//go:build with_gvisor

package engine

import (
	"testing"

	"github.com/metacubex/gvisor/pkg/tcpip"
	"github.com/metacubex/gvisor/pkg/tcpip/link/channel"
	"github.com/metacubex/gvisor/pkg/tcpip/stack"
)

type testTunDispatcher struct {
	stack.NetworkDispatcher
	received *stack.PacketBuffer
}

func (d *testTunDispatcher) DeliverNetworkPacket(_ tcpip.NetworkProtocolNumber, pkt *stack.PacketBuffer) {
	d.received = pkt
}

func TestTunHealthGVisorPacketDelivery(t *testing.T) {
	link := channel.New(1, 1500, "")
	defer link.Close()
	p := &tunProgress{}
	endpoint := &observedEndpoint{LinkEndpoint: link, progress: p}
	dispatcher := &testTunDispatcher{}
	endpoint.Attach(dispatcher)
	packet := stack.NewPacketBuffer(stack.PacketBufferOptions{})
	defer packet.DecRef()
	link.InjectInbound(0x800, packet)
	if dispatcher.received != packet || p.reads.Load() == 0 {
		t.Fatal("packet did not reach the network stack or was not counted")
	}
	p.written(false)
	var packets stack.PacketBufferList
	packets.PushBack(packet)
	if n, err := endpoint.WritePackets(packets); err != nil || n != 1 {
		t.Fatalf("forward packet: %d %v", n, err)
	}
	out := link.Read()
	if out == nil {
		t.Fatal("packet not forwarded")
	}
	out.DecRef()
	if p.firstError.Load() != nil {
		t.Fatal("successful link write did not clear previous failure")
	}
	endpoint.Attach(nil)
	if link.IsAttached() {
		t.Fatal("watcher kept endpoint attached")
	}
}
