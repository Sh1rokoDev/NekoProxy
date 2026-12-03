package engine

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"syscall"
	"time"

	mdns "github.com/miekg/dns"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/dns"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing-tun"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"
)

const dnsObservedType = "neko-dns-observed"

type dnsTransportOptionsKey struct{}

type observedDNSOptions struct {
	Server              string `json:"server"`
	Fallback            string `json:"fallback,omitempty"`
	Rule                int    `json:"rule,omitempty"`
	RuleID              string `json:"rule_id,omitempty"`
	KeepWireGuardBranch bool   `json:"keep_wireguard_branch,omitempty"`
}

type observedDNS struct {
	dns.TransportAdapter
	ctx                 context.Context
	logger              log.ContextLogger
	server              string
	fallback            string
	rule                int
	ruleID              string
	keepWireGuardBranch bool
}

func newObservedDNS(ctx context.Context, logger log.ContextLogger, tag string, opts observedDNSOptions) (adapter.DNSTransport, error) {
	if opts.Server == "" || opts.Server == tag || opts.Fallback == tag || opts.Fallback == opts.Server {
		return nil, errors.New("invalid DNS transport reference")
	}
	dependencies := []string{opts.Server}
	if opts.Fallback != "" {
		dependencies = append(dependencies, opts.Fallback)
	}
	return &observedDNS{
		TransportAdapter: dns.NewTransportAdapter(dnsObservedType, tag, dependencies),
		ctx:              ctx, logger: logger, server: opts.Server, fallback: opts.Fallback,
		rule: opts.Rule, ruleID: opts.RuleID, keepWireGuardBranch: opts.KeepWireGuardBranch,
	}, nil
}

func (*observedDNS) Start(adapter.StartStage, *adapter.Scope) error { return nil }
func (*observedDNS) Close() error                                   { return nil }
func (*observedDNS) Reset()                                         {}

func (d *observedDNS) primary(ctx context.Context) (adapter.DNSTransport, error) {
	if trace := probeTraceFrom(ctx); trace != nil {
		trace.mu.Lock()
		if d.rule > 0 {
			trace.result.Rule = d.rule
			trace.result.RuleID = d.ruleID
		} else if trace.result.Server == "" {
			trace.result.Server = d.Tag()
		}
		trace.mu.Unlock()
	}
	transport, found := service.FromContext[adapter.DNSTransportManager](d.ctx).Transport(d.server)
	if !found {
		return nil, errors.New("DNS transport is unavailable")
	}
	return transport, nil
}

func (d *observedDNS) Exchange(ctx context.Context, message *mdns.Msg) (*mdns.Msg, error) {
	var branch *wireGuardBranch
	if d.keepWireGuardBranch {
		branch = new(wireGuardBranch)
		ctx = context.WithValue(ctx, wireGuardBranchKey{}, branch)
	}
	transport, err := d.primary(ctx)
	if err != nil {
		return nil, err
	}
	if d.fallback == "" {
		return d.exchange(ctx, transport, message)
	}
	limit := 4 * time.Second
	if deadline, ok := ctx.Deadline(); ok {
		limit = min(limit, time.Until(deadline)/2)
	}
	attempt, cancel := context.WithTimeout(ctx, limit)
	response, err := d.exchange(attempt, transport, message.Copy())
	cancel()
	if err == nil || ctx.Err() != nil || !dnsTransportFailure(err) {
		return response, err
	}
	// A failure before the first dial carries no usable branch decision.
	if branch != nil && !branch.hasSelection() {
		return response, err
	}
	fallback, ok := service.FromContext[adapter.DNSTransportManager](d.ctx).Transport(d.fallback)
	if !ok {
		return nil, errors.New("backup DNS transport is unavailable")
	}
	if trace := probeTraceFrom(ctx); trace != nil {
		trace.mu.Lock()
		if trace.result.Server == d.Tag() {
			trace.result.Server = fallback.Tag()
			trace.result.Outbound = ""
		}
		trace.mu.Unlock()
	}
	return d.exchange(ctx, fallback, message)
}

func (d *observedDNS) exchange(ctx context.Context, shared adapter.DNSTransport, message *mdns.Msg) (*mdns.Msg, error) {
	trace := probeTraceFrom(ctx)
	fresh := d.keepWireGuardBranch && d.fallback != ""
	if trace == nil && !fresh {
		return shared.Exchange(ctx, message)
	}
	byTag, _ := d.ctx.Value(dnsTransportOptionsKey{}).(map[string]option.DNSServerOptions)
	logger := d.logger
	if trace != nil {
		byTag, logger = trace.servers, trace.logger
	}
	options, ok := byTag[shared.Tag()]
	if !ok {
		if fresh {
			return nil, errors.New("cannot verify the DNS transport branch")
		}
		return shared.Exchange(ctx, message)
	}
	switch options.Type {
	case "udp", "tcp", "tls", "https", "quic", "h3", wireGuardDNSType:
	default:
		if fresh {
			return nil, errors.New("DNS transport does not support branch verification")
		}
		return shared.Exchange(ctx, message)
	}
	// A pooled connection may have selected a different path. Keep both the
	// probe and branch-checked fallback independent of the live DNS pool.
	registry := service.FromContext[adapter.DNSTransportRegistry](d.ctx)
	transport, err := registry.CreateDNSTransport(d.ctx, logger, options.Tag, options.Type, options.Options)
	if err != nil {
		return nil, err
	}
	scope := adapter.NewScope(ctx, logger)
	defer scope.Close()
	for _, stage := range adapter.ListStartStages {
		if err := scope.Start(options.Tag, transport, stage); err != nil {
			return nil, err
		}
	}
	return transport.Exchange(ctx, message)
}

func (d *observedDNS) ExchangeAsync(ctx context.Context, message *mdns.Msg, callback func(*mdns.Msg, error)) {
	if d.fallback != "" || d.keepWireGuardBranch || probeTraceFrom(ctx) != nil {
		go func() {
			response, err := d.Exchange(ctx, message)
			callback(response, err)
		}()
		return
	}
	transport, err := d.primary(ctx)
	if err != nil {
		callback(nil, err)
		return
	}
	transport.ExchangeAsync(ctx, message, callback)
}

func dnsTransportFailure(err error) bool {
	var netError net.Error
	var socketError *net.OpError
	var errno syscall.Errno
	return errors.Is(err, io.EOF) ||
		errors.Is(err, context.DeadlineExceeded) ||
		(errors.As(err, &socketError) && errors.As(socketError.Err, &errno)) ||
		(errors.As(err, &netError) && netError.Timeout())
}

type DNSProbeResult struct {
	Server           string   `json:"server,omitempty"`
	Outbound         string   `json:"outbound,omitempty"`
	Stage            string   `json:"stage,omitempty"`
	Error            string   `json:"error,omitempty"`
	IPs              []string `json:"ips,omitempty"`
	Rule             int      `json:"rule,omitempty"`
	RuleID           string   `json:"rule_id,omitempty"`
	Address          string   `json:"address,omitempty"`
	Detours          []string `json:"detours,omitempty"`
	WireGuardAddress string   `json:"wireguard_address,omitempty"`
	WireGuardPath    string   `json:"wireguard_path,omitempty"`
}

type dnsProbeKey struct{}
type dnsProbeTrace struct {
	mu      sync.Mutex
	result  DNSProbeResult
	servers map[string]option.DNSServerOptions
	logger  log.ContextLogger
}

func probeTraceFrom(ctx context.Context) *dnsProbeTrace {
	trace, _ := ctx.Value(dnsProbeKey{}).(*dnsProbeTrace)
	return trace
}

func (t *dnsProbeTrace) setOutbound(outbound string) {
	t.mu.Lock()
	t.result.Outbound = outbound
	t.mu.Unlock()
}

func (t *dnsProbeTrace) wireGuardDecision(address netip.Addr, path string) {
	t.mu.Lock()
	t.result.WireGuardAddress = address.String()
	t.result.WireGuardPath = path
	t.mu.Unlock()
}

func (t *dnsProbeTrace) recordDetour(from, to string) {
	t.mu.Lock()
	if t.result.Outbound == "" || t.result.Outbound == from {
		t.result.Outbound = to
	}
	for _, tag := range t.result.Detours {
		if tag == to {
			t.mu.Unlock()
			return
		}
	}
	t.result.Detours = append(t.result.Detours, to)
	t.mu.Unlock()
}

func (t *dnsProbeTrace) stage(stage string) {
	t.mu.Lock()
	t.result.Stage = stage
	t.mu.Unlock()
}

func (t *dnsProbeTrace) snapshot() DNSProbeResult {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.result
}

type dnsProbeTracker struct{}

func (dnsProbeTracker) RoutedConnection(ctx context.Context, conn net.Conn, metadata adapter.InboundContext, _ adapter.Rule, selected adapter.Outbound) net.Conn {
	traceDNSOutbound(ctx, metadata, selected)
	return conn
}

func (dnsProbeTracker) RoutedPacketConnection(ctx context.Context, conn N.PacketConn, metadata adapter.InboundContext, _ adapter.Rule, selected adapter.Outbound) N.PacketConn {
	traceDNSOutbound(ctx, metadata, selected)
	return conn
}

func (dnsProbeTracker) RoutedFlow(context.Context, adapter.InboundContext, adapter.Rule, adapter.Outbound) tun.FlowTracker {
	return nil
}

func traceDNSOutbound(ctx context.Context, metadata adapter.InboundContext, selected adapter.Outbound) {
	trace := probeTraceFrom(ctx)
	if trace == nil || metadata.Inbound != dnsInternalInbound {
		return
	}
	if len(metadata.OutboundChain) > 0 {
		selected = metadata.OutboundChain[len(metadata.OutboundChain)-1]
	}
	trace.setOutbound(selected.Tag())
}

func validateDNSRegex(rules []option.DNSRule) error {
	for _, rule := range rules {
		for _, pattern := range rule.DefaultOptions.DomainRegex {
			if _, err := regexp.Compile(pattern); err != nil {
				return errors.New("invalid Go DNS regular expression")
			}
		}
		if err := validateDNSRegex(rule.LogicalOptions.Rules); err != nil {
			return err
		}
	}
	return nil
}

func (e *Engine) ProbeDNS(ctx context.Context, host, probeURL string) DNSProbeResult {
	e.mu.Lock()
	instance, engineCtx, servers := e.instance, e.ctx, e.dnsByTag
	e.mu.Unlock()
	if instance == nil {
		return DNSProbeResult{Stage: "runtime", Error: "核心未运行"}
	}
	if len(host) > 253 || host == "" {
		return DNSProbeResult{Stage: "dns", Error: "请填写有效的测试域名"}
	}
	if _, valid := mdns.IsDomainName(host); !valid {
		return DNSProbeResult{Stage: "dns", Error: "请填写有效的测试域名"}
	}
	ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	stop := context.AfterFunc(engineCtx, cancel)
	defer stop()
	trace := &dnsProbeTrace{servers: servers, logger: instance.LogFactory().NewLogger("dns-probe")}
	router := service.FromContext[adapter.DNSRouter](engineCtx)
	dnsCtx := context.WithValue(ctx, dnsProbeKey{}, trace)
	addresses, err := router.Lookup(dnsCtx, host, adapter.DNSQueryOptions{
		DisableCache: true, DisableOptimisticCache: true, Timeout: 7 * time.Second,
	})
	result := trace.snapshot()
	if err != nil || len(addresses) == 0 {
		if result.Stage == "" {
			result.Stage = "dns"
		}
		result.Error = "查询失败或没有可用地址，请检查引导解析、上游及路由"
		return result
	}
	result.Stage = ""
	for _, address := range addresses {
		result.IPs = append(result.IPs, address.String())
	}
	if probeURL == "" {
		return result
	}
	manager := service.FromContext[adapter.DNSTransportManager](engineCtx)
	defaultServer := manager.Default()
	if defaultServer != nil && result.Server != defaultServer.Tag() {
		// The user's test hostname may be private or assigned to a split rule.
		// Use a public name for the separate default-path check.
		defaultAddresses, defaultErr := router.Lookup(ctx, "example.com", adapter.DNSQueryOptions{
			Transport: defaultServer, DisableCache: true, DisableOptimisticCache: true, Timeout: 4 * time.Second,
		})
		if defaultErr != nil || len(defaultAddresses) == 0 {
			result.Stage = "default"
			result.Error = "默认 DNS 路径查询失败"
			return result
		}
	}
	target, err := probeTarget(probeURL)
	if err != nil || target.Fqdn != host {
		return DNSProbeResult{Stage: "connection", Error: "连通性测试 URL 须使用测试域名"}
	}
	transport := &http.Transport{
		DisableKeepAlives:   true,
		TLSHandshakeTimeout: 4 * time.Second,
		DialContext: func(dialCtx context.Context, _, _ string) (net.Conn, error) {
			protocol := "http"
			if strings.HasPrefix(probeURL, "https://") {
				protocol = "tls"
			}
			return dialThroughRouter(dialCtx, instance.Router(), N.NetworkTCP, adapter.InboundContext{
				Inbound:     dnsInternalInbound,
				Domain:      host,
				Destination: M.SocksaddrFrom(addresses[0], target.Port),
				Protocol:    protocol,
			})
		},
	}
	defer transport.CloseIdleConnections()
	client := &http.Client{
		Transport:     transport,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, probeURL, nil)
	if err == nil {
		response, requestErr := client.Do(request)
		if requestErr == nil {
			_ = response.Body.Close()
			if dnsProbeHTTPStatus(request.URL, response.StatusCode) {
				return result
			}
		}
	}
	result.Stage = "connection"
	result.Error = "DNS 已返回地址，但无法经当前出站访问连通性测试地址"
	return result
}

func dnsProbeHTTPStatus(target *url.URL, status int) bool {
	if target.Path == "/generate_204" || target.Path == "/gen_204" {
		return status == http.StatusNoContent
	}
	return status >= 200 && status < 300
}
