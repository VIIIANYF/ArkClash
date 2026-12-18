use std::fs;
use std::sync::Arc;
use std::time::Duration;

use ark_ruletunnel::RuleTransport;
use ark_subfetch::{Route, RuntimeView};
use mahoro_core::config::{RawConfig, parse_and_validate_at};
use mahoro_core::stats::ConnectionManager;
use mahoro_core::tunnel::Tunnel;
use tempfile::TempDir;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

pub const DIRECT: &str = "rules: ['IP-CIDR,127.0.0.0/8,DIRECT,no-resolve', 'MATCH,REJECT']";
pub const DEADLINE: Duration = Duration::from_secs(5);

pub struct Setup {
    pub home: TempDir,
    pub raw: RawConfig,
    pub tunnel: Arc<Tunnel>,
    pub route: Route,
}

impl Setup {
    pub fn new(rules: &str) -> Self {
        let home = tempfile::tempdir().unwrap();
        fs::create_dir(home.path().join("profiles")).unwrap();
        fs::create_dir(home.path().join("profile-work")).unwrap();
        let yaml = format!("mode: rule\nfind-process-mode: 'off'\n{rules}");
        let profile = parse_and_validate_at(yaml.as_bytes(), home.path()).unwrap();
        let tunnel =
            Tunnel::from_validated_config_at(&profile, None, ConnectionManager::new(), home.path())
                .unwrap();
        let route = Route {
            boot_id: "boot".to_owned(),
            forward_revision: 7,
        };
        Self {
            home,
            raw: profile.raw,
            tunnel,
            route,
        }
    }

    pub fn view<'a>(&'a self, forward: &'a str) -> RuntimeView<'a> {
        RuntimeView {
            running: true,
            home_dir: self.home.path(),
            forward,
            route: &self.route,
            still_current: &|| true,
        }
    }

    pub fn transport(&self) -> RuleTransport<'_> {
        RuleTransport::new(&self.tunnel, &self.raw, || true)
    }
}

pub async fn read_head(stream: &mut (impl AsyncRead + Unpin)) -> String {
    let mut head = Vec::new();
    while !head.ends_with(b"\r\n\r\n") {
        assert!(head.len() < 4096);
        head.push(stream.read_u8().await.unwrap());
    }
    String::from_utf8(head).unwrap().to_ascii_lowercase()
}

pub async fn receive(listener: &TcpListener) -> (String, TcpStream) {
    let (mut peer, _) = listener.accept().await.unwrap();
    (read_head(&mut peer).await, peer)
}

pub async fn reply(stream: &mut (impl AsyncWrite + Unpin), headers: &str, body: &[u8]) {
    let head = format!(
        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n{headers}\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes()).await.unwrap();
    stream.write_all(body).await.unwrap();
}
