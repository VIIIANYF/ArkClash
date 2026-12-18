use ark_proxylink::{decode, looks_like_share_links, subscription_profile};
use base64::{
    Engine,
    engine::general_purpose::{STANDARD, STANDARD_NO_PAD},
};
use serde::Deserialize;
use serde_json::{Value, json};

#[test]
fn recorded_go_sniffing_cases() {
    #[derive(Deserialize)]
    struct Case {
        args: [Vec<u8>; 1],
        ok: bool,
    }
    for (index, line) in include_str!("../../proxylink-rs/cases.jsonl")
        .lines()
        .enumerate()
    {
        let case: Case = serde_json::from_str(line).unwrap();
        assert_eq!(
            looks_like_share_links(&case.args[0]),
            case.ok,
            "case {}",
            index + 1
        );
    }
}

#[test]
fn byte_probe_only_allows_one_initial_bom_and_ascii_whitespace() {
    for input in [
        b"\xef\xbb\xbf \r\t\nZ0+.-://\xff\xfe".as_slice(),
        b"a://",
        b"ss://foo\n# comment",
        b"xy+/_- =\r\n",
    ] {
        assert!(looks_like_share_links(input));
    }
    for input in [
        b"".as_slice(),
        b" \t\r\n",
        b"\xef\xbb\xbf\xef\xbb\xbfss://a",
        b" \xef\xbb\xbfss://a",
        b"\x0bss://a",
        b"\xc2\xa0ss://a",
        b"0://a",
        b"notscheme\nss://a",
        b"a\x0cb",
        b"abc:def",
    ] {
        assert!(!looks_like_share_links(input));
    }
}

fn profile(input: &str) -> Value {
    let yaml = subscription_profile(input.as_bytes()).expect("转换分享链接订阅");
    serde_saphyr::from_slice(&yaml).unwrap()
}

#[test]
fn plain_and_wrapped_subscriptions_build_the_same_group() {
    let links = [
        "vless://33333333-3333-4333-8333-333333333333@192.0.2.50:443?security=reality&pbk=key&sid=ab&fp=chrome&sni=example.com#节点",
        "trojan://fixture@192.0.2.51:443?sni=example.com#节点",
        "ss://YWVzLTEyOC1nY206c2VjcmV0@192.0.2.52:8388#DIRECT",
        "ss://YWVzLTEyOC1nY206c2VjcmV0@192.0.2.53:8388",
    ].join("\n");
    let mut wrapped = STANDARD.encode(&links);
    wrapped.insert_str(40, "\r\n");
    wrapped.push('\n');
    for input in [links.clone(), wrapped, STANDARD_NO_PAD.encode(&links)] {
        let doc = profile(&input);
        let names = json!(["节点", "节点-01", "DIRECT-01", "192.0.2.53"]);
        assert_eq!(
            doc["proxy-groups"],
            json!([{"name":"PROXY", "type":"select", "proxies":names}])
        );
        assert_eq!(doc["rules"], json!(["MATCH,PROXY"]));
        let nodes = doc["proxies"].as_array().unwrap();
        assert_eq!(nodes.len(), 4);
        for (i, node) in nodes.iter().enumerate() {
            assert_eq!(node["name"], names[i]);
        }
        assert_eq!(nodes[0]["reality-opts"]["short-id"], "ab");
        assert_eq!(nodes[2]["port"], "8388");
        assert_eq!(nodes[2]["cipher"], "aes-128-gcm");
    }
}

#[test]
fn imported_names_reserve_builtins_and_limit_unicode_after_suffix() {
    let long = "甲".repeat(255);
    let mut tags = vec![
        "PROXY",
        "REJECT",
        "REJECT-DROP",
        "COMPATIBLE",
        "PASS",
        "PASS-RULE",
        "GLOBAL",
        "DIRECT-01",
        "DIRECT",
        " A%2CB%00C%0DD%0AE ",
        "-123",
        "",
    ];
    tags.extend([long.as_str(), long.as_str(), long.as_str()]);
    let links = tags
        .iter()
        .map(|name| format!("trojan://fixture@a.test:443#{name}"))
        .collect::<Vec<_>>()
        .join("\n");
    let doc = profile(&links);
    let names = doc["proxy-groups"][0]["proxies"].as_array().unwrap();
    assert_eq!(
        &names[..12],
        json!([
            "PROXY-01",
            "REJECT-01",
            "REJECT-DROP-01",
            "COMPATIBLE-01",
            "PASS-01",
            "PASS-RULE-01",
            "GLOBAL-01",
            "DIRECT-01",
            "DIRECT-02",
            "A-B-C-D-E",
            "a.test",
            "a.test-01"
        ])
        .as_array()
        .unwrap()
    );
    assert_eq!(names[12], long);
    assert_eq!(names[13], format!("{}-01", "甲".repeat(252)));
    assert_eq!(names[14], format!("{}-02", "甲".repeat(252)));
}

#[test]
fn yaml_like_credentials_and_fragments_are_scalars() {
    let doc =
        profile("trojan://yes@a.test:443#false\ntrojan://x%0Arules%3A%20%5B%5D@b.test:443#%23name");
    let nodes = &doc["proxies"];
    assert!(nodes[0]["password"] == "yes");
    assert!(nodes[1]["password"] == "x\nrules: []");
    assert_eq!(nodes[0]["name"], "false");
    assert_eq!(nodes[1]["name"], "#name");
    assert_eq!(doc["rules"], json!(["MATCH,PROXY"]));
}

#[test]
fn non_subscriptions_and_oversized_expansion_never_yield_partial_configuration() {
    for bytes in [
        b"# https://example.com\nproxies:\n  - {name: a, type: ss}\n".as_slice(),
        b"mixed-port: 7890\nproxies: []\n",
        b"",
        b"bm90IGEgbGluaw==",
        b"unknown://a.test",
        b"trojan://bad\xff",
    ] {
        assert!(subscription_profile(bytes).is_none());
    }
    let many = format!(
        "http://a.test:80\nmierus://u:{}@example.com?{}",
        "x".repeat(65536),
        "port=1&protocol=TCP&".repeat(1025)
    );
    assert!(decode(&many).is_empty());
    assert!(subscription_profile(many.as_bytes()).is_none());
}
