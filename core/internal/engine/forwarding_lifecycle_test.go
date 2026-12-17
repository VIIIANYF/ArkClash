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
	"sync/atomic"
	"testing"
	"time"

	corecfg "github.com/VOD-Studio/ArkClash/core/internal/config"
	"github.com/metacubex/http"
	"github.com/metacubex/http/httptest"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

type forwardingCloseErrorConn struct {
	net.Conn
	err error
}

func (conn *forwardingCloseErrorConn) Close() error {
	_ = conn.Conn.Close()
	return conn.err
}

func forwardingBlockedSocks(t *testing.T) (int, <-chan struct{}, <-chan struct{}) {
	t.Helper()
	server, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	entered, closed := make(chan struct{}, 8), make(chan struct{}, 8)
	accepted := make(chan struct{})
	var mu sync.Mutex
	clients := make(map[net.Conn]struct{})
	var workers sync.WaitGroup
	go func() {
		defer close(accepted)
		for {
			client, err := server.Accept()
			if err != nil {
				return
			}
			mu.Lock()
			clients[client] = struct{}{}
			mu.Unlock()
			workers.Add(1)
			go func() {
				defer workers.Done()
				defer func() {
					_ = client.Close()
					mu.Lock()
					delete(clients, client)
					mu.Unlock()
				}()
				_ = client.SetDeadline(time.Now().Add(5 * time.Second))
				var greeting [2]byte
				if _, err := io.ReadFull(client, greeting[:]); err != nil || greeting[0] != 5 {
					return
				}
				if _, err := io.CopyN(io.Discard, client, int64(greeting[1])); err != nil {
					return
				}
				// 故意不回复认证协商：实际拨号尚未成为 statistic tracker。
				entered <- struct{}{}
				_, _ = io.Copy(io.Discard, client)
				closed <- struct{}{}
			}()
		}
	}()
	t.Cleanup(func() {
		_ = server.Close()
		<-accepted
		mu.Lock()
		for client := range clients {
			_ = client.Close()
		}
		mu.Unlock()
		workers.Wait()
	})
	return server.Addr().(*net.TCPAddr).Port, entered, closed
}

func forwardingCoreFixture(t *testing.T, socksPort int) (corecfg.StartOptions, []int) {
	t.Helper()
	options := lifecycleOptions(t)
	ports := []int{inboundPort(t), inboundPort(t), inboundPort(t), inboundPort(t), inboundPort(t)}
	profile := fmt.Sprintf(`mode: rule
log-level: silent
port: %d
mixed-port: %d
proxies:
  - name: Blocked
    type: socks5
    server: 127.0.0.1
    port: %d
    udp: true
listeners:
  - name: CustomHTTP
    type: http
    listen: 127.0.0.1
    port: %d
tunnels:
  - network: [tcp]
    address: 127.0.0.1:%d
    target: 127.0.0.1:9
    proxy: Blocked
  - network: [udp]
    address: 127.0.0.1:%d
    target: 127.0.0.1:9
    proxy: Blocked
rules: ['MATCH,Blocked']
`, ports[0], ports[1], socksPort, ports[2], ports[3], ports[4])
	options.Profile = "forwarding"
	options.ConfigPath = lifecycleWriteProfile(t, options, options.Profile, profile)
	if err := start(options); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = detachTun()
		eng.mu.Lock()
		_ = updateVpnState("stopped", "stopped", false)
		eng.mu.Unlock()
		_ = stop()
	})
	lifecycleVpnState(t, "started", "preparing", true)
	if err := attachTun(11, tunNetworkOptions{Stack: "gvisor", MTU: 1500, DNSHijacking: true}, hostAttachIdentity()); err != nil {
		t.Fatal(err)
	}
	lifecycleVpnState(t, "started", "running", true)
	return options, ports
}

func forwardingAwait(t *testing.T, signal <-chan struct{}, message string) {
	t.Helper()
	select {
	case <-signal:
	case <-time.After(2 * time.Second):
		t.Fatal(message)
	}
}

func TestForwardingDetachCancelsAndJoinsPreTrackerDial(t *testing.T) {
	for _, protocol := range []string{"http", "tcp", "udp"} {
		t.Run(protocol, func(t *testing.T) {
			socksPort, entered, closed := forwardingBlockedSocks(t)
			_, ports := forwardingCoreFixture(t, socksPort)
			port := ports[0]
			network := "tcp"
			if protocol == "tcp" {
				port = ports[3]
			} else if protocol == "udp" {
				port, network = ports[4], "udp"
			}
			client, err := net.DialTimeout(network, fmt.Sprintf("127.0.0.1:%d", port), time.Second)
			if err != nil {
				t.Fatal(err)
			}
			defer client.Close()
			failures, _ := forwardingDialFailures(t)
			if protocol == "http" {
				_, err = io.WriteString(client, "CONNECT 127.0.0.1:9 HTTP/1.1\r\nHost: 127.0.0.1:9\r\n\r\n")
			} else {
				_, err = client.Write([]byte("forwarding-fixture"))
			}
			if err != nil {
				t.Fatal(err)
			}
			forwardingAwait(t, entered, "actual forwarding dial never reached SOCKS fixture")
			done := make(chan error, 1)
			go func() { done <- detachTun() }()
			select {
			case err := <-done:
				if err != nil {
					t.Fatal(err)
				}
			case <-time.After(2 * time.Second):
				t.Fatal("detach retained pre-tracker forwarding work")
			}
			forwardingAwait(t, closed, "detach returned before upstream handshake closed")
			if count := failures.Load(); count != 0 {
				t.Fatalf("dial canceled by detach was counted as failure: %d", count)
			}
		})
	}
}

// 记录本测试期间 tunnel 报告的拨号失败次数与最后一次失败信息。
func forwardingDialFailures(t *testing.T) (*atomic.Int64, *atomic.Pointer[statistic.DialFailure]) {
	t.Helper()
	count := new(atomic.Int64)
	last := new(atomic.Pointer[statistic.DialFailure])
	statistic.SetTrackerObserver(&statistic.TrackerObserver{Fail: func(failure statistic.DialFailure) {
		copied := failure
		last.Store(&copied)
		count.Add(1)
	}})
	t.Cleanup(func() { statistic.SetTrackerObserver(nil) })
	return count, last
}

func TestForwardingReportsExhaustedDialAsFailure(t *testing.T) {
	for _, protocol := range []string{"tcp", "udp"} {
		t.Run(protocol, func(t *testing.T) {
			// 端口 9 在回环上没有监听，经它的 SOCKS 出站必然拨号失败。
			_, ports := forwardingCoreFixture(t, 9)
			port := ports[3]
			if protocol == "udp" {
				port = ports[4]
			}
			failures, lastFailure := forwardingDialFailures(t)
			client, err := net.DialTimeout(protocol, fmt.Sprintf("127.0.0.1:%d", port), time.Second)
			if err != nil {
				t.Fatal(err)
			}
			defer client.Close()
			if _, err := client.Write([]byte("forwarding-fixture")); err != nil {
				t.Fatal(err)
			}
			deadline := time.Now().Add(15 * time.Second)
			for failures.Load() == 0 && time.Now().Before(deadline) {
				time.Sleep(20 * time.Millisecond)
			}
			if count := failures.Load(); count != 1 {
				t.Fatalf("dial failures=%d want 1", count)
			}
			failure := lastFailure.Load()
			if failure == nil || failure.Metadata == nil || failure.Error == "" || len(failure.Chains) == 0 {
				t.Fatalf("dial failure missing metadata/error/chains: %+v", failure)
			}
		})
	}
}

func TestForwardingDetachClosesAcceptedHandshakeSockets(t *testing.T) {
	socksPort, _, _ := forwardingBlockedSocks(t)
	_, ports := forwardingCoreFixture(t, socksPort)
	var clients []net.Conn
	for index, port := range ports[:3] {
		client, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), time.Second)
		if err != nil {
			t.Fatal(err)
		}
		defer client.Close()
		if index == 1 {
			_ = client.SetDeadline(time.Now().Add(time.Second))
			if _, err := client.Write([]byte{5, 1, 0}); err != nil {
				t.Fatal(err)
			}
			var response [2]byte
			if _, err := io.ReadFull(client, response[:]); err != nil || response != [2]byte{5, 0} {
				t.Fatalf("mixed listener did not enter accepted SOCKS handshake: %v", err)
			}
		}
		clients = append(clients, client)
	}
	if err := detachTun(); err != nil {
		t.Fatal(err)
	}
	for _, client := range clients {
		_ = client.SetReadDeadline(time.Now().Add(time.Second))
		if _, err := io.Copy(io.Discard, client); err != nil {
			if timeout, ok := err.(net.Error); ok && timeout.Timeout() {
				t.Fatal("accepted handshake socket survived detach")
			}
		}
	}
}

func TestForwardingReloadJoinsOldDialBeforeReplacingConfig(t *testing.T) {
	socksPort, entered, closed := forwardingBlockedSocks(t)
	options, ports := forwardingCoreFixture(t, socksPort)
	client, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", ports[3]), time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	forwardingAwait(t, entered, "old forwarding dial never reached SOCKS fixture")
	before := *eng.Status()
	done := make(chan error, 1)
	go func() { done <- reload(options.ConfigPath, options.Profile, new(options.Profile)) }()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("reload retained an old forwarding dial")
	}
	forwardingAwait(t, closed, "reload returned with old upstream handshake still open")
	after := eng.Status()
	if after.BootID != before.BootID || after.ConfigRevision != before.ConfigRevision+1 || !after.TunAttached {
		t.Fatal("forwarding quiescence rebuilt TUN or lost configuration identity")
	}
}

func TestForwardingCompletedCloseErrorAllowsReloadAndReconnect(t *testing.T) {
	socksPort, entered, _ := forwardingBlockedSocks(t)
	options, ports := forwardingCoreFixture(t, socksPort)
	inbound, peer := net.Pipe()
	defer peer.Close()
	if err := peer.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	tunnel.Tunnel.HandleTCPConn(&forwardingCloseErrorConn{Conn: inbound, err: errors.New("connection close failed")}, &C.Metadata{})
	if _, err := peer.Read(make([]byte, 1)); !errors.Is(err, io.EOF) {
		t.Fatalf("connection still open before reload: %v", err)
	}

	before, originalTun := *eng.Status(), eng.tun
	if err := reload(options.ConfigPath, options.Profile, &options.Profile); err != nil {
		t.Fatalf("completed connection prevented reload: %v", err)
	}
	after := eng.Status()
	if eng.tun != originalTun || !after.TunAttached || after.Forward != "running" ||
		after.BootID != before.BootID || after.ConfigRevision != before.ConfigRevision+1 {
		t.Fatal("reload did not keep the running TUN and advance the configuration")
	}
	if err := detachTun(); err != nil {
		t.Fatal(err)
	}
	lifecycleVpnState(t, "stopped", "stopped", false)
	lifecycleVpnState(t, "started", "preparing", true)
	if err := attachTun(12, tunNetworkOptions{Stack: "gvisor", MTU: 1500, DNSHijacking: true}, hostAttachIdentity()); err != nil {
		t.Fatalf("completed connection prevented reattach: %v", err)
	}
	lifecycleVpnState(t, "started", "running", true)
	client, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", ports[3]), time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	forwardingAwait(t, entered, "new connection did not reach the upstream proxy after reconnect")
}

func TestForwardingDetachIgnoresBenignClosedAndCanceledStreamErrors(t *testing.T) {
	benign := []struct {
		name string
		err  error
	}{
		{"canceled-stream", fmt.Errorf("close called for canceled stream %d", 264)},
		{"joined-canceled-and-closed", errors.Join(
			fmt.Errorf("close called for canceled stream %d", 808),
			fmt.Errorf("close called for canceled stream %d", 804),
			os.ErrClosed,
			io.ErrClosedPipe,
		)},
		{"wrapped-canceled-stream", fmt.Errorf("hysteria2: %w", fmt.Errorf("close called for canceled stream %d", 96))},
	}
	for _, tc := range benign {
		t.Run(tc.name, func(t *testing.T) {
			socksPort, entered, _ := forwardingBlockedSocks(t)
			forwardingCoreFixture(t, socksPort)
			inbound, peer := net.Pipe()
			defer peer.Close()
			go tunnel.Tunnel.HandleTCPConn(&forwardingCloseErrorConn{Conn: inbound, err: tc.err}, &C.Metadata{
				NetWork: C.TCP, DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: uint16(socksPort),
			})
			if err := peer.SetWriteDeadline(time.Now().Add(2 * time.Second)); err != nil {
				t.Fatal(err)
			}
			if _, err := peer.Write([]byte{5, 1, 0}); err != nil {
				t.Fatal(err)
			}
			forwardingAwait(t, entered, "connection was not forwarding before detach")
			if err := detachTun(); err != nil {
				t.Fatalf("detach failed on benign close error %v: %v", tc.err, err)
			}
			if eng.cleanupFailure != nil {
				t.Fatalf("benign close error latched cleanupFailure: %v", eng.cleanupFailure)
			}
		})
	}

	t.Run("mixed-real-error-still-reported", func(t *testing.T) {
		t.Cleanup(tunnel.ArkClashResumeForwarding)
		realErr := errors.New("real stream teardown failure")
		socksPort, entered, _ := forwardingBlockedSocks(t)
		forwardingCoreFixture(t, socksPort)
		inbound, peer := net.Pipe()
		defer peer.Close()
		go tunnel.Tunnel.HandleTCPConn(&forwardingCloseErrorConn{
			Conn: inbound,
			err:  errors.Join(fmt.Errorf("close called for canceled stream %d", 12), realErr),
		}, &C.Metadata{
			NetWork: C.TCP, DstIP: netip.MustParseAddr("127.0.0.1"), DstPort: uint16(socksPort),
		})
		if err := peer.SetWriteDeadline(time.Now().Add(2 * time.Second)); err != nil {
			t.Fatal(err)
		}
		if _, err := peer.Write([]byte{5, 1, 0}); err != nil {
			t.Fatal(err)
		}
		forwardingAwait(t, entered, "connection was not forwarding before detach")
		err := detachTun()
		if !errors.Is(err, realErr) {
			t.Fatalf("detach did not preserve real close error: got=%v want=%v", err, realErr)
		}
	})
}

func TestLifecycleReloadCancelsOldConfigurationURLTest(t *testing.T) {
	options := lifecycleOptions(t)
	options.Profile = "delay-reload"
	options.ConfigPath = lifecycleWriteProfile(t, options, options.Profile, lifecycleProfile)
	if err := start(options); err != nil {
		t.Fatal(err)
	}
	defer stop()
	entered := make(chan struct{})
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		close(entered)
		<-r.Context().Done()
	}))
	defer server.Close()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	request := delayRequest(ctx, "DIRECT", "Manual", server.URL, 3000)
	response := httptest.NewRecorder()
	done := make(chan struct{})
	go func() {
		getDelay(response, request)
		close(done)
	}()
	forwardingAwait(t, entered, "old configuration URLTest never reached target")
	if err := reload(options.ConfigPath, options.Profile, new(options.Profile)); err != nil {
		t.Fatal(err)
	}
	forwardingAwait(t, done, "reload did not cancel old configuration URLTest")
	if response.Code != http.StatusConflict {
		t.Fatalf("old configuration URLTest returned a usable result: %d", response.Code)
	}
	eng.mu.Lock()
	defer eng.mu.Unlock()
	if len(eng.delays.active) != 0 || len(eng.delaySlots) != 0 {
		t.Fatal("reloaded URLTest retained execution capacity")
	}
}
