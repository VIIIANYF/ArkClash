package config

import (
	"net"
	"net/netip"
	"strconv"
	"strings"
)

// internalControllerPort 是界面与内核通信的内部控制器端口，外部控制器不能占用。
const internalControllerPort = 19090

// DefaultPanelAddress 是外部控制器不从配置读取地址时的监听地址，端口与 PanelPort 一致；界面同名常量与它保持一致。
const DefaultPanelAddress = "127.0.0.1:9090"

// PanelEndpoint 是外部控制器实际采用的监听地址与密钥，地址为空表示不开放。
type PanelEndpoint struct {
	Address            string
	Secret             string
	AddressFromProfile bool
	SecretFromProfile  bool
}

// Port 返回监听端口；不开放或地址无法解析时为 0。
func (p PanelEndpoint) Port() int {
	if p.Address == "" {
		return 0
	}
	_, text, err := net.SplitHostPort(p.Address)
	if err != nil {
		return 0
	}
	port, err := strconv.Atoi(text)
	if err != nil {
		return 0
	}
	return port
}

// ResolvePanel 决定外部控制器的监听地址与密钥（ADR-0056）。只有软件开关能打开面板，配置不能自行开放；
// 开启「从配置读取」后，配置里可用的 external-controller 和非空 secret 各自优先，
// 缺失或不可用的一项沿用软件设置，所以面板始终带密钥。
func ResolvePanel(s GeneralSettings, profileAddress, profileSecret string) PanelEndpoint {
	if s.ControllerSecret == "" {
		return PanelEndpoint{}
	}
	endpoint := PanelEndpoint{Address: DefaultPanelAddress, Secret: s.ControllerSecret}
	if !s.ControllerFromProfile {
		return endpoint
	}
	if address, ok := profilePanelAddress(profileAddress); ok {
		endpoint.Address, endpoint.AddressFromProfile = address, true
	}
	if validPanelSecret(profileSecret) {
		endpoint.Secret, endpoint.SecretFromProfile = profileSecret, true
	}
	return endpoint
}

// profilePanelAddress 只接受 IP、localhost 或留空主机（监听全部网卡）加非特权端口，并避开内部控制器端口。
func profilePanelAddress(raw string) (string, bool) {
	host, text, err := net.SplitHostPort(strings.TrimSpace(raw))
	if err != nil {
		return "", false
	}
	port, err := strconv.Atoi(text)
	if err != nil || port < 1024 || port > 65535 || port == internalControllerPort {
		return "", false
	}
	if host != "" && host != "localhost" {
		if _, err := netip.ParseAddr(host); err != nil {
			return "", false
		}
	}
	return net.JoinHostPort(host, strconv.Itoa(port)), true
}

func validPanelSecret(secret string) bool {
	return secret != "" && validGeneralText(secret, 512) && !strings.ContainsAny(secret, " \t")
}
