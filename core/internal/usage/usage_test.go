package usage

import (
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/http"
	"github.com/metacubex/http/httptest"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/common/atomic"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

type meter struct {
	upload, download int64
	now              time.Time
}

func (m *meter) recorder() *Recorder {
	return New(Options{
		Total: func() (int64, int64) { return m.upload, m.download },
		Now:   func() time.Time { return m.now },
		// 测试只靠显式停止落盘。
		FlushInterval: time.Hour,
	})
}

func stored(t *testing.T, home string) []Hour {
	t.Helper()
	return load(filepath.Join(home, FileName))
}

func TestRecorderAccumulatesDeltasByHourAcrossRestarts(t *testing.T) {
	home := t.TempDir()
	m := &meter{upload: 1000, download: 5000, now: time.Unix(3600*500000, 0)}
	r := m.recorder()
	r.Start(home, false)
	m.upload, m.download = 1300, 5900
	r.session().snapshot()
	m.now = m.now.Add(time.Hour)
	m.upload, m.download = 1400, 6000
	r.Stop()()
	hours := stored(t, home)
	want := []Hour{{Hour: 500000, Upload: 300, Download: 900}, {Hour: 500001, Upload: 100, Download: 100}}
	if len(hours) != 2 || hours[0] != want[0] || hours[1] != want[1] {
		t.Fatalf("hours = %+v, want %+v", hours, want)
	}
	// 内核停止期间累计值的变化不计入；重启后接着同一个小时累加。
	m.upload, m.download = 9000, 9000
	r.Start(home, false)
	m.upload, m.download = 9001, 9002
	r.Stop()()
	hours = stored(t, home)
	if len(hours) != 2 || hours[1] != (Hour{Hour: 500001, Upload: 101, Download: 102}) {
		t.Fatalf("hours after restart = %+v", hours)
	}
}

func TestRecorderTreatsSmallerTotalAsResetAndPrunesOldHours(t *testing.T) {
	home := t.TempDir()
	m := &meter{upload: 100, download: 100, now: time.Unix(3600*500000, 0)}
	r := m.recorder()
	r.Start(home, false)
	m.upload, m.download = 150, 150
	r.session().snapshot()
	m.now = m.now.Add(retainHours * time.Hour)
	m.upload, m.download = 7, 8
	r.Stop()()
	hours := stored(t, home)
	if len(hours) != 1 || hours[0] != (Hour{Hour: 500000 + retainHours, Upload: 7, Download: 8}) {
		t.Fatalf("hours = %+v", hours)
	}
}

func TestRecorderSkipsWritesWithoutTrafficAndRecoversFromDamagedFile(t *testing.T) {
	home := t.TempDir()
	m := &meter{now: time.Unix(3600*500000, 0)}
	r := m.recorder()
	r.Start(home, false)
	r.Stop()()
	if _, err := os.Stat(filepath.Join(home, FileName)); !os.IsNotExist(err) {
		t.Fatalf("idle recorder wrote the file: %v", err)
	}
	if err := os.WriteFile(filepath.Join(home, FileName), []byte("{broken"), 0o600); err != nil {
		t.Fatal(err)
	}
	r.Start(home, false)
	m.download = 10
	r.Stop()()
	if hours := stored(t, home); len(hours) != 1 || hours[0].Download != 10 {
		t.Fatalf("hours = %+v", hours)
	}
}

type fakeUsageTracker struct {
	statistic.Tracker
	id   string
	info *statistic.TrackerInfo
}

func (f *fakeUsageTracker) ID() string                   { return f.id }
func (f *fakeUsageTracker) Close() error                 { return nil }
func (f *fakeUsageTracker) Info() *statistic.TrackerInfo { return f.info }

func TestRecorderTracksHourlyBreakdownWithoutDoubleCounting(t *testing.T) {
	home := t.TempDir()
	now := time.Unix(86400*20500+3600*4, 0)
	tracker := &fakeUsageTracker{
		id: "conn-1",
		info: &statistic.TrackerInfo{
			Chain:         C.Chain{"东京 02", "节点选择"},
			UploadTotal:   atomic.NewInt64(120),
			DownloadTotal: atomic.NewInt64(800),
			Metadata:      &C.Metadata{Host: "www.youtube.com"},
		},
	}
	active := []statistic.Tracker{tracker}
	r := New(Options{
		Total: func() (int64, int64) {
			return tracker.info.UploadTotal.Load(), tracker.info.DownloadTotal.Load()
		},
		ActiveTrackers: func(yield func(statistic.Tracker) bool) {
			for _, tr := range active {
				if !yield(tr) {
					break
				}
			}
		},
		Now:           func() time.Time { return now },
		FlushInterval: time.Hour,
	})
	r.Start(home, false)
	snap := r.session().snapshot()
	wantHour := now.Unix() / 3600
	if len(snap.HourBreakdowns) != 1 || snap.HourBreakdowns[0].Hour != wantHour ||
		len(snap.HourBreakdowns[0].Outbounds) != 1 || snap.HourBreakdowns[0].Outbounds[0].Name != "东京 02" ||
		snap.HourBreakdowns[0].Outbounds[0].Download != 800 || snap.HourBreakdowns[0].Domains[0].Name != "youtube.com" {
		t.Fatalf("first snapshot hourBreakdowns = %+v", snap.HourBreakdowns)
	}
	// 轻量 WebSocket 帧只包含小时总量与修订号，不序列化明细表。
	frameBytes, err := json.Marshal(r.session().streamSnapshot())
	if err != nil {
		t.Fatal(err)
	}
	frameText := string(frameBytes)
	if strings.Contains(frameText, "outbounds") || strings.Contains(frameText, "domains") || strings.Contains(frameText, "hourBreakdowns") {
		t.Fatalf("stream frame leaked breakdown payload: %s", frameText)
	}
	if !strings.Contains(frameText, `"breakdownRev":1`) {
		t.Fatalf("stream frame missing breakdownRev: %s", frameText)
	}
	// 同一连接继续传输并关闭，不能重复计入已上报字节。
	tracker.info.UploadTotal.Add(30)
	tracker.info.DownloadTotal.Add(200)
	r.session().recordClosed(tracker)
	active = nil
	r.Stop()()

	doc, _ := loadDocument(filepath.Join(home, FileName))
	if len(doc.HourBreakdowns) != 1 || doc.HourBreakdowns[0].Outbounds[0].Upload != 150 ||
		doc.HourBreakdowns[0].Outbounds[0].Download != 1000 || doc.HourBreakdowns[0].Domains[0].Download != 1000 {
		t.Fatalf("persisted hourBreakdowns = %+v", doc.HourBreakdowns)
	}
	if got := normalizeDomain("api.video.bilibili.com.cn"); got != "bilibili.com.cn" {
		t.Fatalf("normalizeDomain = %q", got)
	}
}

func TestServeBreakdownIsolatesLocalTimezoneWindowAndKeepsLegacyFallback(t *testing.T) {
	home := t.TempDir()
	// 2026-12-08 15:00Z 是 UTC+8 当天 23:00（前一个本地日），16:00Z 是 UTC+8 次日 00:00（今天）。
	// 两者位于同一个 UTC 日，但按本地时区小时窗口查询「今天」时不得混入 15:00Z 的流量。
	utcDay := time.Date(2026, 12, 8, 0, 0, 0, 0, time.UTC).Unix() / 86400
	yesterdayHour := utcDay*24 + 15
	todayStartHour := utcDay*24 + 16
	todayEndHour := todayStartHour + 24

	// 预先写入一条旧版按天明细（前两天）供升级兼容测试，以及两条同 UTC 日的小时明细。
	seed := document{
		Version: 1,
		Hours: []Hour{
			{Hour: yesterdayHour, Upload: 10, Download: 90},
			{Hour: todayStartHour, Upload: 20, Download: 180},
		},
		HourBreakdowns: []HourBreakdown{
			{
				Hour:      yesterdayHour,
				Outbounds: []NamedUsage{{Name: "昨日节点", Upload: 10, Download: 90}},
				Domains:   []NamedUsage{{Name: "yesterday.example", Upload: 10, Download: 90}},
			},
			{
				Hour:      todayStartHour,
				Outbounds: []NamedUsage{{Name: "今日节点", Upload: 20, Download: 180}},
				Domains:   []NamedUsage{{Name: "today.example", Upload: 20, Download: 180}},
			},
		},
		Days: []DayBreakdown{
			{
				Day:       utcDay - 2,
				Outbounds: []NamedUsage{{Name: "旧版节点", Upload: 5, Download: 45}},
				Domains:   []NamedUsage{{Name: "legacy.example", Upload: 5, Download: 45}},
			},
			// 升级当天已落盘的旧版按天明细应与升级后的新增小时明细合并，不能因当日产生新小时而丢失。
			{
				Day:       utcDay,
				Outbounds: []NamedUsage{{Name: "升级前节点", Upload: 15, Download: 35}},
				Domains:   []NamedUsage{{Name: "pre-upgrade.example", Upload: 15, Download: 35}},
			},
		},
	}
	if err := write(filepath.Join(home, FileName), seed); err != nil {
		t.Fatal(err)
	}

	now := time.Unix(todayStartHour*3600+600, 0)
	r := New(Options{
		Total:         func() (int64, int64) { return 0, 0 },
		Now:           func() time.Time { return now },
		FlushInterval: time.Hour,
	})
	// 未启动时返回 503。
	recNotReady := httptest.NewRecorder()
	r.ServeBreakdown(recNotReady, httptest.NewRequest(http.MethodGet, "/arkclash/usage/breakdown?startHour=0&endHour=24", nil))
	if recNotReady.Code != http.StatusServiceUnavailable {
		t.Fatalf("stopped status = %d, want 503", recNotReady.Code)
	}

	r.Start(home, false)
	defer func() { r.Stop()() }()

	// 参数非法返回 400。
	recBad := httptest.NewRecorder()
	r.ServeBreakdown(recBad, httptest.NewRequest(http.MethodGet, "/arkclash/usage/breakdown?startHour=100&endHour=50", nil))
	if recBad.Code != http.StatusBadRequest {
		t.Fatalf("bad range status = %d, want 400", recBad.Code)
	}

	// 查询 UTC+8「今天」[todayStartHour, todayEndHour)：只命中今日节点，绝不混入昨日节点与重复旧节点。
	recToday := httptest.NewRecorder()
	urlToday := "/arkclash/usage/breakdown?startHour=" + strconv.FormatInt(todayStartHour, 10) + "&endHour=" + strconv.FormatInt(todayEndHour, 10)
	r.ServeBreakdown(recToday, httptest.NewRequest(http.MethodGet, urlToday, nil))
	if recToday.Code != http.StatusOK {
		t.Fatalf("today status = %d body=%s", recToday.Code, recToday.Body.String())
	}
	var todayResp BreakdownResponse
	if err := json.Unmarshal(recToday.Body.Bytes(), &todayResp); err != nil {
		t.Fatal(err)
	}
	todayNames := map[string]int64{}
	for _, item := range todayResp.Outbounds {
		todayNames[item.Name] = item.Upload + item.Download
	}
	if todayNames["今日节点"] != 200 || todayNames["升级前节点"] != 50 {
		t.Fatalf("today outbounds = %+v", todayResp.Outbounds)
	}
	if _, leaked := todayNames["昨日节点"]; leaked {
		t.Fatalf("yesterday hourly breakdown leaked into today window: %+v", todayResp.Outbounds)
	}
	todayDomains := map[string]int64{}
	for _, item := range todayResp.Domains {
		todayDomains[item.Name] = item.Upload + item.Download
	}
	if todayDomains["today.example"] != 200 || todayDomains["pre-upgrade.example"] != 50 {
		t.Fatalf("today domains = %+v", todayResp.Domains)
	}

	// 查询 7 天窗口：完整保留旧版历史天明细、升级当日旧明细以及升级后的各小时明细。
	recWeek := httptest.NewRecorder()
	urlWeek := "/arkclash/usage/breakdown?startHour=" + strconv.FormatInt(todayStartHour-6*24, 10) + "&endHour=" + strconv.FormatInt(todayEndHour, 10)
	r.ServeBreakdown(recWeek, httptest.NewRequest(http.MethodGet, urlWeek, nil))
	if recWeek.Code != http.StatusOK {
		t.Fatalf("week status = %d", recWeek.Code)
	}
	var weekResp BreakdownResponse
	if err := json.Unmarshal(recWeek.Body.Bytes(), &weekResp); err != nil {
		t.Fatal(err)
	}
	gotNames := map[string]int64{}
	for _, item := range weekResp.Outbounds {
		gotNames[item.Name] = item.Upload + item.Download
	}
	if gotNames["今日节点"] != 200 || gotNames["昨日节点"] != 100 || gotNames["旧版节点"] != 50 || gotNames["升级前节点"] != 50 {
		t.Fatalf("week outbounds = %+v", weekResp.Outbounds)
	}
}

func TestRecorderIgnoresDuplicateCloseAndLeaveRace(t *testing.T) {
	home := t.TempDir()
	now := time.Unix(86400*20500+3600*6, 0)
	tracker := &fakeUsageTracker{
		id: "conn-dup-1",
		info: &statistic.TrackerInfo{
			Chain:         C.Chain{"日本 01", "节点选择"},
			UploadTotal:   atomic.NewInt64(100),
			DownloadTotal: atomic.NewInt64(1000),
			Metadata:      &C.Metadata{Host: "example.com"},
		},
	}
	active := []statistic.Tracker{tracker}
	r := New(Options{
		Total: func() (int64, int64) {
			return tracker.info.UploadTotal.Load(), tracker.info.DownloadTotal.Load()
		},
		ActiveTrackers: func(yield func(statistic.Tracker) bool) {
			for _, tr := range active {
				if !yield(tr) {
					break
				}
			}
		},
		Now:           func() time.Time { return now },
		FlushInterval: time.Hour,
	})
	r.Start(home, false)
	defer func() { r.Stop()() }()

	// 首次采样计入 100/1000。
	_ = r.session().snapshot()
	// 模拟 manager.Leave 先发生，期间 sampleLocked 跑过一次，然后 Close 回调才到达且被重复触发 3 次。
	active = nil
	tracker.info.DownloadTotal.Add(250)
	_ = r.session().snapshot()
	r.session().recordClosed(tracker)
	r.session().recordClosed(tracker)
	r.session().recordClosed(tracker)

	snap := r.session().snapshot()
	if len(snap.HourBreakdowns) != 1 || len(snap.HourBreakdowns[0].Outbounds) != 1 {
		t.Fatalf("unexpected breakdowns: %+v", snap.HourBreakdowns)
	}
	got := snap.HourBreakdowns[0].Outbounds[0]
	if got.Upload != 100 || got.Download != 1250 {
		t.Fatalf("duplicate close/leave race inflated usage: got up=%d down=%d want 100/1250", got.Upload, got.Download)
	}
}

func TestRecorderSkipsInternalDialerTrackers(t *testing.T) {
	home := t.TempDir()
	now := time.Unix(86400*20500+3600*7, 0)
	manager := &statistic.Manager{}

	outerLeft, outerRight := net.Pipe()
	defer outerLeft.Close()
	defer outerRight.Close()
	innerLeft, innerRight := net.Pipe()
	defer innerLeft.Close()
	defer innerRight.Close()

	// 外层连接 pushToManager=true，底层代理传输连接 pushToManager=false（与 proxydialer/dns_dialer 一致）。
	outer := statistic.NewTCPTracker(outbound.NewConn(outerLeft, outbound.NewDirect()), manager,
		&C.Metadata{Host: "outer.example"}, nil, 100, 900, true)
	inner := statistic.NewTCPTracker(outbound.NewConn(innerLeft, outbound.NewDirect()), manager,
		&C.Metadata{Host: "proxy-server.example"}, nil, 100, 900, false)

	r := New(Options{
		Total:          manager.Total,
		ActiveTrackers: manager.Range,
		Now:            func() time.Time { return now },
		FlushInterval:  time.Hour,
	})
	r.Start(home, false)
	defer func() { r.Stop()() }()

	_ = r.session().snapshot()
	r.session().recordClosed(inner)
	r.session().recordClosed(outer)
	_ = inner.Close()
	_ = outer.Close()

	snap := r.session().snapshot()
	if len(snap.HourBreakdowns) != 1 || len(snap.HourBreakdowns[0].Outbounds) != 1 {
		t.Fatalf("unexpected breakdowns: %+v", snap.HourBreakdowns)
	}
	got := snap.HourBreakdowns[0].Outbounds[0]
	if got.Upload != 100 || got.Download != 900 {
		t.Fatalf("internal pushToManager=false tracker should be skipped: got up=%d down=%d want 100/900",
			got.Upload, got.Download)
	}
}

func TestLoadDocumentClampsInflatedLegacyBreakdowns(t *testing.T) {
	home := t.TempDir()
	hour := int64(500000)
	seed := document{
		Version: 1,
		Hours:   []Hour{{Hour: hour, Upload: 100, Download: 900}},
		HourBreakdowns: []HourBreakdown{{
			Hour: hour,
			Outbounds: []NamedUsage{
				{Name: "DIRECT", Upload: 200, Download: 1800},
				{Name: "日本 01", Upload: 200, Download: 1800},
			},
		}},
	}
	if err := write(filepath.Join(home, FileName), seed); err != nil {
		t.Fatal(err)
	}
	doc, sanitized := loadDocument(filepath.Join(home, FileName))
	if !sanitized {
		t.Fatalf("expected inflated breakdown to be sanitized")
	}
	var sum int64
	for _, item := range doc.HourBreakdowns[0].Outbounds {
		sum += item.Upload + item.Download
	}
	if sum != 1000 {
		t.Fatalf("sanitized sum = %d, want 1000 (%+v)", sum, doc.HourBreakdowns[0].Outbounds)
	}
}
