use ark_ruleset::{ContentError, LINE_LIMIT, OUTPUT_LIMIT, compile, detect_format, validate_mrs};
use mahoro_rules::mrs::{
    MRS_MAGIC,
    RuleBehavior::{self, Classical, Domain, IpCidr},
    RuleFormat, convert_to_mrs,
};

#[test]
fn mahoro_mrs_round_trip_reports_compacted_count() {
    for (kind, name, source, expected) in [
        (
            Domain,
            "domain",
            "+.example.test\nfoo.test\n",
            "+.example.test\nfoo.test\n",
        ),
        (
            Domain,
            "domain",
            "B.test\n.b.test\n.a.test\n例子.测试\nB.test\n",
            "+.b.test\n.a.test\n例子.测试\n",
        ),
        (
            IpCidr,
            "ipcidr",
            "192.0.2.0/24\n2001:db8::/32\n",
            "192.0.2.0/24\n2001:db8::/32\n",
        ),
        (
            IpCidr,
            "ipcidr",
            "192.0.2.1/25\n192.0.2.200/25\n",
            "192.0.2.0/24\n",
        ),
    ] {
        let mut data = Vec::new();
        convert_to_mrs(source.as_bytes(), kind, RuleFormat::Text, &mut data).unwrap();
        assert_eq!(detect_format(&data), "mrs");
        assert!(validate_mrs(&data, kind));
        assert_eq!(
            compile(&data, name, "mrs"),
            Ok((expected.as_bytes().to_vec(), expected.lines().count()))
        );
        assert!(!validate_mrs(
            &data,
            if kind == Domain { IpCidr } else { Domain }
        ));
        assert!(!validate_mrs(&data, Classical));
        assert_eq!(compile(&data, "classical", "mrs"), Err(ContentError));
        assert_eq!(
            compile(&data[..data.len() - 1], name, "mrs"),
            Err(ContentError)
        );
        *data.last_mut().unwrap() ^= 1;
        assert!(!validate_mrs(&data, kind));
    }
}

// 用单个未压缩块构造 MRS，能独立控制各个长度字段和 LOUDS 位图。
fn frame(bytes: &[u8]) -> Vec<u8> {
    assert!(bytes.len() <= 128 << 10);
    let mut zstd = b"\x28\xb5\x2f\xfd\x00\x38".to_vec();
    let block = (bytes.len() as u32) << 3 | 1;
    zstd.extend_from_slice(&block.to_le_bytes()[..3]);
    zstd.extend_from_slice(bytes);
    zstd
}

fn header(kind: RuleBehavior) -> Vec<u8> {
    let mut data = MRS_MAGIC.to_vec();
    data.push(kind.wire_byte());
    data.extend_from_slice(&1u64.to_be_bytes());
    data.extend_from_slice(&0u64.to_be_bytes());
    data.push(1);
    data
}

fn domain_tree(leaves: u64, bitmap: u64, labels: &[u8]) -> Vec<u8> {
    let mut data = header(Domain);
    for value in [1, leaves, 1, bitmap, labels.len() as u64] {
        data.extend_from_slice(&value.to_be_bytes());
    }
    data.extend_from_slice(labels);
    data
}

#[test]
fn mrs_rejects_invalid_lengths_trailing_data_and_disconnected_trees() {
    let good = domain_tree(2, 0b110, b"a");
    assert_eq!(
        compile(&frame(&good), "domain", "mrs"),
        Ok((b"a\n".to_vec(), 1))
    );
    for offset in [5, 13, 22, 38, 54] {
        let mut data = good.clone();
        data[offset..offset + 8].copy_from_slice(&u64::MAX.to_be_bytes());
        assert!(!validate_mrs(&frame(&data), Domain));
    }
    for count in [0, LINE_LIMIT as u64 + 1] {
        let mut data = good.clone();
        data[5..13].copy_from_slice(&count.to_be_bytes());
        assert!(!validate_mrs(&frame(&data), Domain));
    }
    for offset in [0, 3, 21] {
        let mut data = good.clone();
        data[offset] ^= 0x80;
        assert!(!validate_mrs(&frame(&data), Domain));
    }
    for len in 0..good.len() {
        assert!(!validate_mrs(&frame(&good[..len]), Domain));
    }
    for invalid in [
        domain_tree(2, 0b101, b"a"),
        domain_tree(2, 0b010, b"a"),
        domain_tree(0, 0, b""),
        [good.as_slice(), &[0]].concat(),
    ] {
        assert!(!validate_mrs(&frame(&invalid), Domain));
    }
    for label in [0, b'/', 0xff] {
        let invalid = frame(&domain_tree(2, 0b110, &[label]));
        assert_eq!(compile(&invalid, "domain", "mrs"), Err(ContentError));
    }
    let mut over_window = frame(&good);
    over_window[5] = 0x80;
    assert!(!validate_mrs(&over_window, Domain));
}

#[test]
fn deep_domain_tree_stays_off_the_call_stack() {
    for depth in [2048, 2049] {
        let domain = "a".repeat(depth);
        let mut data = Vec::new();
        convert_to_mrs(domain.as_bytes(), Domain, RuleFormat::Text, &mut data).unwrap();
        assert_eq!(validate_mrs(&data, Domain), depth == 2048);
        let expected = if depth == 2048 {
            Ok((format!("{domain}\n").into_bytes(), 1))
        } else {
            Err(ContentError)
        };
        assert_eq!(compile(&data, "domain", "mrs"), expected);
    }
}

fn ip_range(from: u128, to: u128) -> Vec<u8> {
    let mut data = header(IpCidr);
    data.extend_from_slice(&1u64.to_be_bytes());
    data.extend_from_slice(&from.to_be_bytes());
    data.extend_from_slice(&to.to_be_bytes());
    data
}

#[test]
fn mrs_ip_must_have_same_family_and_increasing_bounds() {
    let v4 = 0xffff_0000_0000_u128;
    for (from, to) in [(0, v4), (v4, u128::MAX), (v4 + 2, v4 + 1), (2, 1)] {
        assert!(!validate_mrs(&frame(&ip_range(from, to)), IpCidr));
    }
    let range = ip_range(v4 + 1, v4 + 3);
    assert_eq!(
        compile(&frame(&range), "ipcidr", "mrs"),
        Ok((b"0.0.0.1/32\n0.0.0.2/31\n".to_vec(), 2))
    );
    let mut overflow = range;
    overflow[22..30].copy_from_slice(&(1u64 << 59).to_be_bytes());
    assert!(!validate_mrs(&frame(&overflow), IpCidr));
}

#[test]
fn zstd_expansion_is_bounded_across_frames_even_in_reserved_bytes() {
    let mut plain = ip_range(0, u128::MAX);
    for total in [OUTPUT_LIMIT, OUTPUT_LIMIT + 1] {
        let mut extra = total - plain.len();
        plain[13..21].copy_from_slice(&(extra as u64).to_be_bytes());
        let mut data = frame(&plain[..21]);
        // 第二帧全由 RLE 块组成，解压后形成保留区。第三帧才有有效载荷。
        data.extend_from_slice(b"\x28\xb5\x2f\xfd\x00\x38");
        while extra > 0 {
            let chunk = extra.min(128 << 10);
            extra -= chunk;
            let block = (chunk as u32) << 3 | 2 | u32::from(extra == 0);
            data.extend_from_slice(&block.to_le_bytes()[..3]);
            data.push(0);
        }
        data.extend_from_slice(&frame(&plain[21..]));
        assert_eq!(validate_mrs(&data, IpCidr), total == OUTPUT_LIMIT);
    }
}
