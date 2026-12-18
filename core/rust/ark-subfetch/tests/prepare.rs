use std::borrow::Cow;
use std::io::Read;
use std::path::Path;

use age::armor::ArmoredReader;
use ark_subfetch::{Error, LIMIT, check_profile_path, decrypt_age, prepare};
use base64::{Engine, engine::general_purpose::STANDARD};
use mahoro_crypto::age::{encrypt_bytes, gen_x25519_key_pair};

const LINK: &str = "trojan://fixture@192.0.2.51:443?sni=fixture.test#test";

#[test]
fn binary_and_armored_age_require_this_subscriptions_identity_and_an_intact_stream() {
    let (secret, public) = gen_x25519_key_pair();
    let (other, _) = gen_x25519_key_pair();
    let plain = b"proxies: []\nrules: ['MATCH,DIRECT']\n";
    let armored = encrypt_bytes(plain, &[public]).unwrap();
    let mut binary = Vec::new();
    ArmoredReader::new(armored.as_slice())
        .read_to_end(&mut binary)
        .unwrap();
    for mut cipher in [armored, binary] {
        assert_eq!(decrypt_age(&cipher, " \t", LIMIT), Err(Error::AgeRequired));
        assert_eq!(decrypt_age(&cipher, &other, LIMIT), Err(Error::AgeDecrypt));
        assert_eq!(decrypt_age(&cipher, "bad", LIMIT), Err(Error::AgeDecrypt));
        let keys = format!("# test\n{other}\n{secret}\n");
        assert_eq!(
            decrypt_age(&cipher, &keys, cipher.len()).unwrap().as_ref(),
            plain
        );
        assert_eq!(
            decrypt_age(&cipher, &keys, cipher.len() - 1),
            Err(Error::TooLarge)
        );
        cipher.truncate(cipher.len() - 40);
        assert_eq!(decrypt_age(&cipher, &secret, LIMIT), Err(Error::AgeDecrypt));
    }
    assert!(matches!(decrypt_age(plain, "bad", LIMIT), Ok(Cow::Borrowed(data)) if data == plain));
}

#[test]
fn links_are_converted_after_decryption_but_ordinary_documents_pass_through() {
    let (secret, public) = gen_x25519_key_pair();
    for links in [format!("{LINK}\n"), STANDARD.encode(LINK)] {
        let encrypted = encrypt_bytes(links.as_bytes(), &[&public]).unwrap();
        let yaml = prepare(links.as_bytes(), "", LIMIT).unwrap();
        assert_eq!(prepare(&encrypted, &secret, LIMIT).unwrap(), yaml);
        assert!(std::str::from_utf8(&yaml).unwrap().contains("MATCH,PROXY"));
        assert_eq!(
            prepare(links.as_bytes(), "", links.len()),
            Err(Error::TooLarge)
        );
        assert_eq!(prepare(links.as_bytes(), "", 16), Err(Error::TooLarge));
    }
    for document in [
        "proxies: []\n".to_owned(),
        format!("{}proxies: []\n", "# 注释\n".repeat(2000)),
        "unsupported://text".to_owned(),
        "VGhpcyBpcyBub3QgYSBsaW5r".to_owned(),
    ] {
        assert!(
            matches!(prepare(document.as_bytes(), "", LIMIT), Ok(Cow::Borrowed(data)) if data == document.as_bytes())
        );
    }
}

#[test]
fn only_direct_children_of_the_two_profile_directories_are_accepted() {
    for (home, path) in [
        ("/data/files", "/data/files/profiles/one.yaml"),
        ("/data/files", "/data/files/profile-work/a.yaml.download"),
        (".", "profiles/a.yaml"),
        ("a/..", "profiles/a.yaml"),
        ("/", "/profiles/a.yaml"),
        ("/data/files", "/data/files/profiles/sub/../one.yaml"),
    ] {
        check_profile_path(Path::new(home), Path::new(path)).unwrap();
    }
    for (home, path) in [
        ("", "profiles/a.yaml"),
        ("/data/files", "/data/files/profiles"),
        ("/data/files", "/data/files/profiles/sub/a.yaml"),
        ("/data/files", "/data/files/profiles/.."),
        ("/data/files", "/data/files/profiles/../other/a.yaml"),
        ("/data/files", "/data/files/profiles-other/a.yaml"),
        ("/data/files", "/data/files-other/profiles/a.yaml"),
    ] {
        assert_eq!(
            check_profile_path(Path::new(home), Path::new(path)),
            Err(Error::InvalidProfilePath)
        );
    }
}
