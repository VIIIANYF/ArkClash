use ark_proxylink::{decode, encode};
use base64::{
    Engine,
    engine::general_purpose::{STANDARD, STANDARD_NO_PAD, URL_SAFE_NO_PAD},
};
use percent_encoding::{NON_ALPHANUMERIC, utf8_percent_encode};
use serde_json::{Value, json};

fn one(input: &str) -> Value {
    let mut result = decode(input);
    assert_eq!(result.len(), 1);
    result.pop().unwrap()
}

fn round_trip(input: Value) -> Value {
    let links = encode(std::slice::from_ref(&input));
    assert!(!links[0].is_empty());
    let decoded = one(&links[0]);
    assert_eq!(input["type"], decoded["type"]);
    assert_eq!(input["server"], decoded["server"]);
    decoded
}

#[test]
fn sip002_plain_encoded_and_legacy_forms() {
    let node = json!({"name":"本地 演示", "type":"ss", "server":"192.0.2.50", "port":443, "cipher":"aes-128-gcm", "password":"synthetic@password/+:#?", "udp-over-tcp":true});
    let links = encode(&[node, json!({"name":"直连", "type":"direct"})]);
    assert_eq!(links.len(), 2);
    assert!(
        links[0]
            == "ss://aes-128-gcm:synthetic%40password%2F+%3A%23%3F@192.0.2.50:443?uot=1#%E6%9C%AC%E5%9C%B0%20%E6%BC%94%E7%A4%BA"
    );
    assert!(links[1].is_empty());
    let ss = one(&links[0]);
    assert_eq!(ss["name"], "本地 演示");
    assert!(ss["password"] == "synthetic@password/+:#?");
    assert_eq!(ss["udp-over-tcp"], true);
    let credentials = "aes-128-gcm:abc:def";
    for uri in [
        format!(
            "ss://{}@example.com:80#test",
            URL_SAFE_NO_PAD.encode(credentials)
        ),
        format!("ss://{}@example.com:80#test", STANDARD.encode(credentials)),
        format!(
            "ss://{}#test",
            STANDARD_NO_PAD.encode(format!("{credentials}@example.com:80"))
        ),
    ] {
        let decoded = one(&uri);
        assert!(decoded["password"] == "abc:def");
        assert_eq!(decoded["cipher"], "aes-128-gcm");
        assert_eq!(decoded["name"], "test");
        assert_eq!(decoded["port"], "80");
    }
    let list = format!("{}\nsocks5://192.0.2.51:1080#example", links[0]);
    let items = decode(&STANDARD.encode(list));
    assert_eq!(items.len(), 2);
    assert_eq!(items[1]["type"], "socks5");
}

#[test]
fn shadowsocks_plugins_and_ssr_parameters() {
    for (plugin, opts) in [
        ("obfs", json!({"mode":"http", "host":"cdn.test"})),
        (
            "v2ray-plugin",
            json!({"mode":"websocket", "host":"cdn.test", "path":"/ws", "tls":true}),
        ),
    ] {
        let decoded = round_trip(
            json!({"type":"ss", "server":"2001:db8::2", "port":90, "cipher":"none", "password":"x", "plugin":plugin, "plugin-opts":opts}),
        );
        assert_eq!(decoded["plugin"], plugin);
        assert_eq!(decoded["plugin-opts"], opts);
    }
    let ssr = json!({"type":"ssr", "name":"节点 A", "server":"example.org", "port":"443", "cipher":"aes-128-ctr", "password":"a:b+", "protocol":"auth_sha1_v4", "obfs":"tls1.2_ticket_auth", "obfs-param":"cdn.test", "protocol-param":"123:x", "udp":true});
    assert!(round_trip(ssr.clone()) == ssr);
}

#[test]
fn http_upgrade_preserves_ws_path_header_and_fast_open() {
    for (kind, aid, fast) in [
        ("vless", 0, false),
        ("vless", 0, true),
        ("vmess", 0, true),
        ("vmess", 4, true),
        ("trojan", 0, false),
    ] {
        let path = "/upgrade?token=fixture";
        let mut ws =
            json!({"path":path, "v2ray-http-upgrade":true, "v2ray-http-upgrade-fast-open":fast});
        if kind != "trojan" {
            ws["headers"] = json!({"Host":"cdn.example.com"});
        }
        let decoded = round_trip(
            json!({"name":"fixture", "type":kind, "server":"192.0.2.50", "port":443, "tls":true, "uuid":"33333333-3333-4333-8333-333333333333", "alterId":aid, "password":"fixture", "network":"ws", "ws-opts":ws}),
        );
        assert_eq!(decoded["network"], "ws");
        let opts = &decoded["ws-opts"];
        assert_eq!(opts["v2ray-http-upgrade"], true);
        assert_eq!(
            opts["v2ray-http-upgrade-fast-open"]
                .as_bool()
                .unwrap_or(false),
            fast
        );
        assert_eq!(opts["path"], path);
        assert_eq!(opts["headers"]["Host"], ws["headers"]["Host"]);
        assert!(opts.get("max-early-data").is_none());
    }
}

#[test]
fn xray_security_packet_encoding_and_transports() {
    let mut vless = json!({"type":"vless", "server":"2001:db8::20", "port":443, "uuid":"id", "flow":"XTLS-RPRX-VISION", "encryption":"none", "tls":true, "servername":"cdn.test", "packet-addr":true, "client-fingerprint":"firefox", "fingerprint":"hash", "alpn":["h2", "http/1.1"], "reality-opts":{"public-key":"key", "short-id":"ab", "support-x25519mlkem768":false}});
    let decoded = round_trip(vless.clone());
    assert_eq!(decoded["flow"], "xtls-rprx-vision");
    assert_eq!(decoded["network"], "tcp");
    assert!(decoded.get("xudp").is_none());
    for key in [
        "packet-addr",
        "reality-opts",
        "encryption",
        "tls",
        "servername",
        "client-fingerprint",
        "fingerprint",
        "alpn",
    ] {
        assert_eq!(decoded[key], vless[key]);
    }
    for (network, opts) in [
        (
            "ws",
            json!({"path":"/test?a=1&b=2", "headers":{"Host":"cdn.test"}, "max-early-data":2048, "early-data-header-name":"X-ED"}),
        ),
        (
            "http",
            json!({"path":["/edge"], "method":"POST", "headers":{"Host":["cdn.test"]}}),
        ),
        ("h2", json!({"path":"/grpc", "host":["cdn.test"]})),
        ("grpc", json!({"grpc-service-name":"svc"})),
        (
            "xhttp",
            json!({"path":"/up", "host":"cdn.test", "mode":"packet-up"}),
        ),
    ] {
        let key = format!("{network}-opts");
        vless["network"] = network.into();
        vless[&key] = opts.clone();
        let mut decoded = round_trip(vless.clone());
        assert_eq!(decoded["network"], network);
        if network == "ws" {
            let headers = decoded[&key]["headers"].as_object_mut().unwrap();
            assert!(headers.remove("User-Agent").is_some());
        }
        assert_eq!(decoded[&key], opts);
    }
    let remote = STANDARD_NO_PAD.encode("example.com:443");
    let node = one(&format!(
        "vless://id@{remote}?security=reality&pbk=test&support-x25519mlkem768=unknown"
    ));
    assert_eq!(node["server"], "example.com");
    assert_eq!(node["client-fingerprint"], "chrome");
    assert_eq!(node["xudp"], true);
    assert!(node["reality-opts"].get("support-x25519mlkem768").is_none());
}

#[test]
fn xhttp_maps_extra_with_independent_download_settings() {
    let extra = json!({"headers":{"X-Test":"ok"}, "noGRPCHeader":true, "xPaddingObfsMode":false,
        "sessionIDPlacement":"header", "sessionPlacement":"path", "sessionIDLength":8, "uplinkChunkSize":33,
        "xmux":{"maxConcurrency":"1-3", "maxConnections":2, "hKeepAlivePeriod":7},
        "downloadSettings":{"address":"down.test", "port":443, "security":"reality",
        "tlsSettings":{"serverName":"cdn.test", "alpn":["h2",5], "allowInsecure":true},
        "realitySettings":{"publicKey":"key", "shortId":"01"},
        "xhttpSettings":{"host":"host.test", "extra":{"xmux":{"hMaxRequestTimes":15}}}}}).to_string();
    let node = one(&format!(
        "vless://id@host:80?type=xhttp&extra={}",
        utf8_percent_encode(&extra, NON_ALPHANUMERIC)
    ));
    let opts = &node["xhttp-opts"];
    assert_eq!(opts["session-placement"], "header");
    assert_eq!(opts["session-length"], "8");
    assert_eq!(opts["uplink-chunk-size"], 33);
    assert_eq!(opts["x-padding-obfs-mode"], false);
    assert_eq!(opts["no-grpc-header"], true);
    assert_eq!(opts["headers"]["X-Test"], "ok");
    assert_eq!(
        opts["reuse-settings"],
        json!({"max-concurrency":"1-3", "max-connections":"2", "h-keep-alive-period":7})
    );
    assert_eq!(
        opts["download-settings"],
        json!({"server":"down.test", "port":443, "tls":true, "servername":"cdn.test", "alpn":["h2"], "skip-cert-verify":true, "reality-opts":{"public-key":"key", "short-id":"01"}, "host":"host.test", "reuse-settings":{"h-max-request-times":"15"}})
    );
}

#[test]
fn vmess_plain_and_v2rayn_differ_in_alter_id_and_transport_fields() {
    let mut vmess = json!({"type":"vmess", "name":"demo", "server":"a.test", "port":443, "uuid":"id", "tls":true, "cipher":"aes-128-gcm", "network":"h2", "h2-opts":{"path":"/a", "host":["cdn.test"]}});
    let plain = round_trip(vmess.clone());
    assert_eq!(plain["alterId"], 0);
    assert_eq!(plain["cipher"], "aes-128-gcm");
    assert!(plain.get("xudp").is_none());
    vmess["alterId"] = 4.into();
    let legacy = round_trip(vmess.clone());
    assert_eq!(legacy["alterId"], "4");
    assert_eq!(legacy["xudp"], true);
    assert_eq!(legacy["h2-opts"], vmess["h2-opts"]);
    let payload = json!({"ps":"demo", "add":"a.test", "port":443, "id":"id", "net":"http", "type":"none", "host":"cdn.test", "path":"/a"});
    let remapped = one(&format!("vmess://{}", STANDARD.encode(payload.to_string())));
    assert_eq!(remapped["h2-opts"], vmess["h2-opts"]);
    assert_eq!(remapped["port"], 443);
}

#[test]
fn hysteria_aliases_auth_hops_and_realm() {
    let hy = one(
        "hysteria://host.test:80?peer=cdn.test&auth=a%2Bb&upmbps=4&downmbps=7&insecure=T&alpn=h3,h2",
    );
    assert!(hy["auth-str"] == "a+b" && hy.get("auth_str").is_none());
    assert_eq!(hy["up"], "4");
    assert_eq!(hy["down"], "7");
    assert_eq!(hy["skip-cert-verify"], true);
    assert!(round_trip(hy.clone()) == hy);
    let hy2 = one(
        "hy2://u:p@host.test:443,5000-6000/?sni=cdn.test&obfs=salamander&obfs-password=fixture&pinSHA256=hash&insecure=1&up=5&down=10&alpn=h3#hop",
    );
    assert_eq!(hy2["ports"], "443,5000-6000");
    assert_eq!(hy2["port"], "443");
    assert!(hy2["password"] == "u:p");
    assert_eq!(hy2["fingerprint"], "hash");
    assert_eq!(round_trip(hy2)["ports"], "443,5000-6000");
    assert_eq!(one("hysteria2://p@host.test")["port"], "443");
    for scheme in ["hysteria2+realm", "hy2+realm"] {
        let realm = one(&format!(
            "{scheme}://tok%2Ben@host.test:8443/id%2F42?auth=fixture&stun=one&stun=two"
        ));
        assert!(realm["password"] == "fixture");
        assert!(
            realm["realm-opts"]
                == json!({"enable":true, "token":"tok+en", "server-url":"https://host.test:8443", "realm-id":"id/42", "stun-servers":["one", "two"]})
        );
        assert!(encode(&[realm])[0].is_empty());
    }
}

#[test]
fn tuic_versions_and_trojan_grpc() {
    let v4 = one(
        "tuic://token@host:7443?congestion_control=bbr&udp_relay_mode=native&disable_sni=1&alpn=h3",
    );
    assert!(v4["token"] == "token");
    assert_eq!(v4["disable-sni"], true);
    assert_eq!(v4["udp-relay-mode"], "native");
    assert!(round_trip(v4.clone()) == v4);
    let v5 = one("tuic://uuid:p%40ss@host:443?sni=cdn.test");
    assert!(v5["password"] == "p@ss" && v5["uuid"] == "uuid" && v5.get("token").is_none());
    assert!(round_trip(v5.clone()) == v5);
    let trojan = one(
        "trojan://p%40ss@host:443?type=grpc&serviceName=svc&allowInsecure=1&fp=firefox&pcs=hash&alpn=h2#t",
    );
    assert_eq!(trojan["skip-cert-verify"], true);
    assert_eq!(trojan["grpc-opts"]["grpc-service-name"], "svc");
    assert!(round_trip(trojan.clone()) == trojan);
}

#[test]
fn http_socks_and_anytls_keep_explicit_default_ports_and_fallback_names() {
    for scheme in ["http", "https", "socks", "socks5", "socks5h"] {
        let port = if scheme == "https" { "443" } else { "80" };
        let encoded = STANDARD.encode("user:pass");
        let item = one(&format!("{scheme}://{encoded}@example.com:{port}"));
        assert_eq!(item["name"], format!("example.com:{port}"));
        assert_eq!(item["port"], port);
        assert_eq!(
            item["type"],
            if scheme.starts_with("http") {
                "http"
            } else {
                "socks5"
            }
        );
        assert_eq!(item["tls"].as_bool().unwrap_or(false), scheme == "https");
        assert!(item["username"] == "user" && item["password"] == "pass");
        assert!(round_trip(item.clone()) == item);
    }
    let item = one("anytls://p%3Aword@[2001:db8::3]:443?sni=example.com&hpkp=hash&insecure=1");
    assert!(item["username"] == "p:word" && item["password"] == "p:word");
    assert_eq!(item["fingerprint"], "hash");
    assert!(round_trip(item.clone()) == item);
}

#[test]
fn mieru_pairs_ports_with_transports_in_order() {
    let list = decode(
        "mierus://u:p@[2001:db8::3]?port=443&port=5000-5003&protocol=TCP&protocol=UDP&profile=example&multiplexing=ON&handshake-mode=fast&traffic-pattern=xyz#chosen",
    );
    assert_eq!(list.len(), 2);
    assert_eq!(list[0]["port"], 443);
    assert_eq!(list[0]["name"], "chosen:443/TCP");
    assert_eq!(list[1]["name"], "chosen:5000-5003/UDP");
    assert_eq!(list[1]["port-range"], "5000-5003");
    for node in list {
        let decoded = round_trip(node.clone());
        for key in [
            "port",
            "port-range",
            "transport",
            "multiplexing",
            "handshake-mode",
            "traffic-pattern",
        ] {
            assert_eq!(decoded[key], node[key]);
        }
    }
}

#[test]
fn rejects_unrepresentable_nodes_and_skips_invalid_lines() {
    let links = encode(&[
        Value::Null,
        json!({"type":"direct", "server":"x"}),
        json!({"type":"http", "port":80}),
        json!({"type":"ss", "server":"x", "port":80, "plugin":"unknown"}),
        json!({"type":"ssr", "server":"::1", "port":80}),
        json!({"type":"trojan", "server":"x", "port":80, "network":"ws", "ws-opts":{"headers":{"Host":"x"}}}),
        json!({"type":"trojan", "server":"x", "port":80, "network":"ws", "ws-opts":{"v2ray-http-upgrade":true, "v2ray-http-upgrade-fast-open":true}}),
    ]);
    assert!(links.iter().all(String::is_empty));
    let invalid = [
        "vless://invalid",
        "vless://id@host:443?type=ws&ed=NaN",
        "vmess://bm90anNvbg==",
        "ss://not-base64@host:443",
        "ssr://!!!",
        "unknown://host:443",
        "http://x",
        "http://[::1:80",
        "https://bad%00host:443",
        "socks5://user%zz@host:80",
        "anytls://host:443#%xx",
        "mierus://user:p@host?port=80",
        "trojan://u@host:443\0",
    ]
    .join("\n");
    assert!(decode(&invalid).is_empty());
    let nested = format!(
        r#"{{"ps":"demo","aid":{}0{}}}"#,
        "[".repeat(20),
        "]".repeat(20)
    );
    assert!(decode(&format!("vmess://{}", STANDARD.encode(nested))).is_empty());
    let large_alpn = format!("tuic://token@host:443?alpn={}", ",".repeat(65535));
    assert!(decode(&large_alpn).is_empty());
    let valid = one(&format!(
        "{invalid}\nVLESS://id@host:443?security=tls&fp=first&fp=last&bad=%zz#ok \r\n"
    ));
    assert_eq!(valid["name"], "ok");
    assert_eq!(valid["client-fingerprint"], "first");
}
