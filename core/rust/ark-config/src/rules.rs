use std::collections::{HashMap, HashSet};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::{options::valid_profile_id, rulesets::RuleSetCatalog};

pub const FILE_NAME: &str = "added-rules.json";
const INVALID: &str = "profile_settings_invalid";

#[derive(Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AddedRules {
    pub revision: String,
    pub rules: Vec<Rule>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub profiles: Vec<ProfileRules>,
}

#[derive(Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ProfileRules {
    pub profile: String,
    pub revision: String,
    pub rules: Vec<Rule>,
    pub disabled: Vec<String>,
    #[serde(default)]
    pub match_target: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub exit_targets: Vec<Exit>,
}

#[derive(Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Exit {
    pub name: String,
    pub target: String,
}

#[derive(Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Rule {
    pub id: String,
    pub kind: String,
    pub payload: String,
    pub target: String,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub custom_exit: bool,
    #[serde(default)]
    pub no_resolve: bool,
    #[serde(default)]
    pub source: bool,
}

fn valid_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 80
}

pub fn valid_target(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 1024
        && name.trim() == name
        && !name.contains([',', '\0', '\r', '\n'])
}

pub fn valid_exit(name: &str) -> bool {
    valid_target(name) && !builtin(&name.to_uppercase()) && !name.eq_ignore_ascii_case("MATCH")
}

fn valid_list(rules: &[Rule]) -> bool {
    let mut ids = HashSet::new();
    rules.len() <= 1000
        && rules
            .iter()
            .all(|rule| rule.valid() && ids.insert(&rule.id))
}

/// 老配置里未编辑的规则不应因解析器升级而挡住其他修改。
pub fn validate_changes(
    rules: &[Rule],
    previous: &[Rule],
    catalog: &RuleSetCatalog,
) -> Result<(), &'static str> {
    if !valid_list(rules) {
        return Err(INVALID);
    }
    let old: HashMap<_, _> = previous.iter().map(|r| (&r.id, r)).collect();
    for rule in rules {
        if old.get(&rule.id) == Some(&rule) {
            continue;
        }
        if rule.kind == "RULE-SET" {
            if catalog.find(&rule.payload).is_none() {
                return Err("rule_set_in_use");
            }
        } else {
            ark_ruleset::validate_added_rule(&rule.raw("DIRECT")).map_err(|_| INVALID)?;
        }
    }
    Ok(())
}

impl Rule {
    pub fn valid(&self) -> bool {
        let target_ok = if self.custom_exit {
            valid_exit(&self.target)
        } else {
            self.target == "MATCH" || builtin(&self.target)
        };
        let text = &self.payload;
        if !target_ok
            || !valid_id(&self.id)
            || text.is_empty()
            || text.len() > 2048
            || text.trim() != text
            || text.contains(['\0', '\r', '\n'])
        {
            return false;
        }
        match self.kind.as_str() {
            "RULE-SET" => ark_ruleset::valid_id(text),
            "IP-CIDR" | "IP-CIDR6" | "IP-SUFFIX" | "IP-ASN" | "GEOIP" => !text.contains(','),
            _ if self.no_resolve || self.source => false,
            "DOMAIN" | "DOMAIN-SUFFIX" | "DOMAIN-KEYWORD" | "DOMAIN-WILDCARD" | "GEOSITE"
            | "SRC-GEOIP" | "SRC-IP-ASN" | "SRC-IP-CIDR" | "SRC-IP-SUFFIX" | "DST-PORT"
            | "SRC-PORT" | "IN-PORT" | "IN-TYPE" | "IN-USER" | "IN-NAME" | "REMATCH-NAME"
            | "NETWORK" | "DSCP" => !text.contains(','),
            "AND" | "OR" | "NOT" => !ark_ruleset::has_non_portable_child(text),
            "DOMAIN-REGEX" => true,
            _ => false,
        }
    }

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

impl Default for AddedRules {
    fn default() -> Self {
        Self {
            revision: "default".into(),
            rules: Vec::new(),
            profiles: Vec::new(),
        }
    }
}

impl AddedRules {
    pub fn validate(&self) -> Result<(), &'static str> {
        if !valid_id(&self.revision) || !valid_list(&self.rules) {
            return Err(INVALID);
        }
        let mut ids = HashSet::new();
        for p in &self.profiles {
            let mut names = HashSet::new();
            let mut disabled = HashSet::new();
            if !valid_profile_id(&p.profile)
                || !ids.insert(&p.profile)
                || !valid_id(&p.revision)
                || !valid_list(&p.rules)
                || (!p.match_target.is_empty() && !valid_target(&p.match_target))
                || p.exit_targets.len() > 1000
                || p.disabled.len() > 1000
                || !p.exit_targets.iter().all(|exit| {
                    valid_exit(&exit.name) && valid_target(&exit.target) && names.insert(&exit.name)
                })
                || !p
                    .disabled
                    .iter()
                    .all(|id| valid_id(id) && disabled.insert(id))
            {
                return Err(INVALID);
            }
        }
        Ok(())
    }

    pub fn for_profile(&self, profile: &str) -> Option<&ProfileRules> {
        self.profiles.iter().find(|entry| entry.profile == profile)
    }

    pub fn effective<'a>(&'a self, local: Option<&'a ProfileRules>) -> Vec<&'a Rule> {
        let disabled: HashSet<_> = local.into_iter().flat_map(|p| &p.disabled).collect();
        local
            .into_iter()
            .flat_map(|p| &p.rules)
            .chain(self.rules.iter().filter(|r| !disabled.contains(&r.id)))
            .collect()
    }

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
        let local = self.for_profile(profile);
        Self::prepend_effective(document, local, &self.effective(local))
    }

    pub(crate) fn prepend_effective(
        document: &mut Map<String, Value>,
        local: Option<&ProfileRules>,
        effective: &[&Rule],
    ) -> Result<(), &'static str> {
        let mut prefix = Vec::with_capacity(effective.len());
        if effective
            .iter()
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
            prefix.extend(
                effective
                    .iter()
                    .map(|rule| Value::String(rule.raw(&rule.target))),
            );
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
