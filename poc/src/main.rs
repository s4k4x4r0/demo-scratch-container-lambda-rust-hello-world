//! Lambda カスタムランタイム（依存ゼロ実装）
//!
//! AWS SDK も lambda_runtime クレートも使わず、std だけで Lambda Runtime API を実装する。
//! Runtime API は実行環境内の localhost に対する平文 HTTP なので、TLS も外部クレートも要らない。
//!
//! ループの中身はこれだけ:
//!   1. GET /runtime/invocation/next   … 次の呼び出しを待つ（ロングポーリング）
//!   2. 処理する（今回は固定の JSON を返すだけ）
//!   3. POST /runtime/invocation/{id}/response … 結果を返す
//!
//! これが RIC（Runtime Interface Client）の正体。

use std::env;
use std::io::{Read, Write};
use std::net::TcpStream;
use std::process;

/// Runtime API のバージョン（パスに含まれる固定値）
const API_VERSION: &str = "2018-06-01";

fn main() {
    // 実行環境が host:port 形式で注入してくる（例: "127.0.0.1:9001"）
    let api = match env::var("AWS_LAMBDA_RUNTIME_API") {
        Ok(v) => v,
        Err(_) => {
            eprintln!("AWS_LAMBDA_RUNTIME_API が未設定です");
            process::exit(1);
        }
    };

    // 呼び出しを延々と処理し続けるのがカスタムランタイムの仕事
    loop {
        if let Err(e) = handle_one(&api) {
            eprintln!("呼び出し処理でエラー: {e}");
        }
    }
}

/// 1 回分の呼び出しを処理する
fn handle_one(api: &str) -> std::io::Result<()> {
    // 1. 次の呼び出しを取得（呼び出しが来るまでサーバ側でブロックされる）
    let next = http_request(
        api,
        "GET",
        &format!("/{API_VERSION}/runtime/invocation/next"),
        &[],
        b"",
    )?;

    // レスポンスヘッダに含まれるリクエスト ID を取り出す（応答先 URL に使う）
    let request_id = header_value(&next.headers, "lambda-runtime-aws-request-id")
        .unwrap_or_default();

    // next.body にイベント（JSON ペイロード）が入っているが、hello-world では使わない

    // 2. 応答ボディを組み立てる
    let payload = br#"{"message":"Hello from a scratch container on Lambda!","runtime":"std-only Rust, no SDK"}"#;

    // 3. 結果を返す
    http_request(
        api,
        "POST",
        &format!("/{API_VERSION}/runtime/invocation/{request_id}/response"),
        &[("Content-Type", "application/json")],
        payload,
    )?;

    Ok(())
}

/// HTTP レスポンス（最小限）
struct Response {
    #[allow(dead_code)]
    status: u16,
    headers: Vec<(String, String)>,
    #[allow(dead_code)]
    body: Vec<u8>,
}

/// std だけで書いた最小 HTTP/1.1 クライアント。
/// `Connection: close` を送り、サーバがクローズするまで読むので Content-Length 解析は不要。
fn http_request(
    authority: &str,
    method: &str,
    path: &str,
    extra_headers: &[(&str, &str)],
    body: &[u8],
) -> std::io::Result<Response> {
    let mut stream = TcpStream::connect(authority)?;

    let mut req = format!(
        "{method} {path} HTTP/1.1\r\nHost: {authority}\r\nConnection: close\r\n"
    );
    for (k, v) in extra_headers {
        req.push_str(&format!("{k}: {v}\r\n"));
    }
    req.push_str(&format!("Content-Length: {}\r\n\r\n", body.len()));

    stream.write_all(req.as_bytes())?;
    stream.write_all(body)?;
    stream.flush()?;

    let mut raw = Vec::new();
    stream.read_to_end(&mut raw)?;

    // ヘッダとボディは空行（\r\n\r\n）で区切られる
    let sep = find_subslice(&raw, b"\r\n\r\n")
        .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::InvalidData, "ヘッダ終端が見つからない"))?;
    let head = String::from_utf8_lossy(&raw[..sep]);
    let body = raw[sep + 4..].to_vec();

    let mut lines = head.split("\r\n");
    let status = lines
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);

    let headers = lines
        .filter_map(|l| l.split_once(':'))
        .map(|(k, v)| (k.trim().to_ascii_lowercase(), v.trim().to_string()))
        .collect();

    Ok(Response { status, headers, body })
}

/// ヘッダ名（小文字）で値を引く
fn header_value(headers: &[(String, String)], name: &str) -> Option<String> {
    headers
        .iter()
        .find(|(k, _)| k == name)
        .map(|(_, v)| v.clone())
}

/// バイト列の中から部分列の開始位置を探す
fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack
        .windows(needle.len())
        .position(|w| w == needle)
}
