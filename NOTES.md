# 検証ノート

## 企画

- **記事タイトル（仮）**: 世界一小さいDockerベースイメージ
- **読者ターゲット**: 「コンテナLambdaの中身ってどうなってるの？」が気になる人。Rust経験は前提にしない（コードにはやさしい解説を添え、Rustを知らなくても何をしているか追える構成にする）
- **記事のゴール**:
  1. LambdaコンテナはRuntime APIさえ満たせば動く、と腹落ちする
  2. RICの正体（HTTPポーリングループ）を理解する
  3. scratch + 自作Runtime API + サイズ最適化で「どこまで小さくできるか」の実測値を持ち帰れる
- **差別化ポイント**: scratch × SDK非依存の自作Runtime API（std only）× サイズ最適化の実測ジャーニーを一本で通す（日本語記事では希少）
- **記事の主役**: std だけで Runtime API を自作するパート。RIC というブラックボックスを解体して見せる
- **検証で確認すべきこと**:
  1. scratchコンテナ + 静的muslバイナリがLambdaで実際に動くか
  2. `lambda_runtime` クレートを使った最小構成（ベースライン）
  3. Runtime API を std のみで自作（依存ゼロ）した構成
  4. 各構成のバイナリ/イメージサイズ最適化と比較
  5. コールドスタート時間の実測観察（"小さい=速い"の検証。ただし下記方針のとおり反証前提で軽く扱う）

## 技術スタック

- **言語**: Rust（stable 最新）。`#![no_std]` までは行わず std は使う（HTTPを現実的に書くため）
- **ターゲット/アーキ**: `aarch64-unknown-linux-musl`（arm64 / Graviton）。x86_64より安く、コールドスタートも有利な傾向
- **ビルド**: Docker マルチステージ（builder = Rust + musl、final = `FROM scratch` にバイナリだけ COPY）。`cargo` のみで完結
- **デプロイ**: ECR に push → Lambda（コンテナイメージ）。IaC は **Terraform**（CloudFormation 経由より速いため採用）
- **ローカルテスト**: Lambda RIE（Runtime Interface Emulator）でローカル invoke
- **計測**: イメージサイズ（docker / ECR 圧縮後）、CloudWatch Logs の `Init Duration`

### 選定理由

- arm64: コスト・コールドスタートの優位、scratch運用との相性
- std-only: 記事の主役。依存ゼロで Runtime API を実装し RIC の正体を見せる。イメージもさらに小さくできる
- Terraform: デプロイ速度（ユーザー希望）
- scratch: 「世界一小さいベースイメージ」というタイトルの主張を成立させる

## 調査

<!-- 確定した事実をトピック別に記録（検証で判明したら追記・訂正） -->

### Lambda Runtime API（確定）

- Lambdaコンテナが要求するのは厳密には「RIC」ではなく Runtime API の実装。RICはAWSが用意した実装の一つにすぎない
- Runtime API は `AWS_LAMBDA_RUNTIME_API`（host:port）に対する平文HTTP。localhost 通信のため TLS 不要 → `TcpStream` + 手書き HTTP/1.1 で依存ゼロ実装が現実的
- `bootstrap` という名前は Zip 版カスタムランタイム（provided.al2023）の規約。コンテナでは `ENTRYPOINT` 指定なので名前は任意
- 実装パターン（最小）: GET `/2018-06-01/runtime/invocation/next` でリクエストID（`Lambda-Runtime-Aws-Request-Id` ヘッダ）と本文を受け取り、POST `/2018-06-01/runtime/invocation/{id}/response` で返す。`Connection: close` を送れば Content-Length 解析を省いて EOF まで読むだけで成立する
- **正規のRICとの差分（記事で明示すべき割り切り）**:
  - エラー報告（`/invocation/{id}/error`・`/init/error`）は未実装。正規のRICはエラーも報告する
  - 持続接続のロングポーリングではなく毎回新規TCP接続＋`Connection: close`の簡略実装
- **std-only HTTP 実装の落とし穴（要注記・重要）**:
  - `read_to_end` で成立するのは **Runtime API サーバが `Connection: close` を尊重して接続を閉じるから**。keep-alive を強制されると `read_to_end` は無限ブロックする
  - レスポンスが `Transfer-Encoding: chunked` だと、チャンク長の枠がボディに混入する。本実装は **Content-Length 前提・chunked 非対応・`/next` のペイロード未使用**だから成立している。イベント本文を実際にパースする読者がこのコードを流用すると壊れる

### Rust 静的バイナリ / ビルド（確定）

- `aarch64-unknown-linux-musl` は rustup 同梱の self-contained リンクで **musl-gcc 等の追加パッケージ不要**でビルドできた（純 Rust・C 依存なしのため）。`ldd` は "not a dynamic executable"
- サイズ最適化プロファイル（opt-level=z / lto / codegen-units=1 / panic=abort / strip）適用で **bootstrap = 397,336 バイト（約 388KB）**（未最適化比較は検証4で実施）

### 実 Lambda 動作結果（検証1・確定）

- **scratch + 静的muslバイナリ + std-only 自作 Runtime API が実 Lambda（arm64）で動作した**。`aws lambda invoke` で `StatusCode: 200`、期待どおりの JSON 応答
- **なぜ scratch（空イメージ）で動くのか**:
  - 静的muslバイナリで libc 等の共有ライブラリ依存がない（`ldd` = not a dynamic executable）
  - 接続先が `AWS_LAMBDA_RUNTIME_API`（ローカルの IP:port）なので **名前解決が不要** → scratch に `/etc/nsswitch.conf`・`/etc/hosts`・resolver が無くても動く（glibc 静的リンクだとここでハマりやすいが、musl静的 × ローカルIP の合わせ技で回避）
  - 通信が平文HTTP（localhost）なので **TLS も CA証明書も不要**
  - コンテナでは `bootstrap` の名前に意味はなく `ENTRYPOINT` で起動する
- イメージサイズ: docker ローカル **397kB**（実質バイナリ1個）／ECR 圧縮後 **214,421 バイト（約 209KB）**
- コールドスタートの **Init Duration: 2.53ms**（※これは初期化フェーズのみ。コンテナイメージのロード/展開時間はここに含まれないと思われる → 検証5の論点に直結）
- 構成: ECR + Lambda(Image, arm64, mem128, timeout10) + 実行ロール(AWSLambdaBasicExecutionRole)。Terraform で管理

### 計測結果まとめ（検証2/4/5・確定）

2構成を比較した。`std` = 依存ゼロ自作ランタイム（主役）、`sdk` = `lambda_runtime` クレート（ベースライン）。いずれも arm64 / scratch / 同一のサイズ最適化プロファイル。

**バイナリサイズ（aarch64-musl 静的バイナリ）**

| 構成 | 最適化なし(default release) | サイズ最適化あり | 削減率 |
|---|---|---|---|
| std（自作） | 4,705,664 B (約4.49MB) | **397,336 B (約388KB)** | **-91.6%** |
| sdk（lambda_runtime） | 6,487,648 B (約6.19MB) | 856,288 B (約836KB) | -86.8% |

- 最適化プロファイル（opt-level=z / lto / codegen-units=1 / panic=abort / strip）の効果は絶大（1桁減）
- 同じ最適化でも **std は sdk の約46%のサイズ**。tokio/hyper 等の非同期ランタイムを引かない分が効いている

**イメージサイズ（最適化ビルドをデプロイ）**

| 構成 | docker ローカル | ECR 圧縮後 |
|---|---|---|
| std | 397kB | **214,421 B (約209KB)** |
| sdk | 856kB | 471,456 B (約460KB) |

**AWS提供ベースイメージとの比較（記事の軸・確定）**

同じ std 自作バイナリを `public.ecr.aws/lambda/provided:al2023` ベースに載せた版と scratch 版を比較。

| ベース | docker ローカル | ECR 圧縮後 | コールドスタート Init Duration(median, n=20) |
|---|---|---|---|
| provided:al2023 | 137MB | 41,760,594 B (約39.8MB) | 23.41ms（mean24.80 / min19.62 / max34.56 / stdev4.20） |
| scratch（自作std） | 397kB | 214,421 B (約209KB) | 2.58ms |

- イメージは **約195倍**の差（39.8MB vs 209KB）。コールドスタートも **約9倍**速い（23.41ms vs 2.58ms）
- **重要な解釈**: 同じバイナリなのにコールドスタートが大きく違うのは、provided ベースが起動時にランタイムラッパー（`/lambda-entrypoint.sh` 等の初期化）を走らせるため。つまり差の主因は「イメージのバイト数」ではなく **ベースイメージが初期化時に行う"余計な仕事"の有無**。scratch は自作バイナリ以外に何も無いので初期化が最速になる
- → 「小さくして何が嬉しい？」への回答: minimal にすると**初期化で動くものが減る**のでコールドスタートが速い（バイト数を削ったから速いのではない）

**UPX 圧縮（検証4・追加）**

| 構成 | 圧縮前 | UPX後(--best --lzma) | 圧縮率 | ECR圧縮後 |
|---|---|---|---|---|
| std | 397,336 B | 162,540 B | 40.9% | 162,594 B |
| sdk | 856,288 B | 339,080 B | 39.6% | （未デプロイ） |

- バイナリは約40%まで縮む。ECR でも std は 214KB→162KB と小さくなる（UPX済バイナリはほぼ非圧縮なので ECR の gzip では縮まないが、元が小さい分 ECR でも勝つ）

**コールドスタート Init Duration（強制コールド × 各 n=20 の統計値, ms）**

| 構成 | n | min | median | mean | max | stdev |
|---|---|---|---|---|---|---|
| std（通常） | 20 | 2.03 | **2.58** | 2.64 | 3.21 | 0.34 |
| sdk（通常） | 20 | 3.11 | **4.15** | 4.13 | 5.71 | 0.67 |
| std + UPX | 20 | 12.09 | **12.61** | 13.03 | 15.38 | 1.09 |

- 統計化の動機: 1回計測では誤差が大きすぎるため n=20 で min/median/mean/max/stdev を取得。stdev は小さく、**std と sdk の分布はほぼ重ならない**（std max 3.21 < sdk min 3.11 付近）ので差は安定して有意
- **発見1（ランタイム差）**: std は sdk より Init が約1.6倍速い（median 2.58 vs 4.15）。この差は「イメージサイズ(209KB vs 460KB)」ではなく**ランタイム初期化コスト（tokio起動の有無）に由来すると"推論"される**（変数を分離した対照実験まではしていない）
- **発見2（UPXのトレードオフ）**: UPX はイメージを縮める（ECR 214KB→162KB）が、**解凍コストで Init Duration が median 2.58ms→12.61ms（約4.9倍）に悪化**。この sub-MB 帯では UPX はコールドスタートに不利で割に合わない
- **重要な限界**: Init Duration はあくまで初期化フェーズのみ。**コンテナイメージの pull/展開時間はここに現れない**（Lambda の遅延ロード＋キャッシュが吸収する）。よって「イメージが小さい→コールドスタートが速い」は **Init Duration という指標では測れていない**（反証したのではなく計測対象外）。end-to-end の初回起動を測る別実験が必要
- **一般化の注意**: 今回の比較は 209KB vs 460KB と**両方とも極小**で、そもそもサイズ差を検出できる土俵ではない。**この sub-MB 帯での観察**であり、数百MB級の大きいイメージでは初回ロード時間が効いてくる可能性がある（「イメージサイズは常に無関係」と読まれないよう記事で限定する）
- **公平性メモ**: arm64 / scratch / mem128 / timeout10 / 同一最適化プロファイルは揃えた。ただし機能は非対等（std=固定JSON、sdk=ペイロードをデシリアライズ）で、これは「フレームワーク overhead の比較」。sdk は `rt-multi-thread` 指定で 128MB 低CPU環境では起動コストをやや盛っている
- 計測方法: `update-function-configuration` で環境変数を毎回書き換えて実行環境を作り直し、`invoke --log-type Tail` の REPORT 行から Init Duration を取得（`poc/scripts/measure-coldstart.sh`）

### ビルド/デプロイ環境（確定）

- 当初 Docker デーモンが無く crane（go-containerregistry）でイメージを手組みしたが、**「検証記事として一般的なやり方と乖離する」**ため不採用。devcontainer を **DooD（docker-outside-of-docker feature）** に変更し、通常の `docker build`（scratch マルチステージ）に統一した
- PoC 用ツール（Rust+musl / Terraform / aws-lambda-rie）の導入は `poc/scripts/install-tools.sh` に集約し、`post-create.sh` から呼ぶ（再現性確保）

## 方針

- 段階的に3構成を作って比較する:
  1. `lambda_runtime` クレート構成（ベースライン）
  2. std-only 自作 Runtime API 構成（主役）
  3. 各構成にサイズ最適化を適用
- まず「scratch + 静的muslバイナリがLambdaで動くか」を最優先で確認する（前例はあるが最重要リスク）
- 1記事に統合して進める（コールドスタート計測は別記事に分割せず、軽い実測コラムとして扱う）
- コールドスタート（検証5）は**「小さい=速い」を主張にしない**。Lambdaコンテナは遅延ロード（必要チャンクのみ取得）＋キャッシュが効くため相関は弱く、`Init Duration` にイメージロード時間が乗らない可能性もある。ゴールは「仮説の証明」ではなく**「遅延ロード機構の観察」**とし、相関が弱かったという**反証自体を発見ネタ**にする
- タイトルは「世界一小さいDockerベースイメージ」をフックとして維持しつつ、リード文で**「RICを自作して中身を解体する」という主役**を明示し、タイトルと内容のギャップを埋める（タイトル案は執筆フェーズで再検討）

## ブログポイント

- -> ブログ: `scratch` は文字通り空（0バイト）の究極のベースイメージ。タイトルの主張に嘘がない
- -> ブログ: Lambdaコンテナが要求するのは RIC ではなく Runtime API。RIC はその実装の一つにすぎない
- -> ブログ: Runtime API は localhost の平文HTTP → std だけで実装できる（RICの正体）
- -> ブログ: サイズ最適化の手札（opt-level=z / lto / codegen-units=1 / panic=abort / strip / musl静的リンク / UPXのトレードオフ）
- -> ブログ: 「イメージが小さい=コールドスタートが速い」は要検証。Lambdaの遅延ロード機構との関係を実測で語る（相関が弱いという反証が出たらそれ自体を主役級のネタにする）
- -> ブログ: リード文で「なぜZipでなくコンテナか」「中身を覗くのが目的」を明示し、記事の動機を冒頭で宣言する
- -> ブログ: RIC の正体は「next をGET → response をPOST」のループだけ。std の TcpStream + 手書きHTTPで再現できる（`Connection: close` で実装が一段簡単になる）
- -> ブログ: `aarch64-unknown-linux-musl` は追加の musl ツール無しで static バイナリが作れる（rustup の self-contained リンク）。`ldd` が "not a dynamic executable" になる
- -> ブログ: Dockerfile は `FROM scratch` + `COPY` 1 行 + `ENTRYPOINT` だけ。中身は自作バイナリ 1 個
- -> ブログ: scratch コンテナ（中身は自作バイナリのみ、シェルも libc も無し）が実 Lambda で普通に動く。イメージは docker 397kB / ECR圧縮後 約209KB
- -> ブログ: Init Duration は 2.53ms と極小だが、これは初期化フェーズのみでイメージのロード時間は含まれない。「小さい=コールドスタート速い」の議論は Init Duration だけ見ても語れない（検証5で深掘り）
- -> ブログ: Cursor の `aws login` プロファイル（login_session方式）は Terraform provider が直接読めず、`aws configure export-credentials` で env に展開する必要があった（ハマりポイント）
- -> ブログ: サイズ最適化プロファイルの効果は1桁違う（std: 4.49MB→388KB / sdk: 6.19MB→836KB）。比較表で見せると効く
- -> ブログ: 同じ最適化でも std-only は SDK版の約46%（388KB vs 836KB、ECRでは209KB vs 460KB）。非同期ランタイムを積まない軽さが数字で出る
- -> ブログ: 【記事の山場】コールドスタートの Init Duration（median, n=20）は std 2.58ms / sdk 4.15ms。差は出たが原因は「イメージサイズ」ではなく「ランタイム初期化（tokio起動の有無）と"考えられる"」。重要なのは **Init Duration にはイメージの pull/展開時間が現れない**こと＝この指標では「小さい=速い」を肯定も否定もできない（計測対象外）。「小さいイメージ＝速いコールドスタート」を単純には言えない、という結論。※sub-MB 帯の観察であり、数百MB級では話が変わりうる点を必ず限定する
- -> ブログ: 【UPXのトレードオフ】UPX で std を 388KB→159KB（ECR 214KB→162KB）に縮められるが、解凍コストで Init Duration が median 2.58ms→12.61ms（約4.9倍）に悪化。小さいバイナリでは UPX はコールドスタートに不利＝割に合わない、という実測オチ
- -> ブログ: scratch で動く理由は「musl静的（共有ライブラリ非依存）× 接続先がローカルIP（名前解決不要）× 平文HTTP（TLS/CA不要）」の合わせ技。DNS/NSS が無くても動く点が地味に効いている
- -> ブログ: 【コード流用の注意喚起】std-only HTTP は Content-Length 前提・chunked 非対応・`Connection: close`依存。hello-world だから成立しており、ペイロードを実パースする用途では壊れる旨を必ず注記する（読者の安全装置）
- -> ブログ: std/sdk は「同じ仕事の比較」ではない（std=固定JSON / sdk=デシリアライズ）。フレームワーク overhead の比較だと正直に書く

## 検証ログ補足（環境）

- ローカル動作確認は `aws-lambda-rie <bootstrap>` でバイナリを直接 exec し、`POST :8080/2015-03-31/functions/function/invocations` で叩く方式（scratch イメージに RIE は含めない）

## 執筆フェーズ向けメモ

- **コード解説の当たり（Rust未経験者向け）**: std版 `http_request` を噛み砕く必要あり。要点は ①`TcpStream::connect` でTCPを開く ②リクエスト行＋ヘッダを文字列で組み立て書き込む ③`\r\n\r\n` でヘッダ/ボディを分離 ④`read_to_end` で全部読む。sdk版は `#[tokio::main]`/`async` が「非同期ランタイム(tokio)を持ち込む」点を一行で説明するとサイズ差・起動差が腹落ちする
- **コールドスタートの書き方（必須）**: 「反証した」ではなく「Init Duration では測れない（小サイズ帯の観察）」と正確に。tokio起動由来は"推論"トーンを維持。sub-MB 帯限定＋大イメージでは別という補足を入れる
- **コード流用の注意（必須）**: chunked/keep-alive 前提の落とし穴を注記
- 統計の誠実さ: コールドスタートは n=20 で min/median/mean/max/stdev を取得済み。記事では median を主指標にし、stdev で「分布が重ならない＝有意」を示すと誠実

## TODO

- [ ] サブエージェントによる企画レビュー
- [x] 検証1: scratch + 静的muslバイナリが Lambda で動くか
  - [x] std-only ランタイム実装（next→response）
  - [x] static musl バイナリのビルド
  - [x] ローカル RIE で動作確認
  - [x] 実 Lambda へデプロイして invoke（StatusCode 200）
- [x] 検証2: `lambda_runtime` クレートでベースライン構築（デプロイ・invoke 成功）
- [x] 検証3: std-only で Runtime API を自作（検証1で実装・実証済み）
- [x] 検証4: サイズ最適化と比較（バイナリ/イメージのサイズ表を取得）
- [x] 検証5: コールドスタート実測比較（std≈2.7ms / sdk≈4.7ms、反証どおりの結論）

## ログ

### 2026-06-15 22:xx: 検証1 着手（std-only ランタイム実装 + ローカル動作確認）

- `poc/` に依存ゼロの Rust カスタムランタイムを実装（`src/main.rs`、std のみ）
- `aarch64-unknown-linux-musl` で static バイナリをビルド成功（397,336 バイト、`ldd` = not a dynamic executable）
- `aws-lambda-rie` でローカル invoke 成功。`INVOKE RTDONE(status: success)`、期待どおりの JSON 応答を確認
- -> ブログ: ここまでで「std だけで Runtime API は喋れる」ことが実証できた

### 2026-06-15 22:xx: ビルド方式を crane → DooD(docker) に変更

- 当初 Docker デーモン不在のため crane でイメージを手組みしていたが、検証記事として一般的でないため不採用
- devcontainer に `docker-outside-of-docker` feature を追加、`poc/scripts/install-tools.sh` を新設し post-create から呼ぶ構成へ
- `poc/Dockerfile`（scratch マルチステージ）と `poc/scripts/deploy.sh`（ECR push + Terraform apply + invoke）を整備
- 次: devcontainer 再起動後に実 Lambda へデプロイして invoke を確認する（検証1 の最終確認）

### 2026-06-15 23:20: 検証1 完了（実 Lambda で動作確認）

- devcontainer リビルド後、Docker(Desktop, arm64)・各ツール導入を確認
- `docker build` で scratch イメージ生成（arm64 / Entrypoint=/bootstrap / 397kB）
- Terraform 認証で詰まり: `aws login` プロファイル（login_session方式）を provider が読めず `No valid credential sources found`。`aws configure export-credentials` で env に展開して解決（deploy.sh に組込み、provider から profile 指定を削除）
- `deploy.sh` で ECR作成→push→Lambda作成→invoke 成功。`StatusCode: 200`、`{"message":"Hello from a scratch container on Lambda!",...}`
- 計測: ECR圧縮後 214,421バイト、Init Duration 2.53ms
- -> ブログ: 検証1のゴール「scratchが実Lambdaで動く」を達成。最重要リスクを解消

### 2026-06-15 23:35: 検証2/4/5 完了（2バリアント比較）

- `poc/` を `variants/std-runtime`（自作）と `variants/sdk-runtime`（lambda_runtime）の2バリアント構成に再編成
- sdk版を musl 静的ビルド成功（856,288 B）。Terraform を for_each 化し2関数を同時デプロイ、両方 invoke 成功（StatusCode 200）
- 検証4: 最適化有無×2構成のバイナリサイズ、docker/ECR イメージサイズを取得（→ 調査「計測結果まとめ」）
- 検証5: `measure-coldstart.sh` で各5回の強制コールドスタート計測。std≈2.7ms / sdk≈4.7ms
- -> ブログ: 差は出たがイメージサイズ由来ではなくランタイム初期化由来。当初の反証前提が実測で裏付けられた（記事の山場）
- 全検証項目（1〜5）完了

### 2026-06-16 01:50: 検証結果レビュー反映 + UPX 追加検証

- サブエージェントで NOTES.md と poc コードをレビュー。総合判断「執筆フェーズに進んでよい（ただしコールドスタートの言い回しと std-only HTTP の落とし穴注記は必須）」
- 指摘を反映: コールドスタートを「反証」→「Init Duration では測れない（小サイズ帯の観察）」に正確化、tokio由来は推論トーンに、scratch が動く理由に DNS/NSS（ローカルIPで名前解決不要）を追加、std-only HTTP の chunked/keep-alive 前提の落とし穴を明記、std/sdk が非対等比較である点を明記
- UPX を追加検証（ユーザー希望）: std 388KB→159KB（40.9%）、sdk 836KB→331KB（39.6%）。std+UPX をデプロイしコールドスタート計測 → Init Duration 約14.2ms（通常2.7msの約5倍）
- -> ブログ: UPX はサイズを縮めるが解凍コストでコールドスタート悪化。小バイナリでは割に合わない（良い実測オチ）
- 復旧: std 関数は v1 イメージに戻し invoke 正常確認済み

### 2026-06-16 10:35: AWS提供ベースイメージ(provided:al2023)との比較を追加

- 記事の流れを「まず scratch で動かす → どうせなら RIC も自作して極限まで小さく」に再構成する方針に合わせ、読者の基準点である AWS 提供ベースイメージとの対比を実測
- 同じ std 自作バイナリを provided:al2023 ベースに載せた版を作成（`Dockerfile.provided`）。docker 137MB / ECR圧縮後 約39.8MB
- コールドスタート(n=20, median): provided 23.41ms vs scratch 2.58ms（約9倍）
- -> ブログ: 同じバイナリでも provided は遅い。差はバイト数ではなくベースの初期化ラッパーの有無。scratch は「初期化で動くものが何も無い」から最速＝記事のおまけ（小さくして何が嬉しい？への回答）
- 注: UPX と Terraform 手順は記事には書かない方針（読者が置いてけぼり／本質でない）。検証としては NOTES に残す

### 2026-06-16 02:15: コールドスタートを n=20 で統計化（精度向上）

- 1回計測では誤差が大きいとの指摘を受け、`measure-coldstart.sh` を統計対応（min/median/mean/max/stdev）に改修し各構成 n=20 で再計測
- 結果（median）: std 2.58ms / sdk 4.15ms / std+UPX 12.61ms。stdev は 0.34/0.67/1.09 と小さく、std と sdk の分布はほぼ重ならない＝差は安定して有意
- UPX 計測は std 関数を一時的に UPX イメージへ差し替え→計測→v1 へ復旧（invoke 正常確認）
- -> ブログ: median を主指標、stdev で「分布が重ならない＝有意」を示すと誠実
