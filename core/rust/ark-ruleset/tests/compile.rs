use ark_ruleset::{
    ContentError, INPUT_LIMIT, LINE_LIMIT, compile, detect_format, has_non_portable_child,
    is_managed_name, managed_name, valid_id,
};
use serde_json::Value;

#[test]
fn recorded_go_cases() {
    for (index, line) in include_str!("../../ruleset-rs/cases.jsonl")
        .lines()
        .enumerate()
    {
        let case: Value = serde_json::from_str(line).unwrap();
        let arg = &case["args"][0];
        let actual = match case["fn"].as_str().unwrap() {
            "ValidID" => Value::from(valid_id(arg.as_str().unwrap())),
            "ManagedName" => Value::from(managed_name(arg.as_str().unwrap())),
            "IsManagedName" => Value::from(is_managed_name(arg.as_str().unwrap())),
            "HasNonPortableChild" => Value::from(has_non_portable_child(arg.as_str().unwrap())),
            "DetectFormat" => {
                let data: Vec<u8> = serde_json::from_value(arg.clone()).unwrap();
                Value::from(detect_format(&data))
            }
            other => panic!("未知样例 {other}"),
        };
        assert_eq!(actual, case["ok"], "cases.jsonl:{}", index + 1);
    }
}

#[test]
fn portable_children_use_go_whitespace_and_case_folding() {
    for rule in [
        "((PROCESS-NAME,curl),(DOMAIN,example.test))",
        "((RULE-SET,foo))",
        "( \t\n\x0c\rsub-rule\t,foo)",
        "(proceſs-path,/bin/sh)",
    ] {
        assert!(has_non_portable_child(rule), "{rule}");
    }
    for rule in [
        "((DOMAIN,example.test),(DST-PORT,443))",
        "(PROCESS-,x)",
        "(\x0bRULE-SET,foo)",
        "(\u{a0}RULE-SET,foo)",
    ] {
        assert!(!has_non_portable_child(rule), "{rule}");
    }
}

#[test]
fn strict_yaml_preserves_scalar_spelling_order_and_duplicates() {
    for (source, kind, expected, count) in [
        (
            "payload: [+.example.test, other.test]\n",
            "domain",
            "+.example.test\nother.test\n",
            2,
        ),
        (
            "rules:\n  - DOMAIN-SUFFIX,example.test\n",
            "classical",
            "DOMAIN-SUFFIX,example.test\n",
            1,
        ),
        (
            "\u{feff}{\"payload\":[\"192.0.2.1/24\",\"2001:db8::4/64\"]}",
            "ipcidr",
            "192.0.2.0/24\n2001:db8::/64\n",
            2,
        ),
        (
            "metadata: {rules: [ignored], more: [1, {a: b}]}\npayload: [001, true, null, '  大写.Test ', 001]\n",
            "domain",
            "001\ntrue\nnull\n大写.Test\n001\n",
            5,
        ),
        (
            "---\nrules:\n  - &anchor 'DOMAIN-REGEX,^a{1,3}$'\nother: *anchor\n...\n",
            "classical",
            "DOMAIN-REGEX,^a{1,3}$\n",
            1,
        ),
    ] {
        assert_eq!(detect_format(source.as_bytes()), "yaml");
        assert_eq!(
            compile(source.as_bytes(), kind, "yaml"),
            Ok((expected.as_bytes().to_vec(), count)),
            "{source}"
        );
    }
}

#[test]
fn yaml_requires_one_document_and_one_scalar_sequence() {
    for source in [
        "[a, b]",
        "metadata: {payload: [a]}",
        "rules: []",
        "payload: a",
        "payload: [a, b",
        "payload: [a]\n---\nrules: [b]",
        "payload: [a]\n---",
        "payload: [a]\npayload: [b]",
        "rules: []\npayload: [b]",
        "payload: [a, [b]]",
        "rules: [a, {b: c}]",
        "payload: [a, '']",
        "rules: [a, '# not a comment']",
        "payload: [a, '// x']",
        "rules: [a, \"b\\0c\"]",
        "other: &seq [a]\npayload: *seq",
        "payload: [&item a, *item]",
        "payload: [a]\nextra: [",
    ] {
        assert_eq!(
            compile(source.as_bytes(), "domain", "yaml"),
            Err(ContentError),
            "{source}"
        );
    }
    for source in [
        "rules: [\"DOMAIN,a\\nDOMAIN,b\"]",
        "payload: [\"DOMAIN,a\\rb\"]",
    ] {
        assert_eq!(
            compile(source.as_bytes(), "classical", "yaml"),
            Err(ContentError)
        );
    }
    let nested = format!(
        "payload: [a]\nextra: {}x{}",
        "[".repeat(1024),
        "]".repeat(1024)
    );
    assert_eq!(
        compile(nested.as_bytes(), "domain", "yaml"),
        Err(ContentError)
    );
}

#[test]
fn text_skips_comments_and_masks_hosts_but_preserves_classical_source() {
    for (source, kind, expected, count) in [
        (
            "\u{feff}# test\r\n  // note\n192.0.2.1/24\n2001:db8::abc/0\n::ffff:192.0.2.42/120",
            "ipcidr",
            "192.0.2.0/24\n::/0\n::ffff:192.0.2.0/120\n",
            3,
        ),
        (
            "\n *.example.test \r\n.elsewhere.test\n+._abc.网络\ne\u{301}.a\n",
            "domain",
            "*.example.test\n.elsewhere.test\n+._abc.网络\ne\u{301}.a\n",
            4,
        ),
        (
            "domain,Example.test\nAND,((DOMAIN-SUFFIX,a),(NOT,((DST-PORT,22))))\nIP-CIDR,192.0.2.3/24,no-resolve",
            "classical",
            "domain,Example.test\nAND,((DOMAIN-SUFFIX,a),(NOT,((DST-PORT,22))))\nIP-CIDR,192.0.2.3/24,no-resolve\n",
            3,
        ),
    ] {
        assert_eq!(
            compile(source.as_bytes(), kind, "text"),
            Ok((expected.as_bytes().to_vec(), count))
        );
    }
}

#[test]
fn one_bad_entry_rejects_the_entire_candidate_without_echoing_input() {
    for (kind, first, invalid) in [
        (
            "domain",
            "a.test",
            &[
                "<html>Error</html>",
                "https://broken.test/path",
                "a..b",
                "a.*b",
                "+",
                "plus.+",
                "a.",
                "a b",
                "192.0.2.0/24",
                "DOMAIN,a",
            ] as &[&str],
        ),
        (
            "ipcidr",
            "192.0.2.1/24",
            &[
                "a.test",
                "192.0.2.1",
                "::1/129",
                "192.0.2.1/024",
                "::1/+1",
                "fe80::1%eth0/64",
            ] as &[&str],
        ),
        (
            "classical",
            "DOMAIN,a",
            &[
                "RULE-SET,nested",
                "match,DIRECT",
                "SUB-RULE,(DOMAIN,test)",
                "UID,12",
                "process-name,foo",
                "OR,((DOMAIN,y),(rule-set,x))",
                "NOT,((UID,12))",
                "AND,((DOMAIN,x),(PROCESS-PATH,/secret))",
                "DOMAIN",
                "IP-CIDR,not-an-ip",
                "NOT,((NETWORK,TCP),(NETWORK,UDP))",
                "NETWORK,x",
                "DOMAIN-REGEX,(",
                "DOMAIN,a\rb",
            ] as &[&str],
        ),
    ] {
        for line in invalid {
            let data = format!("{first}\n{line}\n");
            let err = compile(data.as_bytes(), kind, "text").expect_err(line);
            assert_eq!(err.to_string(), "rule_set_content");
        }
    }
    for data in [
        b"".as_slice(),
        b"# only\n//comments",
        b"abc\n#\0",
        b"abc\n#\xff",
    ] {
        assert_eq!(compile(data, "domain", "text"), Err(ContentError));
    }
    for (kind, format) in [
        ("domain", ""),
        ("auto", "text"),
        ("domain", "auto"),
        ("Domain", "text"),
    ] {
        assert_eq!(compile(b"abc", kind, format), Err(ContentError));
    }
}

#[test]
fn text_limits_are_inclusive_and_measured_in_bytes() {
    let mut input = b"a\n#".to_vec();
    input.resize(INPUT_LIMIT, b'a');
    assert_eq!(compile(&input, "domain", "text"), Ok((b"a\n".to_vec(), 1)));
    input.push(b'a');
    assert_eq!(compile(&input, "domain", "text"), Err(ContentError));
    let mut line = "é".repeat(1024);
    assert_eq!(compile(line.as_bytes(), "domain", "text").unwrap().1, 1);
    line.push('x');
    assert_eq!(
        compile(line.as_bytes(), "domain", "text"),
        Err(ContentError)
    );
    let mut rows = b"::/0\n".repeat(LINE_LIMIT);
    assert_eq!(compile(&rows, "ipcidr", "text").unwrap().1, LINE_LIMIT);
    rows.extend_from_slice(b"::/0");
    assert_eq!(compile(&rows, "ipcidr", "text"), Err(ContentError));
    let logic = format!("{}DOMAIN,x{}", "NOT,((".repeat(128), "))".repeat(128));
    assert_eq!(
        compile(logic.as_bytes(), "classical", "text"),
        Err(ContentError)
    );
}
