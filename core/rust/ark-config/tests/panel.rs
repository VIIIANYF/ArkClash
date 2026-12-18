use ark_config::GeneralSettings;
use ark_config::panel::{DEFAULT_PANEL_ADDRESS, resolve_panel};

#[test]
fn a_profile_cannot_enable_the_panel_or_override_without_consent() {
    let mut settings = GeneralSettings {
        controller_from_profile: true,
        ..GeneralSettings::initial()
    };
    let off = resolve_panel(&settings, ":9097", "profile");
    assert_eq!(off.port(), 0);
    assert!(off.address.is_empty() && off.secret.is_empty());
    settings.controller_secret = "local".into();
    settings.controller_from_profile = false;
    let endpoint = resolve_panel(&settings, "0.0.0.0:9097", "profile");
    assert_eq!(endpoint.address, DEFAULT_PANEL_ADDRESS);
    assert!(
        endpoint.secret == "local"
            && !endpoint.secret_from_profile
            && !endpoint.address_from_profile
    );
}

#[test]
fn invalid_address_and_secret_fall_back_independently() {
    let settings = GeneralSettings {
        controller_secret: "local".into(),
        controller_from_profile: true,
        ..GeneralSettings::initial()
    };
    for (input, expected) in [
        ("0.0.0.0:9097", "0.0.0.0:9097"),
        (":9097", ":9097"),
        (" localhost:09097 ", "localhost:9097"),
        ("[::]:9097", "[::]:9097"),
        ("[fe80::1%eth0]:9097", "[fe80::1%eth0]:9097"),
    ] {
        for bad in ["", "bad secret", "\t", "bad\n", &"a".repeat(513)] {
            let endpoint = resolve_panel(&settings, input, bad);
            assert_eq!(endpoint.address, expected);
            assert_eq!(endpoint.port(), 9097);
            assert!(
                endpoint.address_from_profile
                    && !endpoint.secret_from_profile
                    && endpoint.secret == "local"
            );
        }
    }
    for bad in [
        "",
        ":19090",
        "127.0.0.1:80",
        "127.0.0.1",
        "router.lan:9097",
        "::1:9097",
        ":65536",
        "[::1]:0",
    ] {
        let endpoint = resolve_panel(&settings, bad, "profile");
        assert_eq!(endpoint.address, DEFAULT_PANEL_ADDRESS);
        assert_eq!(endpoint.port(), 9090);
        assert!(
            !endpoint.address_from_profile
                && endpoint.secret_from_profile
                && endpoint.secret == "profile"
        );
    }
    let both = resolve_panel(&settings, "[::1]:65535", "profile");
    assert!(both.address_from_profile && both.secret_from_profile);
    assert_eq!(both.port(), 65535);
}
