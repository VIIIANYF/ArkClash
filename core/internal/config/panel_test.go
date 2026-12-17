package config

import (
	"testing"

	"github.com/VOD-Studio/ArkClash/core/internal/geo"
	mihomoConfig "github.com/metacubex/mihomo/config"
)

func TestResolvePanel(t *testing.T) {
	on := GeneralSettings{ControllerSecret: "app-secret"}
	fromProfile := GeneralSettings{ControllerSecret: "app-secret", ControllerFromProfile: true}
	appDefault := PanelEndpoint{Address: DefaultPanelAddress, Secret: "app-secret"}
	cases := []struct {
		name     string
		settings GeneralSettings
		address  string
		secret   string
		want     PanelEndpoint
	}{
		{name: "switch off ignores profile", settings: GeneralSettings{ControllerFromProfile: true},
			address: "0.0.0.0:9097", secret: "profile-secret"},
		{name: "reading off keeps app settings", settings: on, address: "0.0.0.0:9097", secret: "profile-secret",
			want: appDefault},
		{name: "profile address and secret", settings: fromProfile, address: "0.0.0.0:9097", secret: "profile-secret",
			want: PanelEndpoint{Address: "0.0.0.0:9097", Secret: "profile-secret", AddressFromProfile: true, SecretFromProfile: true}},
		{name: "empty profile secret keeps app secret", settings: fromProfile, address: ":9097",
			want: PanelEndpoint{Address: ":9097", Secret: "app-secret", AddressFromProfile: true}},
		{name: "profile secret without address", settings: fromProfile, secret: "profile-secret",
			want: PanelEndpoint{Address: DefaultPanelAddress, Secret: "profile-secret", SecretFromProfile: true}},
		{name: "ipv6 wildcard", settings: fromProfile, address: "[::]:9097",
			want: PanelEndpoint{Address: "[::]:9097", Secret: "app-secret", AddressFromProfile: true}},
		{name: "localhost", settings: fromProfile, address: " localhost:9097 ",
			want: PanelEndpoint{Address: "localhost:9097", Secret: "app-secret", AddressFromProfile: true}},
		{name: "internal controller port", settings: fromProfile, address: "127.0.0.1:19090", want: appDefault},
		{name: "privileged port", settings: fromProfile, address: "0.0.0.0:80", want: appDefault},
		{name: "hostname", settings: fromProfile, address: "router.lan:9097", want: appDefault},
		{name: "missing port", settings: fromProfile, address: "127.0.0.1", want: appDefault},
		{name: "secret with space", settings: fromProfile, secret: "bad secret", want: appDefault},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := ResolvePanel(tc.settings, tc.address, tc.secret); got != tc.want {
				t.Fatalf("ResolvePanel() = %+v, want %+v", got, tc.want)
			}
		})
	}
}

func TestComposeRawConfigReservesProfilePanelPort(t *testing.T) {
	compose := func(fromProfile bool) *mihomoConfig.RawConfig {
		raw := mihomoConfig.DefaultRawConfig()
		raw.ExternalController = "0.0.0.0:9097"
		raw.Secret = "profile-secret"
		raw.MixedPort = 9097
		raw.Port = PanelPort
		ApplyOverrides(raw, StartOptions{
			HomeDir: t.TempDir(), Profile: "p1", Controller: "127.0.0.1:19090", Secret: "internal",
			General: GeneralSettings{ControllerSecret: "app-secret", ControllerFromProfile: fromProfile},
			Geo:     geo.DefaultSettings(),
		})
		return raw
	}
	raw := compose(true)
	if raw.MixedPort != 0 || raw.Port != PanelPort {
		t.Fatalf("profile panel port not reserved: mixed=%d port=%d", raw.MixedPort, raw.Port)
	}
	if raw.ExternalController != "127.0.0.1:19090" || raw.Secret != "internal" {
		t.Fatalf("internal controller was replaced: %q", raw.ExternalController)
	}
	if raw := compose(false); raw.MixedPort != 9097 || raw.Port != 0 {
		t.Fatalf("default panel port not reserved: mixed=%d port=%d", raw.MixedPort, raw.Port)
	}
}
