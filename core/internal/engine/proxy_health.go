package engine

import (
	"context"
	"encoding/json"
	"io"
	"sync/atomic"
	"time"

	"github.com/VOD-Studio/ArkClash/core/internal/ctrl"
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/adapter/provider"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

// 给 URLTest 的 10 秒选路缓存留出过期时间，不主动测速或重置缓存。
const proxyHealthGrace = 10 * time.Second

type proxyHealthWatch struct {
	node        C.Proxy
	url         string
	revision    uint64
	since       time.Time
	sub         io.Closer
	failure     atomic.Pointer[time.Time]
	unavailable bool
}

// 与首页 getMainGroup 一致。只沿单一选中链向下，不触发懒检查或负载均衡轮转。
func mainHealthTarget() (C.Proxy, string) {
	var node C.Proxy
	switch tunnel.Mode() {
	case tunnel.Global:
		node = tunnel.Proxies()["GLOBAL"]
	case tunnel.Rule:
		if ordered := tunnel.Providers()[provider.ReservedName]; ordered != nil {
			for _, proxy := range ordered.Proxies() {
				if group, ok := proxy.Adapter().(outboundgroup.ProxyGroup); ok && !group.Hidden() && proxy.Name() != "GLOBAL" {
					node = proxy
					break
				}
			}
		}
	}
	url := ""
	seen := make(map[C.Proxy]bool)
	for node != nil && !seen[node] {
		seen[node] = true
		switch node.Type() {
		case C.Selector, C.URLTest, C.Fallback:
			if target := outboundgroup.HealthCheckURL(node.Adapter()); target != "" {
				url = target
			}
			node = node.Unwrap(nil, false)
		default:
			if _, group := node.Adapter().(outboundgroup.ProxyGroup); !group && !isBuiltinProxyType(node.Type()) {
				return node, url
			}
			return nil, ""
		}
	}
	return nil, ""
}

// 配置、选择、自动选路及转发状态都在运行快照发布时交接，旧实例的在途结果不能跨代。
func (e *Engine) syncProxyHealthLocked(status *StatusResponse) {
	var node C.Proxy
	var url string
	if e.current.General.NotifyProxyDown && status.Forward == "running" {
		node, url = mainHealthTarget()
	}
	if w := e.proxyHealth; w != nil {
		if w.node == node && w.url == url && w.revision == status.ForwardRevision {
			return
		}
		_ = w.sub.Close()
		e.proxyHealth = nil
		if w.unavailable {
			e.notifyProxyHealthLocked(false)
		}
	}
	if node == nil {
		return
	}
	w := &proxyHealthWatch{node: node, url: url, revision: status.ForwardRevision, since: time.Now()}
	e.proxyHealth = w
	w.sub = provider.HealthCheckResults().Register(func(result provider.HealthCheckResult) {
		if result.Proxy != w.node || result.Started.Before(w.since) || w.url != "" && result.URL != w.url {
			return
		}
		// 回调持有 mihomo 的订阅锁，只标记状态变化。连续失败共用一个观察窗。
		if result.Alive {
			if w.failure.Swap(nil) != nil {
				go e.applyProxyHealth(w, nil)
			}
			return
		}
		started := result.Started
		if w.failure.CompareAndSwap(nil, &started) {
			time.AfterFunc(proxyHealthGrace, func() { e.applyProxyHealth(w, &started) })
		}
	})
}

func (e *Engine) applyProxyHealth(w *proxyHealthWatch, failure *time.Time) {
	_ = e.withState(func(tx *stateTx) error {
		if e.proxyHealth != w || w.failure.Load() != failure || w.unavailable == (failure != nil) {
			return nil
		}
		// URLTest 的缓存可能刚过期，自动组已回退时不发旧节点的提醒。
		e.syncProxyHealthLocked(e.Status())
		if e.proxyHealth == w {
			w.unavailable = failure != nil
			e.notifyProxyHealthLocked(w.unavailable)
		}
		return nil
	})
}

// 独立序号让宿主丢弃乱序通知，健康变化不推进运行修订号，避免中断在途探测。
func (e *Engine) notifyProxyHealthLocked(unavailable bool) {
	e.proxyHealthSeq++
	body, _ := json.Marshal(struct {
		BootID      string `json:"bootId"`
		Sequence    uint64 `json:"sequence"`
		Unavailable bool   `json:"unavailable"`
	}{e.bootID, e.proxyHealthSeq, unavailable})
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		ctrl.Commands.Invoke(ctx, "vpn/proxy-health", string(body))
	}()
}
