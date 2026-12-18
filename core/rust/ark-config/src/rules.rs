use std::collections::{HashMap, HashSet};

use serde::Deserialize;
use serde_json::{Map, Value};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AddedRules {
    pub revision: String,
    pub rules: Vec<Rule>,
    #[serde(default)]
    pub profiles: Vec<ProfileRules>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ProfileRules {
    pub profile: String,
    pub revision: String,
    pub rules: Vec<Rule>,
    pub disabled: Vec<String>,
    #[serde(default)]
    pub match_target: String,
    #[serde(default)]
    pub exit_targets: Vec<Exit>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Exit {
    pub name: String,
    pub target: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Rule {
    pub id: String,
    pub kind: String,
    pub payload: String,
    pub target: String,
    #[serde(default)]
    pub custom_exit: bool,
    #[serde(default)]
    pub no_resolve: bool,
    #[serde(default)]
    pub source: bool,
}

impl Rule {
    fn raw(&self, target: &str) -> String {
        let managed;
        let payload = if self.kind == "RULE-SET" {
            managed = ark_ruleset::managed_name(&self.payload);
            &managed
        } else {
            &self.payload
        };
        let mut line = format!("{},{payload},{target}", self.kind);
        if self.no_resolve {
            line.push_str(",no-resolve");
        }
        if self.source {
            line.push_str(",src");
        }
        line
    }
}

fn builtin(name: &str) -> bool {
    matches!(
        name,
        "DIRECT" | "REJECT" | "REJECT-DROP" | "PASS" | "PASS-RULE" | "COMPATIBLE" | "GLOBAL"
    )
}

fn last_match(document: &Map<String, Value>) -> Option<&str> {
    document
        .get("rules")?
        .as_array()?
        .iter()
        .rev()
        .find_map(|line| {
            let (kind, target) = line.as_str()?.split_once(',')?;
            let target = target.trim();
            (kind.trim() == "MATCH" && !target.is_empty()).then_some(target)
        })
}

impl AddedRules {
    /// 在脚本最终出站上解析附加规则。全部目标确定后才修改文档，避免预览留下半份规则。
    pub fn prepend(
        &self,
        document: &mut Map<String, Value>,
        profile: &str,
        custom: bool,
    ) -> Result<(), &'static str> {
        if profile.is_empty() || custom {
            return Ok(());
        }
        let local = self.profiles.iter().find(|entry| entry.profile == profile);
        let disabled: HashSet<_> = local.into_iter().flat_map(|p| &p.disabled).collect();
        let effective = local
            .into_iter()
            .flat_map(|p| &p.rules)
            .chain(self.rules.iter().filter(|r| !disabled.contains(&r.id)));
        let mut prefix = Vec::new();
        if effective
            .clone()
            .any(|r| r.custom_exit || r.target == "MATCH")
        {
            let outbounds: HashSet<_> = ["proxy-groups", "proxies"]
                .into_iter()
                .filter_map(|key| document.get(key)?.as_array())
                .flatten()
                .filter_map(|entry| entry.get("name")?.as_str())
                .collect();
            let usable = |name: &str| builtin(name) || outbounds.contains(name);
            let selected = local.map_or("", |p| p.match_target.as_str());
            let fallback = if usable(selected) {
                Some(selected)
            } else {
                last_match(document).filter(|name| usable(name))
            };
            let mapped: HashMap<_, _> = local
                .into_iter()
                .flat_map(|p| &p.exit_targets)
                .filter(|exit| usable(&exit.target))
                .map(|exit| (exit.name.as_str(), exit.target.as_str()))
                .collect();
            for rule in effective {
                let name = rule.target.as_str();
                let target = if rule.custom_exit {
                    mapped
                        .get(name)
                        .copied()
                        .or_else(|| outbounds.get(name).copied())
                        .or(fallback)
                        .unwrap_or("DIRECT")
                } else if name == "MATCH" {
                    // 显式选了已消失的组时，不能静默改走配置的 MATCH。
                    fallback
                        .filter(|_| selected.is_empty() || usable(selected))
                        .ok_or("added_rules_match_target")?
                } else {
                    name
                };
                prefix.push(Value::String(rule.raw(target)));
            }
        } else {
            prefix.extend(effective.map(|rule| Value::String(rule.raw(&rule.target))));
        }
        if prefix.is_empty() {
            return Ok(());
        }
        let rules = document.entry("rules").or_insert(Value::Null);
        if !rules.is_null() {
            prefix.append(rules.as_array_mut().ok_or("profile_settings_invalid")?);
        }
        *rules = Value::Array(prefix);
        Ok(())
    }
}
