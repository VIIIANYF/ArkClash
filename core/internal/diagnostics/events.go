package diagnostics

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime/debug"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/metacubex/mihomo/log"
)

// 落盘事件日志（ADR-0047）：内核把生命周期节点与启动、热切换期间的告警追加到 filesDir/logs/core.jsonl。
// controller 就绪前、内核卡住或进程被杀后，界面仍能从文件里看到停在哪一步。
// 行格式与 entry/src/main/ets/shared/EventLog.ets 一致，两边一起改。
const (
	// 写满后整份改名为 .1，最多占 2 × 64 KiB。
	eventFileLimit = 64 * 1024
	// 一次启动或热切换最多转录的告警条数，配置有大量坏节点时不刷满文件。
	eventWindowLimit = 32
	eventValueLimit  = 120
	eventSource      = "core"
	// Go 运行时把未处理的 panic 与 fatal error 另写一份到这里；界面读运行事件时直接解析，不等内核下次启动。
	crashFileName = "core-crash.txt"
	// 下次启动时把有内容的崩溃原文归档为 core-crash-<毫秒>.txt，只留最近几份，每份截到上限。
	crashArchiveLimit = 3
	crashArchiveBytes = 256 * 1024
	// 调试包可用 hdc file send -b 放入的一次性标记，正式包用户写不进沙箱；内容为 panic 或 abort。
	crashTestMarker = "debug-crash"
	crashTestDelay  = 3 * time.Second
)

type EventFields struct {
	Duration time.Duration
	Message  string
	// 取值只允许 string、bool 和整数；字符串会脱敏截断。
	Values map[string]any
}

type eventLine struct {
	Time    int64          `json:"t"`
	Source  string         `json:"src"`
	Level   string         `json:"lv"`
	Event   string         `json:"ev"`
	Run     string         `json:"run,omitempty"`
	PID     int            `json:"pid,omitempty"`
	Elapsed *int64         `json:"ms,omitempty"`
	Message string         `json:"msg,omitempty"`
	Values  map[string]any `json:"kv,omitempty"`
}

// EventLog 只承载低频事件；所有方法并发安全、失败静默，不向调用方返回错误。
type EventLog struct {
	mu      sync.Mutex
	homeDir string
	run     string
	pid     int
	file    *os.File
	size    int64
	// 仅宿主测试替换，避免真的结束测试进程。
	crash      func(mode string)
	crashDelay time.Duration
}

func NewEventLog() *EventLog {
	return &EventLog{pid: os.Getpid(), crash: crashForTest, crashDelay: crashTestDelay}
}

// Bind 指定沙箱目录与本次启动的关联号；目录变化时换文件，并在新目录挂上崩溃输出。
func (l *EventLog) Bind(homeDir, run string, build *CrashHostBuild) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.run = cleanLogField(run, 32)
	if homeDir == l.homeDir {
		return
	}
	l.closeLocked()
	l.homeDir = homeDir
	if homeDir == "" {
		return
	}
	l.armCrashOutputLocked(build)
	l.armCrashTestLocked()
}

// 崩溃输出是进程级设置，SetCrashOutput 会复制描述符，这里打开后即可关闭。
func (l *EventLog) armCrashOutputLocked(build *CrashHostBuild) {
	dir := filepath.Join(l.homeDir, "logs")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return
	}
	path := filepath.Join(dir, crashFileName)
	if info, err := os.Stat(path); err == nil && info.Size() > 0 {
		archived := filepath.Join(dir, fmt.Sprintf("core-crash-%d.txt", info.ModTime().UnixMilli()))
		if archiveCrashOutput(path, archived) {
			_ = os.Rename(crashHostPath(path), crashHostPath(archived))
			pruneCrashArchives(dir)
		}
	}
	// 当前报告可能刚被归档，先退休旧宿主身份再重开文件。
	_ = os.Remove(crashHostPath(path))
	file, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return
	}
	if err := debug.SetCrashOutput(file, debug.CrashOptions{}); err == nil && build != nil {
		storeCrashHost(path, l.pid, *build)
	}
	_ = file.Close()
}

func archiveCrashOutput(from, to string) bool {
	source, err := os.Open(from)
	if err != nil {
		return false
	}
	data, err := io.ReadAll(io.LimitReader(source, crashArchiveBytes))
	_ = source.Close()
	return err == nil && writeCrashFile(to, data) == nil
}

func pruneCrashArchives(dir string) {
	matches, err := filepath.Glob(filepath.Join(dir, "core-crash-*.txt"))
	if err != nil || len(matches) <= crashArchiveLimit {
		return
	}
	// 文件名里是毫秒时间戳，位数相同时按字典序即按时间排序。
	sort.Strings(matches)
	for _, old := range matches[:len(matches)-crashArchiveLimit] {
		_ = os.Remove(old)
		_ = os.Remove(crashHostPath(old))
	}
}

// 标记只触发一次：先删再触发，避免每次启动都崩溃。
func (l *EventLog) armCrashTestLocked() {
	marker := filepath.Join(l.homeDir, crashTestMarker)
	data, err := os.ReadFile(marker)
	if err != nil {
		return
	}
	if os.Remove(marker) != nil {
		return
	}
	mode := strings.TrimSpace(string(data))
	if mode != "abort" {
		mode = "panic"
	}
	crash, delay := l.crash, l.crashDelay
	go func() {
		time.Sleep(delay)
		crash(mode)
	}()
	l.recordLocked("warning", "core_crash_test", EventFields{Values: map[string]any{"mode": mode}})
}

// panic 走 Go 运行时：原文进崩溃输出文件，随后 abort 留下系统崩溃记录。
// abort 直接发 SIGABRT：c-shared 下 Go 不接管它，模拟 C/NAPI 层崩溃，只有系统崩溃事件能看到。
func crashForTest(mode string) {
	if mode == "abort" {
		_ = syscall.Kill(os.Getpid(), syscall.SIGABRT)
		return
	}
	panic("arkclash crash test")
}

func (l *EventLog) Record(level, event string, fields EventFields) {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.recordLocked(level, event, fields)
}

func (l *EventLog) recordLocked(level, event string, fields EventFields) {
	line := eventLine{
		Time:   time.Now().UnixMilli(),
		Source: eventSource,
		Level:  level,
		Event:  event,
		PID:    l.pid,
	}
	if fields.Duration > 0 {
		ms := fields.Duration.Milliseconds()
		line.Elapsed = &ms
	}
	l.writeLocked(line, fields)
}

func (l *EventLog) writeLocked(line eventLine, fields EventFields) {
	if l.homeDir == "" {
		return
	}
	line.Run = l.run
	line.Message = l.sanitizeLocked(fields.Message, 256)
	if len(fields.Values) > 0 {
		line.Values = make(map[string]any, len(fields.Values))
		for key, value := range fields.Values {
			switch v := value.(type) {
			case string:
				line.Values[key] = l.sanitizeLocked(v, eventValueLimit)
			case bool, int, int64, uint64:
				line.Values[key] = v
			}
		}
	}
	data, err := json.Marshal(line)
	if err != nil {
		return
	}
	l.appendLocked(append(data, '\n'))
}

// 文件里存原文，只遮凭据并把沙箱路径缩成 ~；链接、IP 等是否抹掉由界面按「脱敏」开关在显示和导出时处理。
func (l *EventLog) sanitizeLocked(raw string, limit int) string {
	return SanitizeEventField(raw, l.homeDir, limit)
}

func (l *EventLog) appendLocked(data []byte) {
	path := filepath.Join(l.homeDir, "logs", eventSource+".jsonl")
	if l.file == nil {
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			return
		}
		file, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
		if err != nil {
			return
		}
		info, err := file.Stat()
		if err != nil {
			_ = file.Close()
			return
		}
		l.file = file
		l.size = info.Size()
	}
	n, err := l.file.Write(data)
	l.size += int64(n)
	if err != nil {
		l.closeLocked()
		return
	}
	if l.size >= eventFileLimit {
		l.closeLocked()
		_ = os.Rename(path, path+".1")
	}
}

func (l *EventLog) closeLocked() {
	if l.file != nil {
		_ = l.file.Close()
		l.file = nil
	}
	l.size = 0
}

// CaptureWarnings 在启动或热切换期间订阅 mihomo 日志，把告警和错误按内核日志的脱敏格式记为 event。
// 返回的函数结束订阅并等转录协程退出；不能在持有 l.mu 时调用。
func (l *EventLog) CaptureWarnings(event string) func() {
	sub := log.Subscribe()
	done := make(chan struct{})
	go func() {
		defer close(done)
		count := 0
		// 订阅方的缓冲写满会阻塞 mihomo 的日志分发，必须一直读到通道关闭。
		for item := range sub {
			if item.LogLevel < log.WARNING || count >= eventWindowLimit {
				continue
			}
			count++
			text := describeLog(item, logPolicy{})
			message := text.Message
			if text.Detail != "" && !strings.Contains(message, text.Detail) {
				message += ": " + text.Detail
			}
			l.Record(item.Type(), event, EventFields{Message: message})
		}
	}()
	return func() {
		log.UnSubscribe(sub)
		<-done
	}
}
