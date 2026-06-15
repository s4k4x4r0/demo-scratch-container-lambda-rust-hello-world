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
  5. コールドスタート時間の実測比較（"小さい=速い"が本当か）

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

### Lambda Runtime API（前提理解、要検証）

- Lambdaコンテナが要求するのは厳密には「RIC」ではなく Runtime API の実装。RICはAWSが用意した実装の一つにすぎない
- Runtime API は `AWS_LAMBDA_RUNTIME_API`（host:port）に対する平文HTTP。localhost 通信のため TLS 不要 → `TcpStream` + 手書き HTTP/1.1 で依存ゼロ実装が現実的
- `bootstrap` という名前は Zip 版カスタムランタイム（provided.al2023）の規約。コンテナでは `ENTRYPOINT` 指定なので名前は任意

## 方針

- 段階的に3構成を作って比較する:
  1. `lambda_runtime` クレート構成（ベースライン）
  2. std-only 自作 Runtime API 構成（主役）
  3. 各構成にサイズ最適化を適用
- まず「scratch + 静的muslバイナリがLambdaで動くか」を最優先で確認する（前例はあるが最重要リスク）
- コールドスタートは「小さい=速い」を安易に断言せず実測する。Lambdaコンテナは遅延ロード（必要チャンクのみ取得）でキャッシュが効くため、サイズと起動時間は単純比例しない可能性がある。意外な結果が出たら記事の"発見"ネタにする

## ブログポイント

- -> ブログ: `scratch` は文字通り空（0バイト）の究極のベースイメージ。タイトルの主張に嘘がない
- -> ブログ: Lambdaコンテナが要求するのは RIC ではなく Runtime API。RIC はその実装の一つにすぎない
- -> ブログ: Runtime API は localhost の平文HTTP → std だけで実装できる（RICの正体）
- -> ブログ: サイズ最適化の手札（opt-level=z / lto / codegen-units=1 / panic=abort / strip / musl静的リンク / UPXのトレードオフ）
- -> ブログ: 「イメージが小さい=コールドスタートが速い」は要検証。Lambdaの遅延ロード機構との関係を実測で語る

## TODO

- [ ] サブエージェントによる企画レビュー
- [ ] 検証1: scratch + 静的muslバイナリが Lambda で動くか
- [ ] 検証2: `lambda_runtime` クレートでベースライン構築
- [ ] 検証3: std-only で Runtime API を自作
- [ ] 検証4: サイズ最適化と比較
- [ ] 検証5: コールドスタート実測比較

## ログ

<!-- 時系列で検証結果を追記 -->
