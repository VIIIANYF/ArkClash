use ark_config::{
    filters::{
        LOCAL_PROXY_COUNT, LOCAL_PROXY_LIMIT, LocalProxyBody, invalid_part, valid_expression,
    },
    options::valid_profile_id,
    rules::{self, AddedRules, Rule},
    rulesets::RuleSetCatalog,
};
use serde_json::{Value, json};

#[test]
fn go_filter_profile_and_exit_cases_match() {
    for line in include_str!("../../config-rs/cases.jsonl").lines() {
        let v: Value = serde_json::from_str(line).unwrap();
        let Some(input) = v["args"][0].as_str() else {
            continue;
        };
        let result = match v["fn"].as_str().unwrap() {
            "InvalidProxyFilterPart" => json!(invalid_part(input)),
            "ValidProxyFilterExpression" => json!(valid_expression(input)),
            "ValidProfileID" => json!(valid_profile_id(input)),
            "ValidRuleTargetName" => json!(rules::valid_target(input)),
            "ValidExitName" => json!(rules::valid_exit(input)),
            _ => continue,
        };
        assert_eq!(result, v["ok"], "{line}");
    }
    assert_eq!(invalid_part("(?i)(?<![a-z])hk(?![a-z])`^東京`("), 3);
    assert!(!valid_expression(&"界".repeat(1366)));
}

#[test]
fn local_proxy_verdicts_are_private_and_link_batch_limits_apply_after_decode() {
    let node = json!({"name":"本地演示","type":"ss","server":"192.0.2.50","port":443,"cipher":"aes-128-gcm","password":"example@password/+"});
    let data = json!({"definitions":[node,{"name":"bad","type":"missing","server":"private-marker"},{"name":"direct","type":"direct"}]});
    let input = LocalProxyBody::parse(data.to_string().as_bytes()).unwrap();
    assert_eq!(input.validate(), ["", "local_proxy_rejected", ""]);
    let links = input.encode();
    assert!(links[0].starts_with("ss://") && links[1].is_empty() && links[2].is_empty());
    let body = json!({"lines":[links[0],"vless://invalid"]});
    let decoded = LocalProxyBody::parse(body.to_string().as_bytes())
        .unwrap()
        .decode()
        .unwrap();
    assert_eq!(decoded[0][0]["password"], node["password"]);
    assert!(decoded[1].is_empty());
    assert!(LocalProxyBody::parse(&vec![b' '; LOCAL_PROXY_LIMIT + 1]).is_err());
    let lines = format!("{}\n", links[0]).repeat(LOCAL_PROXY_COUNT);
    let bytes = serde_json::to_vec(&json!({"lines":[lines,links[0]]})).unwrap();
    assert_eq!(
        LocalProxyBody::parse(&bytes).unwrap().decode().unwrap_err(),
        "local_proxy_input"
    );
}

#[test]
fn unchanged_legacy_content_is_retained_but_changes_are_compiled() {
    let mut rules: AddedRules = serde_json::from_value(json!({"revision":"r","rules":[{"id":"1","kind":"IP-CIDR","payload":"bad","target":"DIRECT"}]})).unwrap();
    let catalog = RuleSetCatalog::default();
    rules.validate().unwrap();
    rules::validate_changes(&rules.rules, &rules.rules, &catalog).unwrap();
    assert_eq!(
        rules::validate_changes(&rules.rules, &[], &catalog),
        Err("profile_settings_invalid")
    );
    rules.rules[0].payload = "192.0.2.0/24".into();
    rules::validate_changes(&rules.rules, &[], &catalog).unwrap();
    rules.rules.push(rules.rules[0].clone());
    assert!(rules.validate().is_err());
    let managed: Rule = serde_json::from_value(
        json!({"id":"2","kind":"RULE-SET","payload":"absent","target":"REJECT"}),
    )
    .unwrap();
    assert_eq!(
        rules::validate_changes(&[managed], &[], &catalog),
        Err("rule_set_in_use")
    );
}
