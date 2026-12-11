package diagnostics

import (
	"encoding/json"
	"errors"
	"io"
	"net/url"
	"regexp"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/VOD-Studio/ArkClash/core/internal/ctrl"
	"github.com/metacubex/http"
	"github.com/metacubex/mihomo/log"
)

const diagnosticLogLimit = 5000

var ErrLogsDisabled = errors.New("diagnostic_logs_disabled")

var (
	logTagPrefixPattern = regexp.MustCompile(`(?s)^\[([^\]]+)\] (.+)$`)
	logSafeTagPattern   = regexp.MustCompile(`^[A-Za-z0-9 _.-]{1,24}$`)
	logRoutePattern     = regexp.MustCompile(`^((?:\[[^\]]+\]|[^\s\[\]()]+):\d+|mihomo)(?:\((.*)\))? --> (\S+) (?:(?:match (.+?)|(doesn't match any rule)) )?using (.+)$`)
	logDialPattern      = regexp.MustCompile(`(?s)^dial (.+?) (?:\(match (.+?)\) )?((?:\[[^\]]+\]|[^\s\[\]()]+):\d+|mihomo)(?:\((.*)\))? --> (\S+) error: (.+)$`)
	logICMPPattern      = regexp.MustCompile(`^(\S+) (\S+) --> (\S+) using (.+)$`)
	logDNSUDPPattern    = regexp.MustCompile(`^\[DNS\] hijack udp:(\S+) from (\S+)$`)
	logDNSTCPPattern    = regexp.MustCompile(`^\[DNS\] hijack tcp:(\S+)$`)
	logDNSQueryPattern  = regexp.MustCompile(`^\[DNS\] resolve (\S+) (\S+) from (.+)$`)
	logSniffOKPattern   = regexp.MustCompile(`^\[Sniffer\] Sniff (\S+) \[([^\]]+)\]-->\[([^\]]+)\] success, replace domain \[([^\]]*)\]-->\[([^\]]+)\]$`)
	logWGPattern        = regexp.MustCompile(`(?s)^\[WG\]\([^)]*\)\s*(.+)$`)

	logSecretKVPattern    = regexp.MustCompile(`(?i)\b(authorization|token|password|passwd|pwd|secret|private_key|preshared_key|api[_-]?key|access[_-]?key|auth)\s*[:=]\s*\S+`)
	logBearerPattern      = regexp.MustCompile(`(?i)\bbearer\s+\S+`)
	logURLPattern         = regexp.MustCompile(`([A-Za-z][A-Za-z0-9+.-]*)://[^\s"'<>)\]]+`)
	logUserInfoPattern    = regexp.MustCompile(`[^\s/@:]+:[^\s/@]+@[^\s"'<>)\]]+`)
	logLookupHostPattern  = regexp.MustCompile(`(?i)\blookup\s+[^\s:]+`)
	logIPv6BracketPattern = regexp.MustCompile(`\[[0-9a-fA-F:]+(?:%[^\]]+)?\](?::\d+)?`)
	logIPv4Pattern        = regexp.MustCompile(`\b(?:\d{1,3}\.){3}\d{1,3}(?::\d+)?\b`)
	logIPv6BarePattern    = regexp.MustCompile(`(?i)(?:(?:[0-9a-f]{1,4}:){3,}[0-9a-f:]*|[0-9a-f]{1,4}::[0-9a-f:]*|::[0-9a-f:]+)(?:%[a-z0-9_.-]+)?`)
)

var (
	// 参数可能带密钥、凭据或证书内容的模板只显示构建期提取的字面量。
	logSensitiveTemplatePattern = regexp.MustCompile(`(?i)secret|auth|key|passw|token|cert|private|uuid|userinfo|reality|psk`)
	logAgeKeyPattern            = regexp.MustCompile(`(?i)AGE-SECRET-KEY-1[0-9A-Z]+`)
)

type LogRecord struct {
	ID    string `json:"id"`
	Time  int64  `json:"time"`
	Level string `json:"level"`
	LogText
}

type LogText struct {
	Event   string `json:"event"`
	Tag     string `json:"tag,omitempty"`
	Message string `json:"message"`
	Reason  string `json:"reason,omitempty"`
	Target  string `json:"target,omitempty"`
	Source  string `json:"source,omitempty"`
	Rule    string `json:"rule,omitempty"`
	Proxy   string `json:"proxy,omitempty"`
	Detail  string `json:"detail,omitempty"`
}

type LogsFrame struct {
	Header
	Logs []LogRecord `json:"logs"`
}

// TruncateLogUTF8 在不超过 maxBytes 字节处按 UTF-8 码位边界安全截断字符串。
func TruncateLogUTF8(s string, maxBytes int) string {
	if len(s) <= maxBytes {
		return s
	}
	if maxBytes <= 0 {
		return ""
	}
	end := maxBytes
	for end > 0 && !utf8.RuneStart(s[end]) {
		end--
	}
	return strings.Clone(s[:end])
}

func truncateLogUTF8(s string, maxBytes int) string {
	return TruncateLogUTF8(s, maxBytes)
}

func cleanLogField(raw string, maxBytes int) string {
	cleaned := strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return ' '
		}
		return r
	}, raw)
	cleaned = strings.Join(strings.Fields(cleaned), " ")
	if len(cleaned) > maxBytes {
		return TruncateLogUTF8(cleaned, maxBytes) + "…"
	}
	return cleaned
}

func wireGuardConfigDump(raw string) bool {
	lower := strings.ToLower(raw)
	return strings.Contains(lower, "private_key=") || strings.Contains(lower, "preshared_key=") ||
		strings.Contains(lower, "wireguard ipc conf")
}

func maskCredentials(text string) string {
	text = logAgeKeyPattern.ReplaceAllString(text, "AGE-SECRET-KEY-…")
	text = logBearerPattern.ReplaceAllString(text, "Bearer …")
	return logSecretKVPattern.ReplaceAllString(text, "${1}=…")
}

// PlainLogText 返回关闭脱敏时的日志文本：只遮凭据本身（键值形式的密码与令牌、Bearer、age 私钥、WireGuard 私钥配置），保留链接、域名和地址。
func PlainLogText(raw string, maxBytes int) string {
	if wireGuardConfigDump(raw) {
		return "WireGuard IPC config updated"
	}
	return cleanLogField(maskCredentials(raw), maxBytes)
}

func plainLogText(raw string, maxBytes int) string {
	return PlainLogText(raw, maxBytes)
}

// SanitizeEventField 清理落盘事件字段：将沙箱目录折叠为 ~ 并按原文策略遮盖凭据。
func SanitizeEventField(raw, homeDir string, limit int) string {
	if raw == "" {
		return ""
	}
	if homeDir != "" {
		raw = strings.ReplaceAll(raw, homeDir, "~")
	}
	return PlainLogText(raw, limit)
}

// SanitizeLogText 脱敏自由文本中的链接、凭据、私钥、解析域名和裸 IP，避免代理服务器地址或订阅凭据进入日志与导出文件。
func SanitizeLogText(raw string) string {
	if wireGuardConfigDump(raw) {
		return "WireGuard IPC config updated"
	}
	text := strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return ' '
		}
		return r
	}, raw)
	text = logAgeKeyPattern.ReplaceAllString(text, "AGE-SECRET-KEY-…")
	text = logURLPattern.ReplaceAllString(text, "${1}://…")
	text = logBearerPattern.ReplaceAllString(text, "Bearer …")
	text = logSecretKVPattern.ReplaceAllString(text, "${1}=…")
	text = logUserInfoPattern.ReplaceAllString(text, "…")
	text = logLookupHostPattern.ReplaceAllString(text, "lookup …")
	text = maskLogAddresses(text)
	text = strings.Join(strings.Fields(text), " ")
	if text == "" || text == "…" {
		return ""
	}
	if len(text) > 256 {
		return TruncateLogUTF8(text, 256) + "…"
	}
	return text
}

func sanitizeLogText(raw string) string {
	return SanitizeLogText(raw)
}

func maskLogAddresses(text string) string {
	text = logIPv6BracketPattern.ReplaceAllString(text, "…")
	text = logIPv4Pattern.ReplaceAllString(text, "…")
	return maskBareIPv6(text)
}

// RE2 没有前瞻：逐个检查匹配后一位，紧跟字母、数字或下划线的是 C++/Rust 的作用域（如 OHOS::AppExecFwk），不是地址。
func maskBareIPv6(text string) string {
	locs := logIPv6BarePattern.FindAllStringIndex(text, -1)
	if len(locs) == 0 {
		return text
	}
	var out strings.Builder
	last := 0
	for _, loc := range locs {
		if loc[1] < len(text) && isLogIdentByte(text[loc[1]]) {
			continue
		}
		out.WriteString(text[last:loc[0]])
		out.WriteString("…")
		last = loc[1]
	}
	out.WriteString(text[last:])
	return out.String()
}

func isLogIdentByte(b byte) bool {
	return b == '_' || b >= '0' && b <= '9' || b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z'
}

// SanitizeDNSUpstream 保留公共 DNS 上游协议与主机名，剥离凭据、查询参数和可能含私有 ID 的路径。
func SanitizeDNSUpstream(raw string) string {
	trimmed := cleanLogField(raw, 192)
	if trimmed == "" {
		return ""
	}
	if strings.Contains(trimmed, "://") {
		parsed, err := url.Parse(trimmed)
		if err != nil || parsed.Scheme == "" {
			return "…"
		}
		if parsed.Scheme == "system" {
			return "system://"
		}
		if parsed.Host == "" {
			return parsed.Scheme + "://…"
		}
		path := parsed.Path
		if path != "" && path != "/" && path != "/dns-query" {
			path = "/…"
		}
		return parsed.Scheme + "://" + parsed.Host + path
	}
	return logUserInfoPattern.ReplaceAllString(trimmed, "…")
}

func sanitizeDNSUpstream(raw string) string {
	return SanitizeDNSUpstream(raw)
}

// 日志页「脱敏」开关：redact 为 false 时自由文本只遮凭据，保留链接、域名和地址（ADR-0047）。
type logPolicy struct {
	redact bool
}

func (p logPolicy) freeText(raw string) string {
	if p.redact {
		return sanitizeLogText(raw)
	}
	return plainLogText(raw, 512)
}

// 结构化的目标、来源和 DNS 应答：开启脱敏时抹掉 IP，保留域名，日志页仍能看出访问了哪个网站。
func (p logPolicy) address(raw string, maxBytes int) string {
	text := cleanLogField(raw, maxBytes)
	if p.redact {
		return maskLogAddresses(text)
	}
	return text
}

func (p logPolicy) dnsUpstream(raw string) string {
	if p.redact {
		return sanitizeDNSUpstream(raw)
	}
	return plainLogText(raw, 192)
}

func normalizeDialRule(raw string) string {
	raw = cleanLogField(raw, 160)
	if raw == "" {
		return ""
	}
	if ruleType, payload, ok := strings.Cut(raw, "/"); ok {
		if payload == "" {
			return ruleType
		}
		return ruleType + "(" + payload + ")"
	}
	return raw
}

func parseRouteDiagnosticLog(event log.Event, direct bool, policy logPolicy) LogText {
	fallbackEvent := "route_selected"
	fallbackMsg := "Connection established through selected route"
	if direct {
		fallbackEvent = "route_direct"
		fallbackMsg = "Connection established via DIRECT"
	}
	tagged := logTagPrefixPattern.FindStringSubmatch(event.Payload)
	if len(tagged) != 3 {
		return LogText{Event: fallbackEvent, Message: fallbackMsg}
	}
	tag := cleanLogField(tagged[1], 24)
	match := logRoutePattern.FindStringSubmatch(tagged[2])
	if len(match) != 7 {
		return LogText{Event: fallbackEvent, Tag: tag, Message: fallbackMsg}
	}
	source := policy.address(match[1], 96)
	target := policy.address(match[3], 192)
	rule := cleanLogField(match[4], 160)
	if rule == "" {
		rule = cleanLogField(match[5], 160)
	}
	proxy := cleanLogField(match[6], 160)
	var msg strings.Builder
	msg.WriteByte('[')
	msg.WriteString(tag)
	msg.WriteString("] ")
	msg.WriteString(source)
	msg.WriteString(" --> ")
	msg.WriteString(target)
	if rule != "" {
		if rule == "doesn't match any rule" {
			msg.WriteString(" doesn't match any rule")
		} else {
			msg.WriteString(" match ")
			msg.WriteString(rule)
		}
	}
	msg.WriteString(" using ")
	msg.WriteString(proxy)
	return LogText{
		Event:   fallbackEvent,
		Tag:     tag,
		Message: msg.String(),
		Target:  target,
		Source:  source,
		Rule:    rule,
		Proxy:   proxy,
	}
}

func parseDialDiagnosticLog(event log.Event, policy logPolicy) LogText {
	reason := diagnosticLogCause(event.Payload)
	tagged := logTagPrefixPattern.FindStringSubmatch(event.Payload)
	if len(tagged) != 3 {
		return LogText{Event: "dial_failed", Message: "Connection failed: " + reason, Reason: reason}
	}
	tag := cleanLogField(tagged[1], 24)
	match := logDialPattern.FindStringSubmatch(tagged[2])
	if len(match) != 7 {
		return LogText{Event: "dial_failed", Tag: tag, Message: "Connection failed: " + reason, Reason: reason}
	}
	proxy := cleanLogField(match[1], 160)
	rule := normalizeDialRule(match[2])
	source := policy.address(match[3], 96)
	target := policy.address(match[5], 192)
	detail := policy.freeText(match[6])
	if detail == "" {
		detail = reason
	}
	var msg strings.Builder
	msg.WriteByte('[')
	msg.WriteString(tag)
	msg.WriteString("] dial ")
	msg.WriteString(proxy)
	if rule != "" {
		msg.WriteString(" (match ")
		msg.WriteString(rule)
		msg.WriteByte(')')
	}
	msg.WriteByte(' ')
	msg.WriteString(source)
	msg.WriteString(" --> ")
	msg.WriteString(target)
	msg.WriteString(" error: ")
	msg.WriteString(detail)
	return LogText{
		Event:   "dial_failed",
		Tag:     tag,
		Message: msg.String(),
		Reason:  reason,
		Target:  target,
		Source:  source,
		Rule:    rule,
		Proxy:   proxy,
		Detail:  detail,
	}
}

func parseDNSDiagnosticLog(event log.Event, policy logPolicy) (LogText, bool) {
	switch event.Template {
	case "[DNS] hijack udp:%s from %s":
		if m := logDNSUDPPattern.FindStringSubmatch(event.Payload); len(m) == 3 {
			target := "udp:" + policy.address(m[1], 128)
			source := policy.address(m[2], 96)
			return LogText{
				Event:   "dns_udp",
				Tag:     "DNS",
				Target:  target,
				Source:  source,
				Message: "[DNS] hijack " + target + " from " + source,
			}, true
		}
		return LogText{Event: "dns_udp", Tag: "DNS", Message: "[DNS] hijack udp:… from …"}, true
	case "[DNS] hijack tcp:%s":
		if m := logDNSTCPPattern.FindStringSubmatch(event.Payload); len(m) == 2 {
			target := "tcp:" + policy.address(m[1], 128)
			return LogText{
				Event:   "dns_tcp",
				Tag:     "DNS",
				Target:  target,
				Message: "[DNS] hijack " + target,
			}, true
		}
		return LogText{Event: "dns_tcp", Tag: "DNS", Message: "[DNS] hijack tcp:…"}, true
	case "[DNS] cache hit %s --> %s, expire at %s":
		if body, ok := strings.CutPrefix(event.Payload, "[DNS] cache hit "); ok {
			if domain, rest, ok := strings.Cut(body, " --> "); ok {
				answers, _, _ := strings.Cut(rest, ", expire at ")
				domain = cleanLogField(domain, 192)
				answers = policy.address(answers, 192)
				if domain != "" {
					return LogText{
						Event:   "dns_cache",
						Tag:     "DNS",
						Target:  domain,
						Detail:  answers,
						Message: "[DNS] cache hit " + domain + " --> " + answers,
					}, true
				}
			}
		}
		return LogText{Event: "dns_cache", Tag: "DNS", Message: "[DNS] cache hit …"}, true
	case "[DNS] resolve %s %s from %s":
		if m := logDNSQueryPattern.FindStringSubmatch(event.Payload); len(m) == 4 {
			domain := cleanLogField(m[1], 192)
			qtype := cleanLogField(m[2], 24)
			upstream := policy.dnsUpstream(m[3])
			detail := qtype
			if upstream != "" {
				detail = qtype + " · " + upstream
			}
			return LogText{
				Event:   "dns_query",
				Tag:     "DNS",
				Target:  domain,
				Detail:  detail,
				Message: "[DNS] resolve " + domain + " " + qtype + " from " + upstream,
			}, true
		}
		return LogText{Event: "dns_query", Tag: "DNS", Message: "[DNS] resolve … from …"}, true
	case "[DNS] %s --> %s", "[DNS] %s --> %s from %s":
		if body, ok := strings.CutPrefix(event.Payload, "[DNS] "); ok {
			if domain, rest, ok := strings.Cut(body, " --> "); ok {
				domain = cleanLogField(domain, 192)
				answers, upstream, hasUpstream := strings.Cut(rest, " from ")
				answers = policy.address(answers, 192)
				detail := answers
				msg := "[DNS] " + domain + " --> " + answers
				if hasUpstream {
					safeUpstream := policy.dnsUpstream(upstream)
					if safeUpstream != "" {
						detail = answers + " · " + safeUpstream
						msg += " from " + safeUpstream
					}
				}
				if domain != "" {
					return LogText{
						Event:   "dns_answer",
						Tag:     "DNS",
						Target:  domain,
						Detail:  detail,
						Message: msg,
					}, true
				}
			}
		}
		return LogText{Event: "dns_answer", Tag: "DNS", Message: "[DNS] query answered"}, true
	case "[DNS] resolve %s error: %s":
		if body, ok := strings.CutPrefix(event.Payload, "[DNS] resolve "); ok {
			if domain, errText, ok := strings.Cut(body, " error: "); ok {
				domain = cleanLogField(domain, 192)
				safeErr := policy.freeText(errText)
				msg := "[DNS] resolve " + domain + " failed"
				if safeErr != "" {
					msg = "[DNS] resolve " + domain + " error: " + safeErr
				}
				if domain != "" {
					return LogText{
						Event:   "dns_failed",
						Tag:     "DNS",
						Target:  domain,
						Detail:  safeErr,
						Message: msg,
					}, true
				}
			}
		}
		return LogText{Event: "dns_failed", Tag: "DNS", Message: "[DNS] resolve failed"}, true
	default:
		return LogText{}, false
	}
}

func parseSnifferDiagnosticLog(event log.Event, policy logPolicy) (LogText, bool) {
	if event.Template != "[Sniffer] Sniff %s [%s]-->[%s] success, replace domain [%s]-->[%s]" {
		return LogText{}, false
	}
	if m := logSniffOKPattern.FindStringSubmatch(event.Payload); len(m) == 6 {
		proto := cleanLogField(m[1], 32)
		source := policy.address(m[2], 96)
		oldDomain := policy.address(m[4], 192)
		newDomain := cleanLogField(m[5], 192)
		detail := proto
		if oldDomain != "" && oldDomain != newDomain {
			detail = proto + " · " + oldDomain + " → " + newDomain
		}
		return LogText{
			Event:   "sniffer",
			Tag:     "Sniffer",
			Target:  newDomain,
			Source:  source,
			Detail:  detail,
			Message: "[Sniffer] " + proto + " " + oldDomain + " --> " + newDomain,
		}, true
	}
	return LogText{Event: "sniffer", Tag: "Sniffer", Message: "[Sniffer] Sniff success"}, true
}

func parseICMPDiagnosticLog(event log.Event, policy logPolicy) (LogText, bool) {
	switch event.Template {
	case "[ICMP] %s %s --> %s using fake ping echo", "[ICMP] %s %s --> %s using DIRECT":
		if body, ok := strings.CutPrefix(event.Payload, "[ICMP] "); ok {
			if m := logICMPPattern.FindStringSubmatch(body); len(m) == 5 {
				source := policy.address(m[2], 96)
				target := policy.address(m[3], 192)
				proxy := cleanLogField(m[4], 64)
				return LogText{
					Event:   "route_direct",
					Tag:     "ICMP",
					Source:  source,
					Target:  target,
					Proxy:   proxy,
					Message: "[ICMP] " + source + " --> " + target + " using " + proxy,
				}, true
			}
		}
		return LogText{Event: "route_direct", Tag: "ICMP", Message: "Connection established via DIRECT"}, true
	default:
		return LogText{}, false
	}
}

// 已知模板保留参数（ADR-0047 修订 ADR-0029 的纯字面量做法）。脱敏开启时按组件日志同一标准处理，
// 敏感模板或脱敏后为空时退回构建期提取的字面量。
func describeStaticTemplate(template, literal, payload string, policy logPolicy) LogText {
	text := literal
	if !policy.redact || !logSensitiveTemplatePattern.MatchString(template) {
		if safe := policy.freeText(payload); safe != "" {
			text = safe
		}
	}
	if tagged := logTagPrefixPattern.FindStringSubmatch(text); len(tagged) == 3 && logSafeTagPattern.MatchString(tagged[1]) {
		return LogText{Event: "template", Tag: tagged[1], Message: text}
	}
	return LogText{Event: "template", Message: text}
}

func describeComponentLog(payload string, policy logPolicy) LogText {
	if payload == "" {
		return LogText{Event: "other", Message: "Core event"}
	}
	if wg := logWGPattern.FindStringSubmatch(payload); len(wg) == 2 {
		safe := policy.freeText(wg[1])
		if safe == "" {
			return LogText{Event: "other", Tag: "WG", Message: "Core event"}
		}
		return LogText{Event: "component", Tag: "WG", Message: safe}
	}
	if strings.HasPrefix(payload, "Hopped to ") {
		return LogText{Event: "port_hop", Tag: "QUIC", Message: "Hopped to …"}
	}
	tag := ""
	body := payload
	if tagged := logTagPrefixPattern.FindStringSubmatch(payload); len(tagged) == 3 && logSafeTagPattern.MatchString(tagged[1]) {
		tag = tagged[1]
		body = tagged[2]
	}
	safe := policy.freeText(body)
	if safe == "" {
		return LogText{Event: "other", Tag: tag, Message: "Core event"}
	}
	return LogText{Event: "component", Tag: tag, Message: safe}
}

// DescribeLog 按全量脱敏解析，供写入系统 hilog 等沙箱外的去处使用，与日志页开关无关。
func DescribeLog(event log.Event) LogText {
	return describeLog(event, logPolicy{redact: true})
}

// DescribeLogText 将内核日志模板与原始载荷解析为结构化字段；staticLiteral 为构建期静态模板字面量，自由正文按 redact 策略脱敏。
func DescribeLogText(template, payload, staticLiteral string, redact bool) LogText {
	event := log.Event{Template: template, Payload: payload}
	policy := logPolicy{redact: redact}
	switch template {
	case "[ArkClash] core started":
		return LogText{Event: "core_started", Tag: "ArkClash", Message: event.Template}
	case "[ArkClash] external controller port unavailable":
		return LogText{Event: "controller_unavailable", Tag: "ArkClash", Message: event.Template}
	case "[ArkClash] core stopped with pending VPN resources: %s":
		detail := ""
		if _, rest, ok := strings.Cut(event.Payload, ": "); ok {
			detail = policy.freeText(rest)
		}
		return LogText{Event: "vpn_cleanup", Tag: "ArkClash", Message: "[ArkClash] core stopped with pending VPN resources", Detail: detail}
	case "[ArkClash] reloaded profile %s":
		return LogText{Event: "profile_reloaded", Tag: "ArkClash", Message: "[ArkClash] profile reloaded"}
	case "[%s] %s --> %s using DIRECT":
		return parseRouteDiagnosticLog(event, true, policy)
	case "[%s] %s --> %s using GLOBAL", "[%s] %s --> %s using %s", "[%s] %s --> %s match %s using %s",
		"[%s] %s --> %s doesn't match any rule using %s":
		return parseRouteDiagnosticLog(event, false, policy)
	case "[%s] dial %s %s --> %s error: %s", "[%s] dial %s (match %s/%s) %s --> %s error: %s":
		return parseDialDiagnosticLog(event, policy)
	case "[Rule] use default rules":
		return LogText{Event: "default_rules", Tag: "Rule", Message: event.Template}
	case "[Rule] use %s rules":
		return LogText{Event: "named_rules", Tag: "Rule", Message: "[Rule] use named rules"}
	case "XTLS Vision direct read start", "XTLS Vision direct write start":
		return LogText{Event: "vision_direct", Tag: "XTLS", Message: event.Template}
	}
	if dnsLog, ok := parseDNSDiagnosticLog(event, policy); ok {
		return dnsLog
	}
	if sniffLog, ok := parseSnifferDiagnosticLog(event, policy); ok {
		return sniffLog
	}
	if icmpLog, ok := parseICMPDiagnosticLog(event, policy); ok {
		return icmpLog
	}
	if staticLiteral != "" {
		return describeStaticTemplate(template, staticLiteral, payload, policy)
	}
	return describeComponentLog(payload, policy)
}

// describeLog 将连接、拨号和 DNS 模板解析为结构化字段；自由正文按 policy 处理，凭据始终遮盖。
func describeLog(event log.Event, policy logPolicy) LogText {
	return DescribeLogText(event.Template, event.Payload, log.ArkClashStaticLogMessage(event.Template), policy.redact)
}

func diagnosticLogCause(payload string) string {
	i := strings.LastIndex(payload, " error: ")
	if i < 0 {
		return "dial error"
	}
	payload = strings.ToLower(payload[i+len(" error: "):])
	for _, cause := range []string{"certificate", "connection refused", "timeout", "no such host", "network is unreachable", "authentication"} {
		if strings.Contains(payload, cause) {
			return cause
		}
	}
	if strings.Contains(payload, "deadline exceeded") || strings.Contains(payload, "timed out") {
		return "timeout"
	}
	return "dial error"
}

func (c *diagnosticCollector) collectLogs() {
	input := make(chan log.Event, diagnosticQueueLimit)
	log.SetArkClashLogObserver(func(event log.Event) {
		if len(event.Payload) > 1024 {
			event.Payload = truncateLogUTF8(event.Payload, 1024)
		}
		if len(event.Template) > 512 {
			event.Template = ""
		}
		select {
		case input <- event:
		default:
			c.logDropped.Add(1)
		}
	})
	c.logDone = make(chan struct{})
	go func() {
		defer close(c.logDone)
		for {
			select {
			case <-c.stop:
				return
			case event := <-input:
				c.appendLog(LogRecord{
					ID: diagnosticID(), Time: time.Now().UnixMilli(),
					Level: event.Type(), LogText: describeLog(event, logPolicy{redact: c.hub.redactLogs.Load()}),
				})
			}
		}
	}()
}

func (c *diagnosticCollector) appendLog(record LogRecord) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		return
	}
	if len(c.logs) == diagnosticLogLimit {
		c.logs[c.logHead] = record
		c.logHead = (c.logHead + 1) % diagnosticLogLimit
		c.evicted++
	} else {
		c.logs = append(c.logs, record)
	}
	c.broadcastLocked(diagnosticEvent{kind: "log", log: record})
}

func (c *diagnosticCollector) logsFrameLocked(s *Session, kind string, now time.Time) LogsFrame {
	frame := LogsFrame{Header: c.headerLocked(s, kind, now)}
	if kind == "delta" {
		frame.Logs = make([]LogRecord, 0, len(s.queue))
		for _, event := range s.queue {
			frame.Logs = append(frame.Logs, event.log)
		}
	} else {
		frame.Logs = make([]LogRecord, len(c.logs))
		for i := range frame.Logs {
			frame.Logs[i] = c.logs[(c.logHead+i)%len(c.logs)]
		}
	}
	return frame
}

func (h *Hub) clearLogsLocked() {
	c := h.logs
	if c == nil {
		return
	}
	now := time.Now()
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.closed {
		return
	}
	c.logs = nil
	c.logHead = 0
	c.evicted = 0
	c.logDropped.Store(0)
	for s := range c.sessions {
		if s.closed {
			continue
		}
		clear(s.queue)
		s.queue = s.queue[:0]
		s.dropped = 0
		if s.initial != nil {
			s.initial = c.logsFrameLocked(s, "snapshot", now)
		} else {
			s.needsReset = true
			s.lastFrame = time.Time{}
		}
		s.signalLocked()
	}
	c.kickLocked()
}

type diagnosticLogClearRequest struct {
	ExpectedBootID string `json:"expectedBootId"`
}

func readDiagnosticLogClear(r *http.Request) (diagnosticLogClearRequest, error) {
	var request diagnosticLogClearRequest
	body, err := io.ReadAll(io.LimitReader(r.Body, 4097))
	var fields map[string]json.RawMessage
	if err != nil || len(body) > 4096 || json.Unmarshal(body, &fields) != nil || json.Unmarshal(body, &request) != nil ||
		request.ExpectedBootID == "" {
		return request, errors.New("diagnostics_invalid_request")
	}
	for key := range fields {
		if key != "expectedBootId" {
			return request, errors.New("diagnostics_invalid_request")
		}
	}
	return request, nil
}

func (h *Hub) PostLogsClear(w http.ResponseWriter, r *http.Request) {
	request, err := readDiagnosticLogClear(r)
	if err != nil {
		ctrl.WriteError(w, r, http.StatusBadRequest, err)
		return
	}
	h.mu.Lock()
	status, err := h.bootErrorLocked(request.ExpectedBootID)
	if err == nil {
		h.clearLogsLocked()
	}
	h.mu.Unlock()
	if err != nil {
		ctrl.WriteError(w, r, status, err)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}
