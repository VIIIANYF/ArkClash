use std::convert::Infallible;
use std::sync::Arc;

use ark_config::{GeneralSettings, SettingsRequest, rules::AddedRules};
use ark_ctrl::{ApiError, Commands, EventBus, SETTINGS_LIMIT, decode_json};
use ark_ruletunnel::{Error, RuleTransport};
use axum::body::{Body, Bytes, to_bytes};
use axum::http::{Request, StatusCode};
use axum::response::IntoResponse;
use futures_util::stream;
use mahoro_core::config::parse_and_validate;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;

fn contracts() -> Value {
    serde_json::from_slice(include_bytes!(
        "../../../../internal/testdata/contracts.json"
    ))
    .unwrap()
}

async fn settings(value: &Value) -> Result<SettingsRequest<GeneralSettings>, ApiError> {
    let bytes = Bytes::from(serde_json::to_vec(value).unwrap());
    let chunks = (0..bytes.len()).map(move |i| Ok::<_, Infallible>(bytes.slice(i..=i)));
    decode_json(
        Body::from_stream(stream::iter(chunks)),
        SETTINGS_LIMIT,
        "general_settings_invalid",
    )
    .await
}

#[tokio::test]
async fn bytewise_settings_preserve_revisions_utf8_false_and_error_envelopes() {
    let fixture = contracts();
    assert_eq!(
        serde_json::to_value(GeneralSettings::initial()).unwrap(),
        fixture["defaultSettings"]
    );
    let request = settings(&fixture["settingsRequest"]).await.unwrap();
    assert_eq!(
        serde_json::to_value(request).unwrap(),
        fixture["settingsRequest"]
    );
    let mut unknown = fixture["settingsRequest"].clone();
    unknown["settings"]["coreOverrides"]["unknown"] = true.into();
    for invalid in [&fixture["invalidSettingsRequest"], &unknown] {
        let Err(error) = settings(invalid).await else {
            panic!("invalid settings accepted")
        };
        let response = error.into_response();
        assert_eq!(response.status(), StatusCode::BAD_REQUEST);
        let body = to_bytes(response.into_body(), SETTINGS_LIMIT)
            .await
            .unwrap();
        assert_eq!(
            serde_json::from_slice::<Value>(&body).unwrap(),
            fixture["settingsError"]
        );
    }
}

#[tokio::test]
async fn final_outbounds_and_compiled_rule_order_match_the_shared_profile() {
    let mut fixture = contracts();
    let config = &mut fixture["configuration"];
    let added: AddedRules = serde_json::from_value(config["addedRules"].take()).unwrap();
    let yaml = config["yaml"].as_str().unwrap();
    for mode in ["standard", "scripted", "custom"] {
        let mut document = mahoro_common::yaml::from_str::<Value>(yaml).unwrap();
        assert_eq!(document["proxy-groups"][0]["name"], config["baseGroup"]);
        if mode == "scripted" {
            let output = ark_script::evaluate(
                config["script"].as_str().unwrap().into(),
                serde_json::to_vec(&document).unwrap(),
                &CancellationToken::new(),
            )
            .await
            .unwrap();
            document = serde_json::from_slice(&output).unwrap();
        }
        added
            .prepend(
                document.as_object_mut().unwrap(),
                "fixture",
                mode == "custom",
            )
            .unwrap();
        let parsed = parse_and_validate(&serde_json::to_vec(&document).unwrap()).unwrap();
        let actual: Vec<_> = parsed
            .rules
            .iter()
            .map(|rule| format!("{},{}", rule.payload(), rule.adapter()))
            .collect();
        assert_eq!(json!(actual), config[mode], "{mode}");
    }
}

#[tokio::test]
async fn control_dials_still_follow_rules_while_paused_and_stop_on_cancel() {
    let running = super::running();
    let pause = running.tunnel.suspend_forwarding();
    pause.wait().await;
    let token = CancellationToken::new();
    let client = RuleTransport::new(&running.tunnel, &running.raw, || true);
    let request = || {
        Request::get("http://192.0.2.1/")
            .body(Body::empty())
            .unwrap()
    };
    assert!(matches!(
        client.request(request(), &token).await,
        Err(Error::Http)
    ));
    token.cancel();
    assert!(matches!(
        client.request(request(), &token).await,
        Err(Error::Canceled)
    ));
    assert_eq!(running.tunnel.rules_info()[1].hit_count, 1);
    assert!(running.tunnel.stats().is_empty());
}

#[tokio::test]
async fn builtin_command_can_reply_inline_and_emit_one_event() {
    let commands = Arc::new(Commands::default());
    let weak = Arc::downgrade(&commands);
    let bus = EventBus::default();
    let mut events = bus.subscribe(1);
    commands.set_dispatcher(Some(Arc::new(move |id, name, body| {
        assert_eq!(name, "profiles/select");
        bus.emit_raw(body.to_owned());
        assert!(weak.upgrade().unwrap().reply(id, 200, "{}"));
    })));
    let message = r#"{"profile":"fixture"}"#;
    let request = Request::post("/arkclash/profiles/select")
        .body(Body::from(message))
        .unwrap();
    let reply = commands.forward(request).await.unwrap();
    assert_eq!(reply.status, StatusCode::OK);
    assert_eq!(events.recv().await.unwrap().as_str(), message);
    commands.shutdown();
}

#[test]
fn share_links_and_portable_rule_sets_round_trip() {
    let node = json!({"name":"节点", "server":"proxy.invalid", "type":"trojan", "port":443, "password":"test"});
    let links = ark_proxylink::encode(std::slice::from_ref(&node));
    let parsed = ark_proxylink::decode(&links[0]);
    for key in ["name", "type", "server", "password"] {
        assert_eq!(parsed[0][key], node[key]);
    }
    // 与 Go 的 URL 解析一致：Trojan 链接的端口是字符串，生成配置时必须仍能按数字拨号。
    assert_eq!(parsed[0]["port"], "443");
    let profile = ark_proxylink::subscription_profile(links[0].as_bytes()).unwrap();
    let parsed = parse_and_validate(&profile).unwrap();
    assert_eq!(parsed.raw.proxies.len(), 1);
    let data = b"payload: [192.0.2.33/24]";
    assert_eq!(
        ark_ruleset::compile(data, "ipcidr", ark_ruleset::detect_format(data)).unwrap(),
        (b"192.0.2.0/24\n".to_vec(), 1)
    );
}

#[cfg(target_env = "ohos")]
#[test]
fn native_services_are_optional_in_a_shell_process() {
    use ark_platform::{HilogLevel, read_process_memory, release_memory, write_hilog};
    const STARTED: &str = "[ArkClash] core started";
    assert!(!write_hilog(HilogLevel::Info, "unknown", true, || panic!(
        "untrusted template"
    )));
    assert!(write_hilog(HilogLevel::Info, STARTED, false, || Some(
        "[ArkClash] smoke".into()
    )));
    let info = read_process_memory();
    if let Some(info) = info {
        assert!(info.rss_bytes > 0 || info.pss_swap_bytes > 0);
    }
    eprintln!(
        "HiDebug available: {}, thread cache flush: {}",
        info.is_some(),
        release_memory()
    );
}
