// 分享格式沿用 FlClash（GPL-3.0）core/share_link.go 和 ArkClash 的导入回读约束。
use std::borrow::Cow;

use base64::{
    Engine,
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
};
use serde_json::{Value, json};

use crate::uri::{Query, early_data_path, share, userinfo};
use crate::{MAX_LINK, decode, fallback};

/// 与输入逐项对齐，不支持或无法回读为同一类型的项保留空串。
pub fn encode(definitions: &[Value]) -> Vec<String> {
    definitions.iter().map(|node| {
        encode_one(node).filter(|link| {
            link.len() <= MAX_LINK && matches!(decode(link).as_slice(), [parsed] if parsed["type"] == node["type"])
        }).unwrap_or_default()
    }).collect()
}

fn scalar(value: &Value) -> Cow<'_, str> {
    match value {
        Value::String(s) => Cow::Borrowed(s),
        Value::Number(n) => Cow::Owned(if n.is_f64() {
            n.as_f64().unwrap_or_default().to_string()
        } else {
            n.to_string()
        }),
        Value::Bool(true) => Cow::Borrowed("true"),
        Value::Bool(false) => Cow::Borrowed("false"),
        _ => Cow::Borrowed(""),
    }
}

trait Fields {
    fn text(&self, key: &str) -> Cow<'_, str>;
    fn flag(&self, key: &str) -> bool;
    fn first(&self, key: &str) -> Cow<'_, str>;
    fn alpn(&self) -> Cow<'_, str>;
    fn network(&self) -> &str;
}

impl Fields for Value {
    fn text(&self, key: &str) -> Cow<'_, str> {
        scalar(&self[key])
    }
    fn flag(&self, key: &str) -> bool {
        self[key] == true || self[key] == "true"
    }
    fn first(&self, key: &str) -> Cow<'_, str> {
        match &self[key] {
            Value::Array(items) => items.first().map(scalar).unwrap_or_default(),
            Value::String(s) => Cow::Borrowed(s),
            _ => Cow::Borrowed(""),
        }
    }
    fn alpn(&self) -> Cow<'_, str> {
        match &self["alpn"] {
            Value::Array(items) => {
                let mut alpn = String::new();
                for (i, item) in items.iter().enumerate() {
                    if i != 0 {
                        alpn.push(',');
                    }
                    alpn.push_str(&scalar(item));
                }
                Cow::Owned(alpn)
            }
            Value::String(s) => Cow::Borrowed(s),
            _ => Cow::Borrowed(""),
        }
    }
    fn network(&self) -> &str {
        let network = self["network"].as_str().unwrap_or_default();
        if network == "ws" && self["ws-opts"].flag("v2ray-http-upgrade") {
            "httpupgrade"
        } else {
            network
        }
    }
}

fn encode_one(node: &Value) -> Option<String> {
    let server = node.text("server");
    if server.is_empty() {
        return None;
    }
    let mut scheme = node["type"].as_str()?;
    let mut query = Query::default();
    let mut port = node.text("port");
    let password = node.text("password");
    let name = node.text("name");
    let user = match scheme {
        "ss" => {
            if node.flag("udp-over-tcp") {
                query.set("uot", "1");
            }
            let opts = &node["plugin-opts"];
            match node.text("plugin").as_ref() {
                "" => (),
                "obfs" => query.set(
                    "plugin",
                    format!(
                        "obfs-local;obfs={};obfs-host={}",
                        opts.text("mode"),
                        opts.text("host")
                    ),
                ),
                "v2ray-plugin" => query.set(
                    "plugin",
                    format!(
                        "v2ray-plugin;mode={};host={};path={}{}",
                        opts.text("mode"),
                        opts.text("host"),
                        opts.text("path"),
                        if opts.flag("tls") { ";tls" } else { "" }
                    ),
                ),
                _ => return None,
            }
            Some(userinfo(&node.text("cipher"), Some(&password)))
        }
        "ssr" => {
            // SSR 的主体按冒号分为六段，不能表示 IPv6 地址。
            if server.contains(':') {
                return None;
            }
            let body = format!(
                "{server}:{port}:{}:{}:{}:{}/?obfsparam={}&protoparam={}&remarks={}",
                node.text("protocol"),
                node.text("cipher"),
                node.text("obfs"),
                URL_SAFE_NO_PAD.encode(password.as_bytes()),
                URL_SAFE_NO_PAD.encode(node.text("obfs-param").as_bytes()),
                URL_SAFE_NO_PAD.encode(node.text("protocol-param").as_bytes()),
                URL_SAFE_NO_PAD.encode(name.as_bytes())
            );
            return Some(format!("ssr://{}", URL_SAFE_NO_PAD.encode(body)));
        }
        "vmess" | "vless" => {
            if scheme == "vmess" && !matches!(node.text("alterId").as_ref(), "" | "0") {
                return legacy_vmess(node);
            }
            query = v_query(node);
            if scheme == "vmess" {
                let cipher = node.text("cipher");
                if cipher != "auto" {
                    query.optional("encryption", cipher);
                }
            } else {
                query.optional("flow", node.text("flow"));
                query.optional("encryption", node.text("encryption"));
            }
            Some(userinfo(&node.text("uuid"), None))
        }
        "trojan" => {
            if node.flag("skip-cert-verify") {
                query.set("allowInsecure", "1");
            }
            query.optional("sni", node.text("sni"));
            query.optional("alpn", node.alpn());
            query.optional("fp", node.text("client-fingerprint"));
            query.optional("pcs", node.text("fingerprint"));
            match node.network() {
                network @ ("ws" | "httpupgrade") => {
                    let opts = &node["ws-opts"];
                    if !opts["headers"].text("Host").is_empty()
                        || network == "httpupgrade" && opts.flag("v2ray-http-upgrade-fast-open")
                    {
                        return None;
                    }
                    query.set("type", network);
                    query.optional("path", opts.text("path"));
                }
                "grpc" => grpc_query(&mut query, node),
                _ => (),
            }
            Some(userinfo(&password, None))
        }
        "hysteria" | "hysteria2" => {
            query.optional("obfs", node.text("obfs"));
            query.optional("alpn", node.alpn());
            query.optional("up", node.text("up"));
            query.optional("down", node.text("down"));
            if node.flag("skip-cert-verify") {
                query.set("insecure", "1");
            }
            if scheme == "hysteria" {
                query.optional("peer", node.text("sni"));
                let auth = node.text("auth-str");
                query.optional(
                    "auth",
                    if auth.is_empty() {
                        node.text("auth_str")
                    } else {
                        auth
                    },
                );
                query.optional("protocol", node.text("protocol"));
                None
            } else {
                if node["realm-opts"].flag("enable") {
                    return None;
                }
                let ports = node.text("ports");
                if !ports.is_empty() && !server.contains(':') {
                    port = ports;
                }
                query.optional("sni", node.text("sni"));
                query.optional("obfs-password", node.text("obfs-password"));
                query.optional("pinSHA256", node.text("fingerprint"));
                (!password.is_empty()).then(|| userinfo(&password, None))
            }
        }
        "tuic" => {
            query.optional("congestion_control", node.text("congestion-controller"));
            query.optional("alpn", node.alpn());
            query.optional("sni", node.text("sni"));
            query.optional("udp_relay_mode", node.text("udp-relay-mode"));
            if node.flag("disable-sni") {
                query.set("disable_sni", "1");
            }
            let uuid = node.text("uuid");
            Some(if uuid.is_empty() {
                userinfo(&node.text("token"), None)
            } else {
                userinfo(&uuid, Some(&password))
            })
        }
        "socks5" | "http" => {
            if scheme == "http" && node.flag("tls") {
                scheme = "https";
            }
            let username = node.text("username");
            (!username.is_empty() || !password.is_empty())
                .then(|| userinfo(&username, Some(&password)))
        }
        "anytls" => {
            query.optional("sni", node.text("sni"));
            if node.flag("skip-cert-verify") {
                query.set("insecure", "1");
            }
            query.optional("hpkp", node.text("fingerprint"));
            Some(userinfo(&password, None))
        }
        "mieru" => {
            let range = node.text("port-range");
            let transport = node.text("transport");
            query.set("port", fallback(&range, &port));
            query.set("protocol", fallback(&transport, "TCP"));
            for key in ["multiplexing", "handshake-mode", "traffic-pattern"] {
                query.optional(key, node.text(key));
            }
            return Some(share(
                "mierus",
                Some(userinfo(&node.text("username"), Some(&password))),
                &server,
                None,
                &query,
                &name,
            ));
        }
        _ => return None,
    };
    Some(share(scheme, user, &server, Some(&port), &query, &name))
}

fn grpc_query<'a>(query: &mut Query<'a>, node: &'a Value) {
    query.set("type", "grpc");
    query.optional("serviceName", node["grpc-opts"].text("grpc-service-name"));
}

fn v_query(node: &Value) -> Query<'_> {
    let mut q = Query::default();
    if node.flag("tls") {
        let reality = &node["reality-opts"];
        let key = reality.text("public-key");
        if key.is_empty() {
            q.set("security", "tls");
        } else {
            q.set("security", "reality");
            q.set("pbk", key);
            q.optional("sid", reality.text("short-id"));
            q.optional(
                "support-x25519mlkem768",
                reality.text("support-x25519mlkem768"),
            );
        }
        q.optional("fp", node.text("client-fingerprint"));
        q.optional("alpn", node.alpn());
        q.optional("pcs", node.text("fingerprint"));
    }
    q.optional("sni", node.text("servername"));
    if node.flag("packet-addr") {
        q.set("packetEncoding", "packet");
    } else if !node.flag("xudp") {
        q.set("packetEncoding", "none");
    }
    match node.network() {
        "" | "tcp" => (),
        "http" => {
            let opts = &node["http-opts"];
            q.set("type", "tcp");
            q.set("headerType", "http");
            q.optional("path", opts.first("path"));
            q.optional("host", opts["headers"].first("Host"));
            q.optional("method", opts.text("method"));
        }
        "h2" => {
            let opts = &node["h2-opts"];
            q.set("type", "http");
            q.optional("path", opts.text("path"));
            q.optional("host", opts.first("host"));
        }
        network @ ("ws" | "httpupgrade") => {
            let opts = &node["ws-opts"];
            q.set("type", network);
            q.optional("path", opts.text("path"));
            q.optional("host", opts["headers"].text("Host"));
            if network == "ws" {
                let ed = opts.text("max-early-data");
                if ed != "0" {
                    q.optional("ed", ed);
                }
                let header = opts.text("early-data-header-name");
                if header != "Sec-WebSocket-Protocol" {
                    q.optional("eh", header);
                }
            } else if opts.flag("v2ray-http-upgrade-fast-open") {
                q.set("ed", "0");
            }
        }
        "grpc" => grpc_query(&mut q, node),
        "xhttp" => {
            q.set("type", "xhttp");
            for key in ["path", "host", "mode"] {
                q.optional(key, node["xhttp-opts"].text(key));
            }
        }
        network => q.set("type", network),
    }
    q
}

// 只有 v2rayN 的 Base64 JSON 能携带非零 alterId。
fn legacy_vmess(node: &Value) -> Option<String> {
    let mut data = json!({"v":"2", "ps":node.text("name"), "add":node.text("server"), "port":node.text("port"),
        "id":node.text("uuid"), "aid":node.text("alterId"), "scy":node.text("cipher"),
        "net":"tcp", "type":"none", "host":"", "path":"", "tls":""});
    match node.network() {
        network @ ("ws" | "httpupgrade") => {
            let opts = &node["ws-opts"];
            data["net"] = network.into();
            data["host"] = opts["headers"].text("Host").into_owned().into();
            let path = opts.text("path");
            let ed = opts.text("max-early-data");
            let early = if network == "httpupgrade" {
                opts.flag("v2ray-http-upgrade-fast-open").then_some("0")
            } else {
                (!ed.is_empty() && ed != "0").then_some(ed.as_ref())
            };
            data["path"] = early
                .and_then(|value| early_data_path(&path, Some(value)))
                .map_or_else(|| path.into_owned(), |p| p.0)
                .into();
        }
        "http" => {
            let opts = &node["http-opts"];
            data["type"] = "http".into();
            data["host"] = opts["headers"].first("Host").into_owned().into();
            data["path"] = opts.first("path").into_owned().into();
        }
        "h2" => {
            let opts = &node["h2-opts"];
            data["net"] = "h2".into();
            data["host"] = opts.first("host").into_owned().into();
            data["path"] = opts.text("path").into_owned().into();
        }
        "grpc" => {
            data["net"] = "grpc".into();
            data["path"] = node["grpc-opts"]
                .text("grpc-service-name")
                .into_owned()
                .into();
        }
        _ => (),
    }
    if node.flag("tls") {
        data["tls"] = "tls".into();
        data["sni"] = node.text("servername").into_owned().into();
        data["alpn"] = node.alpn().into_owned().into();
        data["fp"] = node.text("client-fingerprint").into_owned().into();
    }
    let json = serde_json::to_string(&data).ok()?;
    let mut link = String::from("vmess://");
    if json.contains(['&', '<', '>', '\u{2028}', '\u{2029}']) {
        // Go encoding/json 的默认转义也参与 Base64 编码。
        let mut escaped = String::with_capacity(json.len());
        for c in json.chars() {
            match c {
                '&' => escaped.push_str("\\u0026"),
                '<' => escaped.push_str("\\u003c"),
                '>' => escaped.push_str("\\u003e"),
                '\u{2028}' => escaped.push_str("\\u2028"),
                '\u{2029}' => escaped.push_str("\\u2029"),
                _ => escaped.push(c),
            }
        }
        STANDARD.encode_string(escaped, &mut link);
    } else {
        STANDARD.encode_string(json, &mut link);
    }
    Some(link)
}
