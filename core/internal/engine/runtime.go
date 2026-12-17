package engine

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"sync/atomic"
	"time"

	"github.com/VOD-Studio/ArkClash/core/internal/ctrl"
	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/tunnel"
)

// 快照只在持有 mu 的提交点替换，controller 查询不等待配置解析或资源关闭。
// PanelAddress 是外部控制器监听地址：已开放时是实际地址，没能开放时是期望地址，开关关闭时为空；
// PanelAddrProfile、PanelSecretProfile 标出地址、密钥是否读自配置（ADR-0056）。
type StatusResponse struct {
	Profile               string `json:"profile"`
	PanelOpen             bool   `json:"panelOpen"`
	PanelAddress          string `json:"panelAddress,omitempty"`
	PanelAddrProfile      bool   `json:"panelAddressFromProfile,omitempty"`
	PanelSecretProfile    bool   `json:"panelSecretFromProfile,omitempty"`
	ProfileExtension      string `json:"profileExtension,omitempty"`
	StandardRulesRevision string `json:"standardRulesRevision,omitempty"`
	Running               bool   `json:"running"`
	Intent                string `json:"intent"`
	Forward               string `json:"forward"`
	SessionMode           string `json:"sessionMode"`
	ListenersOpen         bool   `json:"listenersOpen"`
	SkippedMixedPort      int    `json:"skippedMixedPort,omitempty"`
	TunAttached           bool   `json:"tunAttached"`
	VpnCreated            bool   `json:"vpnCreated"`
	StartedAt             int64  `json:"startedAt"`
	BootID                string `json:"bootId"`
	Revision              uint64 `json:"revision"`
	ConfigRevision        uint64 `json:"configRevision"`
	ForwardRevision       uint64 `json:"forwardRevision"`
	homeDir               string
	Version               string `json:"version"`
	Mode                  string `json:"mode"`
}

func (e *Engine) subscriptionRouteCurrent(start *StatusResponse) bool {
	now := e.Status()
	if now == nil || !now.Running || now.BootID != start.BootID || now.ForwardRevision != start.ForwardRevision {
		return false
	}
	return start.Forward != "running" || now.Revision == start.Revision
}

func (e *Engine) beginRuntimeLocked() func() {
	e.stopRuntimeRoutesLocked()
	now := time.Now()
	e.bootID = fmt.Sprintf("%x-%x", os.Getpid(), now.UnixNano())
	e.startedAt = 0
	e.revision = 0
	e.configRevision = 1
	e.intent = "stopped"
	e.forward = "stopped"
	e.vpnCreated = false
	e.selections.ops = make(map[string]selectionOperation)
	e.selections.order = nil
	return e.diag.Start(e.diagIdentityLocked())
}

// SetVpnStateFromHost 供宿主入口更新平台 VPN 资源与转发状态；内部持核锁提交并发布快照。
func (e *Engine) SetVpnStateFromHost(intent, forward string, vpnCreated bool) error {
	return e.withState(func(tx *stateTx) error {
		return e.updateVpnStateLocked(intent, forward, vpnCreated)
	})
}

// RuntimeStatusJSON 供宿主入口无锁读取当前运行快照的 JSON 编码。
func (e *Engine) RuntimeStatusJSON() string {
	data, _ := json.Marshal(e.Status())
	return string(data)
}

// 调用方持有 e.mu；平台资源事实与转发状态在同一个提交点发布。
func (e *Engine) updateVpnStateLocked(intent, forward string, vpnCreated bool) error {
	if intent != "started" && intent != "stopped" {
		return fmt.Errorf("invalid_vpn_intent")
	}
	switch forward {
	case "stopped", "preparing", "running", "paused", "interrupted", "failed":
	default:
		return fmt.Errorf("invalid_vpn_forward")
	}
	e.intent = intent
	e.forward = forward
	e.vpnCreated = vpnCreated
	e.publishRuntimeLocked()
	if e.forward != forward {
		return fmt.Errorf("vpn_resources_inconsistent")
	}
	if t, ok := e.tun.(*watchedTun); ok && forward == "running" {
		t.start(e.bootID, e.startedAt)
	}
	return nil
}

func (e *Engine) publishRuntimeLocked() {
	e.revision++
	next := StatusResponse{
		Profile: e.current.Profile, PanelOpen: e.panel != nil, Running: e.running, Intent: e.intent, Forward: e.forward, SessionMode: "tun",
		ListenersOpen: businessListenersOpen(),
		TunAttached:   e.tun != nil, VpnCreated: e.vpnCreated,
		BootID: e.bootID, Revision: e.revision, Version: constant.Version, Mode: tunnel.Mode().String(),
		ConfigRevision: e.configRevision, ProfileExtension: e.current.Script.Identity,
		homeDir: e.current.HomeDir,
	}
	next.StandardRulesRevision = e.current.ProfileRules.Revision
	if e.running {
		panel := e.panelTargetLocked(e.current.General, e.desiredInbound.baseline)
		if e.panel != nil {
			panel = e.panel.endpoint
		}
		next.PanelAddress = panel.Address
		next.PanelAddrProfile, next.PanelSecretProfile = panel.AddressFromProfile, panel.SecretFromProfile
		if next.TunAttached && e.cleanupFailure == nil && e.skippedMixedPort == e.desiredInbound.inbound.MixedPort {
			next.SkippedMixedPort = e.skippedMixedPort
		}
	}
	if next.Forward == "running" && (!e.running || next.Intent != "started" || !next.TunAttached || !next.VpnCreated) ||
		next.Forward == "stopped" && (next.TunAttached || next.VpnCreated || next.ListenersOpen) ||
		next.Forward == "preparing" && (!e.running || next.Intent != "started") ||
		next.Forward == "interrupted" && (!e.running || next.Intent != "started" || !next.TunAttached || !next.VpnCreated) ||
		e.cleanupFailure != nil {
		next.Forward = "failed"
		e.forward = next.Forward
	}
	if next.Forward == "running" {
		if e.startedAt == 0 {
			e.startedAt = time.Now().UnixMilli()
		}
	} else {
		e.startedAt = 0
	}
	next.StartedAt = e.startedAt
	// 系统直连下载不受自动选组变化影响；转发状态或配置切换仍使旧请求失效。
	next.ForwardRevision = next.Revision
	if prev := e.Status(); prev != nil && prev.BootID == next.BootID &&
		prev.ConfigRevision == next.ConfigRevision && prev.Forward == next.Forward {
		next.ForwardRevision = prev.ForwardRevision
	}
	view := &RuntimeView{
		Status:          next,
		HomeDir:         e.current.HomeDir,
		StoreGeneration: e.current.StoreGeneration,
		CaptureLogs:     e.current.General.CaptureLogs,
		DelayTimeout:    e.current.General.DelayTimeout,
	}
	e.view.Store(view)
	e.syncProxyHealthLocked(&next)
	ctrl.Emit(struct {
		Type   string          `json:"type"`
		Status *StatusResponse `json:"status"`
	}{Type: "runtime", Status: &view.Status})
}

type automaticRuntimeGroup interface {
	Now() string
	Proxies() []constant.Proxy
	Refresh(time.Time) time.Duration
}

// 推给界面的「代理集合节点已更新」事件，格式和 entry/src/main/ets/client/ProfileCommands.ets 一致。
type providersUpdatedEvent struct {
	Type    string `json:"type"`
	Profile string `json:"profile"`
}

type runtimeRouteWatch struct {
	e                  *Engine
	bootID             string
	configRevision     uint64
	groups             map[constant.ProxyAdapter]automaticRuntimeGroup
	providers          map[P.ProxyProvider]struct{}
	members            atomic.Pointer[map[constant.Proxy]struct{}]
	changes            atomic.Uint64
	providerChanges    atomic.Uint64
	refresh            atomic.Bool
	published          uint64
	publishedProviders uint64
	wake               chan struct{}
	done               chan struct{}
	subscriptions      []io.Closer
}

func (watch *runtimeRouteWatch) notify() {
	select {
	case watch.wake <- struct{}{}:
	default:
	}
}

// 这些回调由 mihomo 的健康检查和真实选路触发，只入队，不反向取得核心 mu。
func (e *Engine) watchRuntimeRoutesLocked(cfg *config.Config) {
	e.stopRuntimeRoutesLocked()
	watch := &runtimeRouteWatch{
		e: e, bootID: e.bootID, configRevision: e.configRevision,
		groups:    make(map[constant.ProxyAdapter]automaticRuntimeGroup),
		providers: make(map[P.ProxyProvider]struct{}),
		wake:      make(chan struct{}, 1), done: make(chan struct{}),
	}
	for _, proxy := range cfg.Proxies {
		if proxy.Type() != constant.URLTest && proxy.Type() != constant.Fallback {
			continue
		}
		group := proxy.Adapter().(automaticRuntimeGroup)
		group.Now()
		watch.groups[proxy.Adapter()] = group
	}
	for _, item := range cfg.Providers {
		if item.VehicleType() == P.HTTP || item.VehicleType() == P.File {
			watch.providers[item] = struct{}{}
		}
	}
	if len(watch.groups) == 0 && len(watch.providers) == 0 {
		return
	}
	watch.updateMembers()
	e.routes.Store(watch)
	watch.subscriptions = []io.Closer{
		outboundgroup.RouteChangeCallback().Register(func(group constant.ProxyAdapter) {
			if e.routes.Load() != watch {
				return
			}
			if _, ok := watch.groups[group]; !ok {
				return
			}
			watch.changes.Add(1)
			watch.notify()
		}),
		adapter.HealthCheckCallback().Register(func(proxy constant.Proxy) {
			if e.routes.Load() != watch {
				return
			}
			if _, ok := (*watch.members.Load())[proxy]; !ok {
				return
			}
			watch.refresh.Store(true)
			watch.notify()
		}),
		provider.ProxyUpdateCallback().Register(func(item P.ProxyProvider) {
			if e.routes.Load() != watch {
				return
			}
			if _, ok := watch.providers[item]; !ok {
				return
			}
			watch.changes.Add(1)
			watch.providerChanges.Add(1)
			watch.refresh.Store(true)
			watch.notify()
		}),
	}
	watch.updateMembers()
	go watch.run()
}

func (watch *runtimeRouteWatch) updateMembers() {
	members := make(map[constant.Proxy]struct{})
	for _, group := range watch.groups {
		for _, proxy := range group.Proxies() {
			members[proxy] = struct{}{}
		}
	}
	watch.members.Store(&members)
}

func (watch *runtimeRouteWatch) run() {
	e := watch.e
	pending := make(map[constant.ProxyAdapter]time.Time)
	var timer *time.Timer
	var expiry <-chan time.Time
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()
	for {
		select {
		case <-watch.done:
			return
		case <-watch.wake:
		case <-expiry:
		}
		var (
			stale bool
			next  time.Duration
		)
		_ = e.withState(func(tx *stateTx) error {
			if e.routes.Load() != watch || !e.running || e.bootID != watch.bootID || e.configRevision != watch.configRevision {
				stale = true
				return nil
			}
			if watch.refresh.Swap(false) {
				watch.updateMembers()
				now := time.Now()
				for adapter := range watch.groups {
					pending[adapter] = now
				}
			}
			for adapter, since := range pending {
				wait := watch.groups[adapter].Refresh(since)
				if wait <= 0 {
					delete(pending, adapter)
				} else if next == 0 || wait < next {
					next = wait
				}
			}
			if changes := watch.changes.Load(); changes != watch.published {
				watch.published = changes
				e.publishRuntimeLocked()
			}
			if providerChanges := watch.providerChanges.Load(); providerChanges != watch.publishedProviders {
				watch.publishedProviders = providerChanges
				ctrl.Emit(providersUpdatedEvent{Type: "providers", Profile: e.current.Profile})
			}
			return nil
		})
		if stale {
			return
		}
		// 每个健康批次只等真实缓存到期；没有待处理变化时不保留周期任务。
		expiry = nil
		if timer != nil && !timer.Stop() {
			select {
			case <-timer.C:
			default:
			}
		}
		if next > 0 {
			if timer == nil {
				timer = time.NewTimer(next)
			} else {
				timer.Reset(next)
			}
			expiry = timer.C
		}
	}
}

func (e *Engine) stopRuntimeRoutesLocked() {
	watch := e.routes.Swap(nil)
	if watch == nil {
		return
	}
	close(watch.done)
	for _, subscription := range watch.subscriptions {
		_ = subscription.Close()
	}
}
