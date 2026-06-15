//! Lambda カスタムランタイム（ベースライン: lambda_runtime クレート使用）
//!
//! std-only 版との比較対象。AWS 公式の lambda_runtime クレートに Runtime API の
//! ポーリングループを任せる「普通の書き方」。中身は std-only 版と同じ JSON を返す。

use lambda_runtime::{service_fn, Error, LambdaEvent};
use serde_json::{json, Value};

#[tokio::main]
async fn main() -> Result<(), Error> {
    lambda_runtime::run(service_fn(handler)).await
}

async fn handler(_event: LambdaEvent<Value>) -> Result<Value, Error> {
    Ok(json!({
        "message": "Hello from a scratch container on Lambda!",
        "runtime": "lambda_runtime crate (baseline)"
    }))
}
