// Package usage 按小时累计经内核的流量并按小时记录出口与域名分布，持久化供首页和流量统计页展示。
package usage

import (
	"cmp"
	"encoding/json"
	"errors"
	"io"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/VOD-Studio/ArkClash/core/internal/ctrl"
	"github.com/metacubex/http"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

const (
	// FileName 在内核主目录（应用沙箱 filesDir）下；界面进程在内核停止时直接读它。
	// 文件名和字段与 client/TrafficUsage.ets 一致，两边一起改。
	FileName = "traffic-usage.json"
	// 保留 31 天：流量统计页支持今天 / 7 天 / 30 天，按本地时区切天时最早一天会跨到第 31 个 UTC 日。
	retainHours = 31 * 24
	retainDays  = 31

	// 单小时落盘上限；内存中允许略多以减少高频裁剪。
	maxHourOutbounds = 12
	maxHourDomains   = 16
	maxMemOutbounds  = 48
	maxMemDomains    = 96

	// 兼容旧版按 UTC 日落盘的上限。
	maxLegacyDayOutbounds = 16
	maxLegacyDayDomains   = 24

	// currentBreakdownVersion 标记明细统计口径版本：v2 起跳过 pushToManager=false 的内部传输连接并防 Close 重复结算。
	currentBreakdownVersion = 2

	defaultOutboundLimit = 12
	defaultDomainLimit   = 16
	maxQueryOutbounds    = 64
	maxQueryDomains      = 128

	flushInterval  = time.Minute
	streamInterval = 2 * time.Second
)

// Hour 是一个小时内的流量，Hour 为 Unix 时间除以 3600。
// 按小时而不按天存：内核进程拿不到可靠的本地时区，由界面决定哪些小时算同一天。
type Hour struct {
	Hour     int64 `json:"hour"`
	Upload   int64 `json:"upload"`
	Download int64 `json:"download"`
}

// NamedUsage 是按出口或按域名聚合后的单条累计流量。
type NamedUsage struct {
	Name     string     `json:"name"`
	Upload   int64      `json:"upload"`
	Download int64      `json:"download"`
	Apps     []AppUsage `json:"apps,omitempty"`
}

// HourBreakdown 是单个 UTC 小时（Unix 时间除以 3600）内的出口与域名 Top-N 分布。
type HourBreakdown struct {
	Hour      int64        `json:"hour"`
	Outbounds []NamedUsage `json:"outbounds,omitempty"`
	Domains   []NamedUsage `json:"domains,omitempty"`
}

// DayBreakdown 仅用于兼容升级前按 UTC 日落盘的旧文件，新数据一律按小时写入 HourBreakdowns。
type DayBreakdown struct {
	Day       int64        `json:"day"`
	Outbounds []NamedUsage `json:"outbounds,omitempty"`
	Domains   []NamedUsage `json:"domains,omitempty"`
}

type document struct {
	Version          int             `json:"version"`
	BreakdownVersion int             `json:"breakdownVersion,omitempty"`
	Hours            []Hour          `json:"hours"`
	HourBreakdowns   []HourBreakdown `json:"hourBreakdowns,omitempty"`
	Days             []DayBreakdown  `json:"days,omitempty"`
}

// streamFrame 是 WebSocket 推送的轻量快照：只带小时总量与明细修订号，不随 2 秒心跳序列化整套明细表。
type streamFrame struct {
	Type         string `json:"type"`
	Version      int    `json:"version"`
	Hours        []Hour `json:"hours"`
	BreakdownRev uint64 `json:"breakdownRev"`
}

// BreakdownResponse 是 GET /arkclash/usage/breakdown 按 [startHour, endHour) 聚合后的排行结果。
type BreakdownResponse struct {
	StartHour    int64        `json:"startHour"`
	EndHour      int64        `json:"endHour"`
	BreakdownRev uint64       `json:"breakdownRev"`
	Outbounds    []NamedUsage `json:"outbounds"`
	Domains      []NamedUsage `json:"domains"`
}

type trafficPair struct {
	upload   int64
	download int64
}

type trackerState struct {
	upload       int64
	download     int64
	closed       bool
	missingSince int64
	app          *trackerApp
}

const (
	seenTrackerGraceSeconds = 60
	maxSeenTrackers         = 8192
)

type breakdownAccumulator struct {
	outbounds map[string]trafficPair
	domains   map[string]trafficPair
	apps      map[string]*domainAppUsage
}

// Options 的零值字段取默认实现，宿主测试按需替换。
type Options struct {
	Total          func() (upload, download int64)
	ActiveTrackers func(func(statistic.Tracker) bool)
	Now            func() time.Time
	FlushInterval  time.Duration
	StreamInterval time.Duration
	UseCloseHook   *bool
}

// Recorder 在内核运行期间采样 mihomo 的累计流量与出口/域名分布。
type Recorder struct {
	options Options
	mu      sync.Mutex
	current *session
}

type session struct {
	options        Options
	path           string
	useCloseHook   bool
	mu             sync.Mutex
	stopped        bool
	hours          []Hour
	hourBreakdowns map[int64]*breakdownAccumulator
	legacyDays     map[int64]*breakdownAccumulator
	breakdownRev   uint64
	seenTrackers   map[string]trackerState
	upload         int64
	download       int64
	dirty          bool
	flush          chan struct{}
	stop           chan struct{}
	done           chan struct{}
	attribution    *appAttribution
}

// New 创建未启动的记录器。
func New(options Options) *Recorder {
	customTotal := options.Total != nil
	if options.Total == nil {
		options.Total = statistic.DefaultManager.Total
	}
	if options.ActiveTrackers == nil {
		if customTotal {
			options.ActiveTrackers = func(func(statistic.Tracker) bool) {}
		} else {
			options.ActiveTrackers = statistic.DefaultManager.Range
		}
	}
	if options.UseCloseHook == nil {
		useHook := !customTotal
		options.UseCloseHook = &useHook
	}
	if options.Now == nil {
		options.Now = time.Now
	}
	if options.FlushInterval <= 0 {
		options.FlushInterval = flushInterval
	}
	if options.StreamInterval <= 0 {
		options.StreamInterval = streamInterval
	}
	return &Recorder{options: options}
}

// Start 载入已有用量并开始记录；mihomo 的累计值跨内核启停不清零，以当前值为起点。
func (r *Recorder) Start(home string, appAttribution bool) {
	stored, sanitized := loadDocument(filepath.Join(home, FileName))
	hourBreakdowns := hourBreakdownsFromDocument(stored.HourBreakdowns)
	legacyDays := daysFromDocument(stored.Days)
	var initialRev uint64
	if len(hourBreakdowns) > 0 || len(legacyDays) > 0 {
		initialRev = 1
	}
	s := &session{
		options:        r.options,
		path:           filepath.Join(home, FileName),
		useCloseHook:   r.options.UseCloseHook != nil && *r.options.UseCloseHook,
		hours:          stored.Hours,
		hourBreakdowns: hourBreakdowns,
		legacyDays:     legacyDays,
		breakdownRev:   initialRev,
		seenTrackers:   make(map[string]trackerState),
		dirty:          sanitized,
		flush:          make(chan struct{}, 1),
		stop:           make(chan struct{}),
		done:           make(chan struct{}),
	}
	s.upload, s.download = r.options.Total()
	if appAttribution && s.useCloseHook && ctrl.Commands.HasDispatcher() {
		s.startAppAttribution()
	}
	r.mu.Lock()
	previous := r.current
	r.current = s
	r.mu.Unlock()
	if previous != nil {
		previous.markStopped()
		close(previous.stop)
	}
	if s.useCloseHook {
		var onOpen func(statistic.Tracker)
		if s.attribution != nil {
			onOpen = s.recordOpened
		}
		statistic.SetUsageOpenObserver(onOpen)
		statistic.SetUsageCloseObserver(s.recordClosed)
	}
	go s.run()
	if sanitized {
		// 历史脏明细收敛后立即触发一次异步落盘，避免界面进程冷读文件时再次看到旧的虚高数值。
		select {
		case s.flush <- struct{}{}:
		default:
		}
	}
}

// Flush 请求尽快落盘，不等待写入完成。
func (r *Recorder) Flush() {
	if s := r.session(); s != nil {
		select {
		case s.flush <- struct{}{}:
		default:
		}
	}
}

// Stop 结束记录；返回的函数等待最后一次落盘完成。
func (r *Recorder) Stop() func() {
	r.mu.Lock()
	s := r.current
	r.current = nil
	r.mu.Unlock()
	if s == nil {
		return func() {}
	}
	if s.useCloseHook {
		statistic.SetUsageOpenObserver(nil)
		statistic.SetUsageCloseObserver(nil)
	}
	s.markStopped()
	close(s.stop)
	return func() { <-s.done }
}

func (r *Recorder) session() *session {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.current
}

func (s *session) markStopped() {
	s.mu.Lock()
	s.stopped = true
	if s.attribution != nil {
		s.attribution.cancel()
	}
	s.mu.Unlock()
}

func (s *session) recordClosed(tracker statistic.Tracker) {
	if tracker == nil || !statistic.CountsInManagerTotal(tracker) {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.stopped {
		return
	}
	hour := s.options.Now().Unix() / 3600
	s.recordTrackerLocked(hour, tracker.ID(), tracker.Info(), true)
}

func (s *session) run() {
	defer close(s.done)
	ticker := time.NewTicker(s.options.FlushInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ticker.C:
			s.save()
		case <-s.flush:
			s.save()
		case <-s.stop:
			if s.attribution != nil {
				<-s.attribution.done
			}
			s.save()
			return
		}
	}
}

// 当前小时即使没有流量也建桶：跨整点时快照发生变化，订阅中的界面能及时换天。
func (s *session) sampleLocked() {
	upload, download := s.options.Total()
	sent, received := upload-s.upload, download-s.download
	// 累计值变小说明被清零过，清零后的全部读数都是新增。
	if sent < 0 {
		sent = upload
	}
	if received < 0 {
		received = download
	}
	s.upload, s.download = upload, download
	nowUnix := s.options.Now().Unix()
	hour := nowUnix / 3600
	day := nowUnix / 86400
	index, found := slices.BinarySearchFunc(s.hours, hour, func(h Hour, target int64) int { return int(h.Hour - target) })
	if !found {
		s.hours = slices.Insert(s.hours, index, Hour{Hour: hour})
	}
	s.hours[index].Upload += sent
	s.hours[index].Download += received
	s.dirty = s.dirty || sent > 0 || received > 0
	s.hours = slices.DeleteFunc(s.hours, func(h Hour) bool { return h.Hour <= hour-retainHours })

	activeIDs := make(map[string]struct{})
	s.options.ActiveTrackers(func(tracker statistic.Tracker) bool {
		if tracker == nil || !statistic.CountsInManagerTotal(tracker) {
			return true
		}
		id := tracker.ID()
		activeIDs[id] = struct{}{}
		s.recordTrackerLocked(hour, id, tracker.Info(), false)
		return true
	})
	for id, st := range s.seenTrackers {
		if _, alive := activeIDs[id]; alive {
			continue
		}
		if st.missingSince == 0 {
			// 连接刚从 ActiveTrackers 离开但 Close 回调可能尚未到达，保留已计读数防止重复结算。
			st.missingSince = nowUnix
			s.seenTrackers[id] = st
			continue
		}
		if nowUnix-st.missingSince >= seenTrackerGraceSeconds || len(s.seenTrackers) > maxSeenTrackers {
			delete(s.seenTrackers, id)
		}
	}
	s.pruneBreakdownsLocked(hour, day)
}

func (s *session) recordTrackerLocked(hour int64, id string, info *statistic.TrackerInfo, closing bool) {
	if info == nil || id == "" {
		return
	}
	curUp := info.UploadTotal.Load()
	curDown := info.DownloadTotal.Load()
	if curUp < 0 {
		curUp = 0
	}
	if curDown < 0 {
		curDown = 0
	}
	prev, hadPrev := s.seenTrackers[id]
	if hadPrev && prev.closed {
		// 同一连接的 Close 可能在 relay 与 defer 中被重复调用，已结算连接不得再次累加。
		return
	}
	deltaUp := curUp - prev.upload
	deltaDown := curDown - prev.download
	if deltaUp < 0 {
		if hadPrev {
			deltaUp = 0
		} else {
			deltaUp = curUp
		}
	}
	if deltaDown < 0 {
		if hadPrev {
			deltaDown = 0
		} else {
			deltaDown = curDown
		}
	}
	if closing {
		s.seenTrackers[id] = trackerState{
			upload:       max(curUp, prev.upload),
			download:     max(curDown, prev.download),
			closed:       true,
			missingSince: s.options.Now().Unix(),
			app:          prev.app,
		}
	} else {
		s.seenTrackers[id] = trackerState{
			upload:       max(curUp, prev.upload),
			download:     max(curDown, prev.download),
			closed:       false,
			missingSince: 0,
			app:          prev.app,
		}
	}
	if deltaUp == 0 && deltaDown == 0 {
		return
	}
	acc := s.hourBreakdowns[hour]
	if acc == nil {
		acc = newBreakdownAccumulator()
		s.hourBreakdowns[hour] = acc
	}
	outbound := trackerOutbound(info)
	if outbound != "" {
		existing := acc.outbounds[outbound]
		acc.outbounds[outbound] = trafficPair{upload: existing.upload + deltaUp, download: existing.download + deltaDown}
		if len(acc.outbounds) > maxMemOutbounds {
			trimTrafficMap(acc.outbounds, maxHourOutbounds*2)
		}
	}
	domain := trackerDomain(info)
	if domain != "" {
		existing := acc.domains[domain]
		acc.domains[domain] = trafficPair{upload: existing.upload + deltaUp, download: existing.download + deltaDown}
		if len(acc.domains) > maxMemDomains {
			trimTrafficMap(acc.domains, maxHourDomains*2)
			for name := range acc.apps {
				if _, kept := acc.domains[name]; !kept {
					delete(acc.apps, name)
				}
			}
		}
		if _, kept := acc.domains[domain]; kept && prev.app != nil {
			acc.recordApp(domain, prev.app, trafficPair{upload: deltaUp, download: deltaDown})
		}
	}
	s.breakdownRev++
	s.dirty = true
}

func (s *session) pruneBreakdownsLocked(currentHour, currentDay int64) {
	pruned := false
	for hour := range s.hourBreakdowns {
		if hour <= currentHour-retainHours {
			delete(s.hourBreakdowns, hour)
			pruned = true
		}
	}
	for day := range s.legacyDays {
		if day <= currentDay-retainDays {
			delete(s.legacyDays, day)
			pruned = true
		}
	}
	if pruned {
		s.breakdownRev++
		s.dirty = true
	}
}

func (s *session) buildDocumentLocked() document {
	return document{
		Version:          1,
		BreakdownVersion: currentBreakdownVersion,
		Hours:            slices.Clone(s.hours),
		HourBreakdowns:   s.exportHourBreakdownsLocked(),
		Days:             s.exportLegacyDaysLocked(),
	}
}

func (s *session) exportHourBreakdownsLocked() []HourBreakdown {
	if len(s.hourBreakdowns) == 0 {
		return nil
	}
	keys := make([]int64, 0, len(s.hourBreakdowns))
	for hour := range s.hourBreakdowns {
		keys = append(keys, hour)
	}
	slices.Sort(keys)
	result := make([]HourBreakdown, 0, len(keys))
	for _, hour := range keys {
		acc := s.hourBreakdowns[hour]
		outbounds := topNamedUsage(acc.outbounds, maxHourOutbounds)
		domains := topNamedUsage(acc.domains, maxHourDomains)
		for i := range domains {
			domains[i].Apps = acc.apps[domains[i].Name].top()
		}
		if len(outbounds) == 0 && len(domains) == 0 {
			continue
		}
		result = append(result, HourBreakdown{Hour: hour, Outbounds: outbounds, Domains: domains})
	}
	return result
}

func (s *session) exportLegacyDaysLocked() []DayBreakdown {
	if len(s.legacyDays) == 0 {
		return nil
	}
	keys := make([]int64, 0, len(s.legacyDays))
	for day := range s.legacyDays {
		keys = append(keys, day)
	}
	slices.Sort(keys)
	result := make([]DayBreakdown, 0, len(keys))
	for _, day := range keys {
		acc := s.legacyDays[day]
		outbounds := topNamedUsage(acc.outbounds, maxLegacyDayOutbounds)
		domains := topNamedUsage(acc.domains, maxLegacyDayDomains)
		if len(outbounds) == 0 && len(domains) == 0 {
			continue
		}
		result = append(result, DayBreakdown{Day: day, Outbounds: outbounds, Domains: domains})
	}
	return result
}

func (s *session) snapshot() document {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sampleLocked()
	return s.buildDocumentLocked()
}

func (s *session) streamSnapshot() streamFrame {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sampleLocked()
	return streamFrame{
		Type:         "usage",
		Version:      1,
		Hours:        slices.Clone(s.hours),
		BreakdownRev: s.breakdownRev,
	}
}

func (s *session) breakdown(startHour, endHour int64, outboundLimit, domainLimit int) BreakdownResponse {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sampleLocked()
	outbounds := make(map[string]trafficPair)
	domains := make(map[string]trafficPair)
	for hour, acc := range s.hourBreakdowns {
		if hour < startHour || hour >= endHour {
			continue
		}
		mergeTrafficMap(outbounds, acc.outbounds)
		mergeTrafficMap(domains, acc.domains)
	}
	// 新版记录器不会再写入 legacyDays，旧版按天明细与升级后的小时明细互不重叠；
	// 跨本地零点仅部分重叠的旧天桶按未覆盖小时的流量占比折算，避免把前一天大部分流量计入「今天」。
	for day, acc := range s.legacyDays {
		dayStart := day * 24
		dayEnd := dayStart + 24
		if dayEnd <= startHour || dayStart >= endHour {
			continue
		}
		weight := 1.0
		if dayStart < startHour || dayEnd > endHour {
			overlapStart := max(dayStart, startHour)
			overlapEnd := min(dayEnd, endHour)
			var uncoveredDay, uncoveredOverlap int64
			for _, h := range s.hours {
				if h.Hour < dayStart || h.Hour >= dayEnd {
					continue
				}
				if _, hasHourly := s.hourBreakdowns[h.Hour]; hasHourly {
					continue
				}
				total := h.Upload + h.Download
				uncoveredDay += total
				if h.Hour >= overlapStart && h.Hour < overlapEnd {
					uncoveredOverlap += total
				}
			}
			if uncoveredDay > 0 {
				if uncoveredOverlap <= 0 {
					continue
				}
				weight = float64(uncoveredOverlap) / float64(uncoveredDay)
			}
		}
		mergeTrafficMapScaled(outbounds, acc.outbounds, weight)
		mergeTrafficMapScaled(domains, acc.domains, weight)
	}
	outList := topNamedUsage(outbounds, outboundLimit)
	if outList == nil {
		outList = []NamedUsage{}
	}
	domList := topNamedUsage(domains, domainLimit)
	s.populateDomainAppsLocked(domList, startHour, endHour)
	if domList == nil {
		domList = []NamedUsage{}
	}
	return BreakdownResponse{
		StartHour:    startHour,
		EndHour:      endHour,
		BreakdownRev: s.breakdownRev,
		Outbounds:    outList,
		Domains:      domList,
	}
}

// 只有流量变化时才写盘，空闲时不产生 I/O。写入失败保留脏标记，下次重试。
func (s *session) save() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.sampleLocked()
	if !s.dirty {
		return
	}
	if write(s.path, s.buildDocumentLocked()) == nil {
		s.dirty = false
	}
}

func newBreakdownAccumulator() *breakdownAccumulator {
	return &breakdownAccumulator{
		outbounds: make(map[string]trafficPair),
		domains:   make(map[string]trafficPair),
	}
}

func mergeTrafficMap(dst, src map[string]trafficPair) {
	mergeTrafficMapScaled(dst, src, 1.0)
}

func mergeTrafficMapScaled(dst, src map[string]trafficPair, weight float64) {
	if weight <= 0 {
		return
	}
	for name, pair := range src {
		if pair.upload <= 0 && pair.download <= 0 {
			continue
		}
		up := pair.upload
		down := pair.download
		if weight < 1.0 {
			up = int64(float64(up) * weight)
			down = int64(float64(down) * weight)
			if up <= 0 && down <= 0 {
				continue
			}
		}
		prev := dst[name]
		dst[name] = trafficPair{upload: prev.upload + up, download: prev.download + down}
	}
}

func trackerOutbound(info *statistic.TrackerInfo) string {
	for _, hop := range info.Chain {
		trimmed := strings.TrimSpace(hop)
		if trimmed != "" {
			return trimmed
		}
	}
	return "DIRECT"
}

func trackerDomain(info *statistic.TrackerInfo) string {
	if info.Metadata == nil {
		return ""
	}
	if host := strings.TrimSpace(info.Metadata.Host); host != "" {
		return normalizeDomain(host)
	}
	if info.Metadata.DstIP.IsValid() {
		return info.Metadata.DstIP.String()
	}
	return ""
}

func normalizeDomain(raw string) string {
	host := strings.ToLower(strings.TrimSuffix(strings.Trim(strings.TrimSpace(raw), "[]"), "."))
	if host == "" {
		return ""
	}
	if _, err := netip.ParseAddr(host); err == nil {
		return host
	}
	parts := strings.Split(host, ".")
	if len(parts) <= 2 {
		return host
	}
	lastTwo := parts[len(parts)-2] + "." + parts[len(parts)-1]
	switch lastTwo {
	case "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn", "co.uk", "co.jp", "ne.jp", "or.jp", "com.hk", "com.tw", "com.sg":
		if len(parts) >= 3 {
			return strings.Join(parts[len(parts)-3:], ".")
		}
	}
	return lastTwo
}

func topNamedUsage(values map[string]trafficPair, limit int) []NamedUsage {
	if len(values) == 0 || limit <= 0 {
		return nil
	}
	list := make([]NamedUsage, 0, len(values))
	for name, pair := range values {
		if pair.upload <= 0 && pair.download <= 0 {
			continue
		}
		list = append(list, NamedUsage{Name: name, Upload: pair.upload, Download: pair.download})
	}
	slices.SortFunc(list, func(a, b NamedUsage) int {
		if diff := cmp.Compare(b.Upload+b.Download, a.Upload+a.Download); diff != 0 {
			return diff
		}
		return cmp.Compare(a.Name, b.Name)
	})
	if len(list) > limit {
		list = list[:limit]
	}
	return list
}

func trimTrafficMap(values map[string]trafficPair, keep int) {
	top := topNamedUsage(values, keep)
	clear(values)
	for _, entry := range top {
		values[entry.Name] = trafficPair{upload: entry.Upload, download: entry.Download}
	}
}

func hourBreakdownsFromDocument(entries []HourBreakdown) map[int64]*breakdownAccumulator {
	result := make(map[int64]*breakdownAccumulator, len(entries))
	for _, entry := range entries {
		if entry.Hour <= 0 {
			continue
		}
		acc := result[entry.Hour]
		if acc == nil {
			acc = newBreakdownAccumulator()
			result[entry.Hour] = acc
		}
		addNamedUsage(acc.outbounds, entry.Outbounds)
		addNamedUsage(acc.domains, entry.Domains)
		acc.loadApps(entry.Domains)
	}
	return result
}

func daysFromDocument(days []DayBreakdown) map[int64]*breakdownAccumulator {
	result := make(map[int64]*breakdownAccumulator, len(days))
	for _, entry := range days {
		if entry.Day <= 0 {
			continue
		}
		acc := result[entry.Day]
		if acc == nil {
			acc = newBreakdownAccumulator()
			result[entry.Day] = acc
		}
		addNamedUsage(acc.outbounds, entry.Outbounds)
		addNamedUsage(acc.domains, entry.Domains)
	}
	return result
}

func addNamedUsage(dst map[string]trafficPair, items []NamedUsage) {
	for _, item := range items {
		if item.Name == "" || item.Upload < 0 || item.Download < 0 {
			continue
		}
		prev := dst[item.Name]
		dst[item.Name] = trafficPair{upload: prev.upload + item.Upload, download: prev.download + item.Download}
	}
}

// 文件缺失或损坏时从零开始：用量只是展示数据，不能因此挡住内核启动。
func load(path string) []Hour {
	doc, _ := loadDocument(path)
	return doc.Hours
}

func loadDocument(path string) (document, bool) {
	data, err := os.ReadFile(path)
	var stored document
	if err != nil || json.Unmarshal(data, &stored) != nil || stored.Version != 1 {
		return document{Version: 1}, false
	}
	hours := slices.DeleteFunc(stored.Hours, func(h Hour) bool { return h.Hour <= 0 || h.Upload < 0 || h.Download < 0 })
	slices.SortFunc(hours, func(a, b Hour) int { return int(a.Hour - b.Hour) })
	stored.Hours = slices.CompactFunc(hours, func(a, b Hour) bool { return a.Hour == b.Hour })
	sanitized := false
	if stored.BreakdownVersion < currentBreakdownVersion {
		sanitized = sanitizeStoredBreakdowns(&stored)
	}
	return stored, sanitized
}

// 旧版记录器曾因重复结算 Close 与计入 pushToManager=false 的内部传输连接导致明细高于小时总量；
// 载入时以准确的 Hours 总量为上限按比例收敛异常历史桶，确保升级后不再出现单项出口大于总量。
func sanitizeStoredBreakdowns(doc *document) bool {
	if len(doc.Hours) == 0 || (len(doc.HourBreakdowns) == 0 && len(doc.Days) == 0) {
		return false
	}
	hourTotals := make(map[int64]trafficPair, len(doc.Hours))
	hourlyCovered := make(map[int64]struct{}, len(doc.HourBreakdowns))
	for _, hb := range doc.HourBreakdowns {
		hourlyCovered[hb.Hour] = struct{}{}
	}
	dayTotals := make(map[int64]trafficPair)
	dayUncovered := make(map[int64]trafficPair)
	for _, h := range doc.Hours {
		hourTotals[h.Hour] = trafficPair{upload: h.Upload, download: h.Download}
		day := h.Hour / 24
		prev := dayTotals[day]
		dayTotals[day] = trafficPair{upload: prev.upload + h.Upload, download: prev.download + h.Download}
		if _, covered := hourlyCovered[h.Hour]; !covered {
			prevUncovered := dayUncovered[day]
			dayUncovered[day] = trafficPair{upload: prevUncovered.upload + h.Upload, download: prevUncovered.download + h.Download}
		}
	}
	changed := false
	for i := range doc.HourBreakdowns {
		capPair, ok := hourTotals[doc.HourBreakdowns[i].Hour]
		if !ok {
			continue
		}
		if clampNamedUsageList(doc.HourBreakdowns[i].Outbounds, capPair.upload+capPair.download) {
			changed = true
		}
		if clampNamedUsageList(doc.HourBreakdowns[i].Domains, capPair.upload+capPair.download) {
			changed = true
		}
	}
	for i := range doc.Days {
		capPair, ok := dayUncovered[doc.Days[i].Day]
		if !ok {
			capPair, ok = dayTotals[doc.Days[i].Day]
			if !ok {
				continue
			}
		}
		if clampNamedUsageList(doc.Days[i].Outbounds, capPair.upload+capPair.download) {
			changed = true
		}
		if clampNamedUsageList(doc.Days[i].Domains, capPair.upload+capPair.download) {
			changed = true
		}
	}
	return changed
}

func clampNamedUsageList(items []NamedUsage, maxTotal int64) bool {
	if len(items) == 0 || maxTotal < 0 {
		return false
	}
	var sum int64
	for _, item := range items {
		if item.Upload > 0 {
			sum += item.Upload
		}
		if item.Download > 0 {
			sum += item.Download
		}
	}
	if sum <= maxTotal || sum == 0 {
		return false
	}
	if maxTotal == 0 {
		for i := range items {
			items[i].Upload = 0
			items[i].Download = 0
		}
		return true
	}
	ratio := float64(maxTotal) / float64(sum)
	for i := range items {
		if items[i].Upload > 0 {
			items[i].Upload = int64(float64(items[i].Upload) * ratio)
		}
		if items[i].Download > 0 {
			items[i].Download = int64(float64(items[i].Download) * ratio)
		}
	}
	return true
}

func write(path string, value document) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	file, err := os.CreateTemp(filepath.Dir(path), FileName+".*.tmp")
	if err != nil {
		return err
	}
	_, err = file.Write(data)
	err = errors.Join(err, file.Close())
	if err == nil {
		err = os.Rename(file.Name(), path)
	}
	if err != nil {
		_ = os.Remove(file.Name())
	}
	return err
}

func parseLimit(raw string, fallback, maxVal int) (int, error) {
	if raw == "" {
		return fallback, nil
	}
	n, err := strconv.Atoi(raw)
	if err != nil || n <= 0 {
		return 0, errors.New("usage_invalid_request")
	}
	if n > maxVal {
		return maxVal, nil
	}
	return n, nil
}

// ServeBreakdown 按客户端指定的本地时区小时窗口 [startHour, endHour) 聚合出口与域名排行。
func (r *Recorder) ServeBreakdown(w http.ResponseWriter, request *http.Request) {
	if request.Method != http.MethodGet {
		ctrl.WriteError(w, request, http.StatusMethodNotAllowed, errors.New("usage_invalid_request"))
		return
	}
	query := request.URL.Query()
	startHour, err := strconv.ParseInt(query.Get("startHour"), 10, 64)
	if err != nil || startHour < 0 {
		ctrl.WriteError(w, request, http.StatusBadRequest, errors.New("usage_invalid_request"))
		return
	}
	endHour, err := strconv.ParseInt(query.Get("endHour"), 10, 64)
	if err != nil || endHour < startHour || endHour-startHour > retainHours+24 {
		ctrl.WriteError(w, request, http.StatusBadRequest, errors.New("usage_invalid_request"))
		return
	}
	outboundLimit, err := parseLimit(query.Get("outboundLimit"), defaultOutboundLimit, maxQueryOutbounds)
	if err != nil {
		ctrl.WriteError(w, request, http.StatusBadRequest, err)
		return
	}
	domainLimit, err := parseLimit(query.Get("domainLimit"), defaultDomainLimit, maxQueryDomains)
	if err != nil {
		ctrl.WriteError(w, request, http.StatusBadRequest, err)
		return
	}
	s := r.session()
	if s == nil {
		ctrl.WriteError(w, request, http.StatusServiceUnavailable, errors.New("usage_not_ready"))
		return
	}
	data, err := json.Marshal(s.breakdown(startHour, endHour, outboundLimit, domainLimit))
	if err != nil {
		ctrl.WriteError(w, request, http.StatusInternalServerError, err)
		return
	}
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
}

// ServeHTTP 推送轻量用量快照（仅小时总量与明细修订号）：订阅时发一帧，之后只在内容变化时发。
func (r *Recorder) ServeHTTP(w http.ResponseWriter, request *http.Request) {
	if request.Method != http.MethodGet || !strings.EqualFold(request.Header.Get("Upgrade"), "websocket") ||
		request.Header.Get("Sec-WebSocket-Key") == "" {
		ctrl.WriteError(w, request, http.StatusBadRequest, errors.New("usage_invalid_request"))
		return
	}
	s := r.session()
	if s == nil {
		ctrl.WriteError(w, request, http.StatusServiceUnavailable, errors.New("usage_not_ready"))
		return
	}
	conn, rw, err := ctrl.UpgradeWebSocket(w, request)
	if err != nil {
		return
	}
	defer conn.Close()
	closed := make(chan struct{})
	go func() {
		_, _ = io.Copy(io.Discard, rw)
		close(closed)
	}()
	ticker := time.NewTicker(s.options.StreamInterval)
	defer ticker.Stop()
	last := ""
	for {
		data, err := json.Marshal(s.streamSnapshot())
		if err != nil {
			return
		}
		if string(data) != last {
			if conn.SetWriteDeadline(time.Now().Add(5*time.Second)) != nil || ctrl.WriteTextFrame(conn, data) != nil {
				return
			}
			last = string(data)
		}
		select {
		case <-ticker.C:
		case <-closed:
			return
		case <-s.stop:
			return
		}
	}
}
