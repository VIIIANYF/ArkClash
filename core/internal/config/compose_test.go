package config

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/VOD-Studio/ArkClash/core/internal/geo"
	mihomoConfig "github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/constant"
)

func TestBuildRawConfigPreservesUnquotedNumericShortID(t *testing.T) {
	home := t.TempDir()
	path := filepath.Join(home, "profile.yaml")
	content := `mode: rule
proxies:
  - name: reality-node
    type: vless
    server: 198.51.100.1
    port: 443
    uuid: 11111111-1111-1111-1111-111111111111
    tls: true
    network: tcp
    servername: example.com
    reality-opts:
      public-key: 6b48802222222222222222222222222222222222222
      short-id: 0123
proxy-groups:
  - name: Proxy
    type: select
    proxies: [reality-node, DIRECT]
rules:
  - MATCH,Proxy
`
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	rawCfg, err := BuildRawConfig(context.Background(), path, StartOptions{HomeDir: home, Profile: "p1"})
	if err != nil {
		t.Fatalf("BuildRawConfig failed: %v", err)
	}
	opts, ok := rawCfg.Proxy[0]["reality-opts"].(map[string]any)
	if !ok {
		t.Fatalf("missing reality-opts: %#v", rawCfg.Proxy[0])
	}
	shortID, ok := opts["short-id"].(string)
	if !ok || shortID != "0123" {
		t.Fatalf("short-id=%#v, want string \"0123\"", opts["short-id"])
	}
}

func TestComposeRawConfigSanitizesDesktopFieldsAndUnsafeProviders(t *testing.T) {
	home := t.TempDir()
	constant.SetHomeDir(home)
	path := filepath.Join(home, "desktop.yaml")
	content := `mode: rule
mixed-port: 7890
port: 7890
socks-port: 80
redir-port: 7892
tproxy-port: 7893
interface-name: eth0
routing-mark: 6666
external-ui: /usr/share/metacubexd
external-ui-name: ../ui
external-ui-url: https://example.com/ui.zip
ntp:
  enable: true
  write-to-system: true
dns:
  enable: false
  listen: 0.0.0.0:53
  nameserver: []
  default-nameserver: []
  fake-ip-range: ""
proxy-providers:
  abs:
    type: http
    url: https://example.com/abs.yaml
    path: /etc/mihomo/abs.yaml
  win:
    type: http
    url: https://example.com/win.yaml
    path: .\providers\win.yaml
  safe:
    type: http
    url: https://example.com/safe.yaml
    path: ./proxies/safe.yaml
  dupA:
    type: http
    url: https://example.com/shared.yaml
  dupB:
    type: http
    url: https://example.com/shared.yaml
  local:
    type: file
    path: ./proxies/local.yaml
rule-providers:
  escape:
    type: http
    behavior: domain
    url: https://example.com/rules.yaml
    path: ../escape.yaml
proxy-groups:
  - name: Proxy
    type: select
    use: [abs, win, safe, dupA, dupB, local]
    proxies: [DIRECT]
rules:
  - RULE-SET,escape,Proxy
  - MATCH,DIRECT
`
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	opts := StartOptions{
		HomeDir:    home,
		ConfigPath: path,
		Controller: "127.0.0.1:19090",
		Secret:     "secret",
		Profile:    "desktop",
		Geo:        geo.DefaultSettings(),
	}
	rawCfg, err := BuildRawConfig(context.Background(), path, opts)
	if err != nil {
		t.Fatalf("BuildRawConfig: %v", err)
	}
	if err := ComposeRawConfig(rawCfg, opts); err != nil {
		t.Fatalf("ComposeRawConfig: %v", err)
	}

	if rawCfg.ExternalUI != "" || rawCfg.ExternalUIName != "" || rawCfg.ExternalUIURL != "" {
		t.Fatalf("external UI fields not cleared: ui=%q name=%q url=%q",
			rawCfg.ExternalUI, rawCfg.ExternalUIName, rawCfg.ExternalUIURL)
	}
	if rawCfg.Interface != "" || rawCfg.RoutingMark != 0 || rawCfg.NTP.WriteToSystem {
		t.Fatalf("platform-unsafe fields not cleared: iface=%q mark=%d writeToSystem=%v",
			rawCfg.Interface, rawCfg.RoutingMark, rawCfg.NTP.WriteToSystem)
	}
	if rawCfg.MixedPort != 7890 || rawCfg.Port != 0 || rawCfg.SocksPort != 0 ||
		rawCfg.RedirPort != 0 || rawCfg.TProxyPort != 0 {
		t.Fatalf("ports not sanitized: mixed=%d port=%d socks=%d redir=%d tproxy=%d",
			rawCfg.MixedPort, rawCfg.Port, rawCfg.SocksPort, rawCfg.RedirPort, rawCfg.TProxyPort)
	}
	if rawCfg.DNS.Listen != "" {
		t.Fatalf("privileged dns.listen not cleared: %q", rawCfg.DNS.Listen)
	}
	if !rawCfg.DNS.Enable || len(rawCfg.DNS.NameServer) == 0 || len(rawCfg.DNS.DefaultNameserver) == 0 ||
		rawCfg.DNS.FakeIPRange == "" {
		t.Fatalf("DNS baseline not restored: %+v", rawCfg.DNS)
	}

	for _, name := range []string{"abs", "win"} {
		got, _ := rawCfg.ProxyProvider[name]["path"].(string)
		if !strings.HasPrefix(got, filepath.Join("providers", "proxies")+string(filepath.Separator)) {
			t.Fatalf("proxy-provider %s path not confined: %q", name, got)
		}
	}
	if got, _ := rawCfg.ProxyProvider["safe"]["path"].(string); got != "./proxies/safe.yaml" {
		t.Fatalf("safe relative proxy-provider path changed: %q", got)
	}
	if got, _ := rawCfg.ProxyProvider["local"]["path"].(string); got != "./proxies/local.yaml" {
		t.Fatalf("file provider path must remain untouched: %q", got)
	}
	dupA, _ := rawCfg.ProxyProvider["dupA"]["path"].(string)
	dupB, _ := rawCfg.ProxyProvider["dupB"]["path"].(string)
	if dupA == "" || dupB == "" || dupA == dupB {
		t.Fatalf("duplicate URL providers must get distinct paths: dupA=%q dupB=%q", dupA, dupB)
	}
	if got, _ := rawCfg.RuleProvider["escape"]["path"].(string); !strings.HasPrefix(got, filepath.Join("providers", "rules")+string(filepath.Separator)) {
		t.Fatalf("rule-provider escape path not confined: %q", got)
	}
}

func TestComposeRawConfigPreservesUnprivilegedDNSListen(t *testing.T) {
	rawCfg := mihomoConfig.DefaultRawConfig()
	rawCfg.DNS.Listen = "127.0.0.1:1053"
	opts := StartOptions{HomeDir: t.TempDir(), Profile: "p1", Geo: geo.DefaultSettings()}
	ApplyOverrides(rawCfg, opts)
	if rawCfg.DNS.Listen != "127.0.0.1:1053" {
		t.Fatalf("unprivileged dns.listen should be preserved, got %q", rawCfg.DNS.Listen)
	}
}

func TestComposeRawConfigReservesPanelPortWhenEnabled(t *testing.T) {
	rawWithPanel := mihomoConfig.DefaultRawConfig()
	rawWithPanel.MixedPort = PanelPort
	rawWithPanel.Port = PanelPort
	rawWithPanel.SocksPort = 7891
	ApplyOverrides(rawWithPanel, StartOptions{
		HomeDir: t.TempDir(),
		Profile: "p1",
		General: GeneralSettings{ControllerSecret: "panel-secret"},
		Geo:     geo.DefaultSettings(),
	})
	if rawWithPanel.MixedPort != 0 || rawWithPanel.Port != 0 || rawWithPanel.SocksPort != 7891 {
		t.Fatalf("panel port %d not reserved: mixed=%d port=%d socks=%d",
			PanelPort, rawWithPanel.MixedPort, rawWithPanel.Port, rawWithPanel.SocksPort)
	}

	rawWithoutPanel := mihomoConfig.DefaultRawConfig()
	rawWithoutPanel.MixedPort = PanelPort
	ApplyOverrides(rawWithoutPanel, StartOptions{
		HomeDir: t.TempDir(),
		Profile: "p1",
		Geo:     geo.DefaultSettings(),
	})
	if rawWithoutPanel.MixedPort != PanelPort {
		t.Fatalf("port %d should be preserved when panel is disabled, got %d", PanelPort, rawWithoutPanel.MixedPort)
	}
}

func TestComposeRawConfigSanitizesDNSListenConflictsAndMarks(t *testing.T) {
	cases := []struct {
		name        string
		mixedPort   int
		panelSecret string
		listen      string
		wantListen  string
	}{
		{name: "mixed-port conflict", mixedPort: 7890, listen: "0.0.0.0:7890", wantListen: ""},
		{name: "controller port conflict", mixedPort: 7890, listen: "127.0.0.1:19090", wantListen: ""},
		{name: "panel port conflict", mixedPort: 7890, panelSecret: "panel-secret", listen: "0.0.0.0:9090", wantListen: ""},
		{name: "non-ip hostname", mixedPort: 7890, listen: "router.lan:1053", wantListen: ""},
		{name: "valid localhost", mixedPort: 7890, listen: "localhost:1053", wantListen: "localhost:1053"},
		{name: "valid ipv6 loopback", mixedPort: 7890, listen: "[::1]:1053", wantListen: "[::1]:1053"},
		{name: "valid wildcard port", mixedPort: 7890, listen: ":1053", wantListen: ":1053"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			rawCfg := mihomoConfig.DefaultRawConfig()
			rawCfg.MixedPort = tc.mixedPort
			rawCfg.DNS.Listen = tc.listen
			rawCfg.DNS.ListenRoutingMark = 6666
			rawCfg.ExternalControllerRoutingMark = 7777
			rawCfg.ExternalDohServer = "/dns-query"
			ApplyOverrides(rawCfg, StartOptions{
				HomeDir: t.TempDir(),
				Profile: "p1",
				General: GeneralSettings{ControllerSecret: tc.panelSecret},
				Geo:     geo.DefaultSettings(),
			})
			if rawCfg.DNS.Listen != tc.wantListen {
				t.Fatalf("dns.listen = %q, want %q", rawCfg.DNS.Listen, tc.wantListen)
			}
			if rawCfg.DNS.ListenRoutingMark != 0 || rawCfg.ExternalControllerRoutingMark != 0 || rawCfg.ExternalDohServer != "" {
				t.Fatalf("unsafe DNS/controller fields not cleared: dnsMark=%d ctrlMark=%d doh=%q",
					rawCfg.DNS.ListenRoutingMark, rawCfg.ExternalControllerRoutingMark, rawCfg.ExternalDohServer)
			}
		})
	}
}
