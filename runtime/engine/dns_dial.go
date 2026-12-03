package engine

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"sync"
	"time"

	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/adapter/outbound"
	C "github.com/sagernet/sing-box/constant"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/protocol/group"
	"github.com/sagernet/sing-box/route/rule"
	"github.com/sagernet/sing/common/bufio"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/common/pipe"
	"github.com/sagernet/sing/service"
)

const (
	dnsDialType        = "neko-dns-dial"
	dnsInternalInbound = "neko-dns-upstream"
)

type dnsDialOptions struct {
	Outbound string     `json:"outbound,omitempty"`
	Route    bool       `json:"route,omitempty"`
	Address  netip.Addr `json:"address,omitempty"`
	Host     string     `json:"host,omitempty"`
	Resolver string     `json:"resolver,omitempty"`
	Strategy string     `json:"strategy,omitempty"`
}

type dnsDialOutbound struct {
	outbound.Adapter
	ctx    context.Context
	router adapter.Router
	opts   dnsDialOptions
}

func newDNSDial(ctx context.Context, router adapter.Router, _ log.ContextLogger, tag string, opts dnsDialOptions) (adapter.Outbound, error) {
	if (opts.Outbound != "") == opts.Route || opts.Outbound == tag {
		return nil, errors.New("DNS dialer requires a fixed outbound or routing")
	}
	if opts.Address.IsValid() && opts.Resolver != "" {
		return nil, errors.New("DNS dialer cannot use both an address and a resolver")
	}
	var dependencies []string
	if opts.Outbound != "" {
		dependencies = []string{opts.Outbound}
	}
	return &dnsDialOutbound{
		Adapter: outbound.NewAdapter(dnsDialType, tag, []string{N.NetworkTCP, N.NetworkUDP}, dependencies),
		ctx:     ctx, router: router, opts: opts,
	}, nil
}

type dnsDialKey struct{}
type dnsDialStack struct {
	tag    string
	parent *dnsDialStack
}

func (d *dnsDialOutbound) DialContext(ctx context.Context, network string, dest M.Socksaddr) (net.Conn, error) {
	stack, _ := ctx.Value(dnsDialKey{}).(*dnsDialStack)
	for ancestor := stack; ancestor != nil; ancestor = ancestor.parent {
		if ancestor.tag == d.Tag() {
			return nil, errors.New("recursive DNS upstream connection")
		}
	}
	ctx = context.WithValue(ctx, dnsDialKey{}, &dnsDialStack{d.Tag(), stack})
	if d.opts.Address.IsValid() {
		return d.dial(ctx, network, dest.Port, d.opts.Address, d.opts.Host)
	}
	if dest.IsIP() {
		return d.dial(ctx, network, dest.Port, dest.Addr, "")
	}
	manager := service.FromContext[adapter.DNSTransportManager](d.ctx)
	transport, ok := manager.Transport(d.opts.Resolver)
	if !ok || d.opts.Resolver == "" {
		return nil, errors.New("DNS upstream requires an independent bootstrap resolver")
	}
	strategy := C.DomainStrategyPreferIPv4
	switch d.opts.Strategy {
	case "ipv4_only":
		strategy = C.DomainStrategyIPv4Only
	case "ipv6_only":
		strategy = C.DomainStrategyIPv6Only
	}
	options := adapter.DNSQueryOptions{Transport: transport, Strategy: strategy}
	trace := probeTraceFrom(ctx)
	lookupCtx := withoutWireGuardBranch(ctx)
	if trace != nil {
		options.DisableCache = true
		options.DisableOptimisticCache = true
		lookupCtx = context.WithValue(lookupCtx, dnsProbeKey{}, (*dnsProbeTrace)(nil))
	}
	addresses, err := service.FromContext[adapter.DNSRouter](d.ctx).Lookup(lookupCtx, dest.Fqdn, options)
	if err != nil {
		if trace != nil {
			trace.stage("bootstrap")
		}
		return nil, fmt.Errorf("bootstrap lookup: %w", err)
	}
	if len(addresses) == 0 {
		return nil, errors.New("bootstrap returned no address")
	}
	if d.opts.Route {
		// Legacy custom configurations make one policy decision per upstream.
		return d.dial(ctx, network, dest.Port, addresses[0], dest.Fqdn)
	}
	if next, ok := service.FromContext[adapter.OutboundManager](d.ctx).Outbound(d.opts.Outbound); ok {
		if route, ok := next.(*wireGuardRoute); ok {
			if trace != nil {
				trace.setOutbound(route.Tag())
			}
			return route.dialAddresses(ctx, network, dest.Port, addresses)
		}
	}
	for _, address := range addresses[:min(len(addresses), 4)] {
		var conn net.Conn
		conn, err = d.dial(ctx, network, dest.Port, address, dest.Fqdn)
		if err == nil {
			return conn, nil
		}
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
	}
	return nil, err
}

func (d *dnsDialOutbound) ListenPacket(ctx context.Context, dest M.Socksaddr) (net.PacketConn, error) {
	conn, err := d.DialContext(ctx, N.NetworkUDP, dest)
	if err != nil {
		return nil, err
	}
	return bufio.NewUnbindPacketConnWithAddr(conn, dest), nil
}

func (d *dnsDialOutbound) dial(ctx context.Context, network string, port uint16, address netip.Addr, domain string) (net.Conn, error) {
	destination := M.SocksaddrFrom(address.Unmap(), port)
	trace := probeTraceFrom(ctx)
	if !d.opts.Route {
		manager := service.FromContext[adapter.OutboundManager](d.ctx)
		next, ok := manager.Outbound(d.opts.Outbound)
		if !ok {
			return nil, errors.New("DNS outbound is unavailable")
		}
		if trace != nil {
			trace.mu.Lock()
			trace.result.Address = address.String()
			trace.result.Detours = nil
			trace.mu.Unlock()
			trace.setOutbound(group.RealTag(next, network))
		}
		return next.DialContext(ctx, network, destination)
	}
	return dialThroughRouter(ctx, d.router, network, adapter.InboundContext{
		Inbound: dnsInternalInbound, Destination: destination, Domain: domain, UDPConnect: true,
	})
}

type routeHandshake struct {
	once sync.Once
	done chan error
}

func (h *routeHandshake) finish(err error) { h.once.Do(func() { h.done <- err }) }
func (h *routeHandshake) HandshakeSuccess() error {
	h.finish(nil)
	return nil
}

type routedStream struct {
	net.Conn
	*routeHandshake
}

type routedPacket struct {
	N.NetPacketConn
	*routeHandshake
}

func dialThroughRouter(ctx context.Context, router adapter.Router, network string, metadata adapter.InboundContext) (net.Conn, error) {
	handshake := &routeHandshake{done: make(chan error, 1)}
	var client, server net.Conn
	if network == N.NetworkUDP {
		client, server = newDatagramPair(metadata.Destination)
		go router.RoutePacketConnectionEx(ctx, &routedPacket{
			bufio.NewUnbindPacketConnWithAddr(server, metadata.Destination), handshake,
		}, metadata, handshake.finish)
	} else {
		client, server = net.Pipe()
		go router.RouteConnectionEx(ctx, &routedStream{server, handshake}, metadata, handshake.finish)
	}
	select {
	case err := <-handshake.done:
		if err == nil {
			return client, nil
		}
		_ = client.Close()
		if rule.IsRejected(err) {
			if trace := probeTraceFrom(ctx); trace != nil {
				trace.stage("route")
			}
			return nil, errors.New("connection blocked by a routing rule")
		}
		return nil, err
	case <-ctx.Done():
		_ = client.Close()
		return nil, ctx.Err()
	}
}

// A connected UDP pair keeps one write per datagram and uses no OS socket.
type dnsDatagramConn struct {
	in, out     chan []byte
	done, peer  chan struct{}
	once        sync.Once
	read, write pipe.Deadline
	remote      net.Addr
}

func newDatagramPair(destination M.Socksaddr) (net.Conn, net.Conn) {
	ab, ba := make(chan []byte), make(chan []byte)
	a, b := make(chan struct{}), make(chan struct{})
	return &dnsDatagramConn{
		in: ba, out: ab, done: a, peer: b, remote: destination.UDPAddr(),
		read: pipe.MakeDeadline(), write: pipe.MakeDeadline(),
	}, &dnsDatagramConn{
		in: ab, out: ba, done: b, peer: a, remote: destination.UDPAddr(),
		read: pipe.MakeDeadline(), write: pipe.MakeDeadline(),
	}
}

func (c *dnsDatagramConn) Read(p []byte) (int, error) {
	select {
	case data := <-c.in:
		return copy(p, data), nil
	case <-c.done:
		return 0, net.ErrClosed
	case <-c.peer:
		return 0, io.EOF
	case <-c.read.Wait():
		return 0, os.ErrDeadlineExceeded
	}
}

func (c *dnsDatagramConn) Write(p []byte) (int, error) {
	data := append([]byte(nil), p...)
	select {
	case c.out <- data:
		return len(p), nil
	case <-c.done:
		return 0, net.ErrClosed
	case <-c.peer:
		return 0, net.ErrClosed
	case <-c.write.Wait():
		return 0, os.ErrDeadlineExceeded
	}
}

func (c *dnsDatagramConn) Close() error {
	c.once.Do(func() { close(c.done) })
	return nil
}
func (c *dnsDatagramConn) LocalAddr() net.Addr  { return &net.UDPAddr{IP: net.IPv4zero} }
func (c *dnsDatagramConn) RemoteAddr() net.Addr { return c.remote }
func (c *dnsDatagramConn) SetDeadline(t time.Time) error {
	c.read.Set(t)
	c.write.Set(t)
	return nil
}
func (c *dnsDatagramConn) SetReadDeadline(t time.Time) error {
	c.read.Set(t)
	return nil
}
func (c *dnsDatagramConn) SetWriteDeadline(t time.Time) error {
	c.write.Set(t)
	return nil
}
