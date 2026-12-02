package engine

import (
	"context"
	"encoding/json"
	"encoding/pem"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	mdns "github.com/miekg/dns"
	"github.com/sagernet/sing-box/adapter"
	"github.com/sagernet/sing-box/option"
	"github.com/sagernet/sing-box/protocol/group"
	"github.com/sagernet/sing/service"
)

func TestDNSUpstreamUsesRouter(t *testing.T) {
	for _, network := range []string{"udp", "tcp"} {
		t.Run(network, func(t *testing.T) {
			handler := mdns.HandlerFunc(func(w mdns.ResponseWriter, q *mdns.Msg) {
				reply := new(mdns.Msg)
				reply.SetReply(q)
				if q.Question[0].Name == "negative.fixture." {
					reply.Rcode = mdns.RcodeNameError
				} else if q.Question[0].Qtype == mdns.TypeA {
					reply.Answer = []mdns.RR{&mdns.A{
						Hdr: mdns.RR_Header{Name: q.Question[0].Name, Rrtype: mdns.TypeA, Class: mdns.ClassINET},
						A:   net.IPv4(192, 0, 2, 25),
					}}
				}
				_ = w.WriteMsg(reply)
			})
			local := &mdns.Server{Handler: handler}
			var port int
			if network == "udp" {
				conn, err := net.ListenPacket("udp", "127.0.0.1:0")
				if err != nil {
					t.Fatal(err)
				}
				local.PacketConn = conn
				port = conn.LocalAddr().(*net.UDPAddr).Port
			} else {
				listener, err := net.Listen("tcp", "127.0.0.1:0")
				if err != nil {
					t.Fatal(err)
				}
				local.Listener = listener
				port = listener.Addr().(*net.TCPAddr).Port
			}
			started := make(chan struct{})
			local.NotifyStartedFunc = func() { close(started) }
			go func() { _ = local.ActivateAndServe() }()
			defer local.Shutdown()
			select {
			case <-started:
			case <-time.After(2 * time.Second):
				t.Fatal("DNS fixture did not start")
			}
			for _, mode := range []string{"route", "block", "fallback", "negative"} {
				action := map[string]any{
					"inbound": []string{dnsInternalInbound},
					"domain":  []string{"resolver.fixture"},
					"port":    []int{port},
					"network": []string{network},
					"action":  "route", "outbound": "proxy",
				}
				if mode == "block" {
					action["action"] = "reject"
					delete(action, "outbound")
				}
				host, address := "test.fixture", "127.0.0.1"
				if mode == "negative" {
					host = "negative.fixture"
				}
				if mode == "fallback" {
					address = "127.0.0.2"
				}
				cfg, err := json.Marshal(map[string]any{
					"dns": map[string]any{
						"strategy": "ipv4_only", "final": "dns-policy",
						"servers": []map[string]any{
							{"type": network, "tag": "native", "server": "resolver.fixture", "server_port": port, "detour": "dns-dial"},
							{"type": network, "tag": "backup", "server": "127.0.0.1", "server_port": port},
							{"type": dnsObservedType, "tag": "dns-policy", "server": "native", "fallback": "backup"},
						},
					},
					"route": map[string]any{"rules": []map[string]any{action}, "final": "fallback"},
					"outbounds": []map[string]any{
						{"type": "direct", "tag": "fallback"},
						{"type": "direct", "tag": "selected"},
						{"type": "direct", "tag": "initial"},
						{"type": "selector", "tag": "proxy", "outbounds": []string{"initial", "selected"}},
						{"type": dnsDialType, "tag": "dns-dial", "route": true, "host": "resolver.fixture", "address": address},
					},
				})
				if err != nil {
					t.Fatal(err)
				}
				engine := New()
				if err := engine.Start(cfg); err != nil {
					t.Fatal(err)
				}
				ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
				if mode == "route" {
					router := service.FromContext[adapter.DNSRouter](engine.ctx)
					if _, err := router.Lookup(ctx, "warm.fixture", adapter.DNSQueryOptions{}); err != nil {
						t.Fatal(err)
					}
					outbound, _ := engine.instance.Outbound().Outbound("proxy")
					if !outbound.(*group.Selector).SelectOutbound("selected") {
						t.Fatal("could not switch proxy nodes")
					}
				}
				result := engine.ProbeDNS(ctx, host, "")
				cancel()
				if err := engine.Close(); err != nil {
					t.Fatal(err)
				}
				switch mode {
				case "block", "negative":
					if result.Error == "" || result.Server != "dns-policy" {
						t.Fatalf("%s retried or succeeded: %+v", mode, result)
					}
				case "route":
					if result.Error != "" || result.Server != "dns-policy" ||
						result.Outbound != "selected" || strings.Join(result.IPs, ",") != "192.0.2.25" {
						t.Fatalf("unexpected route or answer: %+v", result)
					}
				case "fallback":
					if result.Error != "" || result.Server != "backup" ||
						strings.Join(result.IPs, ",") != "192.0.2.25" {
						t.Fatalf("transport failure did not reach backup: %+v", result)
					}
				}
			}
		})
	}
}

func TestDNSProbeVerifiesDefaultWhenRuleUsesNativeTransport(t *testing.T) {
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		requests.Add(1)
		w.WriteHeader(http.StatusOK)
	}))
	defer server.Close()
	const host = "split.fixture"
	target := "http://" + net.JoinHostPort(host, strconv.Itoa(server.Listener.Addr().(*net.TCPAddr).Port))
	config := []byte(`{
	  "dns": {
	    "servers": [
	      {"type":"hosts","tag":"default","predefined":{}},
	      {"type":"hosts","tag":"split","predefined":{"split.fixture":["127.0.0.1"]}}
	    ],
	    "rules":[{"domain":["split.fixture"],"action":"route","server":"split"}],
	    "final":"default","strategy":"ipv4_only"
	  },
	  "outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}
	}`)
	engine := New()
	if err := engine.Start(config); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = engine.Close() })
	result := engine.ProbeDNS(context.Background(), host, target)
	if result.Stage != "default" || result.Error == "" || len(result.IPs) != 1 || requests.Load() != 0 {
		t.Fatalf("did not verify the default DNS path before probing connectivity: %+v", result)
	}
}

func TestDNSRegexPreflightUsesGoSyntax(t *testing.T) {
	config := []byte(`{"dns":{"rules":[{"domain_regex":["(?=x)"],"server":"dns"}]}}`)
	if err := ValidateConfig(config); err == nil {
		t.Fatal("accepted a Go-incompatible expression")
	}
}

func TestDNSColdStartDoHKeepsHostnameAndUsesIndependentBootstrap(t *testing.T) {
	var bootstrapQueries atomic.Int32
	bootstrapConn, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	bootstrap := &mdns.Server{
		PacketConn: bootstrapConn,
		Handler: mdns.HandlerFunc(func(w mdns.ResponseWriter, q *mdns.Msg) {
			bootstrapQueries.Add(1)
			reply := new(mdns.Msg)
			reply.SetReply(q)
			if q.Question[0].Qtype == mdns.TypeA {
				reply.Answer = []mdns.RR{&mdns.A{
					Hdr: mdns.RR_Header{Name: q.Question[0].Name, Rrtype: mdns.TypeA, Class: mdns.ClassINET},
					A:   net.IPv4(127, 0, 0, 1),
				}}
			}
			_ = w.WriteMsg(reply)
		}),
	}
	ready := make(chan struct{})
	bootstrap.NotifyStartedFunc = func() { close(ready) }
	go func() { _ = bootstrap.ActivateAndServe() }()
	defer bootstrap.Shutdown()
	select {
	case <-ready:
	case <-time.After(2 * time.Second):
		t.Fatal("bootstrap did not start")
	}

	doh := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, request *http.Request) {
		if request.URL.Path != "/custom-dns" || request.TLS.ServerName == "" ||
			!strings.HasPrefix(request.Host, request.TLS.ServerName+":") {
			http.Error(w, "wrong HTTP or TLS authority", http.StatusBadRequest)
			return
		}
		payload, _ := io.ReadAll(request.Body)
		question := new(mdns.Msg)
		if err := question.Unpack(payload); err != nil {
			http.Error(w, "wrong DNS query", http.StatusBadRequest)
			return
		}
		reply := new(mdns.Msg)
		reply.SetReply(question)
		reply.Answer = []mdns.RR{&mdns.A{
			Hdr: mdns.RR_Header{Name: question.Question[0].Name, Rrtype: mdns.TypeA, Class: mdns.ClassINET},
			A:   net.IPv4(127, 0, 0, 1),
		}}
		answer, _ := reply.Pack()
		w.Header().Set("Content-Type", "application/dns-message")
		_, _ = w.Write(answer)
	}))
	defer doh.Close()
	doHURL, err := url.Parse(doh.URL)
	if err != nil {
		t.Fatal(err)
	}
	port, err := strconv.Atoi(doHURL.Port())
	if err != nil {
		t.Fatal(err)
	}
	probeEndpoint := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	defer probeEndpoint.Close()
	testAddress := strings.Replace(probeEndpoint.URL, "127.0.0.1", "health.fixture", 1)

	for _, pinned := range []bool{false, true} {
		tag := doh.Certificate().DNSNames[0]
		dialer := map[string]any{"type": dnsDialType, "tag": "dial", "route": true}
		if pinned {
			dialer["host"], dialer["address"] = tag, "127.0.0.1"
		} else {
			dialer["resolver"] = "boot"
		}
		engine := New()
		certificate := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: doh.Certificate().Raw})
		cfg, err := json.Marshal(map[string]any{
			"dns": map[string]any{
				"strategy": "ipv4_only", "final": "doh",
				"servers": []map[string]any{
					{"tag": "boot", "type": "udp", "server": "127.0.0.1", "server_port": bootstrapConn.LocalAddr().(*net.UDPAddr).Port},
					{"tag": "doh", "type": dnsObservedType, "server": "tls"},
					{"tag": "tls", "type": "https", "server": tag, "server_port": port,
						"path": "/custom-dns", "detour": "dial", "tls": map[string]any{"server_name": tag, "certificate": []string{string(certificate)}}},
				},
			},
			"outbounds": []map[string]any{{"tag": "direct", "type": "direct"}, dialer},
		})
		if err != nil {
			t.Fatal(err)
		}
		if err := engine.Start(cfg); err != nil {
			t.Fatal(err)
		}
		router := service.FromContext[adapter.DNSRouter](engine.ctx)
		if _, err := router.Lookup(context.Background(), "warm.fixture", adapter.DNSQueryOptions{}); err != nil {
			t.Fatal(err)
		}
		bootstrapQueries.Store(0)
		result := engine.ProbeDNS(context.Background(), "health.fixture", testAddress)
		usedBootstrap := bootstrapQueries.Load() > 0
		if pinned {
			diagnostic := resolveEndpoint(context.Background(), engine.ctx, probeServer{
				address:  "private-node.fixture:443",
				resolver: &option.DomainResolveOptions{Server: "boot"},
			})
			if diagnostic.err != nil || bootstrapQueries.Load() == 0 ||
				strings.Join(diagnostic.addresses, ",") != "127.0.0.1" {
				t.Fatalf("node probe did not use its configured bootstrap: %+v", diagnostic)
			}
		}
		if err := engine.Close(); err != nil {
			t.Fatal(err)
		}
		if result.Error != "" || result.Server != "doh" || result.Outbound != "direct" {
			t.Fatalf("pinned=%v: %+v", pinned, result)
		}
		if pinned == usedBootstrap {
			t.Fatalf("pinned=%v, used bootstrap=%v", pinned, usedBootstrap)
		}
	}
}
