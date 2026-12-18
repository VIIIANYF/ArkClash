use std::path::Path;

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use tokio_util::sync::CancellationToken;

use crate::{
    compose::Error,
    document::raw_profile,
    options::{StartOptions, profile_meta, read_json, valid_profile_id},
    rules::{ProfileRules, valid_target},
};

const STORE: &str = "script_store";
const CONFLICT: &str = "script_conflict";

#[derive(Clone, Default)]
pub struct ProfileScript {
    pub identity: String,
    pub source: String,
}

#[derive(Deserialize)]
struct ScriptStore {
    version: u8,
    scripts: Vec<Script>,
    bindings: Vec<Binding>,
}

#[derive(Deserialize)]
struct Script {
    id: String,
    revision: String,
    source: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Binding {
    profile: String,
    mode: String,
    #[serde(default)]
    script_id: String,
}

impl ProfileScript {
    pub fn read(home: &Path, profile: &str) -> Result<Self, &'static str> {
        if profile.is_empty() {
            return Ok(Self::default());
        }
        let Some(store) =
            read_json::<ScriptStore>(&home.join("profiles/scripts.json"), 16 << 20, STORE, STORE)?
        else {
            return Ok(Self::default());
        };
        if store.version != 1 {
            return Err(STORE);
        }
        let Some(binding) = store
            .bindings
            .iter()
            .find(|b| b.profile == profile && b.mode != "standard")
        else {
            return Ok(Self::default());
        };
        if binding.mode != "script" {
            return Err(STORE);
        }
        if binding.script_id.is_empty() {
            return Ok(Self {
                identity: "script".into(),
                source: String::new(),
            });
        }
        let script = store
            .scripts
            .into_iter()
            .find(|s| s.id == binding.script_id && !s.revision.is_empty())
            .ok_or("script_missing")?;
        Ok(Self {
            identity: format!("script:{}:{}", script.id, script.revision),
            source: script.source,
        })
    }

    pub fn enabled(&self) -> bool {
        !self.identity.is_empty()
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct ScriptApplyRequest {
    pub boot_id: String,
    pub profile: String,
    pub identity: String,
    pub standard_revision: Option<String>,
}

impl ScriptApplyRequest {
    pub fn selected_rules<'a>(
        &self,
        options: &'a StartOptions,
    ) -> Result<Option<&'a ProfileRules>, &'static str> {
        let Some(revision) = self.standard_revision.as_deref() else {
            return Ok(options.profile_rules.as_ref());
        };
        let rules = options.added_rules.for_profile(&self.profile);
        if rules.map_or("", |p| &p.revision) != revision {
            return Err("profile_settings_conflict");
        }
        Ok(rules)
    }
}

pub(crate) fn script_input(mut doc: Map<String, Value>) -> Result<Vec<u8>, Error> {
    // 历史 JSON 的 rule 不是脚本字段；即使原配置没有提供者，脚本也可以直接添项。
    doc.remove("rule");
    for key in [
        "proxies",
        "proxy-groups",
        "rules",
        "proxy-providers",
        "rule-providers",
    ] {
        let slot = doc.entry(key).or_insert(Value::Null);
        if slot.is_null() {
            *slot = if key.ends_with("providers") {
                Value::Object(Map::new())
            } else {
                Value::Array(Vec::new())
            };
        }
    }
    serde_json::to_vec(&doc).map_err(|_| Error::Code("script_config"))
}

#[derive(Serialize)]
pub struct ScriptOutbound {
    pub name: String,
    #[serde(rename = "type")]
    pub kind: String,
}

#[derive(Serialize)]
pub struct ScriptOutbounds {
    pub groups: Vec<ScriptOutbound>,
    pub nodes: Vec<ScriptOutbound>,
}

fn collect(doc: &Map<String, Value>, key: &str) -> Vec<ScriptOutbound> {
    doc.get(key)
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|item| {
            let name = item.get("name")?.as_str()?;
            let kind = item.get("type").and_then(Value::as_str).unwrap_or_default();
            (valid_target(name) && kind.len() <= 80).then(|| ScriptOutbound {
                name: name.into(),
                kind: kind.into(),
            })
        })
        .collect()
}

pub async fn outbounds(
    home: &Path,
    profile: &str,
    cancel: &CancellationToken,
) -> Result<ScriptOutbounds, Error> {
    if !valid_profile_id(profile) {
        return Err(CONFLICT.into());
    }
    let home = home.to_owned();
    let profile = profile.to_owned();
    let opts = tokio::task::spawn_blocking(move || {
        if profile_meta(&home, &profile, false)?.is_none_or(|p| p.kind == "custom") {
            return Err(CONFLICT);
        }
        Ok(StartOptions {
            config_path: home.join("profiles").join(format!("{profile}.yaml")),
            script: ProfileScript::read(&home, &profile)?,
            home_dir: home,
            profile,
            ..Default::default()
        })
    })
    .await
    .map_err(|_| STORE)??;
    let (_, doc) = raw_profile(opts, cancel)
        .await
        .map_err(|_| "script_config")?;
    Ok(ScriptOutbounds {
        groups: collect(&doc, "proxy-groups"),
        nodes: collect(&doc, "proxies"),
    })
}
