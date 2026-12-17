package engine

import (
	"context"
	"encoding/json"
	"os"
	"testing"
	"testing/synctest"
	"time"

	"github.com/VOD-Studio/ArkClash/core/internal/ctrl"
	"golang.org/x/sys/unix"
)

func tunSocketPair(t *testing.T) (int, int) {
	t.Helper()
	fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		unix.Close(fds[0])
		unix.Close(fds[1])
	})
	if err = unix.SetNonblock(fds[0], true); err != nil {
		t.Fatal(err)
	}
	return fds[0], fds[1]
}

func TestTunHealthPendingInputNotConsumed(t *testing.T) {
	fd, peer := tunSocketPair(t)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	var p tunProgress
	fault := make(chan string, 1)
	go p.watch(ctx, fd, 10*time.Millisecond, func(reason string) { fault <- reason })
	select {
	case reason := <-fault:
		t.Fatalf("idle fault: %q", reason)
	case <-time.After(30 * time.Millisecond):
	}
	if _, err := unix.Write(peer, []byte("queued")); err != nil {
		t.Fatal(err)
	}
	select {
	case reason := <-fault:
		if reason != "read" {
			t.Fatalf("queued input: %q", reason)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("stalled reader was not detected")
	}
	var buf [16]byte
	if n, err := unix.Read(fd, buf[:]); err != nil || string(buf[:n]) != "queued" {
		t.Fatalf("watcher interfered with the original fd: n=%d err=%v", n, err)
	}
}

func TestTunHealthReadProgressAndIdleCancellation(t *testing.T) {
	fd, peer := tunSocketPair(t)
	var p tunProgress
	if _, err := unix.Write(peer, []byte{1}); err != nil {
		t.Fatal(err)
	}
	before, err := p.waitReadable(t.Context(), fd)
	if err != nil {
		t.Fatal(err)
	}
	var b [1]byte
	if n, err := unix.Read(fd, b[:]); n != 1 || err != nil {
		t.Fatalf("read %d: %v", n, err)
	}
	p.reads.Add(1)
	if _, err := unix.Write(peer, []byte{2}); err != nil {
		t.Fatal(err)
	}
	if reason := p.checkBacklog(fd, before); reason != "" {
		t.Fatalf("busy reader reported as stalled: %q", reason)
	}
	if _, err := unix.Read(fd, b[:]); err != nil {
		t.Fatal(err)
	}
	if reason := p.checkBacklog(fd, p.reads.Load()); reason != "" {
		t.Fatalf("empty queue reported as stalled: %q", reason)
	}
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan string, 1)
	go func() { done <- p.watchReads(ctx, fd, time.Hour) }()
	cancel()
	select {
	case reason := <-done:
		if reason != "" {
			t.Fatalf("normal shutdown reported as %q", reason)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("reader did not stop")
	}
}

func TestTunHealthWriteFailureRequiresPersistentErrors(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		p := tunProgress{writeFault: make(chan struct{}, 1)}
		p.written(false)
		time.Sleep(time.Hour)
		p.written(false)
		p.written(true)
		time.Sleep(tunStallWindow)
		p.written(false)
		time.Sleep(tunStallWindow - time.Millisecond)
		p.written(false)
		select {
		case <-p.writeFault:
			t.Fatal("isolated or recovered errors triggered a restart")
		default:
		}
		time.Sleep(time.Millisecond)
		p.written(false)
		select {
		case <-p.writeFault:
		default:
			t.Fatal("repeated failures never triggered a restart")
		}
	})
}

func TestTunHealthReportsSessionAndCloseCancelsCommand(t *testing.T) {
	fd, _ := tunSocketPair(t)
	watch := &watchedTun{fd: fd, TunHandle: &stubTunHandle{}}
	watch.progress.writeFault = make(chan struct{}, 1)
	reports := make(chan tunFault, 1)
	ctrl.SetCommandDispatcher(func(id int64, name, body string) {
		var fault tunFault
		if name != "vpn/stalled" || json.Unmarshal([]byte(body), &fault) != nil {
			t.Errorf("unexpected command %q: %s", name, body)
		}
		reports <- fault
	})
	defer ctrl.SetCommandDispatcher(nil)
	watch.start("boot.test", 42)
	watch.progress.writeFault <- struct{}{}
	select {
	case got := <-reports:
		if got != (tunFault{BootID: "boot.test", StartedAt: 42, Reason: "write"}) {
			t.Fatalf("wrong fault: %+v", got)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("missing fault command")
	}
	closed := make(chan error, 1)
	go func() { closed <- watch.Close() }()
	select {
	case err := <-closed:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(time.Second):
		t.Fatal("detach waited for the host command reply")
	}
}

func TestTunHealthConcurrentOSFileReaderAndStallDetection(t *testing.T) {
	fd, peer := tunSocketPair(t)
	dup, err := unix.FcntlInt(uintptr(fd), unix.F_DUPFD_CLOEXEC, 0)
	if err != nil {
		t.Fatal(err)
	}
	reader := os.NewFile(uintptr(dup), "tun-reader")
	defer reader.Close()

	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	var p tunProgress
	fault := make(chan string, 1)
	go p.watch(ctx, fd, 25*time.Millisecond, func(reason string) { fault <- reason })

	got := make(chan byte, 4)
	pause := make(chan struct{})
	readerDone := make(chan struct{})
	go func() {
		defer close(readerDone)
		var buf [8]byte
		for {
			select {
			case <-pause:
				return
			default:
			}
			n, readErr := reader.Read(buf[:])
			if n > 0 {
				p.reads.Add(1)
				got <- buf[0]
			}
			if readErr != nil {
				return
			}
		}
	}()
	defer func() {
		_ = reader.Close()
		<-readerDone
	}()

	for i := byte(1); i <= 3; i++ {
		if _, err := unix.Write(peer, []byte{i}); err != nil {
			t.Fatal(err)
		}
		select {
		case b := <-got:
			if b != i {
				t.Fatalf("read byte %d, want %d", b, i)
			}
		case <-time.After(time.Second):
			t.Fatalf("os.File reader missed packet %d", i)
		}
		select {
		case reason := <-fault:
			t.Fatalf("active os.File reader reported stalled on round %d: %q", i, reason)
		case <-time.After(35 * time.Millisecond):
		}
	}

	close(pause)
	if _, err := unix.Write(peer, []byte{4}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-got:
	case <-time.After(time.Second):
		t.Fatal("reader did not consume wake packet before pausing")
	}
	<-readerDone

	if _, err := unix.Write(peer, []byte{5}); err != nil {
		t.Fatal(err)
	}
	select {
	case reason := <-fault:
		if reason != "read" {
			t.Fatalf("stalled os.File reader reported %q", reason)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("stalled os.File reader was not detected")
	}
}

func BenchmarkTunHealthProgress(b *testing.B) {
	var p tunProgress
	b.ReportAllocs()
	for b.Loop() {
		p.reads.Add(1)
		p.written(true)
	}
}
