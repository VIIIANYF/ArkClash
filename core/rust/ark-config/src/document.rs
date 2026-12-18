//! 在转成无类型 JSON 之前保留 Reality 短标识的原始拼写。
use granit_parser::{Event, Parser, ScalarStyle};
use mahoro_common::yaml;
use mahoro_crypto::age;
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};
use std::borrow::Cow;
use tokio_util::sync::CancellationToken;

use crate::{
    compose::Error,
    options::{StartOptions, check_profile_path},
    scripts::script_input,
};

type Document = Map<String, Value>;

#[derive(Clone, Copy)]
enum Container {
    Map { key: bool, short: bool },
    Sequence { short: bool },
}

fn preserve_ids(text: &str) -> Result<Cow<'_, str>, ()> {
    if !text.contains("short-id") {
        return Ok(Cow::Borrowed(text));
    }
    let mut stack = Vec::new();
    let mut out = String::new();
    let mut last = 0;
    let options = granit_parser::options! { emit_comments: false };
    for next in Parser::new_from_str_with_options(text, options) {
        let (event, span) = next.map_err(|_| ())?;
        match event {
            Event::DocumentEnd { .. } => break,
            Event::MappingEnd { .. } | Event::SequenceEnd { .. } => {
                stack.pop();
                continue;
            }
            Event::MappingStart { .. }
            | Event::SequenceStart { .. }
            | Event::Scalar { .. }
            | Event::Alias { .. } => (),
            _ => continue,
        }
        let short = match stack.last_mut() {
            Some(Container::Sequence { short }) => *short,
            Some(Container::Map { key, short }) => {
                let value = !*key && *short;
                *short = *key && event.scalar().is_some_and(|(s, _)| s == "short-id");
                *key = !*key;
                value
            }
            None => false,
        };
        match event {
            Event::SequenceStart { .. } => stack.push(Container::Sequence { short }),
            Event::MappingStart { .. } => stack.push(Container::Map {
                key: true,
                short: false,
            }),
            Event::Scalar { .. } if short => {
                let Some((value, ScalarStyle::Plain { .. })) = event.scalar() else {
                    continue;
                };
                if !value.starts_with([
                    '+', '-', '.', '0', '1', '2', '3', '4', '5', '6', '7', '8', '9',
                ]) || !value
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'+' | b'-' | b'.' | b'_'))
                {
                    continue;
                }
                let start = span.start.byte_offset().ok_or(())?;
                let end = span.end.byte_offset().ok_or(())?;
                if text.get(start..end) != Some(value) {
                    return Err(());
                }
                out.push_str(text.get(last..start).ok_or(())?);
                out.push('\'');
                out.push_str(value);
                out.push('\'');
                last = end;
            }
            _ => (),
        }
    }
    if last == 0 {
        return Ok(Cow::Borrowed(text));
    }
    out.push_str(&text[last..]);
    Ok(Cow::Owned(out))
}

fn decode(data: &[u8]) -> Result<Document, ()> {
    let decrypted;
    let plain = if data.starts_with(age::FILE_HEADER.as_bytes()) {
        decrypted = age::decrypt_bytes(data, &[""]).map_err(|_| ())?;
        &decrypted[..]
    } else {
        data
    };
    let text;
    let input = match plain {
        [0xfe, 0xff, bytes @ ..] | [0xff, 0xfe, bytes @ ..] => {
            let (units, tail) = bytes.as_chunks::<2>();
            if !tail.is_empty() {
                return Err(());
            }
            let convert = if plain[0] == 0xff {
                u16::from_le_bytes
            } else {
                u16::from_be_bytes
            };
            text = char::decode_utf16(units.iter().copied().map(convert))
                .collect::<Result<String, _>>()
                .map_err(|_| ())?;
            &text
        }
        _ => std::str::from_utf8(plain).map_err(|_| ())?,
    };
    yaml::from_str::<Option<Document>>(&preserve_ids(input)?)
        .map(Option::unwrap_or_default)
        .map_err(|_| ())
}

enum Raw {
    Plain(Document),
    Input(Vec<u8>),
}

fn read(opts: &mut StartOptions) -> Result<Raw, Error> {
    let invalid = if opts.script.enabled() {
        "script_config"
    } else {
        "invalid_yaml"
    };
    if opts.config_path.as_os_str().is_empty() {
        if !opts.profile.is_empty() {
            return Err(invalid.into());
        }
        opts.content_hash.clear();
        return Ok(Raw::Plain(Document::new()));
    }
    check_profile_path(&opts.home_dir, &opts.config_path)?;
    let data = std::fs::read(&opts.config_path).map_err(|e| {
        if e.kind() == std::io::ErrorKind::NotFound {
            "not_found"
        } else {
            invalid
        }
    })?;
    if data.is_empty() {
        return Err(invalid.into());
    }
    opts.content_hash = hex::encode(Sha256::digest(&data));
    let doc = decode(&data).map_err(|_| invalid)?;
    drop(data);
    if opts.script.source.is_empty() || opts.custom_rules {
        Ok(Raw::Plain(doc))
    } else {
        Ok(Raw::Input(script_input(doc)?))
    }
}

pub(crate) async fn raw_profile(
    mut opts: StartOptions,
    cancel: &CancellationToken,
) -> Result<(StartOptions, Document), Error> {
    if cancel.is_cancelled() {
        return Err("script_canceled".into());
    }
    let (opts, raw) = tokio::task::spawn_blocking(move || read(&mut opts).map(|raw| (opts, raw)))
        .await
        .map_err(|_| "invalid_yaml")??;
    let doc = match raw {
        Raw::Plain(doc) => doc,
        Raw::Input(input) => {
            let result = ark_script::evaluate(opts.script.source.clone(), input, cancel).await?;
            tokio::task::spawn_blocking(move || serde_json::from_slice(&result))
                .await
                .map_err(|_| "script_config")?
                .map_err(|_| "script_config")?
        }
    };
    if cancel.is_cancelled() {
        return Err("script_canceled".into());
    }
    Ok((opts, doc))
}
