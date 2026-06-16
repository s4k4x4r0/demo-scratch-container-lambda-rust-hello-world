# 世界一小さいDockerベースイメージでLambdaを動かす（Rust製RICを自作）

本記事では、空っぽのベースイメージ `scratch` に Rust 製バイナリ 1 個だけを載せたコンテナを AWS Lambda（arm64）で動かします。ポイントは、AWS が配っている RIC（Runtime Interface Client）を使わず、**Lambda Runtime API を Rust の標準ライブラリ（std）だけで自作する**こと。コンテナ Lambda の「中身」を解体しながら、イメージサイズとコールドスタートも実測します。

## この記事の要約

- Lambda のコンテナは「Runtime API を喋るプロセス」さえあれば動く。RIC はその実装の一つにすぎない
- Runtime API は localhost への平文 HTTP なので、外部クレートも TLS もなしに std だけで実装できる
- `scratch`（空＝世界一小さいベースイメージ）+ 静的バイナリで、ECR 圧縮後 約209KB のイメージが実際に Lambda で動く
- 「イメージが小さい＝コールドスタートが速い」は単純には言えない。コールドスタートの差はイメージサイズより**ランタイムの初期化コスト**で決まり、UPX 圧縮はむしろ起動を遅くする

> サンプルコード一式は以下のリポジトリにあります。
>
> （GitHub リポジトリの URL をここに記載）

## 1. コンテナ Lambda の中身：RIC と Runtime API

Lambda には Zip 形式とコンテナイメージ形式があります。本記事であえてコンテナを使うのは、**実行の仕組みを中身まで覗くため**です。

Lambda の実行環境は、起動したプロセスに対して「次に処理すべきリクエストある？」と渡し、結果を受け取る HTTP の API を提供しています。これが **Lambda Runtime API** です。プロセス側はこの API を相手に、次のループを回し続けるだけです。

1. `GET /2018-06-01/runtime/invocation/next` … 次の呼び出しを待つ（来るまでブロックされる）
2. 受け取ったイベントを処理する
3. `POST /2018-06-01/runtime/invocation/{requestId}/response` … 結果を返す

AWS が各言語向けに配っている **RIC（Runtime Interface Client）** は、このループを実装したライブラリにすぎません。つまり「RIC が必要」なのではなく、「Runtime API を喋るプロセスが必要」なのです。だったら自分で書けるはず、というのが本記事の出発点です。

ここで効いてくる事実が一つあります。Runtime API の接続先は環境変数 `AWS_LAMBDA_RUNTIME_API` で `ホスト:ポート`（実行環境内のローカルアドレス）として渡されます。**localhost への平文 HTTP** なので、TLS も証明書も DNS も要りません。これなら標準ライブラリの TCP ソケットだけで書けます。

## 2. 構成・アーキテクチャ

今回は比較のために 2 つの実装を同じ条件でデプロイします。

| 項目 | 内容 |
|---|---|
| 実装A（主役） | std だけで Runtime API を自作（依存ゼロ） |
| 実装B（比較用） | AWS 公式の `lambda_runtime` クレートを使った普通の構成 |
| 言語 | Rust（static musl バイナリ） |
| アーキテクチャ | arm64（Graviton） |
| ベースイメージ | `scratch`（空イメージ） |
| デプロイ | ECR + Lambda（コンテナイメージ）/ IaC は Terraform |
| 共通条件 | メモリ 128MB / タイムアウト 10s / 同一のサイズ最適化プロファイル |

ターゲットは `aarch64-unknown-linux-musl` を使います。musl をターゲットにすると **共有ライブラリに依存しない完全な静的バイナリ**ができ、`scratch` のように libc すら無いイメージでも動きます。

## 3. 実装

### 3-1. std だけで Runtime API を自作する（実装A）

まずはエントリポイント。環境変数から Runtime API のアドレスを受け取り、ひたすらループするだけです。

```rust
fn main() {
    // 実行環境が "127.0.0.1:9001" のような形で注入してくる
    let api = std::env::var("AWS_LAMBDA_RUNTIME_API").expect("未設定");

    // 呼び出しを延々と処理し続けるのがカスタムランタイムの仕事
    loop {
        if let Err(e) = handle_one(&api) {
            eprintln!("呼び出し処理でエラー: {e}");
        }
    }
}
```

`handle_one` が 1 回分の処理です。「次の呼び出しを取得 → 結果を返す」だけ。

```rust
fn handle_one(api: &str) -> std::io::Result<()> {
    // 1. 次の呼び出しを取得（来るまでブロックされる）
    let next = http_request(api, "GET", "/2018-06-01/runtime/invocation/next", &[], b"")?;

    // レスポンスヘッダからリクエストIDを取り出す（応答先URLに使う）
    let request_id = header_value(&next.headers, "lambda-runtime-aws-request-id")
        .unwrap_or_default();

    // 2. 応答ボディ（今回は固定のJSON）
    let payload = br#"{"message":"Hello from a scratch container on Lambda!"}"#;

    // 3. 結果を返す
    let path = format!("/2018-06-01/runtime/invocation/{request_id}/response");
    http_request(api, "POST", &path, &[("Content-Type", "application/json")], payload)?;

    Ok(())
}
```

ポイントは次のとおりです。

- やっていることは「`next` を GET → `response` を POST」のループだけ。これが RIC の正体です
- リクエスト ID はレスポンスヘッダ `Lambda-Runtime-Aws-Request-Id` に入っており、結果を返す URL に埋め込みます

肝心の HTTP クライアントも自作します。Rust を知らない方向けに流れを言葉にすると、「TCP でつないで、リクエストの文字列を書き込んで、返ってきたバイト列を全部読む」だけです。

```rust
fn http_request(
    authority: &str, method: &str, path: &str,
    extra_headers: &[(&str, &str)], body: &[u8],
) -> std::io::Result<Response> {
    // 1. TCP 接続を開く
    let mut stream = std::net::TcpStream::connect(authority)?;

    // 2. リクエスト行 + ヘッダを文字列として組み立てる
    let mut req = format!(
        "{method} {path} HTTP/1.1\r\nHost: {authority}\r\nConnection: close\r\n"
    );
    for (k, v) in extra_headers {
        req.push_str(&format!("{k}: {v}\r\n"));
    }
    req.push_str(&format!("Content-Length: {}\r\n\r\n", body.len()));

    // 3. 書き込む
    stream.write_all(req.as_bytes())?;
    stream.write_all(body)?;

    // 4. 返事を最後まで読む
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw)?;

    // ヘッダとボディは空行（\r\n\r\n）で区切られているので、そこで分割する
    // ……（ステータス行・ヘッダのパース）
}
```

ポイントと注意点です。

- `Connection: close` を送ることで、サーバが応答後に接続を閉じてくれます。だからボディ長を厳密に計算しなくても「最後まで読む（`read_to_end`）」で受け取れます
- **この実装は hello-world だから成立している割り切り版です**。`Content-Length` 前提で `Transfer-Encoding: chunked` には対応しておらず、サーバが keep-alive を強制すると「最後まで読む」が止まりません。イベントのペイロードを実際にパースする用途に流用すると壊れるので注意してください
- 正規の RIC はエラー報告エンドポイント（`/invocation/{id}/error` など）も実装します。ここでは割愛しています

外部クレートは一切使っていません。`Cargo.toml` の依存は空です。

### 3-2. Dockerfile は scratch + バイナリ 1 個

ビルドしたバイナリを `scratch` に載せるだけです。マルチステージビルドで、ビルド用ステージでコンパイルし、最終イメージは空っぽの `scratch` にバイナリをコピーします。

```dockerfile
# ビルド用ステージ
FROM rust:1.96-slim AS builder
RUN rustup target add aarch64-unknown-linux-musl
WORKDIR /build
COPY Cargo.toml ./
COPY src ./src
RUN cargo build --release --target aarch64-unknown-linux-musl

# 最終イメージ = 世界一小さいベースイメージ scratch
FROM scratch
COPY --from=builder /build/target/aarch64-unknown-linux-musl/release/bootstrap /bootstrap
ENTRYPOINT ["/bootstrap"]
```

ポイントです。

- `scratch` は文字通り「中身が空（0バイト）」の特別なイメージ。最終イメージは実質バイナリ 1 個だけになります
- バイナリ名 `bootstrap` は Zip 版カスタムランタイムの慣習で、コンテナでは `ENTRYPOINT` で起動するため名前は任意です
- 純 Rust（C 依存なし）なので、musl 向けの追加ツール（musl-gcc 等）は不要でした。rustup 同梱の self-contained リンクで静的バイナリができます（`ldd` の結果は `not a dynamic executable`）

### なぜ scratch で動くのか

シェルも libc も無い空のイメージで動くのは、次の条件が噛み合っているからです。

- **静的 musl バイナリ**なので共有ライブラリに依存しない
- 接続先が `AWS_LAMBDA_RUNTIME_API`（ローカルの IP:ポート）なので**名前解決が不要**。`/etc/hosts` や resolver が無くても困らない（glibc 静的リンクではここでハマりがち）
- 通信が**平文 HTTP**なので TLS も CA 証明書も要らない

### 3-3. 比較用：lambda_runtime クレート版（実装B）

普通に書くとこうなる、というベースラインです。

```rust
use lambda_runtime::{service_fn, Error, LambdaEvent};
use serde_json::{json, Value};

#[tokio::main]
async fn main() -> Result<(), Error> {
    lambda_runtime::run(service_fn(handler)).await
}

async fn handler(_event: LambdaEvent<Value>) -> Result<Value, Error> {
    Ok(json!({ "message": "Hello from a scratch container on Lambda!" }))
}
```

- `#[tokio::main]` と `async` が示すとおり、この版は非同期ランタイム **tokio** を引き込みます。後述のサイズと起動時間の差は、ここが効いてきます
- なお実装Bはイベントを `LambdaEvent<Value>` として受け取りデシリアライズしています。実装A（固定 JSON を返すだけ）とは厳密には「同じ仕事」ではなく、**フレームワークのオーバーヘッドの比較**として見てください

### 3-4. Terraform でデプロイ

ECR リポジトリと Lambda 関数を Terraform で作ります。2 実装を同条件で並べるため `for_each` で 2 セット作成します（抜粋）。

```hcl
resource "aws_lambda_function" "this" {
  for_each      = toset(["std", "sdk"])
  function_name = "${var.project}-${each.key}"
  role          = aws_iam_role.lambda.arn

  package_type  = "Image"
  image_uri     = "${aws_ecr_repository.this[each.key].repository_url}:${var.image_tag}"
  architectures = ["arm64"]

  memory_size = 128
  timeout     = 10
}
```

デプロイ後に `aws lambda invoke` で叩くと、ちゃんと返ってきます。

```json
{"message":"Hello from a scratch container on Lambda!"}
```

空っぽの `scratch` に載せた自作ランタイムが、実際の Lambda 上で動きました。

## 4. サイズ最適化と計測

### バイナリのサイズ最適化

Rust の `Cargo.toml` に、サイズ優先の release プロファイルを設定します。

```toml
[profile.release]
opt-level = "z"     # サイズ最小化
lto = true          # リンク時最適化
codegen-units = 1   # 最適化の機会を最大化
panic = "abort"     # パニック巻き戻しコードを排除
strip = true        # シンボル除去
```

このプロファイルの有無で、バイナリサイズは 1 桁変わります。

| 構成 | 最適化なし | サイズ最適化あり | 削減率 |
|---|---|---|---|
| std（自作） | 約4.49MB | **約388KB** | -91.6% |
| sdk（lambda_runtime） | 約6.19MB | 約836KB | -86.8% |

同じ最適化をかけても、std 版は sdk 版の約 46%。tokio/hyper といった非同期ランタイムを積まない分が効いています。

イメージサイズ（デプロイしたもの）はこうなりました。

| 構成 | docker ローカル | ECR 圧縮後 |
|---|---|---|
| std | 397kB | **約209KB** |
| sdk | 856kB | 約460KB |

### UPX 圧縮は「アリ」か？

さらにバイナリ圧縮ツール **UPX** をかけると、サイズはもっと縮みます。

| 構成 | 圧縮前 | UPX後 | 圧縮率 |
|---|---|---|---|
| std | 397,336 B | 162,540 B | 40.9% |
| sdk | 856,288 B | 339,080 B | 39.6% |

std 版はバイナリが約 159KB、ECR 圧縮後も 214KB → 162KB と小さくなります。サイズだけ見れば「アリ」に見えますが、結論は次章のコールドスタート計測まで持ち越します。

## 5. コールドスタートを実測する

「イメージが小さいとコールドスタートが速い」とよく言われます。これを実際に測ってみます。

計測は、`update-function-configuration` で環境変数を毎回書き換えて実行環境を作り直し（＝強制的にコールドスタートさせ）、`invoke` の Tail ログに出る `Init Duration` を拾う方法で、各構成 **n=20** 回行いました。

| 構成 | min | median | mean | max | stdev |
|---|---|---|---|---|---|
| std（通常） | 2.03 | **2.58** | 2.64 | 3.21 | 0.34 |
| sdk（通常） | 3.11 | **4.15** | 4.13 | 5.71 | 0.67 |
| std + UPX | 12.09 | **12.61** | 13.03 | 15.38 | 1.09 |

（単位 ms）

読み取れることです。

- **std は sdk より初期化が速い**（median 2.58ms vs 4.15ms）。ばらつき（stdev）も小さく、両者の分布はほぼ重ならないので差は安定しています。ただしこの差はイメージサイズ（209KB vs 460KB）ではなく、**tokio を起動するかどうか**というランタイム初期化コストに由来すると考えられます
- **UPX 版は逆に遅い**（median 12.61ms、通常版の約 4.9 倍）。解凍コストが毎回のコールドスタートに乗るためです。サイズは縮みますが、この小ささでは割に合いません

### 「小さい=速い」の正確な結論

ここで重要な注意点があります。`Init Duration` は **初期化フェーズだけ**を指す値で、**コンテナイメージの pull / 展開にかかる時間は含まれていません**。Lambda はコンテナイメージを遅延ロード（必要な部分だけ取得）＋キャッシュする仕組みを持っているため、イメージサイズの差はこの指標にはほとんど現れません。

つまり今回の計測は、「小さい＝速い」を**反証した**のではなく、「`Init Duration` という指標では測れていない（イメージサイズ差の影響範囲の外）」というのが正確です。しかも比較対象が 209KB と 460KB で**どちらも極小**。サイズ差を検出できる土俵にそもそも立っていません。数百MB級の大きいイメージでは初回ロードが効いてくる可能性は十分あります。

結論として、**この sub-MB 帯では「イメージを小さくしてもコールドスタートはほぼ変わらない。むしろランタイムを軽くする方が効く」**と言えます。

## さいごに

- Lambda のコンテナは「Runtime API を喋るプロセス」さえあれば動く。RIC はその実装にすぎず、localhost の平文 HTTP なので std だけで自作できる
- `scratch` + 静的 musl バイナリで、中身がバイナリ 1 個だけ・ECR 209KB のイメージが実際に動いた
- サイズ最適化プロファイルの効果は絶大（1 桁減）。一方で UPX はコールドスタートを悪化させ、小さなバイナリでは割に合わない
- 「小さいイメージ＝速いコールドスタート」は単純には成り立たない。少なくとも sub-MB 帯では、効くのはイメージサイズより**ランタイムの軽さ**だった

実用性はさておき、コンテナ Lambda の「中身」を一枚ずつ剥がして確かめると、普段ブラックボックスにしている部分がクリアになります。気になった方はぜひ手元で `scratch` を動かしてみてください。
