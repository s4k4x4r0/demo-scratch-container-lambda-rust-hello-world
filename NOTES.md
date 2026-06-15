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

### Rust 静的バイナリ / ビルド（確定）

- `aarch64-unknown-linux-musl` は rustup 同梱の self-contained リンクで **musl-gcc 等の追加パッケージ不要**でビルドできた（純 Rust・C 依存なしのため）。`ldd` は "not a dynamic executable"
- サイズ最適化プロファイル（opt-level=z / lto / codegen-units=1 / panic=abort / strip）適用で **bootstrap = 397,336 バイト（約 388KB）**（未最適化比較は検証4で実施）

### 実 Lambda 動作結果（検証1・確定）

- **scratch + 静的muslバイナリ + std-only 自作 Runtime API が実 Lambda（arm64）で動作した**。`aws lambda invoke` で `StatusCode: 200`、期待どおりの JSON 応答
- イメージサイズ: docker ローカル **397kB**（実質バイナリ1個）／ECR 圧縮後 **214,421 バイト（約 209KB）**
- コールドスタートの **Init Duration: 2.53ms**（※これは初期化フェーズのみ。コンテナイメージのロード/展開時間はここに含まれないと思われる → 検証5の論点に直結）
- 構成: ECR + Lambda(Image, arm64, mem128, timeout10) + 実行ロール(AWSLambdaBasicExecutionRole)。Terraform で管理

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

## 検証ログ補足（環境）

- ローカル動作確認は `aws-lambda-rie <bootstrap>` でバイナリを直接 exec し、`POST :8080/2015-03-31/functions/function/invocations` で叩く方式（scratch イメージに RIE は含めない）

## TODO

- [ ] サブエージェントによる企画レビュー
- [x] 検証1: scratch + 静的muslバイナリが Lambda で動くか
  - [x] std-only ランタイム実装（next→response）
  - [x] static musl バイナリのビルド
  - [x] ローカル RIE で動作確認
  - [x] 実 Lambda へデプロイして invoke（StatusCode 200）
- [ ] 検証2: `lambda_runtime` クレートでベースライン構築
- [ ] 検証3: std-only で Runtime API を自作
- [ ] 検証4: サイズ最適化と比較
- [ ] 検証5: コールドスタート実測比較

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
