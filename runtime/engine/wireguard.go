package engine

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"sync"
	"time"

	mdns "github.com/miekg/dns"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	"github.com/sagernet/sing-box/common/dialer"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/dns"
	"github.com/sagernet/sing-box/dns/transport"
	"github.com/sagernet/sing-box/include"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing/common/bufio"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"
)

const wireGuardRouteType = "neko-wireguard-route"
const wireGuardDNSType = "neko-wireguard-dns"

func registerWireGuard(ctx context.Context) context.Context {
	ctx = include.Context(ctx)
	outbound.Register(service.FromContext[adapter.OutboundRegistry](ctx).(*outbound.Registry), wireGuardRouteType, newWireGuardRoute)
	outbound.Register(service.FromContext[adapter.OutboundRegistry](ctx).(*outbound.Registry), dnsDialType, newDNSDial)
	dns.RegisterTransport(service.FromContext[adapter.DNSTransportRegistry](ctx).(*dns.TransportRegistry), wireGuardDNSType, newWireGuardDNS)
	dns.RegisterTransport(service.FromContext[adapter.DNSTransportRegistry](ctx).(*dns.TransportRegistry), dnsObservedType, newObservedDNS)
	return ctx
}

type wireGuardRouteOptions struct {
	Endpoint             string         `json:"endpoint"`
	Physical             string         `json:"physical"`
	Allowed              []netip.Prefix `json:"allowed_ips"`
	Scope                []netip.Prefix `json:"scope,omitempty"`
	FallbackOutsideScope bool           `json:"fallback_outside_scope,omitempty"`
	Resolver             string         `json:"resolver"`
	ProtectWindows       bool           `json:"protect_windows,omitempty"`
	BlockUncovered       bool           `json:"block_uncovered,omitempty"`
}

type wireGuardRoute struct {
	outbound.Adapter
	ctx     context.Context
	options wireGuardRouteOptions
}

func newWireGuardRoute(ctx context.Context, _ adapter.Router, _ log.ContextLogger, tag string, options wireGuardRouteOptions) (adapter.Outbound, error) {
	if options.Endpoint == "" || options.Physical == "" || len(options.Allowed) == 0 ||
		options.FallbackOutsideScope && (len(options.Scope) == 0 || options.BlockUncovered || options.ProtectWindows) {
		return nil, errors.New("invalid WireGuard route options")
	}
	return &wireGuardRoute{outbound.NewAdapter(wireGuardRouteType, tag, []string{N.NetworkTCP, N.NetworkUDP}, []string{options.Endpoint, options.Physical}), ctx, options}, nil
}

func (r *wireGuardRoute) addresses(ctx context.Context, dest M.Socksaddr) ([]netip.Addr, error) {
	if dest.IsIP() {
		return []netip.Addr{dest.Addr}, nil
	}
	if !dest.IsDomain() {
		return nil, errors.New("missing WireGuard route destination")
	}
	var options adapter.DNSQueryOptions
	if r.options.Resolver != "" {
		resolver, ok := service.FromContext[adapter.DNSTransportManager](r.ctx).Transport(r.options.Resolver)
		if !ok {
			return nil, errors.New("WireGuard route DNS is unavailable")
		}
		options.Transport = resolver
	}
	ctx = context.WithValue(ctx, dnsProbeKey{}, (*dnsProbeTrace)(nil))
	return service.FromContext[adapter.DNSRouter](r.ctx).Lookup(withoutWireGuardBranch(ctx), dest.Fqdn, options)
}

func (r *wireGuardRoute) selectPath(addresses []netip.Addr) ([]netip.Addr, bool, error) {
	if len(addresses) == 0 {
		return nil, false, errors.New("WireGuard destination has no addresses")
	}
	covered := r.covered(addresses[0])
	if len(r.options.Scope) != 0 || r.options.BlockUncovered || r.options.ProtectWindows {
		covered = !r.options.FallbackOutsideScope
		for _, address := range addresses {
			if prefixContains(r.options.Scope, address) {
				covered = true
				break
			}
		}
	}
	var candidates []netip.Addr
	for _, address := range addresses {
		if r.accepts(address, covered) {
			candidates = append(candidates, address.Unmap())
		}
	}
	if len(candidates) == 0 {
		return nil, covered, errors.New("destination is outside the WireGuard scope or AllowedIPs")
	}
	return candidates[:min(len(candidates), 4)], covered, nil
}

func prefixContains(prefixes []netip.Prefix, address netip.Addr) bool {
	for _, prefix := range prefixes {
		if prefix.Contains(address.Unmap()) {
			return true
		}
	}
	return false
}

func (r *wireGuardRoute) covered(address netip.Addr) bool {
	return prefixContains(r.options.Allowed, address)
}

func (r *wireGuardRoute) accepts(address netip.Addr, tunnel bool) bool {
	if len(r.options.Scope) == 0 {
		return r.covered(address) == tunnel
	}
	inScope := prefixContains(r.options.Scope, address)
	if tunnel {
		return inScope && r.covered(address)
	}
	return r.options.FallbackOutsideScope && !inScope
}

// DNS retries and alternate upstreams carry this decision for one exchange.
type wireGuardBranchKey struct{}
type wireGuardBranch struct {
	mu       sync.Mutex
	selected bool
	tunnel   bool
}

func withoutWireGuardBranch(ctx context.Context) context.Context {
	return context.WithValue(ctx, wireGuardBranchKey{}, (*wireGuardBranch)(nil))
}

func (b *wireGuardBranch) selectBranch(tunnel bool) bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.selected {
		return b.tunnel == tunnel
	}
	b.tunnel, b.selected = tunnel, true
	return true
}

func (b *wireGuardBranch) hasSelection() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.selected
}

func (r *wireGuardRoute) prepareDial(ctx context.Context, addresses []netip.Addr) ([]netip.Addr, adapter.Outbound, bool, error) {
	candidates, tunnel, err := r.selectPath(addresses)
	if err != nil {
		if trace := probeTraceFrom(ctx); trace != nil {
			trace.stage("allowed_ips")
			if len(addresses) != 0 {
				trace.wireGuardDecision(addresses[0], "rejected")
			}
		}
		return nil, nil, tunnel, err
	}
	if branch, _ := ctx.Value(wireGuardBranchKey{}).(*wireGuardBranch); branch != nil && len(r.options.Scope) != 0 && !branch.selectBranch(tunnel) {
		return nil, nil, tunnel, errors.New("DNS retry would change the selected WireGuard path")
	}
	target, err := r.target(tunnel)
	return candidates, target, tunnel, err
}

func (r *wireGuardRoute) target(covered bool) (adapter.Outbound, error) {
	tag := r.options.Endpoint
	if !covered {
		if r.options.ProtectWindows || r.options.BlockUncovered {
			return nil, errors.New("destination is outside WireGuard AllowedIPs")
		}
		tag = r.options.Physical
	}
	result, ok := service.FromContext[adapter.OutboundManager](r.ctx).Outbound(tag)
	if !ok {
		return nil, errors.New("WireGuard route outbound is unavailable")
	}
	return result, nil
}

func (r *wireGuardRoute) DialContext(ctx context.Context, network string, dest M.Socksaddr) (net.Conn, error) {
	addresses, err := r.addresses(ctx, dest)
	if err != nil {
		return nil, err
	}
	return r.dialAddresses(ctx, network, dest.Port, addresses)
}

// The core may pre-resolve a domain while matching IP rules. Keep all of
// those candidates together so its serial retry cannot change branches.
func (r *wireGuardRoute) DialParallelNetwork(ctx context.Context, network string, dest M.Socksaddr, addresses []netip.Addr, _ *C.NetworkStrategy, _ time.Duration) (net.Conn, error) {
	if len(addresses) == 0 {
		return r.DialContext(ctx, network, dest)
	}
	return r.dialAddresses(ctx, network, dest.Port, addresses)
}

func (r *wireGuardRoute) dialAddresses(ctx context.Context, network string, port uint16, addresses []netip.Addr) (net.Conn, error) {
	addresses, target, tunnel, err := r.prepareDial(ctx, addresses)
	if err != nil {
		return nil, err
	}
	for _, address := range addresses {
		r.recordPath(ctx, address, target.Tag(), tunnel)
		var conn net.Conn
		conn, err = target.DialContext(ctx, network, M.SocksaddrFrom(address, port))
		if err == nil {
			return conn, nil
		}
		if ctx.Err() != nil {
			break
		}
	}
	if trace := probeTraceFrom(ctx); trace != nil && tunnel {
		trace.stage("wireguard_connection")
	}
	return nil, err
}

func (r *wireGuardRoute) recordPath(ctx context.Context, address netip.Addr, target string, tunnel bool) {
	if trace := probeTraceFrom(ctx); trace != nil {
		path := "physical"
		if tunnel {
			path = "wireguard"
		}
		trace.wireGuardDecision(address, path)
		trace.recordDetour(r.Tag(), target)
	}
}

func (r *wireGuardRoute) ListenPacketWithDestination(ctx context.Context, dest M.Socksaddr) (net.PacketConn, netip.Addr, error) {
	addresses, err := r.addresses(ctx, dest)
	if err != nil {
		return nil, netip.Addr{}, err
	}
	return r.listenAddresses(ctx, dest.Port, addresses)
}

func (r *wireGuardRoute) ListenSerialNetworkPacket(ctx context.Context, dest M.Socksaddr, addresses []netip.Addr, _ *C.NetworkStrategy) (net.PacketConn, netip.Addr, error) {
	if len(addresses) == 0 {
		return r.ListenPacketWithDestination(ctx, dest)
	}
	return r.listenAddresses(ctx, dest.Port, addresses)
}

func (r *wireGuardRoute) listenAddresses(ctx context.Context, port uint16, addresses []netip.Addr) (net.PacketConn, netip.Addr, error) {
	addresses, target, tunnel, err := r.prepareDial(ctx, addresses)
	if err != nil {
		return nil, netip.Addr{}, err
	}
	for _, address := range addresses {
		r.recordPath(ctx, address, target.Tag(), tunnel)
		var conn net.PacketConn
		conn, err = target.ListenPacket(ctx, M.SocksaddrFrom(address, port))
		if err == nil {
			return &wireGuardPacketConn{PacketConn: conn, route: r, covered: tunnel}, address, nil
		}
		if ctx.Err() != nil {
			break
		}
	}
	return nil, netip.Addr{}, err
}

// A UDP socket may be used with more than one destination. Do not let a
// packet cross the routing boundary chosen for that socket.
type wireGuardPacketConn struct {
	net.PacketConn
	route   *wireGuardRoute
	covered bool
}

func (c *wireGuardPacketConn) WriteTo(p []byte, destination net.Addr) (int, error) {
	target := M.SocksaddrFromNet(destination)
	if !target.IsIP() || !c.route.accepts(target.Addr, c.covered) {
		return 0, errors.New("UDP destination is outside the selected WireGuard route")
	}
	return c.PacketConn.WriteTo(p, destination)
}

func (r *wireGuardRoute) ListenPacket(ctx context.Context, dest M.Socksaddr) (net.PacketConn, error) {
	conn, address, err := r.ListenPacketWithDestination(ctx, dest)
	if err != nil {
		return nil, err
	}
	resolved := M.SocksaddrFrom(address, dest.Port)
	if resolved == dest {
		return conn, nil
	}
	return bufio.NewNATPacketConn(bufio.NewPacketConn(conn), resolved, dest), nil
}

type wireGuardDNSOptions struct {
	option.DialerOptions
	Servers []netip.Addr `json:"servers"`
	// Android's VPN builder reads search_domains from the same config.
	Search []string `json:"search_domains,omitempty"`
}

type wireGuardDNSUpstream struct {
	udp *transport.UDPTransport
	tcp *transport.TCPTransport
}

type wireGuardDNS struct {
	dns.TransportAdapter
	upstreams []wireGuardDNSUpstream
}

func newWireGuardDNS(ctx context.Context, logger log.ContextLogger, tag string, options wireGuardDNSOptions) (adapter.DNSTransport, error) {
	if len(options.Servers) == 0 {
		return nil, errors.New("WireGuard DNS requires a server")
	}
	d, err := dialer.New(ctx, options.DialerOptions, false)
	if err != nil {
		return nil, err
	}
	t := &wireGuardDNS{
		TransportAdapter: dns.NewTransportAdapter(wireGuardDNSType, tag, nil),
		upstreams:        make([]wireGuardDNSUpstream, 0, len(options.Servers)),
	}
	for _, server := range options.Servers {
		address := M.SocksaddrFrom(server, 53)
		t.upstreams = append(t.upstreams, wireGuardDNSUpstream{
			udp: transport.NewUDPRaw(logger, t.TransportAdapter, d, address),
			tcp: transport.NewTCPRaw(t.TransportAdapter, d, address),
		})
	}
	return t, nil
}

func (t *wireGuardDNS) Start(stage adapter.StartStage, scope *adapter.Scope) error {
	for _, upstream := range t.upstreams {
		if err := upstream.udp.Start(stage, scope); err != nil {
			return err
		}
		if err := upstream.tcp.Start(stage, scope); err != nil {
			return err
		}
	}
	return nil
}
func (t *wireGuardDNS) Reset() {
	for _, upstream := range t.upstreams {
		upstream.udp.Reset()
		upstream.tcp.Reset()
	}
}
func (t *wireGuardDNS) Exchange(ctx context.Context, message *mdns.Msg) (*mdns.Msg, error) {
	var last error
	for _, upstream := range t.upstreams {
		attempt, cancel := context.WithTimeout(ctx, 2*time.Second)
		response, err := upstream.udp.Exchange(attempt, message)
		if err == nil && response.Truncated {
			response, err = upstream.tcp.Exchange(attempt, message)
		}
		cancel()
		if err == nil {
			return response, nil
		}
		last = err
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		if !dnsTransportFailure(err) {
			return nil, err
		}
	}
	return nil, last
}
func (t *wireGuardDNS) ExchangeAsync(ctx context.Context, message *mdns.Msg, callback func(*mdns.Msg, error)) {
	go func() { callback(t.Exchange(ctx, message)) }()
}
