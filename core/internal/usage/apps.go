package usage

import (
	"context"
	"encoding/json"
	"net"
	"net/netip"
	"time"

	"github.com/VOD-Studio/ArkClash/core/internal/ctrl"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

const (
	maxAppsPerDomain = 8
	appQueueSize     = 32
	appLookupTimeout = 750 * time.Millisecond
)

type AppUsage struct {
	Bundle   string `json:"bundle"`
	Upload   int64  `json:"upload"`
	Download int64  `json:"download"`
}

type domainAppUsage struct {
	traffic map[string]trafficPair
}

type trackerApp struct {
	bundle   string
	deadline time.Time
	pending  map[*domainAppUsage]trafficPair
}

type appLookup struct {
	flow appFlow
	app  *trackerApp
}

type appFlow struct {
	protocol C.NetWork
	local    netip.AddrPort
	remote   netip.AddrPort
}

type appEndpoint struct {
	Address string `json:"address"`
	Family  int    `json:"family"`
	Port    uint16 `json:"port"`
}

type appAttribution struct {
	queue    chan appLookup
	cancel   context.CancelFunc
	done     chan struct{}
	disabled bool // 由 session.mu 保护
}

func originalAddrPort(addr net.Addr) netip.AddrPort {
	switch raw := addr.(type) {
	case *net.TCPAddr:
		return raw.AddrPort()
	case *net.UDPAddr:
		return raw.AddrPort()
	default:
		return netip.AddrPort{}
	}
}

func endpoint(addr netip.AddrPort) appEndpoint {
	ip := addr.Addr().Unmap().WithZone("")
	family := 1
	if ip.Is6() {
		family = 2
	}
	return appEndpoint{Address: ip.String(), Family: family, Port: addr.Port()}
}

func (s *session) recordOpened(tracker statistic.Tracker) {
	if !statistic.CountsInManagerTotal(tracker) {
		return
	}
	metadata := tracker.Info().Metadata
	if metadata == nil || metadata.Type != C.TUN || (metadata.NetWork != C.TCP && metadata.NetWork != C.UDP) {
		return
	}
	// fake-ip 或嗅探后 DstIP 可能已被改写，查询发送方时必须用原始入站地址。
	local, remote := originalAddrPort(metadata.RawSrcAddr), originalAddrPort(metadata.RawDstAddr)
	if !local.IsValid() || !remote.IsValid() || local.Port() == 0 || remote.Port() == 0 || !s.mu.TryLock() {
		return
	}
	defer s.mu.Unlock()
	if s.stopped || s.attribution.disabled || len(s.attribution.queue) == cap(s.attribution.queue) {
		return
	}
	app := &trackerApp{deadline: time.Now().Add(appLookupTimeout)}
	s.attribution.queue <- appLookup{flow: appFlow{protocol: metadata.NetWork, local: local, remote: remote}, app: app}
	s.seenTrackers[tracker.ID()] = trackerState{app: app}
}

func (s *session) startAppAttribution() {
	ctx, cancel := context.WithCancel(context.Background())
	state := &appAttribution{queue: make(chan appLookup, appQueueSize), cancel: cancel, done: make(chan struct{})}
	s.attribution = state
	go func() {
		defer close(state.done)
		for ctx.Err() == nil {
			select {
			case <-ctx.Done():
				return
			case lookup := <-state.queue:
				if s.resolveApp(ctx, lookup) {
					return
				}
			}
		}
	}()
}

func (s *session) resolveApp(parent context.Context, lookup appLookup) bool {
	var result struct {
		Bundle   string `json:"bundle"`
		Disabled bool   `json:"disabled"`
	}
	ctx, cancel := context.WithDeadline(parent, lookup.app.deadline)
	defer cancel()
	if ctx.Err() == nil {
		request := struct {
			Protocol string      `json:"protocol"`
			Local    appEndpoint `json:"local"`
			Remote   appEndpoint `json:"remote"`
		}{
			Protocol: lookup.flow.protocol.String(),
			Local:    endpoint(lookup.flow.local),
			Remote:   endpoint(lookup.flow.remote),
		}
		body, _ := json.Marshal(request)
		status, reply := ctrl.Commands.Invoke(ctx, "usage/connection-app", string(body))
		if status != 200 || ctx.Err() != nil || json.Unmarshal(reply, &result) != nil {
			return s.finishAppLookup(lookup.app, "", false)
		}
	}
	return s.finishAppLookup(lookup.app, result.Bundle, result.Disabled)
}

func (s *session) finishAppLookup(app *trackerApp, bundle string, disabled bool) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.stopped {
		return true
	}
	app.deadline = time.Time{}
	if len(bundle) <= 256 {
		app.bundle = bundle
	}
	if app.bundle != "" {
		for domain, traffic := range app.pending {
			domain.add(app.bundle, traffic)
			s.breakdownRev++
			s.dirty = true
		}
	}
	app.pending = nil
	if disabled {
		s.attribution.disabled = true
		for len(s.attribution.queue) > 0 {
			queued := <-s.attribution.queue
			queued.app.deadline = time.Time{}
			queued.app.pending = nil
		}
	}
	return disabled
}

func (acc *breakdownAccumulator) recordApp(domain string, app *trackerApp, traffic trafficPair) {
	if app.bundle == "" && app.deadline.IsZero() {
		return
	}
	group := acc.apps[domain]
	if group == nil {
		if len(acc.apps) == maxHourDomains {
			weakest := domain
			bytes := acc.domains[domain].upload + acc.domains[domain].download
			for name := range acc.apps {
				total := acc.domains[name].upload + acc.domains[name].download
				if total < bytes || (total == bytes && name > weakest) {
					weakest, bytes = name, total
				}
			}
			if weakest == domain {
				return
			}
			delete(acc.apps, weakest)
		}
		if acc.apps == nil {
			acc.apps = make(map[string]*domainAppUsage)
		}
		group = &domainAppUsage{}
		acc.apps[domain] = group
	}
	if app.bundle != "" {
		group.add(app.bundle, traffic)
		return
	}
	// 查询期间已经结算的短连接流量，等结果回来再记到对应小时。
	if app.pending == nil {
		app.pending = make(map[*domainAppUsage]trafficPair)
	}
	previous := app.pending[group]
	app.pending[group] = trafficPair{upload: previous.upload + traffic.upload, download: previous.download + traffic.download}
}

func (group *domainAppUsage) add(bundle string, traffic trafficPair) {
	if group.traffic == nil {
		group.traffic = make(map[string]trafficPair)
	}
	previous := group.traffic[bundle]
	group.traffic[bundle] = trafficPair{upload: previous.upload + traffic.upload, download: previous.download + traffic.download}
	if len(group.traffic) > 2*maxAppsPerDomain {
		trimTrafficMap(group.traffic, maxAppsPerDomain)
	}
}

func (group *domainAppUsage) top() []AppUsage {
	if group == nil {
		return nil
	}
	named := topNamedUsage(group.traffic, maxAppsPerDomain)
	if len(named) == 0 {
		return nil
	}
	result := make([]AppUsage, len(named))
	for i, item := range named {
		result[i] = AppUsage{Bundle: item.Name, Upload: item.Upload, Download: item.Download}
	}
	return result
}

func (acc *breakdownAccumulator) loadApps(domains []NamedUsage) {
	for _, domain := range domains {
		if domain.Name == "" || domain.Upload < 0 || domain.Download < 0 || len(domain.Apps) == 0 {
			continue
		}
		for _, app := range domain.Apps {
			if app.Bundle != "" && len(app.Bundle) <= 256 && app.Upload >= 0 && app.Download >= 0 {
				acc.recordApp(domain.Name, &trackerApp{bundle: app.Bundle}, trafficPair{upload: app.Upload, download: app.Download})
			}
		}
	}
}

func (s *session) populateDomainAppsLocked(domains []NamedUsage, startHour, endHour int64) {
	if len(domains) == 0 {
		return
	}
	indices := make(map[string]int, len(domains))
	for i := range domains {
		indices[domains[i].Name] = i
	}
	totals := make([]domainAppUsage, len(domains))
	for hour, bucket := range s.hourBreakdowns {
		if hour < startHour || hour >= endHour {
			continue
		}
		for domain, group := range bucket.apps {
			i, wanted := indices[domain]
			if !wanted || len(group.traffic) == 0 {
				continue
			}
			if totals[i].traffic == nil {
				totals[i].traffic = make(map[string]trafficPair)
			}
			mergeTrafficMap(totals[i].traffic, group.traffic)
		}
	}
	for i := range domains {
		domains[i].Apps = totals[i].top()
	}
}
