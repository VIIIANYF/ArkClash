use std::collections::{HashMap, VecDeque};
use std::fmt::Write;
use std::sync::Arc;

use chrono::{DateTime, SecondsFormat, Utc};
use hickory_proto::rr::{RData, RecordType};
use mahoro_dns::resolver::{QueryInitiator, QueryRecord};
use serde::Serialize;
use tokio::sync::watch;

use crate::session::{Lease, Queue, Step};
use crate::{DNS_LIMIT, Header, Identity, Session, StatsFrame, diagnostic_id};

#[derive(Serialize)]
pub struct DnsRecord {
    pub id: String,
    pub domain: String,
    pub r#type: String,
    pub initiator: &'static str,
    pub upstream: String,
    pub rcode: &'static str,
    pub error: &'static str,
    pub cached: bool,
    pub answers: Vec<String>,
    pub delay: u64,
    pub time: String,
}

#[derive(Serialize)]
pub struct DnsFrame {
    #[serde(flatten)]
    pub header: Header,
    pub records: Vec<Arc<DnsRecord>>,
    pub added: Vec<Arc<DnsRecord>>,
}

// Hickory 的 Display 是英文说明；界面按 DNS 助记符区分错误和空应答。
fn response_code(code: u16) -> &'static str {
    match code {
        0 => "NOERROR",
        1 => "FORMERR",
        2 => "SERVFAIL",
        3 => "NXDOMAIN",
        4 => "NOTIMP",
        5 => "REFUSED",
        6 => "YXDOMAIN",
        7 => "YXRRSET",
        8 => "NXRRSET",
        9 => "NOTAUTH",
        10 => "NOTZONE",
        11 => "DSOTYPENI",
        16 => "BADSIG",
        17 => "BADKEY",
        18 => "BADTIME",
        19 => "BADMODE",
        20 => "BADNAME",
        21 => "BADALG",
        22 => "BADTRUNC",
        23 => "BADCOOKIE",
        _ => "",
    }
}

fn without_dot(mut domain: String) -> String {
    if domain.ends_with('.') {
        domain.pop();
    }
    domain
}

fn answer(data: &RData) -> String {
    match data {
        RData::CNAME(target) => without_dot(target.0.to_ascii()),
        RData::TXT(txt) => {
            let mut out = String::new();
            for item in &txt.txt_data {
                if !out.is_empty() {
                    out.push(' ');
                }
                out.push('"');
                for &byte in item.as_ref() {
                    match byte {
                        b'"' | b'\\' => {
                            out.push('\\');
                            out.push(byte as char);
                        }
                        b' '..=b'~' => out.push(byte as char),
                        _ => write!(out, "\\{byte:03}").unwrap(),
                    }
                }
                out.push('"');
            }
            out
        }
        _ => data.to_string(),
    }
}

impl From<QueryRecord<'_>> for DnsRecord {
    fn from(query: QueryRecord<'_>) -> Self {
        Self {
            id: diagnostic_id(),
            domain: without_dot(query.question.name().to_ascii()),
            r#type: match query.question.query_type() {
                RecordType::Unknown(n) => format!("TYPE{n}"),
                other => other.to_string(),
            },
            initiator: match query.initiator {
                QueryInitiator::App => "app",
                QueryInitiator::Rule => "rule",
                QueryInitiator::Direct => "direct",
                QueryInitiator::Proxy => "proxy",
                QueryInitiator::Other => "other",
            },
            upstream: query.upstream.unwrap_or_default().to_owned(),
            rcode: query
                .message
                .map_or("", |msg| response_code(msg.metadata.response_code.into())),
            error: query.error.unwrap_or_default(),
            cached: query.cached,
            answers: query.message.map_or_else(Vec::new, |msg| {
                msg.answers.iter().map(|rr| answer(&rr.data)).collect()
            }),
            delay: query.elapsed.as_millis() as u64,
            time: DateTime::<Utc>::from(query.start).to_rfc3339_opts(SecondsFormat::AutoSi, true),
        }
    }
}

type DnsQueue = Queue<DnsFrame, Vec<Arc<DnsRecord>>>;

pub(crate) struct Queries {
    pages: HashMap<Arc<str>, DnsQueue>,
    records: VecDeque<Arc<DnsRecord>>,
    queried: u64,
    cached: usize,
    dirty: watch::Sender<()>,
}

impl Queries {
    pub fn new(dirty: watch::Sender<()>) -> Self {
        Self {
            pages: HashMap::new(),
            records: VecDeque::new(),
            queried: 0,
            cached: 0,
            dirty,
        }
    }

    pub fn record(&mut self, record: Arc<DnsRecord>) {
        if self.records.len() == DNS_LIMIT {
            self.cached -= usize::from(self.records.pop_front().unwrap().cached);
        }
        self.cached += usize::from(record.cached);
        self.queried += 1;
        self.records.push_back(record);
        if !self.pages.is_empty() {
            let row = self.records.back().unwrap();
            for page in self.pages.values_mut() {
                page.push(|delta| {
                    delta.push(row.clone());
                    true
                });
            }
        }
        let _ = self.dirty.send(());
    }

    pub fn stats(&self, frame: &mut StatsFrame) {
        frame.dns = self.records.len();
        frame.queried = self.queried;
        frame.dns_cached = self.cached;
    }

    fn snapshot(records: &VecDeque<Arc<DnsRecord>>, header: Header) -> DnsFrame {
        DnsFrame {
            header,
            records: records.iter().cloned().collect(),
            added: vec![],
        }
    }

    pub fn subscribe(&mut self, identity: &Identity, lease: Lease) -> Session<DnsFrame> {
        let evicted = self.queried - self.records.len() as u64;
        let queue = DnsQueue::new(identity, &lease, "dns", evicted, |header| {
            Self::snapshot(&self.records, header)
        });
        let wake = queue.wake.clone();
        self.pages.insert(lease.id.clone(), queue);
        Session::new(lease, wake, |data, id| {
            data.dns.as_ref().unwrap().lock().next(id)
        })
    }

    pub fn unsubscribe(&mut self, id: &str) {
        self.pages.remove(id);
    }

    pub fn visible(&self) -> bool {
        !self.pages.is_empty()
    }

    fn next(&mut self, id: &str) -> Step<DnsFrame> {
        let records = &self.records;
        self.pages.get_mut(id).unwrap().next(
            self.queried - records.len() as u64,
            |header| Self::snapshot(records, header),
            |header, added| DnsFrame {
                header,
                records: vec![],
                added,
            },
        )
    }
}
