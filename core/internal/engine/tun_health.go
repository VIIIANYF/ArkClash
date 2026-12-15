package engine

import (
	"context"
	"encoding/json"
	"errors"
	"os"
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
	// Go 的网络轮询器要求非阻塞描述符；不能为监测去修改原件的 O_NONBLOCK。
	flags, err := unix.FcntlInt(uintptr(fd), unix.F_GETFL, 0)
	if err != nil || flags&unix.O_NONBLOCK == 0 {
		return "unavailable"
	}
	source, err := unix.FcntlInt(uintptr(fd), unix.F_DUPFD_CLOEXEC, 0)
	if err != nil {
		return "unavailable"
	}
	defer unix.Close(source)
	for ctx.Err() == nil {
		before, err := p.waitReadable(ctx, source)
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

// 空闲时由 Go netpoll 等待可读事件。首次可读后立即退订，避免高吞吐下每个包都额外唤醒观察者。
func (p *tunProgress) waitReadable(ctx context.Context, fd int) (uint64, error) {
	dup, err := unix.FcntlInt(uintptr(fd), unix.F_DUPFD_CLOEXEC, 0)
	if err != nil {
		return 0, err
	}
	file := os.NewFile(uintptr(dup), "tun-watch")
	defer file.Close()
	stop := context.AfterFunc(ctx, func() { _ = file.Close() })
	defer stop()
	raw, err := file.SyscallConn()
	if err != nil {
		return 0, err
	}
	before := p.reads.Load()
	var pollErr error
	waiting := false
	err = raw.Read(func(fd uintptr) bool {
		if waiting {
			return true
		}
		waiting = true
		var ready bool
		ready, pollErr = tunReadable(int(fd))
		return ready || pollErr != nil
	})
	return before, errors.Join(err, pollErr)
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
