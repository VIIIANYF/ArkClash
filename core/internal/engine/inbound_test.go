package engine

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	corecfg "github.com/VOD-Studio/ArkClash/core/internal/config"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/dns"
	"github.com/metacubex/mihomo/listener"
	"github.com/metacubex/mihomo/tunnel/statistic"
	D "github.com/miekg/dns"
)

func inboundPort(t *testing.T) int {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	p := l.Addr().(*net.TCPAddr).Port
	l.Close()
	return p
}

func inboundReachable(t *testing.T, port int, open bool) {
	t.Helper()
	c, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), time.Second)
	if c != nil {
		c.Close()
	}
	if (err == nil) != open {
		t.Fatalf("port %d open=%v want=%v: %v", port, err == nil, open, err)
	}
}

func TestInboundDetachedAttachDetachAndReload(t *testing.T) {
	opts := lifecycleOptions(t)
	ports := []int{inboundPort(t), inboundPort(t), inboundPort(t), inboundPort(t), inboundPort(t)}
	profile := fmt.Sprintf(`%s
port: %d
mixed-port: %d
dns:
  enable: true
  enhanced-mode: fake-ip
  listen: 127.0.0.1:%d
  nameserver: [1.1.1.1]
listeners:
  - name: CustomHTTP
    type: http
    listen: 127.0.0.1
    port: %d
tunnels:
  - network: [tcp, udp]
    address: 127.0.0.1:%d
    target: 127.0.0.1:9
    proxy: DIRECT
`, lifecycleProfile, ports[0], ports[1], ports[2], ports[3], ports[4])
	opts.Profile = "inbound"
	opts.ConfigPath = lifecycleWriteProfile(t, opts, opts.Profile, profile)
	if err := start(opts); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { hostTunStopError = nil; stop() })
	for _, p := range ports {
		inboundReachable(t, p, false)
	}
	if eng.Status().ListenersOpen {
		t.Fatal("detached start exposed listeners")
	}
	mode, allow := "direct", true
	if err := setRuntimeOptions(&mode, &allow); err != nil {
		t.Fatal(err)
	}
	if !eng.desiredInbound.inbound.AllowLan {
		t.Fatal("detached LAN setting lost")
	}
	if err := reload(opts.ConfigPath, opts.Profile, new(opts.Profile)); err != nil {
		t.Fatal(err)
	}
	for _, p := range ports {
		inboundReachable(t, p, false)
	}
	if err := attachTun(11, tunNetworkOptions{Stack: "gvisor", MTU: 1500, DNSHijacking: true}, hostAttachIdentity()); err != nil {
		t.Fatal(err)
	}
	for _, p := range ports {
		inboundReachable(t, p, true)
	}
	if !eng.Status().ListenersOpen {
		t.Fatal("actual listeners not reported")
	}
	originalTun := eng.tun
	query := new(D.Msg)
	query.SetQuestion("inbound-test.example.", D.TypeA)
	dnsClient := &D.Client{Net: "udp", Timeout: time.Second}
	if reply, _, err := dnsClient.Exchange(query, fmt.Sprintf("127.0.0.1:%d", ports[2])); err != nil || reply == nil || len(reply.Answer) == 0 {
		t.Fatalf("attached DNS query failed: %v", err)
	}
	if err := reload(opts.ConfigPath, opts.Profile, new(opts.Profile)); err != nil {
		t.Fatal(err)
	}
	if eng.tun != originalTun {
		t.Fatal("connected reload replaced platform TUN")
	}
	for _, p := range ports {
		inboundReachable(t, p, true)
	}

	target, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer target.Close()
	accepted := make(chan net.Conn, 1)
	go func() {
		c, err := target.Accept()
		if err == nil {
			accepted <- c
		}
	}()
	c, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", ports[1]))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	fmt.Fprintf(c, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", target.Addr(), target.Addr())
	if err := c.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(c)
	response, err := http.ReadResponse(reader, &http.Request{Method: http.MethodConnect})
	if err != nil || response.StatusCode != http.StatusOK {
		t.Fatalf("CONNECT failed: %v %v", response, err)
	}
	var upstream net.Conn
	select {
	case upstream = <-accepted:
	case <-time.After(2 * time.Second):
		t.Fatal("proxy did not dial local target")
	}
	defer upstream.Close()
	if err := upstream.SetWriteDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	if _, err := io.WriteString(upstream, "ready"); err != nil {
		t.Fatal(err)
	}
	var marker [5]byte
	if _, err := io.ReadFull(reader, marker[:]); err != nil || string(marker[:]) != "ready" {
		t.Fatalf("CONNECT did not forward target data: %q, %v", marker, err)
	}
	var trackerID string
	targetPort := uint16(target.Addr().(*net.TCPAddr).Port)
	statistic.DefaultManager.Range(func(tracker statistic.Tracker) bool {
		if tracker.Info().Metadata.DstPort != targetPort {
			return true
		}
		trackerID = tracker.ID()
		return false
	})
	if trackerID == "" {
		t.Fatal("live forwarded connection was not tracked")
	}
	mapper, service := resolver.DefaultHostMapper, resolver.DefaultService
	before := *eng.Status()
	if err := detachTun(); err != nil {
		t.Fatal(err)
	}
	if statistic.DefaultManager.Get(trackerID) != nil {
		t.Fatal("forwarding tracker survived detach")
	}
	upstream.SetReadDeadline(time.Now().Add(time.Second))
	var b [1]byte
	if _, err := upstream.Read(b[:]); err == nil {
		t.Fatal("accepted forwarding connection survived detach")
	} else if e, ok := err.(net.Error); ok && e.Timeout() {
		t.Fatal("accepted connection was not closed")
	}
	for _, p := range ports {
		inboundReachable(t, p, false)
	}
	if resolver.DefaultHostMapper != mapper || resolver.DefaultService != service {
		t.Fatal("detach rebuilt resolver")
	}
	after := eng.Status()
	if after.ListenersOpen || before.BootID != after.BootID || before.ConfigRevision != after.ConfigRevision {
		t.Fatal("detach changed core identity or leaked listeners")
	}
}

func TestInboundPartialAttachRollsBack(t *testing.T) {
	opts := lifecycleOptions(t)
	busy, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer busy.Close()
	free := inboundPort(t)
	opts.Profile = "partial"
	opts.ConfigPath = lifecycleWriteProfile(t, opts, opts.Profile, fmt.Sprintf("%s\nport: %d\nmixed-port: %d\n", lifecycleProfile, busy.Addr().(*net.TCPAddr).Port, free))
	if err := start(opts); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { stop() })
	if err := attachTun(11, tunNetworkOptions{Stack: "gvisor", MTU: 1500, DNSHijacking: true}, hostAttachIdentity()); err == nil {
		t.Fatal("partial bind failure accepted")
	}
	if eng.tun != nil || businessListenersOpen() {
		t.Fatal("partial attach left resources open")
	}
	inboundReachable(t, free, false)
	if err := busy.Close(); err != nil {
		t.Fatal(err)
	}
	if err := attachTun(11, tunNetworkOptions{Stack: "gvisor", MTU: 1500, DNSHijacking: true}, hostAttachIdentity()); err != nil {
		t.Fatal(err)
	}
	if err := detachTun(); err != nil {
		t.Fatal(err)
	}
}

func TestInboundBusyMixedPortKeepsTun(t *testing.T) {
	for _, scenario := range []struct {
		name     string
		network  string
		override bool
	}{
		{name: "profile_tcp", network: "tcp"},
		{name: "profile_udp", network: "udp"},
		{name: "override_tcp", network: "tcp", override: true},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			mixedTCP := reserveGeneralPort(t)
			defer mixedTCP.Close()
			httpSocket := reserveGeneralPort(t)
			defer httpSocket.Close()
			otherBusy := reserveGeneralPort(t)
			defer otherBusy.Close()
			mixedPort := mixedTCP.Addr().(*net.TCPAddr).Port
			mixedAddress := mixedTCP.Addr().String()
			releaseBusy := mixedTCP.Close
			if scenario.network == "udp" {
				socket, err := net.ListenPacket("udp", mixedAddress)
				if err != nil {
					t.Fatal(err)
				}
				defer socket.Close()
				if err := mixedTCP.Close(); err != nil {
					t.Fatal(err)
				}
				releaseBusy = socket.Close
			}
			freeHTTP := httpSocket.Addr().(*net.TCPAddr).Port
			if err := httpSocket.Close(); err != nil {
				t.Fatal(err)
			}
			opts := lifecycleOptions(t)
			opts.Profile = "mixed-busy"
			profile := fmt.Sprintf("%s\nport: %d\n", lifecycleProfile, freeHTTP)
			if !scenario.override {
				profile += fmt.Sprintf("mixed-port: %d\n", mixedPort)
			}
			opts.ConfigPath = lifecycleWriteProfile(t, opts, opts.Profile, profile)
			if err := start(opts); err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = stop() })
			if scenario.override {
				settings := eng.current.General
				settings.Revision = "mixed-configured"
				settings.Ports = &corecfg.GeneralPorts{HTTP: freeHTTP, Mixed: mixedPort}
				if err := saveGeneralTestSettings(settings); err != nil {
					t.Fatal(err)
				}
			}
			network := tunNetworkOptions{Stack: "gvisor", MTU: 1500, DNSHijacking: true}
			if err := attachTun(11, network, hostAttachIdentity()); err != nil {
				t.Fatalf("attach with busy mixed port: %v", err)
			}
			originalTun := eng.tun
			if originalTun == nil || !eng.Status().ListenersOpen || listener.GetPorts().MixedPort != 0 {
				t.Fatal("expected attached TUN and other listeners with mixed listener skipped")
			}
			inboundReachable(t, freeHTTP, true)
			if scenario.network == "tcp" {
				complement, err := net.ListenPacket("udp", mixedAddress)
				if err != nil {
					t.Fatalf("UDP half of mixed listener stayed open: %v", err)
				}
				_ = complement.Close()
			} else {
				complement, err := net.Listen("tcp", mixedAddress)
				if err != nil {
					t.Fatalf("TCP half of mixed listener stayed open: %v", err)
				}
				_ = complement.Close()
			}
			events, err := os.ReadFile(filepath.Join(opts.HomeDir, "logs", "core.jsonl"))
			if err != nil || !strings.Contains(string(events), `"ev":"mixed_port_skipped"`) {
				t.Fatalf("expected mixed_port_skipped event: %v", err)
			}
			if err := reload(opts.ConfigPath, opts.Profile, &opts.Profile); err != nil {
				t.Fatalf("reload with busy mixed port: %v", err)
			}
			if eng.tun != originalTun || listener.GetPorts().MixedPort != 0 {
				t.Fatal("reload did not preserve the attached TUN with mixed listener skipped")
			}
			inboundReachable(t, freeHTTP, true)
			settings := eng.current.General
			settings.Revision = "mixed-unrelated-save"
			settings.LogLevel = "debug"
			if err := saveGeneralTestSettings(settings); err != nil {
				t.Fatalf("save unrelated settings with busy mixed port: %v", err)
			}
			settings.Revision = "mixed-live-edit"
			settings.Ports = &corecfg.GeneralPorts{HTTP: freeHTTP, Mixed: otherBusy.Addr().(*net.TCPAddr).Port}
			if err := saveGeneralTestSettings(settings); !errors.Is(err, corecfg.ErrGeneralPort) {
				t.Fatalf("live edit to another busy mixed port: %v", err)
			}
			if eng.tun != originalTun || eng.current.General.Revision != "mixed-unrelated-save" {
				t.Fatal("failed live edit replaced the TUN or committed settings")
			}
			if err := detachTun(); err != nil {
				t.Fatal(err)
			}
			if err := releaseBusy(); err != nil {
				t.Fatal(err)
			}
			if err := attachTun(11, network, hostAttachIdentity()); err != nil {
				t.Fatalf("reconnect after releasing mixed port: %v", err)
			}
			inboundReachable(t, mixedPort, true)
			packet, err := net.ListenPacket("udp", mixedAddress)
			if packet != nil {
				_ = packet.Close()
			}
			if !errors.Is(err, syscall.EADDRINUSE) {
				t.Fatalf("reconnected mixed listener did not bind UDP: %v", err)
			}
		})
	}
}

func TestProfileUnbindableDNSListenDegradesGracefullyWithoutBlockingTun(t *testing.T) {
	opts := lifecycleOptions(t)
	// 仅占用 UDP 端口，模拟鸿蒙系统 mDNS 占用 5353/udp 而 TCP 空闲的半绑定冲突场景。
	busyUDP, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer busyUDP.Close()
	busyAddr := busyUDP.LocalAddr().String()
	freeMixed := inboundPort(t)
	opts.Profile = "profile-dns-busy"
	opts.ConfigPath = lifecycleWriteProfile(t, opts, opts.Profile, fmt.Sprintf(`%s
mixed-port: %d
dns:
  enable: true
  enhanced-mode: fake-ip
  listen: %s
  nameserver: [1.1.1.1]
`, lifecycleProfile, freeMixed, busyAddr))
	if err := start(opts); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { stop() })
	if err := attachTun(11, tunNetworkOptions{Stack: "gvisor", MTU: 1500, DNSHijacking: true}, hostAttachIdentity()); err != nil {
		t.Fatalf("profile auxiliary dns.listen conflict must not block TUN attach: %v", err)
	}
	// 半开 TCP DNS 监听必须已回滚清理，业务代理端口仍正常开放。
	if tcp, udp := dns.ArkClashServerSnapshot(); tcp != "" || udp != "" {
		t.Fatalf("half-open DNS listener leaked after fallback: tcp=%q udp=%q", tcp, udp)
	}
	inboundReachable(t, freeMixed, true)
	// 运行事件中应记录跳过的告警事件，便于后续诊断。
	eventBytes, err := os.ReadFile(filepath.Join(opts.HomeDir, "logs", "core.jsonl"))
	if err != nil || !strings.Contains(string(eventBytes), `"ev":"dns_listen_skipped"`) {
		t.Fatalf("expected dns_listen_skipped event in core.jsonl, err=%v content=%s", err, string(eventBytes))
	}
	// 在线修改与 listen 无关的 DNS 覆写（如 nameserver）不应因未生效的配置 dns.listen 失败。
	nextServers := []string{"9.9.9.9"}
	if err := updateDNSOverrides(corecfg.DNSOverrideRequest{
		BootID:           eng.Status().BootID,
		ExpectedRevision: "default",
		Settings: corecfg.DNSOverrideSettings{
			Revision: "servers-only",
			Entries:  corecfg.DNSOverrideEntries{Servers: &nextServers},
		},
	}); err != nil {
		t.Fatalf("updating unrelated DNS override while profile dns.listen skipped failed: %v", err)
	}
	if tcp, udp := dns.ArkClashServerSnapshot(); tcp != "" || udp != "" {
		t.Fatalf("DNS listener unexpectedly opened after unrelated DNS override: tcp=%q udp=%q", tcp, udp)
	}
	if err := detachTun(); err != nil {
		t.Fatal(err)
	}
}

func TestExplicitDNSOverrideListenConflictReportsDetailAndRollsBack(t *testing.T) {
	opts := lifecycleOptions(t)
	busyTCP, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer busyTCP.Close()
	busyAddr := busyTCP.Addr().String()
	opts.Profile = "explicit-dns-busy"
	opts.ConfigPath = lifecycleWriteProfile(t, opts, opts.Profile, lifecycleProfile+"\ndns:\n  enable: true\n  nameserver: [1.1.1.1]\n")
	if err := start(opts); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { stop() })
	// 未连接时显式写入被占用的 dns.listen 覆写，连接时必须回滚并在错误中透传真实绑定失败原因。
	if err := updateDNSOverrides(corecfg.DNSOverrideRequest{
		BootID:           eng.Status().BootID,
		ExpectedRevision: "default",
		Settings: corecfg.DNSOverrideSettings{
			Revision: "explicit-busy",
			Entries:  corecfg.DNSOverrideEntries{Listen: &busyAddr},
		},
	}); err != nil {
		t.Fatal(err)
	}
	err = attachTun(11, tunNetworkOptions{Stack: "gvisor", MTU: 1500, DNSHijacking: true}, hostAttachIdentity())
	if err == nil {
		t.Fatal("explicit DNS override listen conflict must fail attachTun")
	}
	if !strings.Contains(err.Error(), "DNS binding failed") || !strings.Contains(err.Error(), "tcp:") {
		t.Fatalf("expected detailed DNS binding error containing underlying tcp cause, got: %v", err)
	}
	if eng.tun != nil || businessListenersOpen() {
		t.Fatal("explicit DNS binding failure left TUN or listeners open")
	}
}
