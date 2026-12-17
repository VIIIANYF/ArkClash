package engine

import (
	"context"
	"encoding/json"
	"sync"
	"sync/atomic"
	"time"

	"github.com/VOD-Studio/ArkClash/core/internal/ctrl"
	tun "github.com/metacubex/sing-tun"
	"golang.org/x/sys/unix"
)

// 只在有待处理数据时开一次观察窗，不用外网响应、流量大小或节点拨号结果判断本地故障。
const tunStallWindow = 8 * time.Second

type tunProgress struct {
	reads      atomic.Uint64
	firstError atomic.Pointer[time.Time]
	writeFault chan struct{}
}

type observedDevice struct {
	*tun.NativeTun
	progress *tunProgress
}

// 外部 fd 不带 VNET 头，Mips 走普通 Read/Write；gVisor 从链路端点直接读写 fd。
func (d *observedDevice) Read(p []byte) (int, error) {
	n, err := d.NativeTun.Read(p)
	if n > 0 {
		d.progress.reads.Add(1)
	}
	return n, err
}

func (d *observedDevice) Write(p []byte) (int, error) {
	n, err := d.NativeTun.Write(p)
	d.progress.written(n > 0)
	return n, err
}

func (p *tunProgress) written(ok bool) {
	first := p.firstError.Load()
	if ok {
		if first != nil {
			p.firstError.CompareAndSwap(first, nil)
		}
		return
	}
	// 相隔很久的两个孤立错误不代表连续故障。
	if first == nil || time.Since(*first) > 2*tunStallWindow {
		now := time.Now()
		p.firstError.CompareAndSwap(first, &now)
		return
	}
	if time.Since(*first) >= tunStallWindow && p.firstError.CompareAndSwap(first, nil) {
		select {
		case p.writeFault <- struct{}{}:
		default:
		}
	}
}

type watchedTun struct {
	TunHandle
	progress tunProgress
	fd       int
	cancel   context.CancelFunc
	done     chan struct{}
}

func (t *watchedTun) wrap(device tun.Tun) tun.Tun {
	return &observedDevice{NativeTun: device.(*tun.NativeTun), progress: &t.progress}
}

func (t *watchedTun) Close() error {
	if t.cancel != nil {
		t.cancel()
		<-t.done
	}
	return t.TunHandle.Close()
}

type tunFault struct {
	BootID    string `json:"bootId"`
	StartedAt int64  `json:"startedAt"`
	Reason    string `json:"reason"`
}

func (t *watchedTun) start(bootID string, startedAt int64) {
	if t.cancel != nil {
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	t.cancel = cancel
	t.done = make(chan struct{})
	go func() {
		defer close(t.done)
		t.progress.watch(ctx, t.fd, tunStallWindow, func(reason string) {
			body, _ := json.Marshal(tunFault{BootID: bootID, StartedAt: startedAt, Reason: reason})
			// 只交接故障，不等待重连。宿主处理命令时需要再次进入内核关闭旧 TUN。
			callCtx, stop := context.WithTimeout(ctx, 3*time.Second)
			defer stop()
			ctrl.Commands.Invoke(callCtx, "vpn/stalled", string(body))
		})
	}()
}

// 单独持有只用于观察的副本。绝不读取包，也不改变平台和协议栈共享的文件状态标志。
func (p *tunProgress) watch(ctx context.Context, fd int, window time.Duration, report func(string)) {
	ctx, cancel := context.WithCancel(ctx)
	readFault := make(chan string, 1)
	readerDone := make(chan struct{})
	go func() {
		defer close(readerDone)
		readFault <- p.watchReads(ctx, fd, window)
	}()
	defer func() {
		cancel()
		<-readerDone
	}()
	for {
		select {
		case <-ctx.Done():
			return
		case reason := <-readFault:
			if ctx.Err() != nil {
				return
			}
			report(reason)
			if reason != "unavailable" {
				return
			}
		case <-p.writeFault:
			if ctx.Err() == nil {
				report("write")
			}
			return
		}
	}
}

func (p *tunProgress) watchReads(ctx context.Context, fd int, window time.Duration) string {
	source, err := unix.FcntlInt(uintptr(fd), unix.F_DUPFD_CLOEXEC, 0)
	if err != nil {
		return "unavailable"
	}
	defer unix.Close(source)
	wake, err := newPollWake()
	if err != nil {
		return "unavailable"
	}
	stop := context.AfterFunc(ctx, wake.signal)
	defer func() {
		stop()
		wake.close()
	}()
	for ctx.Err() == nil {
		before, err := p.waitReadableWithWake(ctx, source, wake.r)
		if ctx.Err() != nil {
			return ""
		}
		if err != nil {
			return "unavailable"
		}
		timer := time.NewTimer(window)
		select {
		case <-ctx.Done():
			timer.Stop()
			return ""
		case <-timer.C:
		}
		if reason := p.checkBacklog(source, before); reason != "" {
			return reason
		}
	}
	return ""
}

func (p *tunProgress) checkBacklog(fd int, before uint64) string {
	if p.reads.Load() != before {
		return ""
	}
	pending, err := tunReadable(fd)
	if err != nil {
		return "unavailable"
	}
	if pending && p.reads.Load() == before {
		return "read"
	}
	return ""
}

type pollWake struct {
	mu     sync.Mutex
	r, w   int
	closed bool
}

func newPollWake() (*pollWake, error) {
	var fds [2]int
	if err := unix.Pipe(fds[:]); err != nil {
		return nil, err
	}
	unix.CloseOnExec(fds[0])
	unix.CloseOnExec(fds[1])
	if err := unix.SetNonblock(fds[1], true); err != nil {
		_ = unix.Close(fds[0])
		_ = unix.Close(fds[1])
		return nil, err
	}
	return &pollWake{r: fds[0], w: fds[1]}, nil
}

func (w *pollWake) signal() {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return
	}
	var b [1]byte
	_, _ = unix.Write(w.w, b[:])
}

func (w *pollWake) close() {
	w.mu.Lock()
	if w.closed {
		w.mu.Unlock()
		return
	}
	w.closed = true
	r, wr := w.r, w.w
	w.r, w.w = -1, -1
	w.mu.Unlock()
	_ = unix.Close(wr)
	_ = unix.Close(r)
}

// 空闲时用独立 poll 等待可读，不把 TUN 副本再挂进 Go 全局 epoll，
// 避免在鸿蒙内核上因同文件描述二次 ADD/DEL 破坏 Mips 侧 os.File 的 EPOLLET 读唤醒。
func (p *tunProgress) waitReadable(ctx context.Context, fd int) (uint64, error) {
	wake, err := newPollWake()
	if err != nil {
		return 0, err
	}
	stop := context.AfterFunc(ctx, wake.signal)
	defer func() {
		stop()
		wake.close()
	}()
	return p.waitReadableWithWake(ctx, fd, wake.r)
}

func (p *tunProgress) waitReadableWithWake(ctx context.Context, fd, wakeFD int) (uint64, error) {
	if ctx.Err() != nil {
		return 0, ctx.Err()
	}
	before := p.reads.Load()
	fds := [...]unix.PollFd{
		{Fd: int32(fd), Events: unix.POLLIN},
		{Fd: int32(wakeFD), Events: unix.POLLIN},
	}
	for {
		_, err := unix.Poll(fds[:], -1)
		if err == unix.EINTR {
			if ctx.Err() != nil {
				return before, ctx.Err()
			}
			continue
		}
		if err != nil {
			return 0, err
		}
		if fds[1].Revents != 0 {
			if ctx.Err() != nil {
				return before, ctx.Err()
			}
			return 0, unix.EBADF
		}
		if fds[0].Revents&unix.POLLNVAL != 0 {
			return 0, unix.EBADF
		}
		if fds[0].Revents&(unix.POLLIN|unix.POLLERR|unix.POLLHUP) != 0 {
			return before, nil
		}
	}
}

func tunReadable(fd int) (bool, error) {
	fds := [...]unix.PollFd{{Fd: int32(fd), Events: unix.POLLIN}}
	for {
		_, err := unix.Poll(fds[:], 0)
		if err == unix.EINTR {
			continue
		}
		if fds[0].Revents&unix.POLLNVAL != 0 {
			return false, unix.EBADF
		}
		return fds[0].Revents&(unix.POLLIN|unix.POLLERR|unix.POLLHUP) != 0, err
	}
}
