use std::borrow::Cow;
use std::io::{BufRead, BufReader, Read, Write};

use age::{Decryptor, Identity, IdentityFile, armor::ArmoredReader};
use ark_proxylink::{looks_like_share_links, subscription_profile};
use mahoro_crypto::age::{FILE_HEADER, verify_secret_keys};
use tokio_util::sync::CancellationToken;

use crate::storage::{Stage, bounded_read};
use crate::{Error, LIMIT};

const PEEK: usize = 4096;

pub fn is_age_header(head: &[u8]) -> bool {
    head.starts_with(FILE_HEADER.as_bytes()) || head.starts_with(b"age-encryption.org/v1\n")
}

fn age_reader(input: impl Read, secret_key: &str) -> Result<impl Read, Error> {
    if secret_key.trim().is_empty() {
        return Err(Error::AgeRequired);
    }
    // Mahoro 的 decrypt_bytes 只识别 armor，且会尝试进程全局密钥。订阅只能用自身的身份。
    verify_secret_keys(&[secret_key]).map_err(|_| Error::AgeDecrypt)?;
    let identities = IdentityFile::from_buffer(secret_key.as_bytes())
        .map_err(|_| Error::AgeDecrypt)?
        .into_identities()
        .map_err(|_| Error::AgeDecrypt)?;
    let decryptor = Decryptor::new(ArmoredReader::new(input)).map_err(|_| Error::AgeDecrypt)?;
    decryptor
        .decrypt(identities.iter().map(|id| id.as_ref() as &dyn Identity))
        .map_err(|_| Error::AgeDecrypt)
}

fn decrypt_error(error: Error) -> Error {
    if error == Error::Io {
        Error::AgeDecrypt
    } else {
        error
    }
}

/// 二进制与 ASCII armor 共用同一个认证解密器。非 age 输入按原切片返回，不使用全局密钥。
pub fn decrypt_age<'a>(
    data: &'a [u8],
    secret_key: &str,
    limit: usize,
) -> Result<Cow<'a, [u8]>, Error> {
    let limit = limit.min(LIMIT);
    if data.len() > limit {
        return Err(Error::TooLarge);
    }
    if !is_age_header(data) {
        return Ok(Cow::Borrowed(data));
    }
    bounded_read(age_reader(data, secret_key)?, limit)
        .map(Cow::Owned)
        .map_err(decrypt_error)
}

fn convert<'a>(plain: Cow<'a, [u8]>, limit: usize) -> Result<Cow<'a, [u8]>, Error> {
    // 不能解码的分享链接也要交给上层的配置检查，避免误判为网络失败。
    if let Some(yaml) = subscription_profile(&plain) {
        if yaml.len() > limit {
            return Err(Error::TooLarge);
        }
        return Ok(Cow::Owned(yaml));
    }
    Ok(plain)
}

/// 供内存中的订阅使用；磁盘路径走流式处理，不会为普通 YAML 再分配整份正文。
pub fn prepare<'a>(data: &'a [u8], secret_key: &str, limit: usize) -> Result<Cow<'a, [u8]>, Error> {
    let plain = decrypt_age(data, secret_key, limit)?;
    if looks_like_share_links(&plain[..plain.len().min(PEEK)]) {
        convert(plain, limit.min(LIMIT))
    } else {
        Ok(plain)
    }
}

pub(crate) fn prepare_file(
    stage: Stage,
    secret_key: &str,
    limit: usize,
    cancel: &CancellationToken,
) -> Result<Stage, Error> {
    let mut input = BufReader::with_capacity(PEEK, stage.open(limit)?);
    let head = input.fill_buf().map_err(|_| Error::Io)?;
    if is_age_header(head) {
        let reader = age_reader(input.take(limit as u64 + 1), secret_key)?;
        let (output, mut file) = stage.transformed()?;
        write_decrypted(reader, &mut file, limit, cancel)?;
        return Ok(output);
    }
    if !looks_like_share_links(head) {
        return Ok(stage);
    }
    let data = bounded_read(input, limit)?;
    let converted = convert(Cow::Borrowed(&data), limit)?;
    let Cow::Owned(yaml) = converted else {
        return Ok(stage);
    };
    let (output, mut file) = stage.transformed()?;
    file.write_all(&yaml).map_err(|_| Error::Io)?;
    Ok(output)
}

fn write_decrypted(
    mut plain: impl Read,
    file: &mut impl Write,
    limit: usize,
    cancel: &CancellationToken,
) -> Result<(), Error> {
    let mut head = Vec::with_capacity(PEEK);
    plain
        .by_ref()
        .take(PEEK as u64)
        .read_to_end(&mut head)
        .map_err(|_| Error::AgeDecrypt)?;
    if head.len() > limit {
        return Err(Error::TooLarge);
    }
    if looks_like_share_links(&head) {
        plain
            .take((limit - head.len()) as u64 + 1)
            .read_to_end(&mut head)
            .map_err(|_| Error::AgeDecrypt)?;
        if head.len() > limit {
            return Err(Error::TooLarge);
        }
        return file
            .write_all(&convert(Cow::Owned(head), limit)?)
            .map_err(|_| Error::Io);
    }
    file.write_all(&head).map_err(|_| Error::Io)?;
    let mut remaining = limit - head.len();
    let mut chunk = [0; 16 * 1024];
    loop {
        if cancel.is_cancelled() {
            return Err(Error::Canceled);
        }
        let n = plain.read(&mut chunk).map_err(|_| Error::AgeDecrypt)?;
        if n == 0 {
            return Ok(());
        }
        remaining = remaining.checked_sub(n).ok_or(Error::TooLarge)?;
        file.write_all(&chunk[..n]).map_err(|_| Error::Io)?;
    }
}
