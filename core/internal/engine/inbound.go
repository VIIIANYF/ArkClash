package engine

import (
	"errors"
	"fmt"
	"reflect"
	"syscall"

	corecfg "github.com/VOD-Studio/ArkClash/core/internal/config"
	"github.com/VOD-Studio/ArkClash/core/internal/diagnostics"
	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/dns"
	"github.com/metacubex/mihomo/listener"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
)

// 只保存重开入口与常规设置原地热更新所需的数据，不能延长旧节点、provider 或 resolver 的寿命。
type inboundSettings struct {
	inbound           config.Inbound
	custom            []map[string]any
	tunnels           []LC.Tunnel
	dnsListen         string
	dnsListenExplicit bool
	dnsMark           int
	baseline          corecfg.GeneralBaseline
	// 这份配置的 rule-provider 定义指纹，应用后随实例一起发布，供下一次热切换判断能否复用（ADR-0043）。
	ruleProviderKeys map[string]string
}

func captureInbound(cfg *config.Config, mappings []map[string]any, dnsListenExplicit bool) inboundSettings {
	return inboundSettings{inbound: cfg.General.Inbound, custom: mappings, tunnels: cfg.Tunnels,
		dnsListen: cfg.DNS.Listen, dnsListenExplicit: dnsListenExplicit, dnsMark: cfg.DNS.ListenRoutingMark}
}

func withoutBusinessInbounds(cfg *config.Config) *config.Config {
	next := *cfg
	general := *cfg.General
	general.Port, general.SocksPort, general.RedirPort, general.TProxyPort, general.MixedPort = 0, 0, 0, 0, 0
	general.ShadowSocksConfig, general.VmessConfig = "", ""
	general.TuicServer = LC.TuicServer{}
	general.Tun = LC.Tun{}
	next.General = &general
	dnsConfig := *cfg.DNS
	dnsConfig.Listen = ""
	next.DNS = &dnsConfig
	next.Listeners = nil
	next.Tunnels = nil
	return &next
}

// suppressFakeIPv6Locked 判断当前是否已挂载仅 IPv4 的 TUN，此时不应向客户端下发进不了 TUN 的 Fake-IPv6。
func (e *Engine) suppressFakeIPv6Locked() bool {
	return e.tun != nil && !e.tunIPv6
}

func (e *Engine) configForApplyLocked(cfg *config.Config) *config.Config {
	next := withoutBusinessInbounds(cfg)
	if e.suppressFakeIPv6Locked() && next.DNS != nil && next.DNS.FakeIPPool != nil {
		next.DNS.FakeIPPool6 = nil
	}
	return next
}

func businessListenersOpen() bool {
	p := listener.GetPorts()
	s := listener.ArkClashListenerSnapshot()
	tcp, udp := dns.ArkClashServerSnapshot()
	return p.Port != 0 || p.SocksPort != 0 || p.RedirPort != 0 || p.TProxyPort != 0 || p.MixedPort != 0 ||
		p.ShadowSocksConfig != "" || p.VmessConfig != "" || listener.GetTuicConf().Enable ||
		len(s.Inbound) != 0 || len(s.TCPTunnels) != 0 || len(s.UDPTunnels) != 0 || tcp != "" || udp != ""
}

func closeBusinessInbounds() error {
	// 注册表只调用 mihomo 内部的取消与 Close，不会重入核心 mu。
	err := errors.Join(tunnel.ArkClashSuspendForwarding(), listener.ArkClashCloseListeners(), dns.ArkClashCloseServer())
	if businessListenersOpen() {
		err = errors.Join(err, errors.New("business listeners remain open"))
	}
	return err
}

func (e *Engine) closeBusinessInboundsLocked() error {
	err := closeBusinessInbounds()
	if err == nil {
		e.skippedMixedPort = 0
	}
	if tcp, udp := dns.ArkClashServerSnapshot(); tcp == "" && udp == "" {
		e.activeDNSListen = ""
	}
	return err
}

func (e *Engine) restoreBusinessInboundsLocked(requireMixedPort bool) error {
	s := e.desiredInbound
	custom := make(map[string]C.InboundListener, len(s.custom))
	for _, mapping := range s.custom {
		// ParseListener 只读原始映射；JSON 往返会把整数端口变成浮点数。
		l, err := listener.ParseListener(mapping)
		if err != nil {
			return err
		}
		custom[l.Name()] = l
	}
	b := s.inbound
	listener.SetAllowLan(b.AllowLan)
	listener.SetBindAddress(b.BindAddress)
	inbound.SetSkipAuthPrefixes(b.SkipAuthPrefixes)
	inbound.SetAllowedIPs(b.LanAllowedIPs)
	inbound.SetDisAllowedIPs(b.LanDisAllowedIPs)
	listener.ReCreateHTTP(b.Port, tunnel.Tunnel)
	listener.ReCreateSocks(b.SocksPort, tunnel.Tunnel)
	listener.ReCreateRedir(b.RedirPort, tunnel.Tunnel)
	listener.ReCreateTProxy(b.TProxyPort, tunnel.Tunnel)
	bindErr, cleanupErr := listener.ArkClashReCreateMixed(b.MixedPort, tunnel.Tunnel)
	if cleanupErr != nil {
		return errors.Join(bindErr, cleanupErr)
	}
	e.skippedMixedPort = 0
	if bindErr != nil {
		if requireMixedPort || !errors.Is(bindErr, syscall.EADDRINUSE) {
			return fmt.Errorf("mixed port binding failed: %w", bindErr)
		}
		e.skippedMixedPort = b.MixedPort
	}
	listener.ReCreateShadowSocks(b.ShadowSocksConfig, tunnel.Tunnel)
	listener.ReCreateVmess(b.VmessConfig, tunnel.Tunnel)
	listener.ReCreateTuic(b.TuicServer, tunnel.Tunnel)
	listener.PatchInboundListeners(custom, tunnel.Tunnel, true)
	listener.PatchTunnel(s.tunnels, tunnel.Tunnel)
	e.activeDNSListen = ""
	if s.dnsListen != "" {
		lc := inbound.NewListenConfig()
		lc.SetRouteMark(s.dnsMark)
		dns.ReCreateServer(s.dnsListen, lc, resolver.DefaultService)
		tcp, udp := dns.ArkClashServerSnapshot()
		if tcp == "" || udp == "" {
			bindErr := dns.ArkClashLastListenError()
			if !s.dnsListenExplicit {
				// TUN 的 DNS 已在内存内经 DNSHijack 交给 resolver.DefaultService，配置自带的
				// dns.listen 属于辅助监听；绑定失败时清理半开端口并记告警，不阻断系统 VPN 建连。
				if closeErr := dns.ArkClashCloseServer(); closeErr != nil {
					return closeErr
				}
				msg := "DNS listen unavailable"
				if bindErr != nil {
					msg = bindErr.Error()
				}
				log.Warnln("[ArkClash] profile dns.listen skipped: %s", msg)
				e.events.Record("warning", "dns_listen_skipped", diagnostics.EventFields{Message: msg})
			} else if bindErr != nil {
				return fmt.Errorf("DNS binding failed: %w", bindErr)
			} else {
				return errors.New("DNS binding failed")
			}
		} else {
			e.activeDNSListen = s.dnsListen
		}
	} else {
		dns.ReCreateServer("", nil, nil)
	}
	if err := e.verifyBusinessInboundsLocked(custom); err != nil {
		return err
	}
	tunnel.ArkClashResumeForwarding()
	if e.skippedMixedPort != 0 {
		message := fmt.Sprintf("mixed-port %d: address already in use", e.skippedMixedPort)
		log.Warnln("[ArkClash] %s; mixed listener skipped", message)
		e.events.Record("warning", "mixed_port_skipped", diagnostics.EventFields{Message: message})
	}
	return nil
}

func (e *Engine) effectiveMixedPort(port int) int {
	if port == e.skippedMixedPort {
		return 0
	}
	return port
}

func (e *Engine) verifyBusinessInboundsLocked(custom map[string]C.InboundListener) error {
	b := e.desiredInbound.inbound
	want := listener.Ports{Port: b.Port, SocksPort: b.SocksPort, RedirPort: b.RedirPort, TProxyPort: b.TProxyPort,
		MixedPort: e.effectiveMixedPort(b.MixedPort), ShadowSocksConfig: b.ShadowSocksConfig, VmessConfig: b.VmessConfig}
	if !reflect.DeepEqual(*listener.GetPorts(), want) {
		return errors.New("business port binding failed")
	}
	if !reflect.DeepEqual(listener.GetTuicConf(), b.TuicServer) && (b.TuicServer.Enable || listener.GetTuicConf().Enable) {
		return errors.New("TUIC binding failed")
	}
	s := listener.ArkClashListenerSnapshot()
	if len(s.Inbound) != len(custom) {
		return errors.New("custom listener binding failed")
	}
	for name := range custom {
		if !s.Inbound[name] {
			return fmt.Errorf("custom listener binding failed: %s", name)
		}
	}
	tcpWant, udpWant := make(map[string]bool), make(map[string]bool)
	for _, t := range e.desiredInbound.tunnels {
		key := fmt.Sprintf("%s/%s/%s", t.Address, t.Target, t.Proxy)
		for _, network := range t.Network {
			if network == "tcp" {
				tcpWant[key] = true
			} else {
				udpWant[key] = true
			}
		}
	}
	if !reflect.DeepEqual(s.TCPTunnels, tcpWant) || !reflect.DeepEqual(s.UDPTunnels, udpWant) {
		return errors.New("tunnel binding failed")
	}
	tcp, udp := dns.ArkClashServerSnapshot()
	if e.activeDNSListen != "" && (tcp == "" || udp == "") {
		return errors.New("DNS binding failed")
	}
	if e.activeDNSListen == "" && (tcp != "" || udp != "") {
		return errors.New("unexpected DNS listener")
	}
	return nil
}
