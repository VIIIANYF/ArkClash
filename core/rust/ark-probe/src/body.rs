use std::io;

use ark_ctrl::ApiError;
use ark_ruletunnel::RuleBody;
use async_compression::tokio::bufread::GzipDecoder;
use futures_util::TryStreamExt;
use http_body_util::BodyExt;
use regex::Regex;
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio_util::io::StreamReader;

use crate::invalid;

const JSON_LIMIT: usize = 64 << 10;
const SCAN_LIMIT: usize = 8 << 20;
const CHUNK: usize = 32 << 10;
const OVERLAP: usize = 256;

pub(super) enum Mode {
    None,
    Small,
    Html,
    Json,
    Scan(Regex),
}

impl Mode {
    pub(super) fn parse(mode: &str, pattern: &str) -> Result<Self, ApiError> {
        let bad_pattern = || invalid("invalid_probe_scan_pattern");
        let mode = match mode {
            "none" => Self::None,
            "small" => Self::Small,
            "html" => Self::Html,
            "json" => Self::Json,
            "scan" => {
                if pattern.is_empty() || pattern.len() > 512 {
                    return Err(bad_pattern());
                }
                return mahoro_core::go_regexp::compile(pattern)
                    .map(Self::Scan)
                    .map_err(|_| bad_pattern());
            }
            _ => return Err(invalid("invalid_probe_body_mode")),
        };
        if !pattern.is_empty() {
            return Err(bad_pattern());
        }
        Ok(mode)
    }

    pub(super) async fn collect(&self, body: RuleBody, gzip: bool) -> io::Result<String> {
        let mut stream = StreamReader::new(body.into_data_stream().map_err(io::Error::other));
        if gzip {
            let mut decoder = GzipDecoder::new(stream);
            decoder.multiple_members(true);
            self.read(&mut decoder).await
        } else {
            self.read(&mut stream).await
        }
    }

    async fn read(&self, reader: &mut (dyn AsyncRead + Send + Unpin)) -> io::Result<String> {
        let limit = match self {
            Self::None => return Ok(String::new()),
            Self::Small => 16 << 10,
            Self::Html => 512 << 10,
            Self::Json => JSON_LIMIT + 1,
            Self::Scan(pattern) => return scan(reader, pattern).await,
        };
        let mut bytes = Vec::new();
        reader.take(limit as u64).read_to_end(&mut bytes).await?;
        if matches!(self, Self::Json) && bytes.len() > JSON_LIMIT {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "probe_json_too_large",
            ));
        }
        Ok(String::from_utf8(bytes)
            .unwrap_or_else(|err| String::from_utf8_lossy(err.as_bytes()).into_owned()))
    }
}

async fn scan(reader: &mut (dyn AsyncRead + Send + Unpin), pattern: &Regex) -> io::Result<String> {
    let mut window = vec![0; CHUNK + OVERLAP];
    let mut retained = 0;
    let mut remaining = SCAN_LIMIT;
    while remaining > 0 {
        let end = retained + CHUNK.min(remaining);
        let read = reader.read(&mut window[retained..end]).await?;
        if read == 0 {
            break;
        }
        remaining -= read;
        let used = retained + read;
        let text = String::from_utf8_lossy(&window[..used]);
        if let Some(hit) = pattern.find(&text) {
            // 同窗内地区字段之后的拒绝标记也要交给服务规则，不能只截取正则命中的部分。
            return Ok(text[hit.start()..].to_owned());
        }
        retained = OVERLAP.min(used);
        window.copy_within(used - retained..used, 0);
    }
    Ok(String::new())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn scan_preserves_restriction_evidence_and_never_reads_beyond_its_budget() {
        for (pattern, evidence) in [
            (
                r#"isServiceRestricted|"currentTerritory":"[^"]+""#,
                r#""currentTerritory":"US","isServiceRestricted":true"#,
            ),
            (
                r#""webapp\.app-context"\s*:\s*\{[^{}]*?"region"\s*:\s*"[^"]*"|Access Denied"#,
                r#""webapp.app-context":{"region":"GB"}} Access Denied"#,
            ),
            (r#",2,1,200,"[A-Z]{3}"#, r#",2,1,200,"USA"#),
        ] {
            let mode = Mode::parse("scan", pattern).unwrap();
            let mut page = vec![b'x'; CHUNK - 3];
            page.extend_from_slice(evidence.as_bytes());
            assert_eq!(mode.read(&mut page.as_slice()).await.unwrap(), evidence);
        }
        let mut page = vec![b'x'; SCAN_LIMIT];
        page.extend_from_slice(b"marker");
        let mut reader = page.as_slice();
        let mode = Mode::parse("scan", "marker").unwrap();
        assert_eq!(mode.read(&mut reader).await.unwrap(), "");
        assert_eq!(reader, b"marker");
    }

    #[tokio::test]
    async fn prefix_modes_stop_without_eof_and_json_requires_a_complete_body() {
        let page = vec![b'x'; (512 << 10) + 5];
        for (mode, expected) in [
            (Mode::None, 0),
            (Mode::Small, 16 << 10),
            (Mode::Html, 512 << 10),
        ] {
            let mut reader = page.as_slice();
            assert_eq!(
                mode.read(&mut reader).await.unwrap().as_bytes(),
                &page[..expected]
            );
            assert_eq!(reader.len(), page.len() - expected);
        }
        let mut exact = &page[..JSON_LIMIT];
        assert_eq!(Mode::Json.read(&mut exact).await.unwrap().len(), JSON_LIMIT);
        let mut reader = page.as_slice();
        assert_eq!(
            Mode::Json.read(&mut reader).await.unwrap_err().kind(),
            io::ErrorKind::InvalidData
        );
        assert_eq!(reader.len(), page.len() - JSON_LIMIT - 1);
    }
}
