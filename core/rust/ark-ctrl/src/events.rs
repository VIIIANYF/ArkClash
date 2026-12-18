use std::{
    collections::HashMap,
    pin::Pin,
    sync::{Arc, Mutex, Weak},
    task::{Context, Poll},
};

use axum::{extract::Request, response::Response};
use futures_util::{Stream, StreamExt};
use serde::Serialize;
use tokio::sync::mpsc;

use crate::{ApiError, SocketSessions, SocketUpgrade, Utf8Bytes};

#[derive(Default)]
struct Subscribers {
    next_id: u64,
    senders: HashMap<u64, mpsc::Sender<Utf8Bytes>>,
    closed: bool,
}

/// 仅用于允许丢失中间通知的运行时事件；诊断增量有独立的 reset 契约。
#[derive(Default)]
pub struct EventBus {
    subscribers: Arc<Mutex<Subscribers>>,
    sessions: SocketSessions,
}

impl EventBus {
    /// 每个接收方有独立的有界队列；队列已满时只丢弃该接收方的新事件。
    pub fn subscribe(&self, capacity: usize) -> Subscription {
        let (sender, receiver) = mpsc::channel(capacity.max(1));
        let mut subscribers = self.subscribers.lock().unwrap();
        subscribers.next_id += 1;
        let id = subscribers.next_id;
        if !subscribers.closed {
            subscribers.senders.insert(id, sender);
        }
        Subscription {
            id,
            subscribers: Arc::downgrade(&self.subscribers),
            receiver,
        }
    }

    pub fn emit(&self, event: &impl Serialize) {
        if self.subscribers.lock().unwrap().senders.is_empty() {
            return;
        }
        if let Ok(json) = serde_json::to_string(event) {
            self.emit_raw(json);
        }
    }

    /// ArkTS 已编码的 JSON 直接作为文本帧推送，订阅者之间共享正文。
    pub fn emit_raw(&self, event: impl Into<Utf8Bytes>) {
        let text = event.into();
        let subscribers = self.subscribers.lock().unwrap();
        for sender in subscribers.senders.values() {
            let _ = sender.try_send(text.clone());
        }
    }

    pub fn serve(&self, request: Request) -> Result<Response, ApiError> {
        let upgrade = SocketUpgrade::new(request, "websocket handshake required")?;
        self.sessions.serve(upgrade, self.subscribe(16))
    }

    pub async fn shutdown(&self) {
        {
            let mut subscribers = self.subscribers.lock().unwrap();
            subscribers.closed = true;
            subscribers.senders.clear();
        }
        self.sessions.shutdown().await;
    }
}

pub struct Subscription {
    id: u64,
    subscribers: Weak<Mutex<Subscribers>>,
    receiver: mpsc::Receiver<Utf8Bytes>,
}

impl Subscription {
    pub async fn recv(&mut self) -> Option<Utf8Bytes> {
        self.next().await
    }
}

impl Stream for Subscription {
    type Item = Utf8Bytes;

    fn poll_next(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        // 停核后不再交付旧代次积压的事件。
        if self.receiver.is_closed() {
            return Poll::Ready(None);
        }
        self.receiver.poll_recv(cx)
    }
}

impl Drop for Subscription {
    fn drop(&mut self) {
        if let Some(subscribers) = self.subscribers.upgrade() {
            subscribers.lock().unwrap().senders.remove(&self.id);
        }
    }
}
