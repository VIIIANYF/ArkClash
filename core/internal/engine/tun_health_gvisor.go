//go:build with_gvisor

package engine

import (
	"github.com/metacubex/gvisor/pkg/tcpip"
	"github.com/metacubex/gvisor/pkg/tcpip/stack"
)

type observedEndpoint struct {
	stack.LinkEndpoint
	progress *tunProgress
}

func (d *observedDevice) NewEndpoint() (stack.LinkEndpoint, stack.NICOptions, error) {
	endpoint, options, err := d.NativeTun.NewEndpoint()
	if err != nil {
		return nil, options, err
	}
	return &observedEndpoint{LinkEndpoint: endpoint, progress: d.progress}, options, nil
}

func (d *observedDevice) WritePacket(packet *stack.PacketBuffer) (int, error) {
	n, err := d.NativeTun.WritePacket(packet)
	d.progress.written(n > 0)
	return n, err
}

func (e *observedEndpoint) WritePackets(packets stack.PacketBufferList) (int, tcpip.Error) {
	n, err := e.LinkEndpoint.WritePackets(packets)
	if n > 0 || err != nil {
		e.progress.written(n > 0)
	}
	return n, err
}

func (e *observedEndpoint) Attach(dispatcher stack.NetworkDispatcher) {
	if dispatcher == nil {
		e.LinkEndpoint.Attach(nil)
		return
	}
	e.LinkEndpoint.Attach(&observedDispatcher{NetworkDispatcher: dispatcher, progress: e.progress})
}

type observedDispatcher struct {
	stack.NetworkDispatcher
	progress *tunProgress
}

func (d *observedDispatcher) DeliverNetworkPacket(protocol tcpip.NetworkProtocolNumber, packet *stack.PacketBuffer) {
	d.progress.reads.Add(1)
	d.NetworkDispatcher.DeliverNetworkPacket(protocol, packet)
}
