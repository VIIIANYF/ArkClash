use ark_ruleset::{
    ContentError, PROVIDER_LIMIT, validate_added_rule, validate_provider, validate_replacement,
};
use mahoro_rules::mrs::{RuleBehavior, RuleFormat, convert_to_mrs};

#[test]
fn provider_rules_check_every_entry_without_imposing_portability() {
    for (behavior, format, input) in [
        ("domain", "yaml", "payload:\n  - 'a.example.test'\n"),
        ("ipcidr", "text", "192.0.2.0/24\n"),
        ("classical", "text", "DOMAIN,example.test\n"),
        ("classical", "text", "UID,12\nPROCESS-NAME,client\n"),
    ] {
        validate_provider(input.as_bytes(), behavior, format).unwrap();
    }
    for (behavior, format, input) in [
        ("domain", "text", "good.test\nbad/domain.test"),
        ("domain", "yaml", "payload: [ok.test, [bad.test]]"),
        (
            "domain",
            "yaml",
            "payload: [ok.test]\n---\nrules: [other.test]",
        ),
        ("ipcidr", "text", "192.0.2.0/24\ninvalid"),
        ("classical", "text", "DOMAIN,ok.test\nRULE-SET,nested"),
        (
            "classical",
            "text",
            "DOMAIN,ok.test\nAND,((DOMAIN,y),(RULE-SET,x))",
        ),
        ("classical", "text", "DOMAIN,ok.test\nMATCH,DIRECT"),
        ("classical", "text", "DOMAIN,ok.test\nIP-CIDR,invalid"),
    ] {
        assert_eq!(
            validate_replacement(input.as_bytes(), behavior, format),
            Err(ContentError)
        );
    }
    let mut data = b"ok.test\n#".to_vec();
    data.resize(PROVIDER_LIMIT, b'x');
    validate_replacement(&data, "domain", "text").unwrap();
    data.push(b'x');
    assert_eq!(
        validate_replacement(&data, "domain", "text"),
        Err(ContentError)
    );
}

#[test]
fn provider_mrs_requires_matching_behavior() {
    let mut data = Vec::new();
    convert_to_mrs(
        b"ok.example.test\n",
        RuleBehavior::Domain,
        RuleFormat::Text,
        &mut data,
    )
    .unwrap();
    validate_provider(&data, "domain", "mrs").unwrap();
    assert_eq!(validate_provider(&data, "ipcidr", "mrs"), Err(ContentError));
}

#[test]
fn added_rules_keep_their_target_and_use_the_runtime_parser() {
    for line in [
        "DOMAIN-REGEX,^a{1,3}$,DIRECT",
        "IP-CIDR,192.0.2.0/24,DIRECT,no-resolve,src",
        "AND,((DOMAIN,ok.test),(DST-PORT,443)),DIRECT",
        "RULE-SET,__arkclash_ruleset_sample,DIRECT",
    ] {
        validate_added_rule(line).unwrap();
    }
    for line in [
        "DOMAIN,a",
        "IP-CIDR,invalid,DIRECT",
        "DOMAIN-REGEX,(,DIRECT",
    ] {
        assert_eq!(validate_added_rule(line), Err(ContentError));
    }
    let deep = format!(
        "{}DOMAIN,x{},DIRECT",
        "NOT,((".repeat(100),
        "))".repeat(100)
    );
    assert_eq!(validate_added_rule(&deep), Err(ContentError));
}
