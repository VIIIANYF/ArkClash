package engine

import (
	"encoding/json"
	"testing"
	"testing/synctest"
	"time"

	"github.com/VOD-Studio/ArkClash/core/internal/ctrl"
	"github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/tunnel"
)

func TestProxyHealthAlerts(t *testing.T) {
	opts := lifecycleOptions(t)
	opts.Profile = "health"
	opts.ConfigPath = lifecycleWriteProfile(t, opts, opts.Profile, `mode: rule
proxies:
  - {name: Local, type: http, server: 127.0.0.1, port: 1}
proxy-groups:
  - {name: Manual, type: select, proxies: [Local, DIRECT], url: "http://127.0.0.1/check"}
rules: ['MATCH,Manual']
`)
	if err := start(opts); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = stop() })
	if err := attachTun(11, tunNetworkOptions{Stack: "gvisor", MTU: 1500, DNSHijacking: true}, hostAttachIdentity()); err != nil {
		t.Fatal(err)
	}
	lifecycleVpnState(t, "started", "running", true)
	if eng.proxyHealth != nil {
		t.Fatal("默认关闭时不应订阅")
	}
	settings := eng.current.General
	settings.Revision, settings.NotifyProxyDown = "health-on", true
	if err := saveGeneralTestSettings(settings); err != nil {
		t.Fatal(err)
	}
	node := tunnel.Proxies()["Local"]
	if eng.proxyHealth == nil || eng.proxyHealth.node != node {
		t.Fatal("未监听首页选中的具体节点")
	}
	revision := eng.Status().Revision
	result := provider.HealthCheckResult{Proxy: node, URL: "http://127.0.0.1/check", Started: time.Now()}
	synctest.Test(t, func(t *testing.T) {
		alerts := make(chan bool, 2)
		ctrl.SetCommandDispatcher(func(id int64, name, body string) {
			defer ctrl.ReplyCommand(id, 200, []byte("{}"))
			var signal struct{ Unavailable bool }
			if name != "vpn/proxy-health" || json.Unmarshal([]byte(body), &signal) != nil {
				t.Errorf("意外的通知命令 %q", name)
			}
			select {
			case alerts <- signal.Unavailable:
			default:
				t.Error("收到多余的节点异常通知")
			}
		})
		defer ctrl.SetCommandDispatcher(nil)
		emit := provider.HealthCheckResults().EmitSync
		other := result
		other.URL += "-other"
		emit(other)
		other = result
		other.Proxy = tunnel.Proxies()["DIRECT"]
		emit(other)
		time.Sleep(proxyHealthGrace)
		synctest.Wait()
		if len(alerts) != 0 {
			t.Fatal("其他节点或检查地址不应触发提醒")
		}
		emit(result)
		time.Sleep(proxyHealthGrace / 2)
		emit(result)
		synctest.Wait()
		if len(alerts) != 0 {
			t.Fatal("观察期内提前通知")
		}
		time.Sleep(proxyHealthGrace)
		synctest.Wait()
		emit(result)
		time.Sleep(proxyHealthGrace)
		synctest.Wait()
		result.Alive = true
		emit(result)
		synctest.Wait()
		if len(alerts) != 2 {
			t.Fatalf("持续失败应只提醒一次并在恢复时撤回，收到 %d 次通知", len(alerts))
		}
		if failed, recovered := <-alerts, <-alerts; !failed || recovered {
			t.Fatalf("节点异常通知顺序有误，收到 %t、%t", failed, recovered)
		}
		if eng.Status().Revision != revision {
			t.Fatal("健康检查不应改变运行修订号")
		}
	})
	settings.Revision, settings.NotifyProxyDown = "health-off", false
	if err := saveGeneralTestSettings(settings); err != nil || eng.proxyHealth != nil {
		t.Fatalf("关闭提醒后应立即取消订阅，错误 %v", err)
	}
	if err := detachTun(); err != nil {
		t.Fatal(err)
	}
	lifecycleVpnState(t, "stopped", "stopped", false)
}
