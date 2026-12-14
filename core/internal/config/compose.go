package config

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"github.com/VOD-Studio/ArkClash/core/internal/geo"
	"github.com/VOD-Studio/ArkClash/core/internal/ruleset"
	"github.com/VOD-Studio/ArkClash/core/internal/script"
	"github.com/metacubex/mihomo/component/process"
	mihomoConfig "github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
	"go.yaml.in/yaml/v3"
)

// 预览 YAML 的输出上限，防止异常脚本展开超大配置占满内存。
const PreviewOutputLimit = 24 << 20

var (
	ErrCustomTunUnsupported   = errors.New("custom TUN listeners are not supported")
	ErrPreviewCoreUnavailable = errors.New("preview_core_unavailable")
	ErrPreviewInvalidProfile  = errors.New("preview_invalid_profile")
	ErrPreviewNotFound        = errors.New("not_found")
	ErrPreviewInvalidYAML     = errors.New("invalid_yaml")
	ErrPreviewCustomTun       = errors.New("preview_custom_tun")
	ErrPreviewTooLarge        = errors.New("preview_too_large")
	ErrPreviewBuildFailed     = errors.New("preview_build_failed")
)

type PreviewResponse struct {
	Profile         string `json:"profile"`
	BootID          string `json:"bootId"`
	ConfigRevision  uint64 `json:"configRevision"`
	ContentRevision string `json:"contentRevision"`
	ContentHash     string `json:"contentHash"`
	Applied         bool   `json:"applied"`
	RunningProfile  string `json:"runningProfile"`
	CustomRules     bool   `json:"customRules"`
	ScriptIdentity  string `json:"scriptIdentity,omitempty"`
	YAML            string `json:"yaml"`
}

// PreviewBuild 承载锁外生成的预览产物，由引擎在持锁核对运行态身份后组装最终响应。
type PreviewBuild struct {
	Options StartOptions
	Meta    PreviewProfileMeta
	Hash    string
	YAML    string
}

func (p PreviewBuild) ShortHash() string {
	if len(p.Hash) > 12 {
		return p.Hash[:12]
	}
	return p.Hash
}

func BuildRawConfig(ctx context.Context, path string, opts StartOptions) (*mihomoConfig.RawConfig, error) {
	rawCfg, _, err := BuildRawConfigWithHash(ctx, path, opts)
	return rawCfg, err
}

func BuildRawConfigWithHash(ctx context.Context, path string, opts StartOptions) (*mihomoConfig.RawConfig, string, error) {
	if path == "" {
		if opts.Profile != "" {
			return nil, "", errors.New("selected profile requires a configuration path")
		}
		return mihomoConfig.DefaultRawConfig(), "", nil
	}
	buf, err := os.ReadFile(path)
	if err != nil {
		return nil, "", err
	}
	if len(buf) == 0 {
		return nil, "", errors.New("selected configuration is empty")
	}
	sum := sha256.Sum256(buf)
	hash := hex.EncodeToString(sum[:])
	if opts.Script.Enabled() {
		rawCfg, err := ScriptRawConfig(ctx, buf, opts.Script)
		return rawCfg, hash, err
	}
	rawCfg, err := decodeRawConfigYAML(buf)
	return rawCfg, hash, err
}

// ComposeRawConfig 组装实际交给 mihomo 的原始配置；运行加载与运行时预览共用同一套规则。
func ComposeRawConfig(rawCfg *mihomoConfig.RawConfig, opts StartOptions) error {
	if opts.Profile != "" && !opts.CustomRules {
		rules := opts.AddedRules.Effective(opts.ProfileRules)
		if err := PrependAddedRules(rawCfg, rules, opts.ProfileRules.MatchTarget, opts.ProfileRules.ExitTargets); err != nil {
			return err
		}
		if err := opts.RuleSets.Attach(rawCfg, opts.HomeDir, rules); err != nil {
			return err
		}
	}
	ApplyOverrides(rawCfg, opts)
	if opts.Profile != "" && opts.DNS.IsEnabled() && opts.DNS.Entries.MissingProxyServers(&rawCfg.DNS) {
		return ErrDNSProxyServersRequired
	}
	// 自定义 TUN 不经过平台 fd 所有权，不能让订阅绕过唯一的系统 VPN。
	for _, mapping := range rawCfg.Listeners {
		if kind, _ := mapping["type"].(string); kind == "tun" {
			return ErrCustomTunUnsupported
		}
	}
	return nil
}

// ApplyOverrides forces the settings ArkClash owns, whatever the profile says.
func ApplyOverrides(rawCfg *mihomoConfig.RawConfig, opts StartOptions) {
	// 外部控制器端口按配置原值算，下面会用内部控制器覆盖 external-controller 与 secret。
	panelPort := ResolvePanel(opts.General, rawCfg.ExternalController, rawCfg.Secret).Port()
	opts.General.Apply(rawCfg)
	// The TUN is created by VpnExtensionAbility and handed over as an fd, so the
	// profile must not try to create its own.
	rawCfg.Tun.Enable = false
	rawCfg.Tun.AutoRoute = false
	rawCfg.Tun.AutoRedirect = false
	rawCfg.Tun.AutoDetectInterface = false
	rawCfg.IPTables.Enable = false

	// 节点选择只从每配置文件恢复，避免 mihomo 全局同名组缓存覆盖它。
	rawCfg.Profile.StoreSelected = false
	// 只有资源管理器可以调度更新，订阅不能覆盖来源或启动第二个更新器。
	rawCfg.GeoXUrl = mihomoConfig.RawGeoXUrl{
		Mmdb: opts.Geo.URLs.MMDB, ASN: opts.Geo.URLs.ASN,
		GeoIp: opts.Geo.URLs.GeoIP, GeoSite: opts.Geo.URLs.GeoSite,
	}
	rawCfg.GeoAutoUpdate = false
	rawCfg.GeoUpdateInterval = opts.Geo.IntervalHours

	// The UI process drives the core over this controller only.
	rawCfg.ExternalController = opts.Controller
	rawCfg.Secret = opts.Secret
	rawCfg.ExternalControllerTLS = ""
	rawCfg.ExternalControllerUnix = ""
	rawCfg.ExternalControllerPipe = ""
	rawCfg.ExternalControllerRoutingMark = 0
	rawCfg.ExternalDohServer = ""
	rawCfg.ExternalUI = ""
	rawCfg.ExternalUIName = ""
	rawCfg.ExternalUIURL = ""

	// 鸿蒙禁用了 netlink，也不能按外置网卡/路由标记绑定或改系统时钟（见 platform-pitfalls.md）。
	rawCfg.Interface = ""
	rawCfg.RoutingMark = 0
	rawCfg.DNS.ListenRoutingMark = 0
	rawCfg.NTP.WriteToSystem = false

	// 把越界、Windows 风格或同 URL 碰撞的 HTTP provider 路径收敛到沙箱内，避免 IsSafePath 拒载。
	confineHTTPProviders(rawCfg.ProxyProvider, opts.HomeDir, "proxies")
	confineHTTPProviders(rawCfg.RuleProvider, opts.HomeDir, "rules")

	if opts.General.Ports == nil {
		sanitizeProfilePorts(rawCfg, panelPort)
	}

	// Process lookup scans /proc for every connection and cannot map to apps on
	// HarmonyOS anyway; it only costs battery.
	rawCfg.FindProcessMode = process.FindProcessOff

	// DNS from the TUN is hijacked into mihomo, so the resolver has to be on.
	if !rawCfg.DNS.Enable {
		rawCfg.DNS.Enable = true
		rawCfg.DNS.EnhancedMode = constant.DNSFakeIP
	}
	if opts.Profile != "" && opts.DNS.IsEnabled() {
		opts.DNS.Entries.Apply(&rawCfg.DNS)
	}
	if (!opts.DNS.IsEnabled() || opts.DNS.Entries.Listen == nil) && rawCfg.DNS.Listen != "" {
		reserved := reservedInboundPorts(rawCfg, panelPort)
		if port, ok := unprivilegedListenPort(rawCfg.DNS.Listen); !ok || reserved[port] {
			rawCfg.DNS.Listen = ""
		}
	}
	ensureDNSBaseline(&rawCfg.DNS)
	if opts.Profile != "" && opts.General.AppendSystemDNS {
		AppendSystemDNS(&rawCfg.DNS)
	}

	// 用户在界面上选过的出站模式和局域网代理优先于配置，热切换后不会被新配置改回去（ADR-0010）。
	if m, ok := tunnel.ModeMapping[strings.ToLower(opts.Mode)]; ok {
		rawCfg.Mode = m
	}
	if opts.AllowLan != nil {
		rawCfg.AllowLan = *opts.AllowLan
	}
}

func confineHTTPProviders(providers map[string]map[string]any, home, kind string) {
	if len(providers) == 0 {
		return
	}
	urlCounts := make(map[string]int, len(providers))
	names := make([]string, 0, len(providers))
	for name, mapping := range providers {
		names = append(names, name)
		kindStr, _ := mapping["type"].(string)
		if !strings.EqualFold(kindStr, "http") {
			continue
		}
		rawPath, _ := mapping["path"].(string)
		rawURL, _ := mapping["url"].(string)
		if rawPath == "" && rawURL != "" {
			urlCounts[rawURL]++
		}
	}
	slices.Sort(names)
	for _, name := range names {
		mapping := providers[name]
		kindStr, _ := mapping["type"].(string)
		if !strings.EqualFold(kindStr, "http") {
			continue
		}
		rawPath, _ := mapping["path"].(string)
		rawURL, _ := mapping["url"].(string)
		needsConfine := false
		if rawPath == "" {
			needsConfine = rawURL != "" && urlCounts[rawURL] > 1
		} else {
			needsConfine = !safeProviderPath(home, rawPath)
		}
		if needsConfine {
			sum := sha256.Sum256([]byte(name + "@" + rawURL))
			mapping["path"] = filepath.Join("providers", kind, hex.EncodeToString(sum[:12]))
		}
	}
}

func safeProviderPath(home, rawPath string) bool {
	if rawPath == "" || strings.ContainsRune(rawPath, '\\') || strings.ContainsRune(rawPath, '\x00') {
		return false
	}
	if home == "" {
		if filepath.IsAbs(rawPath) {
			return false
		}
		cleaned := filepath.Clean(rawPath)
		return cleaned != "." && cleaned != ".." && !strings.HasPrefix(cleaned, ".."+string(filepath.Separator))
	}
	homeClean := filepath.Clean(home)
	resolved := rawPath
	if !filepath.IsAbs(resolved) {
		resolved = filepath.Join(homeClean, resolved)
	}
	resolved = filepath.Clean(resolved)
	rel, err := filepath.Rel(homeClean, resolved)
	if err != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(rel) {
		return false
	}
	return true
}

func sanitizeProfilePorts(rawCfg *mihomoConfig.RawConfig, panelPort int) {
	// 鸿蒙非 root 沙箱无 CAP_NET_ADMIN / iptables，tproxy 的 IP_TRANSPARENT 必报 EPERM；
	// 特权端口、重复端口与内部控制/面板端口同样无法绑定，避免连接阶段因桌面/路由配置失败回滚。
	rawCfg.RedirPort = 0
	rawCfg.TProxyPort = 0
	seen := map[int]bool{19090: true}
	if panelPort != 0 {
		seen[panelPort] = true
	}
	for _, port := range []*int{&rawCfg.MixedPort, &rawCfg.Port, &rawCfg.SocksPort} {
		if *port < 1024 || *port > 65535 || seen[*port] {
			*port = 0
			continue
		}
		seen[*port] = true
	}
}

func reservedInboundPorts(rawCfg *mihomoConfig.RawConfig, panelPort int) map[int]bool {
	reserved := map[int]bool{19090: true}
	if panelPort != 0 {
		reserved[panelPort] = true
	}
	for _, port := range []int{rawCfg.MixedPort, rawCfg.Port, rawCfg.SocksPort} {
		if port > 0 {
			reserved[port] = true
		}
	}
	for _, mapping := range rawCfg.Listeners {
		if port, ok := parsePortValue(mapping["port"]); ok && port > 0 {
			reserved[port] = true
		}
	}
	for _, tunnelItem := range rawCfg.Tunnels {
		if _, portText, err := net.SplitHostPort(tunnelItem.Address); err == nil {
			if port, err := strconv.Atoi(portText); err == nil && port > 0 {
				reserved[port] = true
			}
		}
	}
	return reserved
}

func parsePortValue(raw any) (int, bool) {
	switch v := raw.(type) {
	case int:
		return v, true
	case int64:
		return int(v), true
	case uint64:
		return int(v), true
	case float64:
		return int(v), float64(int(v)) == v
	case string:
		port, err := strconv.Atoi(strings.TrimSpace(v))
		return port, err == nil
	default:
		return 0, false
	}
}

func unprivilegedListenPort(address string) (int, bool) {
	host, portText, err := net.SplitHostPort(address)
	if err != nil {
		return 0, false
	}
	if host != "" && host != "localhost" {
		if _, err := netip.ParseAddr(host); err != nil {
			return 0, false
		}
	}
	port, err := strconv.Atoi(portText)
	if err != nil || port < 1024 || port > 65535 {
		return 0, false
	}
	return port, true
}

func validUnprivilegedListen(address string) bool {
	_, ok := unprivilegedListenPort(address)
	return ok
}

func ensureDNSBaseline(raw *mihomoConfig.RawDNS) {
	if len(raw.NameServer) == 0 {
		raw.NameServer = []string{"https://doh.pub/dns-query", "tls://223.5.5.5:853"}
	}
	if len(raw.DefaultNameserver) == 0 {
		raw.DefaultNameserver = []string{"114.114.114.114", "223.5.5.5", "8.8.8.8", "1.0.0.1"}
	}
	if raw.EnhancedMode == constant.DNSFakeIP && raw.FakeIPRange == "" && raw.FakeIPRange6 == "" {
		raw.FakeIPRange = "198.18.0.1/16"
	}
}

// BuildPreview 在核心锁外读取磁盘并组装指定配置的完整 YAML 预览。
func BuildPreview(ctx context.Context, base StartOptions, profile string) (PreviewBuild, error) {
	home := base.HomeDir
	meta, err := ReadPreviewProfileMeta(home, profile)
	if err != nil {
		return PreviewBuild{}, SanitizePreviewError(err)
	}

	previewOpts := StartOptions{
		HomeDir:    home,
		ConfigPath: filepath.Join(home, "profiles", profile+".yaml"),
		Controller: base.Controller,
		Secret:     base.Secret,
		Profile:    profile,
		Mode:       base.Mode,
		AllowLan:   base.AllowLan,
	}
	if previewOpts.Geo, err = geo.ReadSettings(home); err != nil {
		return PreviewBuild{}, SanitizePreviewError(err)
	}
	if previewOpts.General, err = ReadGeneralSettings(home); err != nil {
		return PreviewBuild{}, SanitizePreviewError(err)
	}
	if previewOpts.DNS, err = ReadDNSOverrides(home); err != nil {
		return PreviewBuild{}, SanitizePreviewError(err)
	}
	if previewOpts.AddedRules, err = ReadAddedRules(home); err != nil {
		return PreviewBuild{}, SanitizePreviewError(err)
	}
	if previewOpts.RuleSets, err = ReadRuleSets(home); err != nil {
		return PreviewBuild{}, SanitizePreviewError(err)
	}
	if err := LoadProfileExtension(&previewOpts); err != nil {
		return PreviewBuild{}, SanitizePreviewError(err)
	}
	if meta.Kind == "custom" {
		previewOpts.CustomRules = true
	}

	rawCfg, hash, err := BuildRawConfigWithHash(ctx, previewOpts.ConfigPath, previewOpts)
	if err != nil {
		return PreviewBuild{}, SanitizePreviewBuildError(err, previewOpts.Script.Enabled())
	}
	if err := ComposeRawConfig(rawCfg, previewOpts); err != nil {
		return PreviewBuild{}, SanitizePreviewError(err)
	}
	// 内部控制面密钥仅用于同机 IPC，不暴露给预览页面或剪贴板。
	rawCfg.Secret = ""

	var out bytes.Buffer
	encoder := yaml.NewEncoder(&out)
	encoder.SetIndent(2)
	encodeErr := encoder.Encode(rawCfg)
	closeErr := encoder.Close()
	if encodeErr != nil || closeErr != nil {
		return PreviewBuild{}, ErrPreviewBuildFailed
	}
	if out.Len() > PreviewOutputLimit {
		return PreviewBuild{}, ErrPreviewTooLarge
	}

	return PreviewBuild{
		Options: previewOpts,
		Meta:    meta,
		Hash:    hash,
		YAML:    out.String(),
	}, nil
}

// PreviewMatchesCurrent 核对已保存版本、脚本、规则与设置是否与当前运行配置一致。
func PreviewMatchesCurrent(current, preview StartOptions, previewHash string) bool {
	if current.Profile == "" || current.Profile != preview.Profile {
		return false
	}
	if current.ContentHash != "" && previewHash != "" && current.ContentHash != previewHash {
		return false
	}
	if current.CustomRules != preview.CustomRules {
		return false
	}
	if !preview.CustomRules {
		if current.Script.Identity != preview.Script.Identity ||
			current.ProfileRules.Revision != preview.ProfileRules.Revision ||
			current.AddedRules.Revision != preview.AddedRules.Revision ||
			current.RuleSets.Revision != preview.RuleSets.Revision {
			return false
		}
	}
	return current.DNS.Revision == preview.DNS.Revision &&
		current.General.Revision == preview.General.Revision &&
		current.Geo == preview.Geo
}

func SanitizePreviewBuildError(err error, scriptEnabled bool) error {
	if errors.Is(err, os.ErrNotExist) {
		return ErrPreviewNotFound
	}
	var scriptErr *script.Error
	if errors.As(err, &scriptErr) {
		return scriptErr
	}
	if errors.Is(err, ErrScriptConfig) || errors.Is(err, ErrScriptMissing) || errors.Is(err, ErrScriptStore) {
		return err
	}
	if scriptEnabled {
		return ErrScriptConfig
	}
	return ErrPreviewInvalidYAML
}

func SanitizePreviewError(err error) error {
	var scriptErr *script.Error
	if errors.As(err, &scriptErr) {
		return scriptErr
	}
	switch {
	case errors.Is(err, ErrPreviewCoreUnavailable),
		errors.Is(err, ErrPreviewInvalidProfile),
		errors.Is(err, ErrPreviewNotFound),
		errors.Is(err, ErrPreviewInvalidYAML),
		errors.Is(err, ErrPreviewTooLarge),
		errors.Is(err, ErrScriptMissing),
		errors.Is(err, ErrScriptStore),
		errors.Is(err, ErrScriptConfig),
		errors.Is(err, ErrAddedRulesMatchTarget),
		errors.Is(err, ErrDNSProxyServersRequired),
		errors.Is(err, ErrRuleSetInUse),
		errors.Is(err, ErrRuleSetInput),
		errors.Is(err, ruleset.ErrContent),
		errors.Is(err, ErrSettingsInvalid),
		errors.Is(err, ErrSettingsIO),
		errors.Is(err, ErrDNSInvalid),
		errors.Is(err, ErrDNSIO),
		errors.Is(err, ErrGeneralInvalid),
		errors.Is(err, ErrGeneralIO):
		return err
	case errors.Is(err, ErrCustomTunUnsupported):
		return ErrPreviewCustomTun
	default:
		return ErrPreviewBuildFailed
	}
}
