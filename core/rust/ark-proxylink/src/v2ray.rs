use serde_json::{Value, json};

use crate::uri::{Link, Query, early_data_path};
use crate::{Decoder, alpn, base64_text, fallback, go_bool, optional};

impl Decoder {
    pub fn v_share(&self, node: &mut Value, link: &Link<'_>, kind: &str) -> Option<()> {
        if kind == "vless" && link.port.is_empty() {
            let decoded = base64_text(&link.server, false)?;
            let remote = Link::parse(&decoded, false)?;
            if remote.server.is_empty() || remote.port.is_empty() {
                return None;
            }
            node["server"] = remote.server.into_owned().into();
            node["port"] = remote.port.into();
        } else if link.server.is_empty() || link.port.is_empty() {
            return None;
        }
        node["uuid"] = link.user.as_ref().into();
        node["udp"] = true.into();
        let q = &link.query;
        let security = q.get("security").to_ascii_lowercase();
        if security.ends_with("tls") || security == "reality" {
            node["tls"] = true.into();
            node["client-fingerprint"] = q.or("fp", "chrome").into();
            alpn(node, q.get("alpn"))?;
            optional(node, "fingerprint", q.get("pcs"));
        }
        optional(node, "servername", q.get("sni"));
        if !q.get("pbk").is_empty() {
            let mut opts = json!({"public-key":q.get("pbk"), "short-id":q.get("sid")});
            if let Some(enabled) = go_bool(q.get("support-x25519mlkem768")) {
                opts["support-x25519mlkem768"] = enabled.into();
            }
            node["reality-opts"] = opts;
        }
        match q.get("packetEncoding") {
            "none" => (),
            "packet" => node["packet-addr"] = true.into(),
            _ => node["xudp"] = true.into(),
        }
        let network = q.or("type", "tcp").to_ascii_lowercase();
        let network = match network.as_str() {
            "tcp" if q.get("headerType").eq_ignore_ascii_case("http") => "http",
            "http" => "h2",
            other => other,
        };
        self.transport(node, network, q, false)?;
        if kind == "vless" {
            if !q.get("flow").is_empty() {
                node["flow"] = q.get("flow").to_ascii_lowercase().into();
            }
            optional(node, "encryption", q.get("encryption"));
        } else {
            node["alterId"] = 0.into();
            node["cipher"] = q.or("encryption", "auto").into();
        }
        Some(())
    }

    pub fn transport(
        &self,
        node: &mut Value,
        network: &str,
        q: &Query<'_>,
        trojan: bool,
    ) -> Option<()> {
        node["network"] = network.into();
        match network {
            "ws" | "httpupgrade" => {
                let mut opts =
                    json!({"path":q.get("path"), "headers":{"User-Agent":self.user_agent()}});
                let upgrade = network == "httpupgrade";
                if !trojan {
                    opts["headers"]["Host"] = q.get("host").into();
                    let ed = q.get("ed");
                    let early = if ed.is_empty() {
                        None
                    } else {
                        Some(ed.parse().ok()?)
                    };
                    early_data(&mut opts, upgrade, early, q.get("eh"));
                }
                websocket(node, opts, upgrade);
            }
            "grpc" => node["grpc-opts"] = json!({"grpc-service-name":q.get("serviceName")}),
            "http" | "h2" if !trojan => {
                http(node, network, q.get("host"), q.get("path"), q.get("method"))
            }
            "xhttp" if !trojan => {
                let mut opts = json!({});
                for key in ["path", "host", "mode"] {
                    optional(&mut opts, key, q.get(key));
                }
                if let Some(extra) = object(q.get("extra")) {
                    xhttp_extra(&mut opts, extra);
                }
                node["xhttp-opts"] = opts;
            }
            _ => (),
        }
        Some(())
    }

    pub fn legacy_vmess(&mut self, data: &str) -> Option<Value> {
        let mut fields = object(data)?;
        let mut node =
            json!({"type":"vmess", "udp":true, "xudp":true, "tls":false, "skip-cert-verify":false});
        node["name"] = self.name(fields["ps"].as_str()?).into();
        for (src, dst) in [("add", "server"), ("port", "port"), ("id", "uuid")] {
            if !matches!(
                fields[src],
                Value::String(_) | Value::Number(_) | Value::Null
            ) {
                return None;
            }
            node[dst] = fields[src].take();
        }
        node["alterId"] = if fields.get("aid").is_some() {
            fields["aid"].take()
        } else {
            0.into()
        };
        node["cipher"] = fallback(text(&fields, "scy"), "auto").into();
        optional(&mut node, "servername", text(&fields, "sni"));
        if let Some(tls) = fields["tls"].as_str() {
            node["tls"] = tls.to_ascii_lowercase().ends_with("tls").into();
            if let Some(protocols) = fields["alpn"].as_str() {
                if protocols.is_empty() {
                    node["alpn"] = json!([""]);
                } else {
                    alpn(&mut node, protocols)?;
                }
            }
        }
        if let Some(network) = fields["net"].as_str() {
            let network = network.to_ascii_lowercase();
            let network = if fields["type"] == "http" {
                "http"
            } else if network == "http" {
                "h2"
            } else {
                &network
            };
            node["network"] = network.into();
            let host = text(&fields, "host");
            let path = text(&fields, "path");
            match network {
                "http" | "h2" => http(&mut node, network, host, path, ""),
                "ws" | "httpupgrade" => {
                    let upgrade = network == "httpupgrade";
                    let mut opts = json!({"headers":{}});
                    optional(&mut opts["headers"], "Host", host);
                    let path = fallback(path, "/");
                    if path.contains('?')
                        && let Some((clean, early, header)) = early_data_path(path, None)
                    {
                        early_data(&mut opts, upgrade, early, &header);
                        opts["path"] = clean.into();
                    } else {
                        opts["path"] = path.into();
                    }
                    websocket(&mut node, opts, upgrade);
                }
                "grpc" => node["grpc-opts"] = json!({"grpc-service-name":fields["path"]}),
                _ => (),
            }
        }
        Some(node)
    }
}

fn websocket(node: &mut Value, mut opts: Value, upgrade: bool) {
    if upgrade {
        node["network"] = "ws".into();
        opts["v2ray-http-upgrade"] = true.into();
    }
    node["ws-opts"] = opts;
}

fn early_data(opts: &mut Value, upgrade: bool, early: Option<i64>, header: &str) {
    if let Some(n) = early {
        if upgrade {
            opts["v2ray-http-upgrade-fast-open"] = true.into();
        } else {
            opts["max-early-data"] = n.into();
            opts["early-data-header-name"] = "Sec-WebSocket-Protocol".into();
        }
    }
    optional(opts, "early-data-header-name", header);
}

fn http(node: &mut Value, network: &str, host: &str, path: &str, method: &str) {
    let path = fallback(path, "/");
    if network == "http" {
        let mut opts = json!({"headers":{}, "path":[path]});
        if !host.is_empty() {
            opts["headers"]["Host"] = json!([host]);
        }
        optional(&mut opts, "method", method);
        node["http-opts"] = opts;
    } else {
        let mut opts = json!({"path":path});
        if !host.is_empty() {
            opts["host"] = json!([host]);
        }
        node["h2-opts"] = opts;
    }
}

fn object(data: &str) -> Option<Value> {
    // 分享格式只有少量字段，限制嵌套 JSON 对解析栈和堆的放大。
    if data.is_empty() || data.len() > 1 << 20 {
        return None;
    }
    let value: Value = serde_json::from_str(data).ok()?;
    if !value.is_object() || !bounded_fields(&value, 16, &mut 4096) {
        return None;
    }
    Some(value)
}

fn bounded_fields(value: &Value, depth: usize, remaining: &mut usize) -> bool {
    if depth == 0 || *remaining == 0 {
        return false;
    }
    *remaining -= 1;
    match value {
        Value::Object(map) => map
            .values()
            .all(|v| bounded_fields(v, depth - 1, remaining)),
        Value::Array(items) => items
            .iter()
            .all(|v| bounded_fields(v, depth - 1, remaining)),
        _ => true,
    }
}

fn text<'a>(fields: &'a Value, key: &str) -> &'a str {
    fields[key].as_str().unwrap_or_default()
}

fn copy_text(dst: &mut Value, src: &Value, keys: &[(&str, &str)]) {
    for &(key, target) in keys {
        optional(dst, target, text(src, key));
    }
}

fn copy_int(dst: &mut Value, src: &Value, key: &str, target: &str) {
    if let Some(n) = src[key].as_f64() {
        dst[target] = (n as i64).into();
    }
}

fn copy_range(dst: &mut Value, src: &Value, key: &str, target: &str) {
    if let Some(n) = src[key].as_f64() {
        dst[target] = (n as i64).to_string().into();
    } else {
        optional(dst, target, text(src, key));
    }
}

fn copy_object(dst: &mut Value, key: &str, src: &mut Value) {
    if src[key].as_object().is_some_and(|m| !m.is_empty()) {
        dst[key] = src[key].take();
    }
}

fn reuse_settings(opts: &mut Value, xmux: &Value) {
    if !xmux.is_object() {
        return;
    }
    let mut reuse = json!({});
    for (src, dst) in [
        ("maxConnections", "max-connections"),
        ("maxConcurrency", "max-concurrency"),
        ("cMaxReuseTimes", "c-max-reuse-times"),
        ("hMaxRequestTimes", "h-max-request-times"),
        ("hMaxReusableSecs", "h-max-reusable-secs"),
    ] {
        copy_range(&mut reuse, xmux, src, dst);
    }
    copy_int(&mut reuse, xmux, "hKeepAlivePeriod", "h-keep-alive-period");
    if reuse.as_object().is_some_and(|m| !m.is_empty()) {
        opts["reuse-settings"] = reuse;
    }
}

fn xhttp_extra(opts: &mut Value, mut extra: Value) {
    copy_object(opts, "headers", &mut extra);
    if extra["noGRPCHeader"] == true {
        opts["no-grpc-header"] = true.into();
    }
    if let Some(enabled) = extra["xPaddingObfsMode"].as_bool() {
        opts["x-padding-obfs-mode"] = enabled.into();
    }
    copy_text(
        opts,
        &extra,
        &[
            ("xPaddingBytes", "x-padding-bytes"),
            ("xPaddingKey", "x-padding-key"),
            ("xPaddingHeader", "x-padding-header"),
            ("xPaddingPlacement", "x-padding-placement"),
            ("xPaddingMethod", "x-padding-method"),
            ("uplinkHTTPMethod", "uplink-http-method"),
            ("sessionPlacement", "session-placement"),
            ("sessionIDPlacement", "session-placement"),
            ("sessionKey", "session-key"),
            ("sessionIDKey", "session-key"),
            ("sessionIDTable", "session-table"),
            ("seqPlacement", "seq-placement"),
            ("seqKey", "seq-key"),
            ("uplinkDataPlacement", "uplink-data-placement"),
            ("uplinkDataKey", "uplink-data-key"),
        ],
    );
    copy_range(opts, &extra, "sessionIDLength", "session-length");
    for (src, dst) in [
        ("uplinkChunkSize", "uplink-chunk-size"),
        ("scMaxEachPostBytes", "sc-max-each-post-bytes"),
        ("scMinPostsIntervalMs", "sc-min-posts-interval-ms"),
    ] {
        copy_int(opts, &extra, src, dst);
    }
    reuse_settings(opts, &extra["xmux"]);
    if !extra["downloadSettings"].is_object() {
        return;
    }
    let download = &mut extra["downloadSettings"];
    let mut ds = json!({});
    optional(&mut ds, "server", text(download, "address"));
    copy_int(&mut ds, download, "port", "port");
    let security = text(download, "security").to_ascii_lowercase();
    if matches!(security.as_str(), "tls" | "reality") {
        ds["tls"] = true.into();
        let tls = &download["tlsSettings"];
        copy_text(
            &mut ds,
            tls,
            &[
                ("serverName", "servername"),
                ("fingerprint", "client-fingerprint"),
            ],
        );
        if tls["allowInsecure"] == true {
            ds["skip-cert-verify"] = true.into();
        }
        if tls["alpn"].is_array()
            && let Value::Array(mut list) = download["tlsSettings"]["alpn"].take()
        {
            list.retain(Value::is_string);
            if !list.is_empty() {
                ds["alpn"] = Value::Array(list);
            }
        }
        if security == "reality" {
            let mut reality = json!({});
            copy_text(
                &mut reality,
                &download["realitySettings"],
                &[("publicKey", "public-key"), ("shortId", "short-id")],
            );
            if reality.as_object().is_some_and(|m| !m.is_empty()) {
                ds["reality-opts"] = reality;
            }
        }
    }
    if download["xhttpSettings"].is_object() {
        let xhttp = &mut download["xhttpSettings"];
        copy_text(&mut ds, xhttp, &[("path", "path"), ("host", "host")]);
        copy_object(&mut ds, "headers", xhttp);
        reuse_settings(&mut ds, &xhttp["extra"]["xmux"]);
    }
    if ds.as_object().is_some_and(|m| !m.is_empty()) {
        opts["download-settings"] = ds;
    }
}
