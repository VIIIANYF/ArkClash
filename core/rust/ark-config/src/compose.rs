use std::{
    collections::{HashMap, HashSet},
    fmt::Write,
    path::{Component, Path},
};

use mahoro_core::config::{ValidatedConfig, parse_and_validate_at, unmarshal_raw_config};
use serde::Serialize;
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};
use tokio_util::sync::CancellationToken;

use crate::{
    dns,
    document::raw_profile,
    general::GeneralBaseline,
    options::{StartOptions, valid_profile_id},
    panel::{INTERNAL_CONTROLLER_PORT, resolve_panel},
    rules::AddedRules,
};

pub const PREVIEW_LIMIT: usize = 24 << 20;
const BUILD_FAILED: &str = "preview_build_failed";
const CUSTOM_TUN: &str = "custom TUN listeners are not supported";
type Document = Map<String, Value>;

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("{0}")]
    Code(&'static str),
    #[error(transparent)]
    Script(#[from] ark_script::ScriptError),
    #[error(transparent)]
    Geo(ark_geo::Error),
}
impl From<&'static str> for Error {
    fn from(code: &'static str) -> Self {
        Self::Code(code)
    }
}

impl Error {
    fn preview(self) -> Self {
        match self {
            Self::Code(CUSTOM_TUN) => Self::Code("preview_custom_tun"),
            Self::Geo(_)
            | Self::Code(
                "profile_settings_conflict"
                | "invalid_profile_path"
                | "general_settings_apply_failed",
            ) => Self::Code(BUILD_FAILED),
            other => other,
        }
    }
}

fn confined(home: &Path, path: &str) -> bool {
    if path.contains(['\\', '\0']) {
        return false;
    }
    let path = Path::new(path);
    let relative = if path.is_absolute() {
        if home.as_os_str().is_empty() {
            return false;
        }
        let Ok(relative) = path.strip_prefix(home) else {
            return false;
        };
        relative
    } else {
        path
    };
    let mut depth = 0;
    let mut current = home.to_path_buf();
    for component in relative.components() {
        match component {
            Component::CurDir => (),
            Component::Normal(name) => {
                depth += 1;
                current.push(name);
                if current.is_symlink() {
                    return false;
                }
            }
            Component::ParentDir if depth > 0 => {
                current.pop();
                depth -= 1;
            }
            _ => return false,
        }
    }
    depth > 0
}

fn confine_providers(doc: &mut Document, home: &Path, key: &str, kind: &str) {
    let Some(providers) = doc.get_mut(key).and_then(Value::as_object_mut) else {
        return;
    };
    let http = |v: &Value| {
        v["type"]
            .as_str()
            .is_some_and(|t| t.eq_ignore_ascii_case("http"))
    };
    let mut counts = HashMap::new();
    for v in providers.values().filter(|v| http(v)) {
        if v["path"].as_str().is_none_or(str::is_empty)
            && let Some(url) = v["url"].as_str().filter(|s| !s.is_empty())
        {
            *counts.entry(url).or_insert(0) += 1;
        }
    }
    let mut replacements = Vec::new();
    for (name, v) in providers.iter().filter(|(_, v)| http(v)) {
        let url = v["url"].as_str().unwrap_or_default();
        let path = v["path"].as_str().unwrap_or_default();
        let needs_path = if path.is_empty() {
            counts.get(url).is_some_and(|n| *n > 1)
        } else {
            !confined(home, path)
        };
        if needs_path {
            let digest = Sha256::new()
                .chain_update(name)
                .chain_update(b"@")
                .chain_update(url)
                .finalize();
            replacements.push((
                name.clone(),
                format!("providers/{kind}/{}", hex::encode(&digest[..12])),
            ));
        }
    }
    for (name, path) in replacements {
        providers[&name]["path"] = path.into();
    }
}

fn port(value: &Value) -> Option<u16> {
    match value {
        Value::String(s) => s.trim().parse().ok(),
        Value::Number(n) => n.as_u64()?.try_into().ok(),
        _ => None,
    }
}

fn inbound_ports(
    doc: &mut Document,
    panel: u16,
    inherited: bool,
) -> Result<HashSet<u16>, &'static str> {
    let mut used = HashSet::from([INTERNAL_CONTROLLER_PORT, panel]);
    if inherited {
        doc.insert("redir-port".into(), 0.into());
        doc.insert("tproxy-port".into(), 0.into());
    }
    for key in ["mixed-port", "port", "socks-port"] {
        let Some(value) = doc.get_mut(key) else {
            continue;
        };
        let p = port(value).unwrap_or_default();
        if inherited {
            *value = if p >= 1024 && used.insert(p) {
                p.into()
            } else {
                0.into()
            };
        } else {
            used.insert(p);
        }
    }
    for listener in doc
        .get("listeners")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        if listener["type"] == "tun" {
            return Err(CUSTOM_TUN);
        }
        if let Some(p) = port(&listener["port"]) {
            used.insert(p);
        }
    }
    for tunnel in doc
        .get("tunnels")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let addr = tunnel["address"]
            .as_str()
            .or_else(|| tunnel.as_str()?.split(',').nth(1).map(str::trim));
        if let Some(p) = addr.and_then(|s| s.rsplit_once(':')?.1.parse::<u16>().ok()) {
            used.insert(p);
        }
    }
    Ok(used)
}

pub fn apply_overrides(doc: &mut Document, opts: &StartOptions) -> Result<(), &'static str> {
    let text = |key: &str| doc.get(key).and_then(Value::as_str).unwrap_or_default();
    let panel = resolve_panel(&opts.general, text("external-controller"), text("secret"));
    opts.general.apply(doc)?;
    for (section, flags) in [
        (
            "tun",
            &[
                "enable",
                "auto-route",
                "auto-redirect",
                "auto-detect-interface",
            ][..],
        ),
        ("iptables", &["enable"]),
        ("profile", &["store-selected"]),
        ("ntp", &["write-to-system"]),
    ] {
        let map = doc.entry(section).or_insert(Value::Null);
        if map.is_null() {
            *map = Value::Object(Map::new());
        }
        let map = map.as_object_mut().ok_or("invalid_yaml")?;
        for key in flags {
            map.insert((*key).into(), false.into());
        }
    }
    doc.insert("geox-url".into(), json!(opts.geo.urls));
    doc.insert("geo-auto-update".into(), false.into());
    doc.insert("geo-update-interval".into(), opts.geo.interval_hours.into());
    doc.insert(
        "external-controller".into(),
        opts.controller.as_str().into(),
    );
    doc.insert("secret".into(), opts.secret.as_str().into());
    for key in [
        "external-controller-tls",
        "external-controller-unix",
        "external-controller-pipe",
        "external-doh-server",
        "external-ui",
        "external-ui-name",
        "external-ui-url",
        "interface-name",
    ] {
        doc.insert(key.into(), "".into());
    }
    for key in ["external-controller-routing-mark", "routing-mark"] {
        doc.insert(key.into(), 0.into());
    }
    doc.insert("find-process-mode".into(), "off".into());
    confine_providers(doc, &opts.home_dir, "proxy-providers", "proxies");
    confine_providers(doc, &opts.home_dir, "rule-providers", "rules");
    let reserved = inbound_ports(doc, panel.port(), opts.general.ports.is_none())?;
    dns::apply(
        doc,
        &opts.dns,
        !opts.profile.is_empty(),
        opts.general.append_system_dns,
        &reserved,
    )?;
    let mode = opts.mode.to_ascii_lowercase();
    if matches!(mode.as_str(), "rule" | "global" | "direct") {
        doc.insert("mode".into(), mode.into());
    }
    if let Some(allow) = opts.allow_lan {
        doc.insert("allow-lan".into(), allow.into());
    }
    Ok(())
}

fn compose(doc: &mut Document, opts: &StartOptions, preview: bool) -> Result<(), Error> {
    if !opts.profile.is_empty() && !opts.custom_rules {
        let local = opts.profile_rules.as_ref();
        let rules = opts.added_rules.effective(local);
        AddedRules::prepend_effective(doc, local, &rules)?;
        if preview {
            opts.rule_sets
                .attach(doc, &opts.home_dir, rules.into_iter())?;
        } else {
            opts.rule_sets
                .attach_runtime(doc, &opts.home_dir, rules.into_iter())?;
        }
    }
    apply_overrides(doc, opts)?;
    Ok(())
}

pub struct Candidate {
    pub options: StartOptions,
    pub baseline: GeneralBaseline,
    pub config: ValidatedConfig,
}

/// 构建运行候选，不启动监听、转发或定时任务。热更新可传入尚未持久化的设置。
pub async fn build(opts: StartOptions, cancel: &CancellationToken) -> Result<Candidate, Error> {
    let (opts, mut doc) = raw_profile(opts, cancel).await?;
    let result = tokio::task::spawn_blocking(move || {
        let mut baseline = GeneralBaseline::capture(&doc, &opts.dns, !opts.profile.is_empty())?;
        compose(&mut doc, &opts, false)?;
        let bytes = serde_json::to_vec(&doc).map_err(|_| "invalid_yaml")?;
        drop(doc);
        let config = parse_and_validate_at(&bytes, &opts.home_dir).map_err(|_| {
            if opts.script.enabled() {
                "script_config"
            } else {
                "invalid_yaml"
            }
        })?;
        baseline.finalize_dns(&config.raw.dns, opts.general.append_system_dns);
        Ok(Candidate {
            options: opts,
            baseline,
            config,
        })
    })
    .await
    .map_err(|_| "invalid_yaml")?;
    if cancel.is_cancelled() {
        return Err("script_canceled".into());
    }
    result
}

pub async fn load(options: StartOptions, cancel: &CancellationToken) -> Result<Candidate, Error> {
    let (options, _) = tokio::task::spawn_blocking(move || options.load(false))
        .await
        .map_err(|_| "profile_settings_io")??;
    build(options, cancel).await
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PreviewResponse {
    pub profile: String,
    pub boot_id: String,
    pub config_revision: u64,
    pub content_revision: String,
    pub content_hash: String,
    pub applied: bool,
    pub running_profile: String,
    pub custom_rules: bool,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub script_identity: String,
    pub yaml: String,
}

pub struct Preview {
    options: StartOptions,
    content_revision: String,
    yaml: String,
}

impl Preview {
    pub fn matches(&self, current: &StartOptions) -> bool {
        let p = &self.options;
        !current.profile.is_empty()
            && current.profile == p.profile
            && (current.content_hash.is_empty()
                || p.content_hash.is_empty()
                || current.content_hash == p.content_hash)
            && current.custom_rules == p.custom_rules
            && (p.custom_rules
                || (current.script.identity == p.script.identity
                    && current.profile_rules.as_ref().map(|r| &r.revision)
                        == p.profile_rules.as_ref().map(|r| &r.revision)
                    && current.added_rules.revision == p.added_rules.revision
                    && current.rule_sets.revision == p.rule_sets.revision))
            && current.dns.revision == p.dns.revision
            && current.general.revision == p.general.revision
            && current.geo == p.geo
    }

    /// 读盘及脚本运行之后，再用当前持锁快照判断是否已经生效。
    pub fn response(self, current: &StartOptions, boot: &str, revision: u64) -> PreviewResponse {
        let applied = self.matches(current);
        let mut hash = self.options.content_hash;
        hash.truncate(12);
        PreviewResponse {
            profile: self.options.profile,
            boot_id: boot.into(),
            config_revision: revision,
            content_revision: self.content_revision,
            content_hash: hash,
            applied,
            running_profile: current.profile.clone(),
            custom_rules: self.options.custom_rules,
            script_identity: self.options.script.identity,
            yaml: self.yaml,
        }
    }
}

struct LimitedYaml {
    text: String,
    overflow: bool,
}
impl Write for LimitedYaml {
    fn write_str(&mut self, s: &str) -> std::fmt::Result {
        if s.len() > PREVIEW_LIMIT - self.text.len() {
            self.overflow = true;
            return Err(std::fmt::Error);
        }
        self.text.push_str(s);
        Ok(())
    }
}

pub async fn preview(
    base: &StartOptions,
    profile: &str,
    cancel: &CancellationToken,
) -> Result<Preview, Error> {
    if !valid_profile_id(profile) {
        return Err("preview_invalid_profile".into());
    }
    // 不把内部 bearer 密钥传入预览链路。脚本执行后同样会覆盖配置自己的 secret。
    let options = StartOptions {
        home_dir: base.home_dir.clone(),
        config_path: base
            .home_dir
            .join("profiles")
            .join(format!("{profile}.yaml")),
        profile: profile.into(),
        controller: base.controller.clone(),
        mode: base.mode.clone(),
        allow_lan: base.allow_lan,
        ..Default::default()
    };
    let (opts, meta) = tokio::task::spawn_blocking(move || options.load(true))
        .await
        .map_err(|_| BUILD_FAILED)?
        .map_err(Error::preview)?;
    let (opts, mut doc) = raw_profile(opts, cancel).await.map_err(Error::preview)?;
    let result = tokio::task::spawn_blocking(move || {
        compose(&mut doc, &opts, true).map_err(Error::preview)?;
        let mut out = LimitedYaml {
            text: String::new(),
            overflow: false,
        };
        serde_saphyr::to_fmt_writer(&mut out, &doc).map_err(|_| {
            if out.overflow {
                "preview_too_large"
            } else {
                BUILD_FAILED
            }
        })?;
        drop(doc);
        // 不创建 Tunnel 或加载提供者；仅要求展示结果能被内核按同一结构解码。
        unmarshal_raw_config(out.text.as_bytes()).map_err(|_| {
            if opts.script.enabled() {
                "script_config"
            } else {
                "invalid_yaml"
            }
        })?;
        Ok(Preview {
            options: opts,
            content_revision: meta.map(|m| m.content_revision).unwrap_or_default(),
            yaml: out.text,
        })
    })
    .await
    .map_err(|_| BUILD_FAILED)?;
    if cancel.is_cancelled() {
        return Err("script_canceled".into());
    }
    result
}
