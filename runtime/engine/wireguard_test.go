//go:build with_wireguard && with_gvisor

package engine

import (
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strconv"
	"strings"
	"testing"
	"time"

	mdns "github.com/miekg/dns"
	"github.com/sagernet/gvisor/pkg/buffer"
	"github.com/sagernet/gvisor/pkg/tcpip"
	"github.com/sagernet/gvisor/pkg/tcpip/adapters/gonet"
	"github.com/sagernet/gvisor/pkg/tcpip/link/channel"
	"github.com/sagernet/gvisor/pkg/tcpip/network/ipv4"
	"github.com/sagernet/gvisor/pkg/tcpip/network/ipv6"
	"github.com/sagernet/gvisor/pkg/tcpip/stack"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/log"
	"github.com/sagernet/sing-tun"
	M "github.com/sagernet/sing/common/metadata"
	N "github.com/sagernet/sing/common/network"
	"github.com/sagernet/sing/service"
)

func TestWireGuardRouteThroughRealPeer(t *testing.T) {
	keys := func() (string, string) {
		private, err := ecdh.X25519().GenerateKey(rand.Reader)
		if err != nil {
			t.Fatal(err)
		}
		return base64.StdEncoding.EncodeToString(private.Bytes()), base64.StdEncoding.EncodeToString(private.PublicKey().Bytes())
	}
	serverKey, serverPublic := keys()
	clientKey, clientPublic := keys()
	socket, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	port := socket.LocalAddr().(*net.UDPAddr).Port
	if err := socket.Close(); err != nil {
		t.Fatal(err)
	}
	start := func(options string) *Engine {
		t.Helper()
		engine := New()
		if err := engine.Start([]byte(options)); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = engine.Close() })
		return engine
	}
	secureDNS := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.TLS.ServerName != "example.com" {
			t.Errorf("unexpected TLS server name: %q", r.TLS.ServerName)
		}
		payload, err := io.ReadAll(r.Body)
		if err != nil {
			t.Error(err)
			return
		}
		query := new(mdns.Msg)
		if err := query.Unpack(payload); err != nil || len(query.Question) != 1 {
			t.Errorf("invalid DoH query: %v", err)
			return
		}
		answer := new(mdns.Msg).SetReply(query)
		answer.Answer = []mdns.RR{&mdns.A{
			Hdr: mdns.RR_Header{Name: query.Question[0].Name, Rrtype: mdns.TypeA, Class: mdns.ClassINET},
			A:   net.IPv4(198, 51, 100, 24),
		}}
		packed, err := answer.Pack()
		if err != nil {
			t.Error(err)
			return
		}
		w.Header().Set("Content-Type", "application/dns-message")
		_, _ = w.Write(packed)
	}))
	defer secureDNS.Close()
	certificate := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: secureDNS.Certificate().Raw})
	httpServer := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodConnect {
			conn, rw, err := w.(http.Hijacker).Hijack()
			if err != nil {
				t.Error(err)
				return
			}
			defer conn.Close()
			_, _ = rw.WriteString("HTTP/1.1 200 Connection Established\r\n\r\n")
			_ = rw.Flush()
			if r.Host == "192.0.2.44:443" {
				upstream, err := net.DialTimeout("tcp", secureDNS.Listener.Addr().String(), time.Second)
				if err != nil {
					t.Error(err)
					return
				}
				defer upstream.Close()
				finished := make(chan struct{})
				go func() { _, _ = io.Copy(upstream, rw.Reader); close(finished) }()
				_, _ = io.Copy(conn, upstream)
				_ = conn.Close()
				<-finished
				return
			}
			if _, err := http.ReadRequest(rw.Reader); err != nil {
				t.Error(err)
				return
			}
			_, _ = rw.WriteString("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nvia proxy")
			_ = rw.Flush()
			return
		}
		_, _ = io.WriteString(w, "via peer")
	}))
	defer httpServer.Close()
	_, serverPort, _ := net.SplitHostPort(httpServer.Listener.Addr().String())
	servicePort, _ := strconv.Atoi(serverPort)
	peer := start(fmt.Sprintf(`{"log":{"disabled":true},"outbounds":[{"type":"direct","tag":"direct"}],
	  "dns":{"servers":[{"type":"hosts","tag":"fixture","predefined":{"wireguard.test":["10.67.0.1"]}}]},
	  "route":{"rules":[{"inbound":["peer"],"port":53,"action":"hijack-dns"}],"final":"direct"},
	  "endpoints":[{"type":"wireguard","tag":"peer","system":false,"listen_port":%d,
	    "address":["10.67.0.1/24","fd67::1/64"],"private_key":%q,"peers":[{"public_key":%q,"allowed_ips":["10.67.0.2/32","fd67::2/128"]}]}]}`,
		port, serverKey, clientPublic))
	client := start(fmt.Sprintf(`{"log":{"disabled":true},
	  "dns":{"strategy":"ipv4_only","final":"dns",
	    "servers":[{"type":"neko-wireguard-dns","tag":"dns","servers":["10.67.0.3"],"detour":"direct"},
	      {"type":"hosts","tag":"bootstrap","predefined":{"mixed-node.test":["127.0.0.1","10.67.0.1","fd67::1"]}},
	      {"type":"udp","tag":"routed-dns","server":"10.67.0.3","detour":"dns-dial"},
	      {"type":"neko-dns-observed","tag":"dns-rule-1","server":"routed-dns","rule":1},
	      {"type":"https","tag":"over-proxy","server":"example.com","detour":"fixed-dns-dial","tls":{"enabled":true,"server_name":"example.com","certificate":[%q]}},
	      {"type":"https","tag":"scoped-https","server":"example.com","detour":"scoped-dns-dial","tls":{"enabled":true,"server_name":"example.com","certificate":[%q]}},
	      {"type":"https","tag":"outside-https","server":"example.com","detour":"outside-dns-dial","tls":{"enabled":true,"server_name":"example.com","certificate":[%q]}},
	      {"type":"neko-dns-observed","tag":"dns-rule-2","server":"over-proxy","rule":2},
	      {"type":"neko-dns-observed","tag":"dns-rule-3","server":"scoped-https","fallback":"outside-https","rule":3,"keep_wireguard_branch":true},
	      {"type":"neko-dns-observed","tag":"dns-rule-4","server":"outside-https","rule":4,"keep_wireguard_branch":true}],
	    "rules":[{"domain":["wireguard.test"],"server":"dns-rule-1","action":"route"},
	      {"domain":["international.test"],"server":"dns-rule-2","action":"route"},
	      {"domain":["scoped.test"],"server":"dns-rule-3","action":"route"},
	      {"domain":["outside.test"],"server":"dns-rule-4","action":"route"}]},
	  "outbounds":[{"type":"direct","tag":"physical"},{"type":"neko-wireguard-route","tag":"direct","endpoint":"wg","physical":"physical","allowed_ips":["10.67.0.0/24","fd67::/64"],"resolver":"dns"},
	    {"type":"neko-dns-dial","tag":"dns-dial","route":true},
	    {"type":"neko-dns-dial","tag":"fixed-dns-dial","outbound":"strict-proxy","address":"192.0.2.44"},
	    {"type":"neko-dns-dial","tag":"scoped-dns-dial","outbound":"scoped-proxy","address":"192.0.2.44"},
	    {"type":"neko-dns-dial","tag":"outside-dns-dial","outbound":"outside-proxy","address":"192.0.2.44"},
	    {"type":"neko-wireguard-route","tag":"strict-wg","endpoint":"wg","physical":"physical","allowed_ips":["10.67.0.0/24","fd67::/64"],"block_uncovered":true},
	    {"type":"neko-wireguard-route","tag":"scoped-wg","endpoint":"wg","physical":"physical","allowed_ips":["10.67.0.0/24","fd67::/64"],"scope":["10.67.0.0/24"],"fallback_outside_scope":true,"resolver":"bootstrap"},
	    {"type":"http","tag":"scoped-proxy","server":"mixed-node.test","server_port":%d,"detour":"scoped-wg"},
	    {"type":"http","tag":"outside-proxy","server":"127.0.0.1","server_port":%d,"detour":"scoped-wg"},
	    {"type":"http","tag":"strict-proxy","server":"10.67.0.1","server_port":%d,"detour":"strict-wg"},
	    {"type":"http","tag":"proxy","server":"10.67.0.1","server_port":%d,"detour":"direct"},
	    {"type":"http","tag":"proxy-unmatched","server":"127.0.0.1","server_port":%d,"detour":"direct"}],
	  "endpoints":[{"type":"wireguard","tag":"wg","system":false,"address":["10.67.0.2/24","fd67::2/64"],"private_key":%q,
	    "peers":[{"address":"127.0.0.1","port":%d,"public_key":%q,"allowed_ips":["10.67.0.0/24","fd67::/64"]}]}],
	  "route":{"final":"direct","default_domain_resolver":{"server":"dns"},"rules":[
	    {"inbound":["wg"],"action":"reject"},
	    {"inbound":["tun-in"],"port":53,"action":"hijack-dns"},
	    {"inbound":["tun-in"],"ip_cidr":["10.67.0.0/24","fd67::/64"],"action":"route","outbound":"wg"}]}}`,
		string(certificate), string(certificate), string(certificate), servicePort, servicePort, servicePort, servicePort, servicePort, clientKey, port, serverPublic))
	get := func(tag, destination, want string) {
		t.Helper()
		outbound, ok := client.instance.Outbound().Outbound(tag)
		if !ok {
			t.Fatalf("missing outbound %s", tag)
		}
		httpClient := http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{
			DisableKeepAlives: true,
			DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
				return outbound.DialContext(ctx, network, M.ParseSocksaddr(address))
			},
		}}
		response, err := httpClient.Get("http://" + destination)
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		if body, err := io.ReadAll(response.Body); err != nil || string(body) != want {
			t.Fatalf("outbound %s: response %q, err %v", tag, body, err)
		}
	}
	get("direct", "10.67.0.1:"+serverPort, "via peer")
	get("direct", "wireguard.test:"+serverPort, "via peer")
	get("proxy", "192.0.2.1:80", "via proxy")
	get("scoped-proxy", "192.0.2.1:80", "via proxy")
	get("outside-proxy", "192.0.2.1:80", "via proxy")
	if result := client.ProbeDNS(context.Background(), "wireguard.test", ""); result.Error != "" || len(result.IPs) != 1 || result.IPs[0] != "10.67.0.1" || result.Rule != 1 || result.Outbound != "wg" {
		t.Fatalf("routed DNS did not use the WireGuard peer: %+v", result)
	}
	if result := client.ProbeDNS(context.Background(), "international.test", ""); result.Error != "" || len(result.IPs) != 1 || result.IPs[0] != "198.51.100.24" || result.Rule != 2 || result.Outbound != "strict-proxy" {
		t.Fatalf("DNS did not use the pinned HTTPS resolver through both hops: %+v", result)
	}
	for _, entry := range []struct{ host, path, ip string }{
		{"scoped.test", "wireguard", "10.67.0.1"},
		{"outside.test", "physical", "127.0.0.1"},
	} {
		result := client.ProbeDNS(context.Background(), entry.host, "")
		if result.Error != "" || len(result.IPs) != 1 || result.IPs[0] != "198.51.100.24" ||
			result.WireGuardAddress != entry.ip || result.WireGuardPath != entry.path || result.Address != "192.0.2.44" {
			t.Fatalf("%s used the wrong first hop: %+v", entry.host, result)
		}
	}
	dnsRouter := service.FromContext[adapter.DNSRouter](client.ctx)
	lookup := func(host string) ([]netip.Addr, error) {
		t.Helper()
		return dnsRouter.Lookup(context.Background(), host, adapter.DNSQueryOptions{
			DisableCache: true, DisableOptimisticCache: true, Timeout: 1200 * time.Millisecond,
		})
	}
	// Warm the physical transport so a cross-branch fallback could reuse it.
	for _, host := range []string{"outside.test", "scoped.test"} {
		if ips, err := lookup(host); err != nil || len(ips) != 1 || ips[0].String() != "198.51.100.24" {
			t.Fatalf("ordinary DNS lookup %s: %v, %v", host, ips, err)
		}
	}
	strict, _ := client.instance.Outbound().Outbound("strict-wg")
	if conn, err := strict.DialContext(context.Background(), "tcp", M.ParseSocksaddr(httpServer.Listener.Addr().String())); err == nil {
		_ = conn.Close()
		t.Fatal("strict WireGuard allowed an uncovered TCP address")
	}
	probe := func(destination string) map[string]any {
		t.Helper()
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		return client.Test(ctx, []string{"wg"}, "http://"+destination)["wg"].(map[string]any)
	}
	if result := probe("wireguard.test:" + serverPort); result["delay"] == nil {
		t.Fatalf("WireGuard endpoint probe failed: %v", result)
	}
	if result := probe(httpServer.Listener.Addr().String()); result["error"] == nil || result["delay"] != nil {
		t.Fatalf("WireGuard endpoint probe reached an uncovered destination: %v", result)
	}
	t.Run("TLS over IPv4 packets", func(t *testing.T) {
		testWireGuardHTTPSFromTun(t, client.instance.Router(), "127.0.0.1:0", "172.19.0.1/30", "10.67.0.1", ipv4.ProtocolNumber)
	})
	t.Run("TLS over IPv6 packets", func(t *testing.T) {
		testWireGuardHTTPSFromTun(t, client.instance.Router(), "[::1]:0", "fdfe:dcba:9876::1/126", "fd67::1", ipv6.ProtocolNumber)
	})
	if err := peer.Close(); err != nil {
		t.Fatal(err)
	}
	dnsCtx, stopDNS := context.WithTimeout(context.Background(), 300*time.Millisecond)
	dnsResult := client.ProbeDNS(dnsCtx, "wireguard.test", "")
	stopDNS()
	if dnsResult.Error == "" {
		t.Fatalf("routed DNS answered without the WireGuard peer: %+v", dnsResult)
	}
	proxyDNSCtx, stopProxyDNS := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer stopProxyDNS()
	if result := client.ProbeDNS(proxyDNSCtx, "international.test", ""); result.Error == "" {
		t.Fatalf("strict DNS answered without the WireGuard peer: %+v", result)
	}
	partialCtx, stopPartial := context.WithTimeout(context.Background(), 900*time.Millisecond)
	defer stopPartial()
	if result := client.ProbeDNS(partialCtx, "scoped.test", ""); result.Error == "" || result.WireGuardPath != "wireguard" {
		t.Fatalf("a failed in-scope DNS request changed branches: %+v", result)
	}
	if result := client.ProbeDNS(context.Background(), "outside.test", ""); result.Error != "" || result.WireGuardPath != "physical" {
		t.Fatalf("an out-of-scope DNS request needs the physical path: %+v", result)
	}
	if ips, err := lookup("scoped.test"); err == nil || len(ips) != 0 {
		t.Fatalf("ordinary DNS lookup reused a fallback from another branch: %v, %v", ips, err)
	}
	if ips, err := lookup("outside.test"); err != nil || len(ips) != 1 {
		t.Fatalf("ordinary out-of-scope DNS lookup failed: %v, %v", ips, err)
	}
	get("outside-proxy", "192.0.2.1:80", "via proxy")
	scoped, _ := client.instance.Outbound().Outbound("scoped-proxy")
	connectionCtx, stopConnection := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer stopConnection()
	if conn, err := scoped.DialContext(connectionCtx, N.NetworkTCP, M.ParseSocksaddr("192.0.2.1:80")); err == nil {
		_ = conn.Close()
		t.Fatal("an in-scope business connection changed branches after WG stopped")
	}
	scopedRoute, _ := client.instance.Outbound().Outbound("scoped-wg")
	resolvedCtx, stopResolved := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer stopResolved()
	preResolved := []netip.Addr{netip.MustParseAddr("127.0.0.1"), netip.MustParseAddr("10.67.0.1")}
	if conn, err := scopedRoute.(*wireGuardRoute).DialParallelNetwork(resolvedCtx, N.NetworkTCP,
		M.ParseSocksaddr("mixed-node.test:"+serverPort), preResolved, nil, 0); err == nil {
		_ = conn.Close()
		t.Fatal("pre-resolved domain candidates changed branches after WG stopped")
	}
	get("direct", httpServer.Listener.Addr().String(), "via peer")
	get("proxy-unmatched", "192.0.2.1:80", "via proxy")
	outbound, _ := client.instance.Outbound().Outbound("direct")
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	conn, err := outbound.DialContext(ctx, "tcp", M.SocksaddrFrom(netip.MustParseAddr("10.67.0.1"), uint16(servicePort)))
	if err == nil {
		conn.Close()
		t.Fatal("covered destination unexpectedly connected after the WireGuard peer stopped")
	}
}

func TestWireGuardScopeKeepsMixedAddressCandidatesOnOneBranch(t *testing.T) {
	route := wireGuardRoute{options: wireGuardRouteOptions{
		Allowed:              []netip.Prefix{netip.MustParsePrefix("10.0.0.0/24"), netip.MustParsePrefix("fd00::/64")},
		Scope:                []netip.Prefix{netip.MustParsePrefix("10.0.0.0/24"), netip.MustParsePrefix("fd00::/64")},
		FallbackOutsideScope: true,
	}}
	outside := netip.MustParseAddr("192.0.2.1")
	inside := netip.MustParseAddr("fd00::5")
	candidates, tunnel, err := route.selectPath([]netip.Addr{outside, inside})
	if err != nil || !tunnel || len(candidates) != 1 || candidates[0] != inside {
		t.Fatalf("mixed candidates: %v, %v, %v", candidates, tunnel, err)
	}
	if route.accepts(outside, true) || route.accepts(inside, false) {
		t.Fatal("UDP can cross a selected branch")
	}
	candidates, tunnel, err = route.selectPath([]netip.Addr{outside})
	if err != nil || tunnel || len(candidates) != 1 || candidates[0] != outside {
		t.Fatalf("outside candidates: %v, %v, %v", candidates, tunnel, err)
	}
	route.options.Allowed = route.options.Allowed[:1]
	if _, tunnel, err := route.selectPath([]netip.Addr{outside, inside}); err == nil || !tunnel {
		t.Fatal("an address in scope without an eligible peer switched to physical")
	}
}

// Feed packets from a separate client TCP stack through the same dispatcher
// used by the Windows system TUN, without requiring a driver or elevation.
func testWireGuardHTTPSFromTun(t *testing.T, router adapter.Router, loopback, source, destination string, protocol tcpip.NetworkProtocolNumber) {
	t.Helper()
	payload := strings.Repeat("HTTPS over WireGuard\n", 4096)
	listener, err := net.Listen("tcp", loopback)
	if err != nil {
		t.Fatal(err)
	}
	server := &httptest.Server{Listener: listener, Config: &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if body, err := io.ReadAll(r.Body); err != nil || string(body) != payload {
			http.Error(w, "bad request body", http.StatusBadRequest)
			return
		}
		_, _ = io.WriteString(w, payload)
	})}}
	server.StartTLS()
	defer server.Close()
	port := uint16(server.Listener.Addr().(*net.TCPAddr).Port)
	link := channel.New(256, 1408, "")
	ipStack, err := tun.NewGVisorStackWithOptions(link, stack.NICOptions{}, false)
	if err != nil {
		t.Fatal(err)
	}
	defer ipStack.Close()
	prefix := netip.MustParsePrefix(source)
	if err := ipStack.AddProtocolAddress(tun.DefaultNIC, tcpip.ProtocolAddress{
		Protocol:          protocol,
		AddressWithPrefix: tcpip.AddressWithPrefix{Address: tun.AddressFromAddr(prefix.Addr()), PrefixLen: prefix.Bits()},
	}, stack.AddressProperties{}); err != nil {
		t.Fatal(err)
	}
	dispatcher := tun.NewForwardDispatcher(tunTCPHandler{router: router}, tunTCPWriteback{link, protocol}, log.NewNOPFactory().Logger(), 0, 0)
	defer dispatcher.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	readDone := make(chan struct{})
	defer func() {
		cancel()
		<-readDone
	}()
	go func() {
		defer close(readDone)
		for {
			packet := link.ReadContext(ctx)
			if packet == nil {
				return
			}
			view := packet.ToView()
			packet.DecRef()
			forwarded := dispatcher.Dispatch(view.AsSlice())
			dispatcher.Flush()
			view.Release()
			if !forwarded {
				t.Error("TUN packet did not take the WireGuard packet path")
				cancel()
				return
			}
		}
	}()
	transport := server.Client().Transport.(*http.Transport).Clone()
	defer transport.CloseIdleConnections()
	transport.DialContext = func(ctx context.Context, network, address string) (net.Conn, error) {
		return gonet.DialContextTCP(ctx, ipStack, tcpip.FullAddress{
			NIC: tun.DefaultNIC, Addr: tun.AddressFromAddr(netip.MustParseAddr(destination)), Port: port,
		}, protocol)
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, server.URL, strings.NewReader(payload))
	if err != nil {
		t.Fatal(err)
	}
	response, err := (&http.Client{Transport: transport}).Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if body, err := io.ReadAll(response.Body); err != nil || response.StatusCode != http.StatusOK || string(body) != payload {
		t.Fatalf("HTTPS through WireGuard: HTTP %d, %d bytes, err %v", response.StatusCode, len(body), err)
	}
}

type tunTCPHandler struct {
	tun.Handler
	router adapter.Router
}

func (h tunTCPHandler) JudgeFlow(_ uint8, source, destination netip.AddrPort, firstPacket []byte) tun.FlowVerdict {
	result := h.router.PreMatch(adapter.InboundContext{
		Inbound: "tun-in", InboundType: "tun", Network: N.NetworkTCP,
		Source: M.SocksaddrFromNetIP(source), Destination: M.SocksaddrFromNetIP(destination),
	}, firstPacket)
	if port, ok := result.Outbound.(tun.Port); result.Action == adapter.PreMatchFlow && ok {
		return tun.FlowVerdict{Action: tun.ActionFlow, Port: port}
	}
	return tun.FlowVerdict{Action: tun.ActionAccept}
}

type tunTCPWriteback struct {
	link     *channel.Endpoint
	protocol tcpip.NetworkProtocolNumber
}

func (tunTCPWriteback) ReturnHeadroom() int { return 0 }

func (w tunTCPWriteback) WriteReturnPackets(packets [][]byte) error {
	for _, data := range packets {
		packet := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(data)})
		w.link.InjectInbound(w.protocol, packet)
		packet.DecRef()
	}
	return nil
}

func TestWireGuardRouteRejectsUncoveredWhenProtected(t *testing.T) {
	var options wireGuardRouteOptions
	if err := json.Unmarshal([]byte(`{"allowed_ips":["0.0.0.0/0"],"protect_windows":true}`), &options); err != nil {
		t.Fatal(err)
	}
	route := &wireGuardRoute{options: options}
	_, err := route.target(route.covered(netip.MustParseAddr("2001:db8::1")))
	if err == nil || !strings.Contains(err.Error(), "outside WireGuard") {
		t.Fatalf("uncovered protected destination: %v", err)
	}
}
