use super::*;

#[tokio::test]
async fn interrupted_response_only_accepts_an_exact_tail_or_a_fresh_200() {
    let payload = site("new.test");
    let original = site("previous.test");
    let len = payload.len();
    let split = len / 2;
    for mode in ["resume", "restart", "short", "changed", "retry-limit"] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("geosite.dat");
        fs::write(&path, &original).unwrap();
        let server = listener().await;
        let m = manager(dir.path(), settings(&server)).await;
        m.enqueue(BOOT, &[SITE]).unwrap();
        let (mut first, _) = accept(&server).await;
        let head = format!(
            "HTTP/1.1 200 OK\r\nETag: \"one\"\r\nAccept-Ranges: bytes\r\nContent-Length: {len}\r\n\r\n"
        );
        first.write_all(head.as_bytes()).await.unwrap();
        first.write_all(&payload[..split]).await.unwrap();
        drop(first);
        let (mut second, head) = accept(&server).await;
        assert!(head.contains(&format!("\r\nrange: bytes={split}-\r\n")));
        assert!(head.contains("\r\nif-range: \"one\"\r\n"));
        if mode == "restart" {
            ok(second, &site("different.test")).await;
        } else {
            let end = if mode == "short" { len - 2 } else { len - 1 };
            let tag = if mode == "changed" { "two" } else { "one" };
            let head = format!(
                "HTTP/1.1 206 Partial Content\r\nETag: \"{tag}\"\r\nContent-Range: bytes {split}-{end}/{len}\r\nContent-Length: {}\r\n\r\n",
                end + 1 - split
            );
            second.write_all(head.as_bytes()).await.unwrap();
            if mode == "retry-limit" {
                drop(second);
                let (mut third, request) = accept(&server).await;
                assert!(request.contains("if-range:"));
                third.write_all(head.as_bytes()).await.unwrap();
            } else {
                second.write_all(&payload[split..=end]).await.unwrap();
            }
        }
        let snapshot = done(&m).await;
        let item = snapshot.item(SITE);
        let current = fs::read(&path).unwrap();
        match mode {
            "resume" => {
                assert_eq!(item.outcome, Outcome::Updated);
                assert_eq!(item.received_bytes, len as u64);
                assert_eq!(current, payload);
            }
            "restart" => assert_eq!(current, site("different.test")),
            _ => {
                assert_eq!(item.outcome, Outcome::Failed);
                if mode != "retry-limit" {
                    assert_eq!(item.error, "geo_invalid_data");
                }
                assert_eq!(current, original);
            }
        }
        m.close();
        m.wait().await;
    }
}

#[tokio::test]
async fn stalled_body_releases_the_rule_connection_before_resuming() {
    let dir = tempfile::tempdir().unwrap();
    let server = listener().await;
    let m = manager(dir.path(), settings(&server)).await;
    let data = site("resume.test");
    let len = data.len();
    m.enqueue(BOOT, &[SITE]).unwrap();
    let (mut peer, _) = accept(&server).await;
    let head = format!(
        "HTTP/1.1 200 OK\r\nAccept-Ranges: bytes\r\nETag: \"stall\"\r\nContent-Length: {len}\r\n\r\n"
    );
    peer.write_all(head.as_bytes()).await.unwrap();
    until(&m, |s| s.item(SITE).total_bytes == len as u64).await;
    advance(Duration::from_secs(2)).await;
    peer.write_all(&data[..5]).await.unwrap();
    until(&m, |s| s.item(SITE).received_bytes == 5).await;
    advance(Duration::from_secs(31)).await;
    closed(peer).await;
    let (mut peer, request) = accept(&server).await;
    assert!(request.contains("\r\nrange: bytes=5-\r\n"));
    let head = format!(
        "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 5-{}/*\r\nContent-Length: {}\r\n\r\n",
        len - 1,
        len - 5
    );
    peer.write_all(head.as_bytes()).await.unwrap();
    peer.write_all(&data[5..]).await.unwrap();
    assert_eq!(done(&m).await.item(SITE).outcome, Outcome::Updated);
    assert_eq!(fs::read(dir.path().join("GeoSite.dat")).unwrap(), data);
    m.close();
    m.wait().await;
}

#[tokio::test]
async fn unchanged_bytes_validate_and_only_a_matching_local_hash_permits_304() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("geosite.dat");
    let original = site("old.test");
    fs::write(&path, &original).unwrap();
    let stamp = std::time::SystemTime::now() - Duration::from_secs(7200);
    fs::File::options()
        .write(true)
        .open(&path)
        .unwrap()
        .set_modified(stamp)
        .unwrap();
    let stamp = fs::metadata(&path).unwrap().modified().unwrap();
    let server = listener().await;
    let m = manager(dir.path(), settings(&server)).await;
    m.enqueue(BOOT, &[SITE]).unwrap();
    let (mut peer, _) = accept(&server).await;
    peer.write_all(b"HTTP/1.1 200 OK\r\nETag: \"fixture\"\r\n\r\n")
        .await
        .unwrap();
    peer.write_all(&original).await.unwrap();
    drop(peer);
    let snapshot = done(&m).await;
    let item = snapshot.item(SITE);
    assert_eq!(item.outcome, Outcome::Unchanged);
    assert!(
        item.managed
            && item.modified_at
                > stamp
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_millis() as u64
    );
    assert_eq!(fs::metadata(&path).unwrap().modified().unwrap(), stamp);
    let meta = read_metadata(dir.path(), SITE).unwrap();
    assert_eq!(meta.etag, "\"fixture\"");
    assert_eq!(meta.last_updated_at, item.modified_at);
    assert!(meta.last_attempt_at > 0 && meta.managed);
    m.enqueue(BOOT, &[SITE]).unwrap();
    let (mut peer, request) = accept(&server).await;
    assert!(request.contains("\r\nif-none-match: \"fixture\"\r\n"));
    peer.write_all(b"HTTP/1.1 304 Not Modified\r\n\r\n")
        .await
        .unwrap();
    assert_eq!(done(&m).await.item(SITE).outcome, Outcome::Unchanged);
    m.enqueue(BOOT, &[SITE]).unwrap();
    let (mut peer, request) = accept(&server).await;
    assert!(request.contains("if-none-match:"));
    fs::write(&path, b"invalid").unwrap();
    peer.write_all(b"HTTP/1.1 304 Not Modified\r\n\r\n")
        .await
        .unwrap();
    assert_eq!(done(&m).await.item(SITE).error, "geo_io");
    m.enqueue(BOOT, &[SITE]).unwrap();
    let (peer, request) = accept(&server).await;
    assert!(!request.contains("if-none-match:"));
    ok(peer, b"invalid").await;
    assert_eq!(done(&m).await.item(SITE).error, "geo_invalid_data");
    m.close();
    m.wait().await;
}

#[tokio::test]
async fn failures_preserve_file_and_timestamp_and_only_expose_codes() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("GeoSite.dat");
    fs::write(&path, site("old.test")).unwrap();
    let stamp = fs::metadata(&path).unwrap().modified().unwrap();
    let server = listener().await;
    let mut config = settings(&server);
    config.urls.geosite.push_str("?token=fixture-private");
    let m = manager(dir.path(), config).await;
    for (reply, error) in [
        (
            "503 Unavailable\r\nContent-Length: 0\r\n\r\n",
            "geo_http_503",
        ),
        ("200 OK\r\nContent-Length: 0\r\n\r\n", "geo_invalid_data"),
        (
            "200 OK\r\nContent-Length: 67108865\r\n\r\n",
            "geo_invalid_data",
        ),
        (
            "200 OK\r\nContent-Length: 1234\r\n\r\npartial",
            "geo_download_failed",
        ),
        (
            "302 Redirect\r\nLocation: ftp://fixture.invalid/\r\n\r\n",
            "geo_invalid_url",
        ),
        (
            "302 Redirect\r\nLocation: https://u:p@fixture.invalid/\r\n\r\n",
            "geo_invalid_url",
        ),
        (
            "302 Redirect\r\nLocation: //u@fixture.invalid/path\r\n\r\n",
            "geo_invalid_url",
        ),
    ] {
        m.enqueue(BOOT, &[SITE]).unwrap();
        let (mut peer, _) = accept(&server).await;
        peer.write_all(format!("HTTP/1.1 {reply}").as_bytes())
            .await
            .unwrap();
        drop(peer);
        let snapshot = done(&m).await;
        assert_eq!(snapshot.item(SITE).error, error);
        assert_eq!(snapshot.item(SITE).outcome, Outcome::Failed);
        assert!(
            !serde_json::to_string(snapshot.as_ref())
                .unwrap()
                .contains("fixture-private")
        );
        assert_eq!(fs::metadata(&path).unwrap().modified().unwrap(), stamp);
        assert_eq!(fs::read(&path).unwrap(), site("old.test"));
    }
    m.enqueue(BOOT, &[SITE]).unwrap();
    let (peer, _) = accept(&server).await;
    advance(Duration::from_secs(31)).await;
    closed(peer).await;
    assert_eq!(done(&m).await.item(SITE).error, "geo_timeout");
    m.close();
    m.wait().await;
}

#[tokio::test]
async fn redirected_body_uses_idle_timeout_and_latest_events_survive_backpressure() {
    let dir = tempfile::tempdir().unwrap();
    let server = listener().await;
    let target = listener().await;
    let m = manager(dir.path(), settings(&server)).await;
    let mut events = m.events().unwrap();
    let first = events.next().await.unwrap();
    let initial: serde_json::Value = serde_json::from_str(first.as_str()).unwrap();
    assert_eq!(initial["type"], "geo");
    assert_eq!(initial["snapshot"]["bootId"], BOOT);
    let payload = site("download.test");
    m.enqueue(BOOT, &[SITE]).unwrap();
    let (mut peer, _) = accept(&server).await;
    let redirect = format!(
        "HTTP/1.1 307 Redirect\r\nLocation: http://{}/file\r\n\r\n",
        target.local_addr().unwrap()
    );
    peer.write_all(redirect.as_bytes()).await.unwrap();
    let (mut peer, request) = accept(&target).await;
    assert!(request.starts_with("get /file "));
    peer.write_all(
        format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n",
            payload.len()
        )
        .as_bytes(),
    )
    .await
    .unwrap();
    let head = until(&m, |s| s.item(SITE).total_bytes != 0).await;
    assert_eq!(head.item(SITE).received_bytes, 0);
    for (idx, chunk) in payload.chunks(8).enumerate() {
        advance(Duration::from_secs(12)).await;
        peer.write_all(chunk).await.unwrap();
        until(&m, |s| s.item(SITE).received_bytes > (idx * 8) as u64).await;
    }
    let terminal = done(&m).await;
    assert_eq!(terminal.item(SITE).outcome, Outcome::Updated);
    let frame = events.next().await.unwrap();
    let latest: serde_json::Value = serde_json::from_str(frame.as_str()).unwrap();
    assert_eq!(
        latest["snapshot"],
        serde_json::to_value(terminal.as_ref()).unwrap()
    );
    assert_eq!(m.events().unwrap().next().await.unwrap(), frame);
    m.close();
    m.wait().await;
    assert!(events.next().await.is_some());
    assert!(events.next().await.is_none());
    assert!(matches!(m.events(), Err(Error::Canceled)));
}
