use std::borrow::Cow;
use std::hash::BuildHasher;

use base64::{Engine, engine::GeneralPurpose};
use serde_json::{Value, json};

use crate::uri::{Link, Query, userinfo};
use crate::{
    Decoder, MAX_DATA, MAX_NODES, RAW, STD, URL_RAW, alpn, base64_text, fallback, go_bool,
    optional, unwrapped,
};

impl Decoder {
    pub fn parse(&mut self, scheme: &str, body: &str) -> Option<Value> {
        let hy2 = matches!(
            scheme,
            "hy2" | "hysteria2" | "hy2+realm" | "hysteria2+realm"
        );
        match scheme {
            "ssr" => return self.shadowsocks_r(body),
            "vmess" => {
                if !body.contains('@')
                    && let Some(data) = base64_text(body, false)
                {
                    return self.legacy_vmess(&data);
                }
            }
            "trojan" | "vless" | "ss" | "tuic" | "hysteria" | "http" | "https" | "socks"
            | "socks5" | "socks5h" | "anytls" | "mierus" => (),
            _ if hy2 => (),
            _ => return None,
        }
        let link = Link::parse(body, hy2)?;
        if scheme == "mierus" {
            self.mieru(&link);
            return None;
        }
        let mut name = Cow::Borrowed(link.name.as_ref());
        let kind = match scheme {
            "socks" | "socks5" | "socks5h" | "http" | "https" | "anytls" => {
                if link.server.is_empty() || link.port.is_empty() {
                    return None;
                }
                if link.name.is_empty() {
                    name = Cow::Owned(format!("{}:{}", link.server, link.port));
                }
                match scheme {
                    "anytls" => scheme,
                    "http" | "https" => "http",
                    _ => "socks5",
                }
            }
            _ if hy2 => "hysteria2",
            _ => scheme,
        };
        let name = self.name(&name);
        if kind == "ss" {
            return shadowsocks(link, name);
        }
        let q = &link.query;
        let mut node = json!({"type":kind, "server":link.server, "port":link.port});
        node["name"] = name.into();
        match kind {
            "http" | "socks5" => {
                // 与转换器一致：先还原 Userinfo.String，再尝试标准 Base64。
                let auth = userinfo(&link.user, link.password.as_deref());
                let decoded = if auth.contains(':') {
                    None
                } else {
                    base64_text(&auth, false)
                };
                let mut fields = decoded.as_deref().unwrap_or(&auth).split(':');
                node["username"] = fields.next().unwrap_or_default().into();
                let password = fields.next().unwrap_or_default();
                node["password"] = if fields.next().is_some() {
                    ""
                } else {
                    password
                }
                .into();
                node["skip-cert-verify"] = true.into();
                if scheme == "https" {
                    node["tls"] = true.into();
                }
            }
            "anytls" => {
                node["username"] = link.user.as_ref().into();
                node["password"] = link.password.as_deref().unwrap_or(&link.user).into();
                node["sni"] = q.get("sni").into();
                node["fingerprint"] = q.get("hpkp").into();
                node["skip-cert-verify"] = (q.get("insecure") == "1").into();
                node["udp"] = true.into();
            }
            "hysteria" | "hysteria2" => {
                node["obfs"] = q.get("obfs").into();
                node["skip-cert-verify"] = go_bool(q.get("insecure")).unwrap_or(false).into();
                alpn(&mut node, q.get("alpn"))?;
                if hy2 {
                    hysteria2(&mut node, &link, scheme.ends_with("+realm"));
                } else {
                    node["sni"] = q.get("peer").into();
                    node["auth-str"] = q.get("auth").into();
                    node["protocol"] = q.get("protocol").into();
                    node["up"] = q.or("up", q.get("upmbps")).into();
                    node["down"] = q.or("down", q.get("downmbps")).into();
                }
            }
            "tuic" => {
                node["udp"] = true.into();
                if let Some(password) = link.password {
                    node["uuid"] = link.user.into_owned().into();
                    node["password"] = password.into_owned().into();
                } else {
                    node["token"] = link.user.into_owned().into();
                }
                optional(
                    &mut node,
                    "congestion-controller",
                    q.get("congestion_control"),
                );
                optional(&mut node, "sni", q.get("sni"));
                optional(&mut node, "udp-relay-mode", q.get("udp_relay_mode"));
                alpn(&mut node, q.get("alpn"))?;
                if q.get("disable_sni") == "1" {
                    node["disable-sni"] = true.into();
                }
            }
            "trojan" => {
                node["password"] = link.user.into_owned().into();
                node["udp"] = true.into();
                node["skip-cert-verify"] = go_bool(q.get("allowInsecure")).unwrap_or(false).into();
                node["client-fingerprint"] = q.or("fp", "chrome").into();
                optional(&mut node, "fingerprint", q.get("pcs"));
                optional(&mut node, "sni", q.get("sni"));
                alpn(&mut node, q.get("alpn"))?;
                let network = q.get("type").to_ascii_lowercase();
                if !network.is_empty() {
                    self.transport(&mut node, &network, q, true)?;
                }
            }
            "vless" | "vmess" => self.v_share(&mut node, &link, kind)?,
            _ => return None,
        }
        Some(node)
    }

    // 转换器为非旧版 WebSocket 链接轮换浏览器 UA，不从宿主或网络读取。
    pub fn user_agent(&self) -> &'static str {
        const AGENTS: [&str; 3] = [
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/65.0.3325.162 Safari/537.36",
            "Mozilla/5.0 (Windows NT 6.1; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/45.0.2454.85 Safari/537.36",
            "Mozilla/5.0 (Linux; Android 7.0; Moto C Build/NRD90M.059) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/69.0.3497.100 Mobile Safari/537.36",
        ];
        AGENTS[self.names.hasher().hash_one(self.nodes.len()) as usize % AGENTS.len()]
    }

    fn mieru(&mut self, link: &Link<'_>) {
        let q = &link.query;
        let ports = q.all("port");
        let protocols = q.all("protocol");
        if link.server.is_empty() || ports.is_empty() || ports.len() != protocols.len() {
            return;
        }
        let base = fallback(&link.name, q.or("profile", &link.server));
        let password = link.password.as_deref().unwrap_or_default();
        let keys = ["multiplexing", "handshake-mode", "traffic-pattern"];
        // 共享的大字段和端口列表可相乘，必须在复制名称和凭据之前检查展开量。
        let shared = base.len()
            + link.server.len()
            + link.user.len()
            + password.len()
            + keys.iter().map(|k| q.get(k).len()).sum::<usize>();
        self.expanded = self
            .expanded
            .saturating_add(shared.saturating_mul(ports.len() - 1));
        if self.expanded > MAX_DATA {
            return;
        }
        for (port, protocol) in ports.iter().zip(protocols) {
            let name = self.name(&format!("{base}:{port}/{protocol}"));
            let (key, value) = if port.contains('-') {
                ("port-range", Value::from(port.as_ref()))
            } else if let Ok(n) = port.parse::<i64>() {
                ("port", n.into())
            } else {
                continue;
            };
            let mut node = json!({"type":"mieru", "server":link.server, "transport":protocol, "udp":true, "username":link.user, "password":password});
            node["name"] = name.into();
            node[key] = value;
            for key in keys {
                optional(&mut node, key, q.get(key));
            }
            self.nodes.push(node);
            if self.nodes.len() > MAX_NODES {
                return;
            }
        }
    }

    fn shadowsocks_r(&mut self, body: &str) -> Option<Value> {
        let decoded = base64_text(body, true)?;
        let (remote, raw) = decoded.split_once("/?")?;
        let mut parts = remote.split(':');
        let (server, port, protocol, cipher, obfs, password) = (
            parts.next()?,
            parts.next()?,
            parts.next()?,
            parts.next()?,
            parts.next()?,
            parts.next()?,
        );
        if parts.next().is_some() {
            return None;
        }
        let raw = raw.replace('+', "-").replace('/', "_");
        let q = Query::parse(&raw, true)?;
        let field = |s: &str| {
            URL_RAW
                .decode(s)
                .map(|bytes| String::from_utf8_lossy(&bytes).into_owned())
                .unwrap_or_default()
        };
        let mut node = json!({"type":"ssr", "server":server, "port":port, "protocol":protocol, "cipher":cipher, "obfs":obfs, "udp":true});
        node["name"] = self.name(&field(q.get("remarks"))).into();
        node["password"] = field(&password.replace('+', "-").replace('/', "_")).into();
        optional(&mut node, "obfs-param", &field(q.get("obfsparam")));
        optional(&mut node, "protocol-param", &field(q.get("protoparam")));
        Some(node)
    }
}

fn hysteria2(node: &mut Value, link: &Link<'_>, realm: bool) {
    let q = &link.query;
    if link.port.is_empty() {
        node["port"] = "443".into();
    }
    optional(node, "ports", link.ports);
    for key in ["obfs-password", "sni", "up", "down"] {
        node[key] = q.get(key).into();
    }
    node["fingerprint"] = q.get("pinSHA256").into();
    if realm {
        let mut server = if link.server.contains(':') {
            format!("https://[{}]", link.server)
        } else {
            format!("https://{}", link.server)
        };
        if !link.port.is_empty() {
            server.push(':');
            server.push_str(link.port);
        }
        let mut opts = json!({"enable":true});
        opts["server-url"] = server.into();
        if let Some(pass) = &link.password {
            opts["token"] = format!("{}:{pass}", link.user).into();
        } else {
            optional(&mut opts, "token", &link.user);
        }
        optional(&mut opts, "realm-id", &link.realm_id());
        if !q.all("stun").is_empty() {
            opts["stun-servers"] = json!(q.all("stun"));
        }
        node["realm-opts"] = opts;
        optional(node, "password", q.get("auth"));
    } else {
        let auth = userinfo(&link.user, link.password.as_deref());
        if !auth.is_empty() {
            node["password"] = auth.into();
        }
    }
}

fn shadowsocks(link: Link<'_>, name: String) -> Option<Value> {
    let decoded;
    let link = if link.port.is_empty() {
        decoded = String::from_utf8(RAW.decode(link.server.as_bytes()).ok()?).ok()?;
        Link::parse(&decoded, false)?
    } else {
        link
    };
    let (cipher, password) = if let Some(password) = link.password {
        (link.user.into_owned(), password.into_owned())
    } else {
        ss_credentials(&link.user)?
    };
    let mut node = json!({"type":"ss", "server":link.server, "port":link.port, "udp":true});
    node["name"] = name.into();
    node["cipher"] = cipher.into();
    node["password"] = password.into();
    let query = &link.query;
    if query.get("udp-over-tcp") == "true" || query.get("uot") == "1" {
        node["udp-over-tcp"] = true.into();
    }
    let plugin = query.get("plugin");
    if plugin.contains(';') {
        let info = format!("pluginName={}", plugin.replace(';', "&"));
        let fields = Query::parse(&info, false)?;
        let kind = fields.get("pluginName");
        if kind.contains("obfs") {
            node["plugin"] = "obfs".into();
            node["plugin-opts"] =
                json!({"mode":fields.get("obfs"), "host":fields.get("obfs-host")});
        } else if kind.contains("v2ray-plugin") {
            node["plugin"] = "v2ray-plugin".into();
            node["plugin-opts"] = json!({"mode":fields.or("mode", fields.get("obfs")), "host":fields.or("host", fields.get("obfs-host")), "path":fields.get("path"), "tls":plugin.contains("tls")});
        }
    }
    Some(node)
}

// Go 的 DecodeString 即使报错也会保留错误前已解出的完整四元组；SIP002 兼容路径使用这段前缀。
fn decoded_prefix(engine: &GeneralPurpose, input: &[u8]) -> Vec<u8> {
    let mut output = Vec::with_capacity(input.len() / 4 * 3);
    for group in input.chunks(4) {
        let mut bytes = [0; 3];
        let Ok(len) = engine.decode_slice(group, &mut bytes) else {
            break;
        };
        output.extend_from_slice(&bytes[..len]);
        if group.contains(&b'=') {
            break;
        }
    }
    output
}

fn ss_credentials(user: &str) -> Option<(String, String)> {
    let input = unwrapped(user);
    let bytes = URL_RAW
        .decode(input.as_bytes())
        .unwrap_or_else(|_| decoded_prefix(&STD, input.as_bytes()));
    let text = String::from_utf8_lossy(&bytes);
    let (cipher, password) = text.split_once(':')?;
    if ss_method(cipher, password) {
        return Some((cipher.to_owned(), password.to_owned()));
    }
    let bytes = decoded_prefix(&RAW, input.as_bytes());
    let text = String::from_utf8_lossy(&bytes);
    let (cipher, password) = text.split_once(':').unwrap_or((&text, ""));
    Some((cipher.to_owned(), password.to_owned()))
}

// 只用来选择 Base64 回退分支，不在分享模块实例化适配器或验证节点的可连接性。
fn ss_method(cipher: &str, password: &str) -> bool {
    if matches!(cipher, "none" | "plain" | "dummy") {
        return true;
    }
    if password.is_empty() {
        return false;
    }
    let key_len = match cipher {
        "2022-blake3-aes-128-gcm" | "2022-blake3-aes-128-ccm" => 16,
        "2022-blake3-aes-256-gcm" | "2022-blake3-aes-256-ccm" => 32,
        "2022-blake3-chacha20-poly1305" | "2022-blake3-chacha8-poly1305"
            if !password.contains(':') =>
        {
            32
        }
        _ => {
            return matches!(
                cipher,
                "aes-128-ctr"
                    | "aes-192-ctr"
                    | "aes-256-ctr"
                    | "aes-128-cfb"
                    | "aes-192-cfb"
                    | "aes-256-cfb"
                    | "rc4-md5"
                    | "chacha20-ietf"
                    | "xchacha20"
                    | "chacha20"
                    | "aes-128-gcm"
                    | "aes-192-gcm"
                    | "aes-256-gcm"
                    | "chacha20-ietf-poly1305"
                    | "xchacha20-ietf-poly1305"
                    | "chacha8-ietf-poly1305"
                    | "xchacha8-ietf-poly1305"
                    | "rabbit128-poly1305"
                    | "aes-128-ccm"
                    | "aes-192-ccm"
                    | "aes-256-ccm"
                    | "aes-128-gcm-siv"
                    | "aes-256-gcm-siv"
                    | "aegis-128l"
                    | "aegis-256"
                    | "aez-384"
                    | "deoxys-ii-256-128"
                    | "lea-128-gcm"
                    | "lea-192-gcm"
                    | "lea-256-gcm"
                    | "ascon128"
                    | "ascon128a"
            );
        }
    };
    password.split(':').all(|k| {
        STD.decode(unwrapped(k).as_bytes())
            .is_ok_and(|v| v.len() >= key_len)
    })
}
