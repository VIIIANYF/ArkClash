package engine

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	corecfg "github.com/VOD-Studio/ArkClash/core/internal/config"
	"github.com/VOD-Studio/ArkClash/core/internal/ctrl"
	"github.com/VOD-Studio/ArkClash/core/internal/providers"
	"github.com/gobwas/ws"
	"github.com/metacubex/http"
	"github.com/metacubex/http/httptest"
	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	RP "github.com/metacubex/mihomo/rules/provider"
	"github.com/metacubex/mihomo/tunnel"
	D "github.com/miekg/dns"
)

func waitForCondition(t *testing.T, timeout time.Duration, desc string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for {
		if cond() {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", desc)
		}
		time.Sleep(15 * time.Millisecond)
	}
}

func providerTestStart(t *testing.T, home, profileID, yamlContent string) (string, uint64) {
	t.Helper()
	profilesDir := filepath.Join(home, "profiles")
	if err := os.MkdirAll(profilesDir, 0o700); err != nil {
		t.Fatalf("mkdir profiles: %v", err)
	}
	if err := os.MkdirAll(filepath.Join(home, "profile-work"), 0o700); err != nil {
		t.Fatalf("mkdir profile-work: %v", err)
	}
	configPath := filepath.Join(profilesDir, profileID+".yaml")
	if err := os.WriteFile(configPath, []byte(yamlContent), 0o600); err != nil {
		t.Fatalf("write config: %v", err)
	}
	err := start(corecfg.StartOptions{
		HomeDir:    home,
		ConfigPath: configPath,
		Controller: "127.0.0.1:0",
		Secret:     "provider-test-secret",
		Profile:    profileID,
	})
	if err != nil {
		t.Fatalf("start core: %v", err)
	}
	t.Cleanup(func() { _ = stop() })
	status := eng.Status()
	if status == nil {
		t.Fatal("missing runtime status after start")
	}
	return status.BootID, status.ConfigRevision
}

func doJSONRequest(handler http.HandlerFunc, method, target string, payload any) *httptest.ResponseRecorder {
	var body *bytes.Reader
	if payload != nil {
		raw, _ := json.Marshal(payload)
		body = bytes.NewReader(raw)
	} else {
		body = bytes.NewReader(nil)
	}
	req := httptest.NewRequest(method, target, body)
	req.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	handler(rec, req)
	return rec
}

func findProviderItem(t *testing.T, items []providers.Item, kind, name string) providers.Item {
	t.Helper()
	for _, item := range items {
		if item.Kind == kind && item.Name == name {
			return item
		}
	}
	t.Fatalf("provider (%s, %s) not found in %+v", kind, name, items)
	return providers.Item{}
}

func TestProvidersSameNameDistinguishedAndManagedExcluded(t *testing.T) {
	home := t.TempDir()
	proxyFile := filepath.Join(home, "shared-proxies.yaml")
	ruleFile := filepath.Join(home, "shared-rules.yaml")
	if err := os.WriteFile(proxyFile, []byte("proxies:\n  - { name: P1, type: ss, server: 1.1.1.1, port: 8388, cipher: aes-128-gcm, password: pass }\n  - { name: P2, type: ss, server: 1.1.1.2, port: 8388, cipher: aes-128-gcm, password: pass }\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(ruleFile, []byte("payload:\n  - 'example.test'\n  - 'sub.example.test'\n  - 'third.example.test'\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg := fmt.Sprintf(`mode: rule
proxy-providers:
  shared:
    type: file
    path: %s
  inline-p:
    type: inline
    payload:
      - { name: Inline-1, type: ss, server: 2.2.2.2, port: 8388, cipher: aes-128-gcm, password: pass }
rule-providers:
  shared:
    type: file
    behavior: domain
    format: yaml
    path: %s
  inline-r:
    type: inline
    behavior: domain
    payload:
      - 'inline.example.test'
proxy-groups:
  - name: Proxy
    type: select
    use: [shared, inline-p]
    proxies: [DIRECT]
rules:
  - RULE-SET,shared,Proxy
  - RULE-SET,inline-r,DIRECT
  - MATCH,Proxy
`, proxyFile, ruleFile)
	bootID, rev := providerTestStart(t, home, "p-same", cfg)

	rec := doJSONRequest(eng.providers.HandleList, http.MethodGet, "/arkclash/providers", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /arkclash/providers status=%d body=%s", rec.Code, rec.Body.String())
	}
	var snap providers.Snapshot
	if err := json.Unmarshal(rec.Body.Bytes(), &snap); err != nil {
		t.Fatalf("decode snapshot: %v", err)
	}
	if snap.BootID != bootID || snap.ConfigRevision != rev || snap.Profile != "p-same" {
		t.Fatalf("unexpected identity: %+v", snap)
	}
	if len(snap.Items) != 4 {
		t.Fatalf("expected 4 user providers (no Compatible), got %d: %+v", len(snap.Items), snap.Items)
	}
	sharedProxy := findProviderItem(t, snap.Items, "proxy", "shared")
	if sharedProxy.VehicleType != "file" || sharedProxy.Count != 2 || sharedProxy.Updatable || !sharedProxy.Replaceable || sharedProxy.UpdatedAt <= 0 {
		t.Fatalf("unexpected shared proxy provider: %+v", sharedProxy)
	}
	sharedRule := findProviderItem(t, snap.Items, "rule", "shared")
	if sharedRule.VehicleType != "file" || sharedRule.Count != 3 || sharedRule.Behavior != "domain" || sharedRule.Format != "yaml" || sharedRule.Updatable || !sharedRule.Replaceable || sharedRule.UpdatedAt <= 0 {
		t.Fatalf("unexpected shared rule provider: %+v", sharedRule)
	}
	inlineProxy := findProviderItem(t, snap.Items, "proxy", "inline-p")
	if inlineProxy.VehicleType != "inline" || inlineProxy.Count != 1 || inlineProxy.Updatable || inlineProxy.Replaceable {
		t.Fatalf("unexpected inline proxy provider: %+v", inlineProxy)
	}
	inlineRule := findProviderItem(t, snap.Items, "rule", "inline-r")
	if inlineRule.VehicleType != "inline" || inlineRule.Count != 1 || inlineRule.Updatable || inlineRule.Replaceable {
		t.Fatalf("unexpected inline rule provider: %+v", inlineRule)
	}
	if sharedProxy.SubscriptionInfo != nil || sharedRule.SubscriptionInfo != nil ||
		inlineProxy.SubscriptionInfo != nil || inlineRule.SubscriptionInfo != nil {
		t.Fatal("non-HTTP providers exposed subscription info")
	}
}

func TestProviderSubscriptionInfoEventsWithUnchangedNodes(t *testing.T) {
	const (
		providerName = "quota-sub"
		profileA     = "quota-profile-a"
		profileB     = "quota-profile-b"
		nodes        = "proxies:\n  - { name: Fixture-1, type: ss, server: 192.0.2.1, port: 8388, cipher: aes-128-gcm, password: pass }\n"
	)
	home := t.TempDir()
	var download atomic.Int64
	download.Store(200)
	source := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.UserAgent() == "Quota-Fixture-A" {
			w.Header().Set("subscription-userinfo", fmt.Sprintf("upload=100; download=%d; total=1000; expire=1900000000", download.Load()))
		}
		_, _ = fmt.Fprint(w, nodes)
	}))
	t.Cleanup(source.Close)
	profile := func(userAgent string) string {
		return fmt.Sprintf(`mode: rule
proxy-providers:
  %s:
    type: http
    url: %q
    path: quota-nodes.yaml
    interval: 3600
    header:
      User-Agent: [%s]
proxy-groups:
  - name: Proxy
    type: select
    use: [%s]
rules:
  - MATCH,DIRECT
`, providerName, source.URL, userAgent, providerName)
	}
	bootID, revision := providerTestStart(t, home, profileA, profile("Quota-Fixture-A"))
	proxy := tunnel.Providers()[providerName]
	if proxy == nil {
		t.Fatal("proxy provider is missing")
	}
	waitForCondition(t, 3*time.Second, "subscription provider to load nodes", func() bool {
		return proxy.Count() == 1
	})

	events := httptest.NewServer(http.HandlerFunc(eng.providers.HandleEvents))
	t.Cleanup(events.Close)
	dialer := ws.Dialer{Timeout: 3 * time.Second}
	conn, reader, _, err := dialer.Dial(context.Background(), "ws"+strings.TrimPrefix(events.URL, "http")+"/arkclash/providers/events")
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if reader == nil {
		reader = bufio.NewReader(conn)
	} else {
		defer ws.PutReader(reader)
	}
	readEvent := func() providers.Snapshot {
		frame, err := ws.ReadFrame(reader)
		if err != nil {
			t.Fatal(err)
		}
		if frame.Header.OpCode != ws.OpText {
			t.Fatalf("expected provider snapshot text frame, got opcode %d", frame.Header.OpCode)
		}
		var event struct {
			Type     string             `json:"type"`
			Snapshot providers.Snapshot `json:"snapshot"`
		}
		if err := json.Unmarshal(frame.Payload, &event); err != nil {
			t.Fatal(err)
		}
		if event.Type != "providers" {
			t.Fatalf("unexpected event type: %q", event.Type)
		}
		return event.Snapshot
	}
	if err := conn.SetReadDeadline(time.Now().Add(3 * time.Second)); err != nil {
		t.Fatal(err)
	}
	initial := readEvent()
	item := findProviderItem(t, initial.Items, "proxy", providerName)
	want := providers.SubscriptionInfo{Upload: 100, Download: 200, Total: 1000, Expire: 1900000000}
	if initial.BootID != bootID || initial.ConfigRevision != revision || initial.Profile != profileA ||
		item.Count != 1 || item.SubscriptionInfo == nil || *item.SubscriptionInfo != want {
		t.Fatalf("unexpected initial provider state: profile=%q count=%d subscription=%+v", initial.Profile, item.Count, item.SubscriptionInfo)
	}

	// 直接调用与定时刷新相同的入口，验证仅响应头变化也会触发快照推送。
	nodeVersion := proxy.Version()
	want.Download = 450
	download.Store(want.Download)
	if err := proxy.Update(); err != nil {
		t.Fatal(err)
	}
	if proxy.Version() != nodeVersion {
		t.Fatal("unchanged response body replaced the provider's nodes")
	}
	if err := conn.SetReadDeadline(time.Now().Add(3 * time.Second)); err != nil {
		t.Fatal(err)
	}
	for {
		updated := readEvent()
		item = findProviderItem(t, updated.Items, "proxy", providerName)
		if updated.Revision <= initial.Revision || item.SubscriptionInfo == nil || item.SubscriptionInfo.Download == 200 {
			continue
		}
		if updated.BootID != bootID || updated.ConfigRevision != revision || updated.Profile != profileA ||
			item.Count != 1 || *item.SubscriptionInfo != want {
			t.Fatalf("unexpected refreshed provider state: profile=%q count=%d subscription=%+v", updated.Profile, item.Count, item.SubscriptionInfo)
		}
		break
	}

	// 两份配置共用节点缓存，另一份配置的请求头不同，不能复用上一份配置的订阅信息。
	otherPath := filepath.Join(home, "profiles", profileB+".yaml")
	if err := os.WriteFile(otherPath, []byte(profile("Quota-Fixture-B")), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := reload(otherPath, profileB, nil); err != nil {
		t.Fatal(err)
	}
	response := doJSONRequest(eng.providers.HandleList, http.MethodGet, "/arkclash/providers", nil)
	if response.Code != http.StatusOK {
		t.Fatalf("GET /arkclash/providers status=%d", response.Code)
	}
	var reloaded providers.Snapshot
	if err := json.Unmarshal(response.Body.Bytes(), &reloaded); err != nil {
		t.Fatal(err)
	}
	item = findProviderItem(t, reloaded.Items, "proxy", providerName)
	if reloaded.Profile != profileB || item.Count != 1 || item.SubscriptionInfo != nil {
		t.Fatalf("unexpected provider after reload: profile=%q count=%d subscription=%+v", reloaded.Profile, item.Count, item.SubscriptionInfo)
	}
}

func TestProvidersUpdateAndReplaceLiveEffect(t *testing.T) {
	home := t.TempDir()
	var proxyBody atomic.Value
	var ruleBody atomic.Value
	var failServer atomic.Bool
	proxyBody.Store("proxies:\n  - { name: Remote-1, type: ss, server: 10.0.0.1, port: 8388, cipher: aes-128-gcm, password: pass }\n")
	ruleBody.Store("payload:\n  - 'old.example.test'\n")

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if failServer.Load() {
			w.WriteHeader(http.StatusInternalServerError)
			_, _ = w.Write([]byte("secret-upstream-token-leak"))
			return
		}
		switch r.URL.Path {
		case "/proxies.yaml":
			_, _ = w.Write([]byte(proxyBody.Load().(string)))
		case "/rules.yaml":
			_, _ = w.Write([]byte(ruleBody.Load().(string)))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	// 预先准备一个 MRS 规则 provider 验证二进制格式替换与拒绝。
	mrsPath := filepath.Join(home, "initial.mrs")
	var mrsBuf bytes.Buffer
	if err := RP.ConvertToMrs([]byte("initial-mrs.example.test\n"), P.Domain, P.TextRule, &mrsBuf); err != nil {
		t.Fatalf("build initial mrs: %v", err)
	}
	if err := os.WriteFile(mrsPath, mrsBuf.Bytes(), 0o600); err != nil {
		t.Fatal(err)
	}

	cfg := fmt.Sprintf(`mode: rule
proxy-providers:
  remote-p:
    type: http
    interval: 3600
    url: %s/proxies.yaml
    path: %s/remote-p.yaml
rule-providers:
  remote-r:
    type: http
    behavior: domain
    format: yaml
    interval: 86400
    url: %s/rules.yaml
    path: %s/remote-r.yaml
  local-mrs:
    type: file
    behavior: domain
    format: mrs
    path: %s
proxy-groups:
  - name: Proxy
    type: select
    use: [remote-p]
    proxies: [DIRECT]
rules:
  - RULE-SET,remote-r,Proxy
  - RULE-SET,local-mrs,Proxy
  - MATCH,DIRECT
`, srv.URL, home, srv.URL, home, mrsPath)
	bootID, rev := providerTestStart(t, home, "p-live", cfg)

	// 0. 未开启转发时，启动阶段的未缓存 HTTP proxy/rule provider 在后台异步加载成功，不阻塞 Start。
	waitForCondition(t, 3*time.Second, "initial HTTP proxy provider count=1", func() bool {
		return tunnel.Providers()["remote-p"].Count() == 1
	})
	waitForCondition(t, 3*time.Second, "initial HTTP rule provider match", func() bool {
		return tunnel.RuleProviders()["remote-r"].Match(&C.Metadata{Host: "old.example.test"}, C.RuleMatchHelper{})
	})

	// 1. 远程刷新 proxy-provider 和 rule-provider 并验证新节点/规则生效。
	proxyBody.Store("proxies:\n  - { name: Remote-1, type: ss, server: 10.0.0.1, port: 8388, cipher: aes-128-gcm, password: pass }\n  - { name: Remote-2, type: ss, server: 10.0.0.2, port: 8388, cipher: aes-128-gcm, password: pass }\n")
	ruleBody.Store("payload:\n  - 'fresh.example.test'\n  - 'fresh2.example.test'\n")

	rec := doJSONRequest(eng.providers.HandleUpdate, http.MethodPost, "/arkclash/providers/update", providers.UpdateRequest{
		BootID: bootID, ConfigRevision: rev, Kind: "proxy", Name: "remote-p",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("update proxy provider failed: %d %s", rec.Code, rec.Body.String())
	}
	var snap providers.Snapshot
	_ = json.Unmarshal(rec.Body.Bytes(), &snap)
	item := findProviderItem(t, snap.Items, "proxy", "remote-p")
	if item.Count != 2 || item.Outcome != "updated" || item.Phase != "idle" || item.Error != "" || item.IntervalSeconds != 3600 {
		t.Fatalf("unexpected updated proxy provider: %+v", item)
	}
	ruleSnap := findProviderItem(t, snap.Items, "rule", "remote-r")
	if ruleSnap.IntervalSeconds != 86400 {
		t.Fatalf("unexpected remote rule interval: %+v", ruleSnap)
	}
	localSnap := findProviderItem(t, snap.Items, "rule", "local-mrs")
	if localSnap.IntervalSeconds != 0 {
		t.Fatalf("unexpected local rule interval: %+v", localSnap)
	}
	if tunnel.Providers()["remote-p"].Count() != 2 {
		t.Fatalf("live proxy provider count not updated")
	}

	// 重复更新同内容返回 unchanged。
	rec = doJSONRequest(eng.providers.HandleUpdate, http.MethodPost, "/arkclash/providers/update", providers.UpdateRequest{
		BootID: bootID, ConfigRevision: rev, Kind: "proxy", Name: "remote-p",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("unchanged update failed: %d %s", rec.Code, rec.Body.String())
	}
	_ = json.Unmarshal(rec.Body.Bytes(), &snap)
	if findProviderItem(t, snap.Items, "proxy", "remote-p").Outcome != "unchanged" {
		t.Fatalf("expected unchanged outcome")
	}

	rec = doJSONRequest(eng.providers.HandleUpdate, http.MethodPost, "/arkclash/providers/update", providers.UpdateRequest{
		BootID: bootID, ConfigRevision: rev, Kind: "rule", Name: "remote-r",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("update rule provider failed: %d %s", rec.Code, rec.Body.String())
	}
	rp := tunnel.RuleProviders()["remote-r"]
	if !rp.Match(&C.Metadata{Host: "fresh.example.test"}, C.RuleMatchHelper{}) {
		t.Fatal("updated rule provider did not match fresh.example.test")
	}

	// 2. 远程刷新失败不泄露上游错误且保持原有效资源。
	failServer.Store(true)
	rec = doJSONRequest(eng.providers.HandleUpdate, http.MethodPost, "/arkclash/providers/update", providers.UpdateRequest{
		BootID: bootID, ConfigRevision: rev, Kind: "rule", Name: "remote-r",
	})
	if rec.Code != http.StatusBadGateway || !strings.Contains(rec.Body.String(), "provider_update_failed") || strings.Contains(rec.Body.String(), "secret-upstream-token-leak") {
		t.Fatalf("unexpected failed update response: %d %s", rec.Code, rec.Body.String())
	}
	if !rp.Match(&C.Metadata{Host: "fresh.example.test"}, C.RuleMatchHelper{}) {
		t.Fatal("previous valid rule was lost after failed remote update")
	}

	// 3. 本地文件替换（proxy + yaml rule + mrs rule），并验证损坏文件被拒绝且保留旧资源。
	badProxyCand := filepath.Join(home, "profile-work", "bad-proxy.yaml")
	_ = os.WriteFile(badProxyCand, []byte("not: valid-proxies\n"), 0o600)
	rec = doJSONRequest(eng.providers.HandleReplace, http.MethodPost, "/arkclash/providers/replace", providers.ReplaceRequest{
		BootID: bootID, ConfigRevision: rev, Kind: "proxy", Name: "remote-p", Candidate: badProxyCand,
	})
	if rec.Code != http.StatusUnprocessableEntity || !strings.Contains(rec.Body.String(), "provider_invalid_content") {
		t.Fatalf("expected 422 for bad proxy candidate, got %d %s", rec.Code, rec.Body.String())
	}
	if tunnel.Providers()["remote-p"].Count() != 2 {
		t.Fatal("bad proxy replace disturbed active proxies")
	}

	goodProxyCand := filepath.Join(home, "profile-work", "good-proxy.yaml")
	_ = os.WriteFile(goodProxyCand, []byte("proxies:\n  - { name: Local-1, type: ss, server: 10.1.0.1, port: 8388, cipher: aes-128-gcm, password: pass }\n  - { name: Local-2, type: ss, server: 10.1.0.2, port: 8388, cipher: aes-128-gcm, password: pass }\n  - { name: Local-3, type: ss, server: 10.1.0.3, port: 8388, cipher: aes-128-gcm, password: pass }\n"), 0o600)
	rec = doJSONRequest(eng.providers.HandleReplace, http.MethodPost, "/arkclash/providers/replace", providers.ReplaceRequest{
		BootID: bootID, ConfigRevision: rev, Kind: "proxy", Name: "remote-p", Candidate: goodProxyCand,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("good proxy replace failed: %d %s", rec.Code, rec.Body.String())
	}
	if tunnel.Providers()["remote-p"].Count() != 3 {
		t.Fatalf("expected 3 proxies after replace, got %d", tunnel.Providers()["remote-p"].Count())
	}

	// 坏 YAML 规则（即使末尾带换行也不能绕过校验！）
	badRuleCand := filepath.Join(home, "profile-work", "bad-rule.yaml")
	_ = os.WriteFile(badRuleCand, []byte("just random text\nsecond line\n"), 0o600)
	rec = doJSONRequest(eng.providers.HandleReplace, http.MethodPost, "/arkclash/providers/replace", providers.ReplaceRequest{
		BootID: bootID, ConfigRevision: rev, Kind: "rule", Name: "remote-r", Candidate: badRuleCand,
	})
	if rec.Code != http.StatusUnprocessableEntity {
		t.Fatalf("expected 422 for bad yaml rule candidate, got %d %s", rec.Code, rec.Body.String())
	}
	if !rp.Match(&C.Metadata{Host: "fresh.example.test"}, C.RuleMatchHelper{}) {
		t.Fatal("bad rule replace disturbed active rule")
	}

	goodRuleCand := filepath.Join(home, "profile-work", "good-rule.yaml")
	_ = os.WriteFile(goodRuleCand, []byte("payload:\n  - 'replaced.example.test'\n"), 0o600)
	rec = doJSONRequest(eng.providers.HandleReplace, http.MethodPost, "/arkclash/providers/replace", providers.ReplaceRequest{
		BootID: bootID, ConfigRevision: rev, Kind: "rule", Name: "remote-r", Candidate: goodRuleCand,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("good rule replace failed: %d %s", rec.Code, rec.Body.String())
	}
	if !rp.Match(&C.Metadata{Host: "replaced.example.test"}, C.RuleMatchHelper{}) || rp.Match(&C.Metadata{Host: "fresh.example.test"}, C.RuleMatchHelper{}) {
		t.Fatal("replaced yaml rule did not take effect")
	}

	// MRS 替换：错误 behavior（ipcidr 替换 domain）被拒；正确 MRS 生效。
	var wrongMrs bytes.Buffer
	if err := RP.ConvertToMrs([]byte("10.0.0.0/8\n"), P.IPCIDR, P.TextRule, &wrongMrs); err != nil {
		t.Fatal(err)
	}
	wrongMrsCand := filepath.Join(home, "profile-work", "wrong.mrs")
	_ = os.WriteFile(wrongMrsCand, wrongMrs.Bytes(), 0o600)
	rec = doJSONRequest(eng.providers.HandleReplace, http.MethodPost, "/arkclash/providers/replace", providers.ReplaceRequest{
		BootID: bootID, ConfigRevision: rev, Kind: "rule", Name: "local-mrs", Candidate: wrongMrsCand,
	})
	if rec.Code != http.StatusUnprocessableEntity {
		t.Fatalf("expected 422 for wrong-behavior mrs, got %d %s", rec.Code, rec.Body.String())
	}

	var goodMrs bytes.Buffer
	if err := RP.ConvertToMrs([]byte("mrs-replaced.example.test\n"), P.Domain, P.TextRule, &goodMrs); err != nil {
		t.Fatal(err)
	}
	goodMrsCand := filepath.Join(home, "profile-work", "good.mrs")
	_ = os.WriteFile(goodMrsCand, goodMrs.Bytes(), 0o600)
	rec = doJSONRequest(eng.providers.HandleReplace, http.MethodPost, "/arkclash/providers/replace", providers.ReplaceRequest{
		BootID: bootID, ConfigRevision: rev, Kind: "rule", Name: "local-mrs", Candidate: goodMrsCand,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("good mrs replace failed: %d %s", rec.Code, rec.Body.String())
	}
	if !tunnel.RuleProviders()["local-mrs"].Match(&C.Metadata{Host: "mrs-replaced.example.test"}, C.RuleMatchHelper{}) {
		t.Fatal("replaced mrs rule did not take effect")
	}

	// 沙箱外路径被拒绝。
	outside := filepath.Join(t.TempDir(), "outside.yaml")
	_ = os.WriteFile(outside, []byte("payload:\n  - 'outside.example.test'\n"), 0o600)
	rec = doJSONRequest(eng.providers.HandleReplace, http.MethodPost, "/arkclash/providers/replace", providers.ReplaceRequest{
		BootID: bootID, ConfigRevision: rev, Kind: "rule", Name: "remote-r", Candidate: outside,
	})
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for outside candidate, got %d %s", rec.Code, rec.Body.String())
	}
}

func TestProvidersMutexAndStaleConfigRejection(t *testing.T) {
	home := t.TempDir()
	entered := make(chan struct{}, 2)
	release := make(chan struct{})
	unblock := sync.OnceFunc(func() { close(release) })
	var blockProxy atomic.Bool

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/slow-proxies.yaml":
			if blockProxy.Load() {
				select {
				case entered <- struct{}{}:
				default:
				}
				<-release
			}
			_, _ = w.Write([]byte("proxies:\n  - { name: Slow-1, type: ss, server: 10.2.0.1, port: 8388, cipher: aes-128-gcm, password: pass }\n"))
		case "/fast-rules.yaml":
			_, _ = w.Write([]byte("payload:\n  - 'fast.example.test'\n"))
		}
	}))
	defer srv.Close()
	defer unblock()

	cfgA := fmt.Sprintf(`mode: rule
proxy-providers:
  same:
    type: http
    url: %s/slow-proxies.yaml
    path: %s/same-p.yaml
rule-providers:
  same:
    type: http
    behavior: domain
    format: yaml
    url: %s/fast-rules.yaml
    path: %s/same-r.yaml
proxy-groups:
  - name: Proxy
    type: select
    use: [same]
    proxies: [DIRECT]
rules:
  - RULE-SET,same,Proxy
  - MATCH,DIRECT
`, srv.URL, home, srv.URL, home)
	bootID, revA := providerTestStart(t, home, "p-a", cfgA)
	// 初始下载也访问同一路径，等后台按顺序加载完 proxy 和 rule 后再阻塞手动更新。
	waitForCondition(t, 3*time.Second, "initial HTTP rule provider match", func() bool {
		return tunnel.RuleProviders()["same"].Match(&C.Metadata{Host: "fast.example.test"}, C.RuleMatchHelper{})
	})
	blockProxy.Store(true)

	var wg sync.WaitGroup
	var firstCode int
	var firstBody string
	wg.Add(1)
	go func() {
		defer wg.Done()
		rec := doJSONRequest(eng.providers.HandleUpdate, http.MethodPost, "/arkclash/providers/update", providers.UpdateRequest{
			BootID: bootID, ConfigRevision: revA, Kind: "proxy", Name: "same",
		})
		firstCode = rec.Code
		firstBody = rec.Body.String()
	}()

	select {
	case <-entered:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for first update to enter HTTP handler")
	}

	// 同名同 kind 互斥返回 409 provider_busy。
	busyRec := doJSONRequest(eng.providers.HandleUpdate, http.MethodPost, "/arkclash/providers/update", providers.UpdateRequest{
		BootID: bootID, ConfigRevision: revA, Kind: "proxy", Name: "same",
	})
	if busyRec.Code != http.StatusConflict || !strings.Contains(busyRec.Body.String(), "provider_busy") {
		t.Fatalf("expected provider_busy, got %d %s", busyRec.Code, busyRec.Body.String())
	}

	// 同名不同 kind（rule vs proxy）互不阻塞！
	ruleRec := doJSONRequest(eng.providers.HandleUpdate, http.MethodPost, "/arkclash/providers/update", providers.UpdateRequest{
		BootID: bootID, ConfigRevision: revA, Kind: "rule", Name: "same",
	})
	if ruleRec.Code != http.StatusOK {
		t.Fatalf("same-name rule provider should not be blocked by proxy provider: %d %s", ruleRec.Code, ruleRec.Body.String())
	}

	// 操作进行中切换配置 -> configRevision 前进 -> 放行旧请求必须返回 provider_stale_config 且不污染新快照。
	cfgBPath := filepath.Join(home, "profiles", "p-b.yaml")
	cfgB := `mode: rule
proxies:
  - { name: Only-B, type: ss, server: 10.3.0.1, port: 8388, cipher: aes-128-gcm, password: pass }
proxy-groups:
  - name: Proxy
    type: select
    proxies: [Only-B, DIRECT]
rules:
  - MATCH,Proxy
`
	if err := os.WriteFile(cfgBPath, []byte(cfgB), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := reload(cfgBPath, "p-b", nil); err != nil {
		t.Fatalf("reload to p-b: %v", err)
	}
	unblock()
	wg.Wait()

	if firstCode != http.StatusConflict || !strings.Contains(firstBody, "provider_stale_config") {
		t.Fatalf("expected stale config rejection after reload, got %d %s", firstCode, firstBody)
	}
	snapRec := doJSONRequest(eng.providers.HandleList, http.MethodGet, "/arkclash/providers", nil)
	var snap providers.Snapshot
	_ = json.Unmarshal(snapRec.Body.Bytes(), &snap)
	if snap.Profile != "p-b" || snap.ConfigRevision == revA || len(snap.Items) != 0 {
		t.Fatalf("new config provider snapshot was polluted: %+v", snap)
	}
}

func TestProxyDefinitionByIdentityAndCollision(t *testing.T) {
	home := t.TempDir()
	provA := filepath.Join(home, "prov-a.yaml")
	provB := filepath.Join(home, "prov-b.yaml")
	if err := os.WriteFile(provA, []byte(`proxies:
  - name: HK-01
    type: vless
    server: hk-a.example.test
    port: 443
    uuid: 11111111-1111-1111-1111-111111111111
    tls: true
    network: grpc
    servername: a.sni.example.test
    grpc-opts:
      grpc-service-name: svc-a
`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(provB, []byte(`proxies:
  - name: HK-01
    type: trojan
    server: hk-b.example.test
    port: 8443
    password: trojan-b-password
    sni: b.sni.example.test
    network: ws
    ws-opts:
      path: /ws-b
      headers:
        Host: b.cdn.example.test
`), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg := fmt.Sprintf(`mode: rule
proxies:
  - name: Direct-WS
    type: vmess
    server: direct.example.test
    port: 443
    uuid: 22222222-2222-2222-2222-222222222222
    alterId: 0
    cipher: auto
    tls: true
    servername: direct.sni.example.test
    network: ws
    ws-opts:
      path: /direct
      headers:
        Host: direct.cdn.example.test
proxy-providers:
  prov-a:
    type: file
    path: %s
    override:
      tfo: true
  prov-b:
    type: file
    path: %s
proxy-groups:
  - name: Proxy
    type: select
    proxies: [Direct-WS, DIRECT]
    use: [prov-a, prov-b]
rules:
  - MATCH,Proxy
`, provA, provB)
	bootID, rev := providerTestStart(t, home, "p-def", cfg)

	snap, err := captureProxySnapshot()
	if err != nil {
		t.Fatalf("capture snapshot: %v", err)
	}
	members := snap.Members["Proxy"]
	var directID, hkAID, hkBID, directBuiltinID string
	for _, m := range members {
		switch {
		case m.Name == "Direct-WS":
			directID = m.ID
		case m.Name == "HK-01" && m.Provider == "prov-a":
			hkAID = m.ID
		case m.Name == "HK-01" && m.Provider == "prov-b":
			hkBID = m.ID
		case m.Name == "DIRECT":
			directBuiltinID = m.ID
		}
	}
	if directID == "" || hkAID == "" || hkBID == "" || directBuiltinID == "" || hkAID == hkBID {
		t.Fatalf("unexpected members: %+v", members)
	}

	// 1. 直接定义节点（带 WS 传输参数）
	rec := doJSONRequest(postProxyDefinition, http.MethodPost, "/arkclash/proxies/definition", proxyDefinitionRequest{
		BootID: bootID, ConfigRevision: rev, ID: directID, Group: "Proxy",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("direct definition failed: %d %s", rec.Code, rec.Body.String())
	}
	var res proxyDefinitionResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &res); err != nil {
		t.Fatal(err)
	}
	if res.Name != "Direct-WS" || res.Provider != "" || res.Definition["server"] != "direct.example.test" {
		t.Fatalf("unexpected direct definition: %+v", res)
	}
	wsOpts, _ := res.Definition["ws-opts"].(map[string]any)
	if wsOpts["path"] != "/direct" {
		t.Fatalf("missing ws-opts in direct definition: %+v", res.Definition)
	}
	if errCode := corecfg.ValidateLocalProxy(res.Definition); errCode != "" {
		t.Fatalf("exported direct definition failed local proxy validation: %s", errCode)
	}

	// 2. 跨 Provider 同名节点 HK-01 (prov-a vs prov-b) 按 id 精确区分且保留各自协议/传输/override 参数！
	recA := doJSONRequest(postProxyDefinition, http.MethodPost, "/arkclash/proxies/definition", proxyDefinitionRequest{
		BootID: bootID, ConfigRevision: rev, ID: hkAID, Group: "Proxy",
	})
	if recA.Code != http.StatusOK {
		t.Fatalf("prov-a definition failed: %d %s", recA.Code, recA.Body.String())
	}
	var resA proxyDefinitionResponse
	_ = json.Unmarshal(recA.Body.Bytes(), &resA)
	if resA.Provider != "prov-a" || resA.Definition["type"] != "vless" || resA.Definition["server"] != "hk-a.example.test" || resA.Definition["tfo"] != true {
		t.Fatalf("unexpected prov-a HK-01 definition: %+v", resA)
	}
	grpcOpts, _ := resA.Definition["grpc-opts"].(map[string]any)
	if grpcOpts["grpc-service-name"] != "svc-a" {
		t.Fatalf("missing grpc-opts in prov-a definition: %+v", resA.Definition)
	}
	if errCode := corecfg.ValidateLocalProxy(resA.Definition); errCode != "" {
		t.Fatalf("exported prov-a definition failed local proxy validation: %s", errCode)
	}

	recB := doJSONRequest(postProxyDefinition, http.MethodPost, "/arkclash/proxies/definition", proxyDefinitionRequest{
		BootID: bootID, ConfigRevision: rev, ID: hkBID, Group: "Proxy",
	})
	if recB.Code != http.StatusOK {
		t.Fatalf("prov-b definition failed: %d %s", recB.Code, recB.Body.String())
	}
	var resB proxyDefinitionResponse
	_ = json.Unmarshal(recB.Body.Bytes(), &resB)
	if resB.Provider != "prov-b" || resB.Definition["type"] != "trojan" || resB.Definition["server"] != "hk-b.example.test" {
		t.Fatalf("unexpected prov-b HK-01 definition: %+v", resB)
	}
	wsOptsB, _ := resB.Definition["ws-opts"].(map[string]any)
	if wsOptsB["path"] != "/ws-b" {
		t.Fatalf("missing ws-opts in prov-b definition: %+v", resB.Definition)
	}
	if errCode := corecfg.ValidateLocalProxy(resB.Definition); errCode != "" {
		t.Fatalf("exported prov-b definition failed local proxy validation: %s", errCode)
	}

	// 3. 策略组、内置节点、过期配置版本均被拒绝。
	groupRec := doJSONRequest(postProxyDefinition, http.MethodPost, "/arkclash/proxies/definition", proxyDefinitionRequest{
		BootID: bootID, ConfigRevision: rev, ID: snap.Proxies["Proxy"].ID, Group: "",
	})
	if groupRec.Code != http.StatusBadRequest || !strings.Contains(groupRec.Body.String(), "proxy_not_exportable") {
		t.Fatalf("expected proxy_not_exportable for group, got %d %s", groupRec.Code, groupRec.Body.String())
	}
	builtinRec := doJSONRequest(postProxyDefinition, http.MethodPost, "/arkclash/proxies/definition", proxyDefinitionRequest{
		BootID: bootID, ConfigRevision: rev, ID: directBuiltinID, Group: "Proxy",
	})
	if builtinRec.Code != http.StatusBadRequest || !strings.Contains(builtinRec.Body.String(), "proxy_not_exportable") {
		t.Fatalf("expected proxy_not_exportable for DIRECT, got %d %s", builtinRec.Code, builtinRec.Body.String())
	}
	staleRec := doJSONRequest(postProxyDefinition, http.MethodPost, "/arkclash/proxies/definition", proxyDefinitionRequest{
		BootID: bootID, ConfigRevision: rev + 1, ID: directID, Group: "Proxy",
	})
	if staleRec.Code != http.StatusConflict || !strings.Contains(staleRec.Body.String(), "proxy_stale_config") {
		t.Fatalf("expected proxy_stale_config, got %d %s", staleRec.Code, staleRec.Body.String())
	}
}

func TestHTTPProvidersLoadWithoutForwardingAndAcrossReload(t *testing.T) {
	home := t.TempDir()
	var proxyBody atomic.Value
	proxyBody.Store("proxies:\n  - { name: Init-1, type: ss, server: 10.4.0.1, port: 8388, cipher: aes-128-gcm, password: pass }\n")

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/p1.yaml":
			_, _ = w.Write([]byte(proxyBody.Load().(string)))
		case "/r1.yaml":
			_, _ = w.Write([]byte("payload:\n  - 'init.example.test'\n"))
		case "/p2.yaml":
			_, _ = w.Write([]byte("proxies:\n  - { name: Reloaded-1, type: ss, server: 10.5.0.1, port: 8388, cipher: aes-128-gcm, password: pass }\n"))
		case "/r2.yaml":
			_, _ = w.Write([]byte("payload:\n  - 'reloaded.example.test'\n"))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	cfg1 := fmt.Sprintf(`mode: rule
proxy-providers:
  sub:
    type: http
    url: %s/p1.yaml
    path: %s/sub1.yaml
rule-providers:
  rules:
    type: http
    behavior: domain
    format: yaml
    url: %s/r1.yaml
    path: %s/rules1.yaml
proxy-groups:
  - name: Proxy
    type: select
    use: [sub]
    proxies: [DIRECT]
rules:
  - RULE-SET,rules,Proxy
  - MATCH,DIRECT
`, srv.URL, home, srv.URL, home)
	bootID, rev := providerTestStart(t, home, "p-http-init", cfg1)
	t.Cleanup(func() {
		_ = detachTun()
		eng.mu.Lock()
		_ = updateVpnState("stopped", "stopped", false)
		eng.mu.Unlock()
	})

	// 1. 预热未连接阶段：未缓存 HTTP proxy/rule provider 在后台异步加载生效，节点快照可见。
	waitForCondition(t, 3*time.Second, "Init-1 in proxy snapshot", func() bool {
		return hasSnapshotNode(t, "Proxy", "Init-1")
	})
	waitForCondition(t, 3*time.Second, "initial HTTP rule provider match", func() bool {
		return tunnel.RuleProviders()["rules"].Match(&C.Metadata{Host: "init.example.test"}, C.RuleMatchHelper{})
	})

	// 2. 未连接阶段手动刷新 proxy-provider：更新节点并推送 providers 事件给界面刷新。
	events, unsubscribe := ctrl.SubscribeEvents(16)
	defer unsubscribe()
	proxyBody.Store("proxies:\n  - { name: Init-1, type: ss, server: 10.4.0.1, port: 8388, cipher: aes-128-gcm, password: pass }\n  - { name: Updated-2, type: ss, server: 10.4.0.2, port: 8388, cipher: aes-128-gcm, password: pass }\n")
	rec := doJSONRequest(eng.providers.HandleUpdate, http.MethodPost, "/arkclash/providers/update", providers.UpdateRequest{
		BootID: bootID, ConfigRevision: rev, Kind: "proxy", Name: "sub",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("disconnected proxy provider update failed: %d %s", rec.Code, rec.Body.String())
	}
	if id := snapshotNodeID(t, "Proxy", "Updated-2"); id == "" {
		t.Fatal("Updated-2 missing from proxy snapshot after disconnected update")
	}
	deadline := time.After(2 * time.Second)
	gotProvidersEvent := false
	for !gotProvidersEvent {
		select {
		case raw := <-events:
			var evt struct {
				Type    string `json:"type"`
				Profile string `json:"profile"`
			}
			if json.Unmarshal(raw, &evt) == nil && evt.Type == "providers" && evt.Profile == "p-http-init" {
				gotProvidersEvent = true
			}
		case <-deadline:
			t.Fatal("timed out waiting for providers event after proxy-provider update")
		}
	}

	// 3. 连接 VPN 后热切换至新配置：CommitReload 暂停业务转发期间，新配置的 HTTP provider 仍可正常初始加载。
	lifecycleVpnState(t, "started", "preparing", true)
	if err := attachTun(12, tunNetworkOptions{Stack: "gvisor", MTU: 1500, DNSHijacking: true}, hostAttachIdentity()); err != nil {
		t.Fatal(err)
	}
	lifecycleVpnState(t, "started", "running", true)

	cfg2Path := filepath.Join(home, "profiles", "p-http-reload.yaml")
	cfg2 := fmt.Sprintf(`mode: rule
proxy-providers:
  sub2:
    type: http
    url: %s/p2.yaml
    path: %s/sub2.yaml
rule-providers:
  rules2:
    type: http
    behavior: domain
    format: yaml
    url: %s/r2.yaml
    path: %s/rules2.yaml
proxy-groups:
  - name: Proxy
    type: select
    use: [sub2]
    proxies: [DIRECT]
rules:
  - RULE-SET,rules2,Proxy
  - MATCH,DIRECT
`, srv.URL, home, srv.URL, home)
	if err := os.WriteFile(cfg2Path, []byte(cfg2), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := reload(cfg2Path, "p-http-reload", nil); err != nil {
		t.Fatalf("reload while connected: %v", err)
	}
	waitForCondition(t, 3*time.Second, "Reloaded-1 in proxy snapshot", func() bool {
		return hasSnapshotNode(t, "Proxy", "Reloaded-1")
	})
	waitForCondition(t, 3*time.Second, "reloaded HTTP rule provider match", func() bool {
		return tunnel.RuleProviders()["rules2"].Match(&C.Metadata{Host: "reloaded.example.test"}, C.RuleMatchHelper{})
	})
}

func hasSnapshotNode(t *testing.T, group, name string) bool {
	t.Helper()
	graph, err := captureProxySnapshot()
	if err != nil {
		t.Fatal(err)
	}
	for _, m := range graph.Members[group] {
		if m.Name == name && m.ID != "" {
			return true
		}
	}
	return false
}

func TestGistStyleHangingProvidersDoNotBlockStart(t *testing.T) {
	home := t.TempDir()
	release := make(chan struct{})
	var closeOnce sync.Once
	unlock := func() { closeOnce.Do(func() { close(release) }) }
	defer unlock()

	// 模拟用户 Gist 自建配置场景：1 个静态节点 + 18 个代理组 + 未缓存的被墙 HTTP proxy/rule provider（连接后挂起不回包）。
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-r.Context().Done():
		case <-release:
		}
	}))
	defer func() {
		unlock()
		srv.Close()
	}()

	var b strings.Builder
	fmt.Fprintf(&b, `mode: rule
proxies:
  - { name: Bootstrap-1, type: ss, server: 10.9.0.1, port: 8388, cipher: aes-128-gcm, password: pass }
proxy-providers:
  sub:
    type: http
    url: %s/sub.yaml
    path: %s/sub.yaml
    interval: 3600
rule-providers:
  gh_rules_1:
    type: http
    behavior: domain
    format: yaml
    url: %s/rules1.yaml
    path: %s/rules1.yaml
    interval: 86400
  gh_rules_2:
    type: http
    behavior: domain
    format: yaml
    url: %s/rules2.yaml
    path: %s/rules2.yaml
    interval: 86400
proxy-groups:
`, srv.URL, home, srv.URL, home, srv.URL, home)
	for i := 1; i <= 18; i++ {
		fmt.Fprintf(&b, "  - name: Group-%02d\n    type: select\n    use: [sub]\n    proxies: [Bootstrap-1, DIRECT]\n", i)
	}
	b.WriteString("rules:\n  - RULE-SET,gh_rules_1,Group-01\n  - RULE-SET,gh_rules_2,Group-02\n  - MATCH,Group-01\n")

	profileDir := filepath.Join(home, "profiles")
	if err := os.MkdirAll(profileDir, 0o755); err != nil {
		t.Fatal(err)
	}
	cfgPath := filepath.Join(profileDir, "gist-style.yaml")
	if err := os.WriteFile(cfgPath, []byte(b.String()), 0o600); err != nil {
		t.Fatal(err)
	}

	startedAt := time.Now()
	startDone := make(chan error, 1)
	go func() {
		startDone <- start(corecfg.StartOptions{
			HomeDir:    home,
			ConfigPath: cfgPath,
			Controller: "127.0.0.1:0",
			Secret:     "secret",
			Profile:    "gist-style",
			Mode:       "rule",
		})
	}()

	select {
	case err := <-startDone:
		if err != nil {
			t.Fatalf("Engine.Start() failed: %v", err)
		}
		t.Logf("Engine.Start() completed in %v with hanging HTTP providers", time.Since(startedAt))
	case <-time.After(3 * time.Second):
		unlock()
		err := <-startDone
		_ = stop()
		t.Fatalf("Engine.Start() blocked >3s on hanging HTTP providers (start err=%v) — reproduces 30s core startup timed out", err)
	}
	t.Cleanup(func() {
		if err := stop(); err != nil {
			t.Errorf("Engine.Stop() failed: %v", err)
		}
	})

	// 确认内核已就绪，18 个代理组和静态节点立即可见（不必等被墙 provider 超时）。
	if status := eng.Status(); status == nil || !status.Running || status.Profile != "gist-style" {
		t.Fatalf("core not running after start: %+v", status)
	}
	if id := snapshotNodeID(t, "Group-01", "Bootstrap-1"); id == "" {
		t.Fatal("Bootstrap-1 missing from Group-01 immediately after start")
	}

	// Stop 必须立即取消仍在后台挂起的 HTTP provider 请求，不能等 20s 超时。
	stopAt := time.Now()
	if err := stop(); err != nil {
		t.Fatalf("Engine.Stop() failed: %v", err)
	}
	if elapsed := time.Since(stopAt); elapsed > 2*time.Second {
		t.Fatalf("Engine.Stop() took %v waiting on hanging HTTP providers", elapsed)
	}
}

func TestCorruptNonemptyHTTPProviderCacheDefersToAsync(t *testing.T) {
	home := t.TempDir()
	release := make(chan struct{})
	var closeOnce sync.Once
	unlock := func() { closeOnce.Do(func() { close(release) }) }
	defer unlock()

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-r.Context().Done():
		case <-release:
		}
	}))
	defer func() {
		unlock()
		srv.Close()
	}()

	// 预先写入非空但已损坏/截断的本地缓存文件，验证启动仍不会同步阻塞在远端回退下载上。
	corruptProxyCache := filepath.Join(home, "corrupt-sub.yaml")
	corruptRuleCache := filepath.Join(home, "corrupt-rules.yaml")
	if err := os.WriteFile(corruptProxyCache, []byte("proxies: [broken\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(corruptRuleCache, []byte("payload: [broken\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	cfg := fmt.Sprintf(`mode: rule
proxies:
  - { name: Bootstrap-1, type: ss, server: 10.9.0.1, port: 8388, cipher: aes-128-gcm, password: pass }
proxy-providers:
  sub:
    type: http
    url: %s/sub.yaml
    path: %s
    interval: 3600
rule-providers:
  rules:
    type: http
    behavior: domain
    format: yaml
    url: %s/rules.yaml
    path: %s
    interval: 86400
proxy-groups:
  - name: Proxy
    type: select
    use: [sub]
    proxies: [Bootstrap-1, DIRECT]
rules:
  - RULE-SET,rules,Proxy
  - MATCH,DIRECT
`, srv.URL, corruptProxyCache, srv.URL, corruptRuleCache)

	profileDir := filepath.Join(home, "profiles")
	if err := os.MkdirAll(profileDir, 0o755); err != nil {
		t.Fatal(err)
	}
	cfgPath := filepath.Join(profileDir, "corrupt-cache.yaml")
	if err := os.WriteFile(cfgPath, []byte(cfg), 0o600); err != nil {
		t.Fatal(err)
	}

	startDone := make(chan error, 1)
	go func() {
		startDone <- start(corecfg.StartOptions{
			HomeDir:    home,
			ConfigPath: cfgPath,
			Controller: "127.0.0.1:0",
			Secret:     "secret",
			Profile:    "corrupt-cache",
			Mode:       "rule",
		})
	}()

	select {
	case err := <-startDone:
		if err != nil {
			t.Fatalf("Engine.Start() failed: %v", err)
		}
	case <-time.After(3 * time.Second):
		unlock()
		err := <-startDone
		_ = stop()
		t.Fatalf("Engine.Start() blocked >3s on corrupt nonempty HTTP provider cache (err=%v)", err)
	}
	t.Cleanup(func() {
		if err := stop(); err != nil {
			t.Errorf("Engine.Stop() failed: %v", err)
		}
	})

	stopAt := time.Now()
	if err := stop(); err != nil {
		t.Fatalf("Engine.Stop() failed: %v", err)
	}
	if elapsed := time.Since(stopAt); elapsed > 2*time.Second {
		t.Fatalf("Engine.Stop() took %v waiting on corrupt-cache async fallback", elapsed)
	}
}

func TestOwnRequestConnPreservesPacketConnAndUDPProviderFetch(t *testing.T) {
	// 1. 验证 OwnRequestConn 包装 UDP 连接后保留 net.PacketConn，且流式 TCP 连接不误判为 PacketConn。
	reqCtx, release := resolver.WithRequestContext(context.Background())

	udpListener, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen udp: %v", err)
	}
	defer udpListener.Close()
	udpConn, err := net.Dial("udp4", udpListener.LocalAddr().String())
	if err != nil {
		t.Fatalf("dial udp: %v", err)
	}
	ownedUDP := resolver.OwnRequestConn(reqCtx, udpConn)
	if _, ok := ownedUDP.(net.PacketConn); !ok {
		t.Fatalf("OwnRequestConn stripped net.PacketConn from %T", ownedUDP)
	}

	tcpA, tcpB := net.Pipe()
	defer tcpB.Close()
	ownedTCP := resolver.OwnRequestConn(reqCtx, tcpA)
	if _, ok := ownedTCP.(net.PacketConn); ok {
		t.Fatalf("OwnRequestConn unexpectedly exposed net.PacketConn on stream conn %T", ownedTCP)
	}
	// 释放请求上下文时，被纳管的连接应被自动关闭，避免释放阻塞。
	release()

	// 2. 端到端验证：纯 UDP 上游 DNS 解析域名型 HTTP proxy-provider 不被 miekg/dns 误加 TCP 长度前缀。
	var dnsQueries atomic.Int32
	var badPacket atomic.Value
	dnsConn, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen udp dns: %v", err)
	}
	defer dnsConn.Close()

	go func() {
		buf := make([]byte, 4096)
		for {
			n, addr, readErr := dnsConn.ReadFrom(buf)
			if readErr != nil {
				return
			}
			var req D.Msg
			if unpackErr := req.Unpack(buf[:n]); unpackErr != nil {
				badPacket.Store(fmt.Sprintf("invalid UDP DNS datagram (%d bytes): %v", n, unpackErr))
				continue
			}
			dnsQueries.Add(1)
			resp := new(D.Msg)
			resp.SetReply(&req)
			for _, q := range req.Question {
				if q.Qtype == D.TypeA && strings.EqualFold(q.Name, "provider.example.test.") {
					resp.Answer = append(resp.Answer, &D.A{
						Hdr: D.RR_Header{Name: q.Name, Rrtype: D.TypeA, Class: D.ClassINET, Ttl: 60},
						A:   net.ParseIP("127.0.0.1").To4(),
					})
				}
			}
			packed, packErr := resp.Pack()
			if packErr == nil {
				_, _ = dnsConn.WriteTo(packed, addr)
			}
		}
	}()

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte("proxies:\n  - { name: UDP-DNS-Node, type: ss, server: 10.5.0.1, port: 8388, cipher: aes-128-gcm, password: pass }\n"))
	}))
	defer srv.Close()
	_, httpPort, err := net.SplitHostPort(srv.Listener.Addr().String())
	if err != nil {
		t.Fatalf("split http addr: %v", err)
	}

	home := t.TempDir()
	cfg := fmt.Sprintf(`mode: rule
dns:
  enable: true
  ipv6: false
  nameserver:
    - udp://%s
proxy-providers:
  sub:
    type: http
    url: http://provider.example.test:%s/sub.yaml
    path: %s/sub.yaml
proxy-groups:
  - name: Proxy
    type: select
    use: [sub]
    proxies: [DIRECT]
rules:
  - MATCH,DIRECT
`, dnsConn.LocalAddr().String(), httpPort, home)
	providerTestStart(t, home, "p-udp-dns-provider", cfg)

	waitForCondition(t, 3*time.Second, "UDP-DNS-Node loaded via UDP DNS", func() bool {
		return hasSnapshotNode(t, "Proxy", "UDP-DNS-Node")
	})
	if msg, ok := badPacket.Load().(string); ok && msg != "" {
		t.Fatal(msg)
	}
	if dnsQueries.Load() == 0 {
		t.Fatal("expected local UDP DNS server to handle provider hostname query")
	}
}

func startStaticUDPDNSServer(t *testing.T, ipv4 string) string {
	t.Helper()
	conn, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen udp dns: %v", err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	targetIP := net.ParseIP(ipv4).To4()
	go func() {
		buf := make([]byte, 4096)
		for {
			n, addr, readErr := conn.ReadFrom(buf)
			if readErr != nil {
				return
			}
			var req D.Msg
			if req.Unpack(buf[:n]) != nil {
				continue
			}
			resp := new(D.Msg)
			resp.SetReply(&req)
			for _, q := range req.Question {
				if q.Qtype == D.TypeA {
					resp.Answer = append(resp.Answer, &D.A{
						Hdr: D.RR_Header{Name: q.Name, Rrtype: D.TypeA, Class: D.ClassINET, Ttl: 300},
						A:   targetIP,
					})
				}
			}
			if packed, packErr := resp.Pack(); packErr == nil {
				_, _ = conn.WriteTo(packed, addr)
			}
		}
	}()
	return conn.LocalAddr().String()
}

func TestDNSRuleProviderAsyncPriorityAndCacheInvalidation(t *testing.T) {
	foreignDNS := startStaticUDPDNSServer(t, "203.0.113.9")
	chinaDNS := startStaticUDPDNSServer(t, "114.114.114.1")

	cnRequested := make(chan struct{})
	releaseCN := make(chan struct{})
	releaseSlow := make(chan struct{})
	var cnReqOnce, releaseCNOnce, releaseSlowOnce sync.Once
	var cnVersion atomic.Int32
	cnVersion.Store(1)

	unlockAll := func() {
		releaseCNOnce.Do(func() { close(releaseCN) })
		releaseSlowOnce.Do(func() { close(releaseSlow) })
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/cn.yaml" {
			cnReqOnce.Do(func() { close(cnRequested) })
			select {
			case <-r.Context().Done():
				return
			case <-releaseCN:
			}
			if cnVersion.Load() == 1 {
				_, _ = w.Write([]byte("payload:\n  - 'baidu.test'\n  - 'qq.test'\n"))
			} else {
				_, _ = w.Write([]byte("payload:\n  - 'baidu.test'\n  - 'qq.test'\n  - 'bilibili.test'\n"))
			}
			return
		}
		// 其余 20 个普通分流规则集持续挂起，用来验证 DNS 依赖规则集必须抢先获得并发槽位。
		select {
		case <-r.Context().Done():
		case <-releaseSlow:
		}
	}))
	defer func() {
		unlockAll()
		srv.Close()
	}()

	home := t.TempDir()
	var rpBuf, ruleBuf strings.Builder
	for i := 1; i <= 20; i++ {
		name := fmt.Sprintf("slow_%02d", i)
		fmt.Fprintf(&rpBuf, "  %s:\n    type: http\n    behavior: domain\n    format: yaml\n    url: %s/%s.yaml\n    path: %s/%s.yaml\n    interval: 86400\n",
			name, srv.URL, name, home, name)
		fmt.Fprintf(&ruleBuf, "  - RULE-SET,%s,DIRECT\n", name)
	}
	fmt.Fprintf(&rpBuf, "  cn:\n    type: http\n    behavior: domain\n    format: yaml\n    url: %s/cn.yaml\n    path: %s/cn.yaml\n    interval: 86400\n",
		srv.URL, home)

	cfg := fmt.Sprintf(`mode: rule
dns:
  enable: true
  ipv6: false
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  fake-ip-filter:
    - 'rule-set:cn'
  nameserver:
    - udp://%s
  nameserver-policy:
    'rule-set:cn':
      - udp://%s
rule-providers:
%sproxies:
  - { name: Proxy-1, type: ss, server: 10.9.0.1, port: 8388, cipher: aes-128-gcm, password: pass }
proxy-groups:
  - name: Proxy
    type: select
    proxies: [Proxy-1, DIRECT]
rules:
%s  - MATCH,DIRECT
`, foreignDNS, chinaDNS, rpBuf.String(), ruleBuf.String())

	bootID, _ := providerTestStart(t, home, "dns-rule-priority", cfg)

	// 即使 20 个普通规则集挂死，被 DNS 引用的 cn 规则集仍必须在首批并发槽中立即发起拉取。
	select {
	case <-cnRequested:
	case <-time.After(3 * time.Second):
		t.Fatal("DNS-referenced rule-provider cn was starved behind slow non-DNS providers")
	}

	// cn 尚未落盘前：国内域名落入默认海外 DNS 并被缓存，海外域名分配 Fake-IP。
	beforeIP, err := resolver.ResolveIPv4(context.Background(), "baidu.test")
	if err != nil {
		t.Fatalf("resolve baidu.test before cn loaded: %v", err)
	}
	if beforeIP.String() != "203.0.113.9" {
		t.Fatalf("expected foreign DNS IP before cn loaded, got %s", beforeIP)
	}

	queryServiceA := func(host string) netip.Addr {
		t.Helper()
		req := new(D.Msg)
		req.SetQuestion(D.Fqdn(host), D.TypeA)
		resp, qErr := resolver.DefaultService.ServeMsg(context.Background(), req)
		if qErr != nil || resp == nil || len(resp.Answer) == 0 {
			t.Fatalf("DNS service query %s failed: resp=%v err=%v", host, resp, qErr)
		}
		a, ok := resp.Answer[0].(*D.A)
		if !ok {
			t.Fatalf("expected A record for %s, got %T", host, resp.Answer[0])
		}
		ip, ok := netip.AddrFromSlice(a.A)
		if !ok {
			t.Fatalf("invalid IPv4 answer for %s", host)
		}
		return ip.Unmap()
	}

	googleFakeIP := queryServiceA("google.test")
	if !resolver.IsFakeIP(googleFakeIP) {
		t.Fatalf("expected google.test to receive Fake-IP, got %s", googleFakeIP)
	}

	// 放行 cn（20 个普通规则集仍保持挂起），等待 cn 加载生效。
	releaseCNOnce.Do(func() { close(releaseCN) })
	waitForCondition(t, 3*time.Second, "cn rule-provider loaded", func() bool {
		rp, ok := tunnel.RuleProviders()["cn"]
		return ok && rp.Count() == 2
	})

	// cn 加载完成后，旧的海外 DNS 缓存应已自动清理，立刻命中国内 DNS 且跳过 Fake-IP。
	waitForCondition(t, 3*time.Second, "baidu.test resolves via china DNS after cn loaded", func() bool {
		ip, err := resolver.ResolveIPv4(context.Background(), "baidu.test")
		return err == nil && ip.String() == "114.114.114.1"
	})
	serviceIP := queryServiceA("baidu.test")
	if serviceIP.String() != "114.114.114.1" {
		t.Fatalf("expected real china DNS IP via DefaultService after cn loaded, got %s", serviceIP)
	}

	// 清理 DNS 缓存不得 FlushFakeIP：已分配给海外站点的 Fake-IP 反查必须保持有效。
	if host, existed := resolver.FindHostByIP(googleFakeIP); !existed || host != "google.test" {
		t.Fatalf("existing Fake-IP mapping lost after cn update: host=%q existed=%v", host, existed)
	}

	// 热更新常规设置重建 Resolvers 后，再更新 cn 规则集仍应清理到最新 Resolvers 的缓存。
	prevResolver := resolver.DefaultResolver
	if err := updateGeneralSettings(corecfg.SettingsRequest[corecfg.GeneralSettings]{
		BootID:           bootID,
		ExpectedRevision: "default",
		Settings: corecfg.GeneralSettings{
			Revision:        "rev-1",
			DelayTimeout:    5000,
			LogLevel:        "info",
			AppendSystemDNS: false,
			CoreOverrides:   &corecfg.GeneralCoreOverrides{IPv6: new(true)},
		},
	}); err != nil {
		t.Fatalf("updateGeneralSettings failed: %v", err)
	}
	if resolver.DefaultResolver == prevResolver {
		t.Fatal("expected updateGeneralSettings(IPv6) to rebuild DefaultResolver")
	}
	biliBefore, err := resolver.ResolveIPv4(context.Background(), "bilibili.test")
	if err != nil || biliBefore.String() != "203.0.113.9" {
		t.Fatalf("expected bilibili.test to hit foreign DNS before cn v2, got %v err=%v", biliBefore, err)
	}
	cnVersion.Store(2)
	if err := tunnel.RuleProviders()["cn"].Update(); err != nil {
		t.Fatalf("update cn rule-provider v2: %v", err)
	}
	waitForCondition(t, 3*time.Second, "bilibili.test resolves via china DNS after cn v2 update", func() bool {
		ip, err := resolver.ResolveIPv4(context.Background(), "bilibili.test")
		return err == nil && ip.String() == "114.114.114.1"
	})

	// 停止引擎必须立刻取消那 20 个仍在挂起的慢速规则集。
	stopAt := time.Now()
	if err := stop(); err != nil {
		t.Fatalf("Engine.Stop() failed: %v", err)
	}
	if elapsed := time.Since(stopAt); elapsed > 2*time.Second {
		t.Fatalf("Engine.Stop() took %v waiting on slow providers", elapsed)
	}
}

func TestIPv4OnlyTunBlocksFakeIPv6WithoutBreakingOutboundIPv6(t *testing.T) {
	// 鸿蒙禁用 netlink，net.InterfaceAddrs() 失败会导致 mihomo 的 verifyIP6() 恒返 true；
	// 宿主测试设置该环境变量复现真实鸿蒙行为。
	t.Setenv("SKIP_SYSTEM_IPV6_CHECK", "1")

	home := t.TempDir()
	cfg := `mode: rule
ipv6: true
dns:
  enable: true
  ipv6: true
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/15
  fake-ip-range6: 2001:2::1/48
  nameserver:
    - 223.5.5.5
proxies:
  - { name: Proxy-1, type: ss, server: 10.9.0.1, port: 8388, cipher: aes-128-gcm, password: pass }
proxy-groups:
  - name: Proxy
    type: select
    proxies: [Proxy-1, DIRECT]
rules:
  - MATCH,DIRECT
`
	bootID, rev := providerTestStart(t, home, "ipv4-tun-fakeip6", cfg)

	queryDNS := func(host string, qtype uint16) *D.Msg {
		t.Helper()
		req := new(D.Msg)
		req.SetQuestion(D.Fqdn(host), qtype)
		resp, err := resolver.DefaultService.ServeMsg(context.Background(), req)
		if err != nil {
			t.Fatalf("ServeMsg %s type=%d failed: %v", host, qtype, err)
		}
		return resp
	}

	// 挂载 TUN 前配置自身允许 Fake-IPv6。
	if resp := queryDNS("before.test", D.TypeAAAA); len(resp.Answer) != 1 {
		t.Fatalf("expected Fake-IPv6 before TUN attach, got answers=%v", resp.Answer)
	}

	// 挂载 IPv4-only TUN：禁止下发 Fake-IPv6，保持 Fake-IPv4 与内核出站 IPv6 正常。
	if err := attachTun(42, TunNetworkOptions{Stack: "gvisor", IPv6: false, MTU: 1500}, AttachIdentity{
		BootID: bootID, Profile: "ipv4-tun-fakeip6", ConfigRevision: rev,
	}); err != nil {
		t.Fatalf("attach IPv4-only TUN: %v", err)
	}
	if resp := queryDNS("foreign.test", D.TypeAAAA); resp.Rcode != D.RcodeSuccess || len(resp.Answer) != 0 {
		t.Fatalf("expected empty AAAA under IPv4-only TUN, got rcode=%d answers=%v", resp.Rcode, resp.Answer)
	}
	if resp := queryDNS("foreign.test", D.TypeA); len(resp.Answer) != 1 {
		t.Fatalf("expected Fake-IPv4 under IPv4-only TUN, got answers=%v", resp.Answer)
	}
	if resolver.DisableIPv6 {
		t.Fatal("IPv4-only TUN must not disable kernel outbound IPv6 (resolver.DisableIPv6)")
	}

	// 挂着 IPv4-only TUN 执行热切换，Fake-IPv6 仍应保持屏蔽。
	cfgPath := filepath.Join(home, "profiles", "ipv4-tun-fakeip6.yaml")
	if err := reload(cfgPath, "ipv4-tun-fakeip6", nil); err != nil {
		t.Fatalf("reload under IPv4-only TUN: %v", err)
	}
	if resp := queryDNS("reloaded.test", D.TypeAAAA); resp.Rcode != D.RcodeSuccess || len(resp.Answer) != 0 {
		t.Fatalf("expected empty AAAA after reload under IPv4-only TUN, got rcode=%d answers=%v", resp.Rcode, resp.Answer)
	}
	if resp := queryDNS("reloaded.test", D.TypeA); len(resp.Answer) != 1 {
		t.Fatalf("expected Fake-IPv4 after reload under IPv4-only TUN, got answers=%v", resp.Answer)
	}

	// 卸载并改挂支持 IPv6 的 TUN：Fake-IPv6 应立即恢复。
	if err := detachTun(); err != nil {
		t.Fatalf("detach TUN: %v", err)
	}
	status := eng.Status()
	if err := attachTun(43, TunNetworkOptions{Stack: "gvisor", IPv6: true, MTU: 1500}, AttachIdentity{
		BootID: status.BootID, Profile: "ipv4-tun-fakeip6", ConfigRevision: status.ConfigRevision,
	}); err != nil {
		t.Fatalf("attach IPv6 TUN: %v", err)
	}
	if resp := queryDNS("foreign.test", D.TypeAAAA); len(resp.Answer) != 1 {
		t.Fatalf("expected Fake-IPv6 answer when TUN IPv6 is enabled, got answers=%v", resp.Answer)
	}
	if err := detachTun(); err != nil {
		t.Fatalf("detach IPv6 TUN: %v", err)
	}
}
