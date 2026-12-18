use super::*;

async fn run(source: &str) -> Result<Vec<u8>, ScriptError> {
    evaluate(
        source.into(),
        br#"{"token":"private-value"}"#.to_vec(),
        &CancellationToken::new(),
    )
    .await
}

#[tokio::test]
async fn isolated_async_scripts_and_original_bytes() {
    for result in ["null", "undefined"] {
        let input = " { \"name\" : \"香港\" }\n";
        let output = evaluate(
            format!("const main = c => {{ c.name = ''; return {result} }}"),
            input.as_bytes().to_vec(),
            &CancellationToken::new(),
        )
        .await
        .unwrap();
        assert_eq!(output, input.as_bytes());
    }
    let setup = "const main = c => { console.log(c); globalThis.leak = c; return c }";
    run(setup).await.unwrap();
    let result = run(r#"async function main(c) {
        for (let k of ['fetch','require','setTimeout','leak']) if (k in globalThis) throw 1;
        return await Promise.resolve().then(() => ({name: '香港'}));
    }"#)
    .await
    .unwrap();
    assert_eq!(result, r#"{"name":"香港"}"#.as_bytes());
}

#[tokio::test]
async fn reports_only_stage_and_location() {
    for (source, expected) in [
        ("// 中文\nfunction main( {", "syntax"),
        ("let main = 1", "entry"),
        ("function main(c) { throw new Error(c.token) }", "execution"),
        (
            "const main = async c => { throw new Error(c.token) }",
            "rejection",
        ),
        ("const main = () => new Promise(() => {})", "pending"),
        ("const main = () => []", "return"),
        ("const main = () => ({ toJSON() {return []} })", "return"),
        ("const main = c => { c.self = c; return c }", "return"),
        ("function main() { return {x: main()} }", "stack"),
        (
            "const main = () => ({x:new ArrayBuffer(270*1024*1024)})",
            "memory",
        ),
    ] {
        let error = run(source).await.unwrap_err();
        assert_eq!(error.code, expected);
        assert!(!error.to_string().contains("private-value"));
        if expected == "syntax" {
            assert_eq!(error.line, 2);
        }
    }
    let bad = evaluate(
        "const main = c => c".into(),
        b"{\0}".to_vec(),
        &CancellationToken::new(),
    )
    .await;
    assert_eq!(bad.unwrap_err().code, "input");
    let oversized = evaluate(
        " ".repeat(SOURCE_LIMIT + 1),
        Vec::new(),
        &CancellationToken::new(),
    )
    .await;
    assert_eq!(oversized.unwrap_err().code, "size");
    let oversized = evaluate(
        String::new(),
        vec![0; CONFIG_LIMIT + 1],
        &CancellationToken::new(),
    )
    .await;
    assert_eq!(oversized.unwrap_err().code, "size");
}

#[tokio::test]
async fn stops_busy_scripts_and_returns_the_slot() {
    for source in [
        "const main = () => {for (;;) {}}",
        "const main = async () => {for (;;) await 0}",
    ] {
        let err = evaluate_with_timeout(
            source.into(),
            b"{}".to_vec(),
            &CancellationToken::new(),
            Duration::from_millis(40),
        )
        .await
        .unwrap_err();
        assert_eq!(err.code, "timeout");
    }
    let stop = CancellationToken::new();
    let (result, ()) = tokio::join!(
        evaluate(
            "const main = () => {while (true) {}}".into(),
            b"{}".to_vec(),
            &stop
        ),
        async {
            tokio::time::sleep(Duration::from_millis(20)).await;
            stop.cancel();
        },
    );
    assert_eq!(result.unwrap_err().code, "canceled");
    assert_eq!(
        evaluate("invalid".into(), Vec::new(), &stop)
            .await
            .unwrap_err()
            .code,
        "canceled"
    );
    assert_eq!(
        run("const main = () => ({ready:true})").await.unwrap(),
        br#"{"ready":true}"#
    );
}
