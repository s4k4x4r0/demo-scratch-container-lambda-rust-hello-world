#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# 2つのバリアント（std / sdk）の scratch イメージをビルドして ECR に push し、
# Terraform で Lambda を 2 関数デプロイして invoke する。
#
# 前提: aws-access スキルで `--profile blog-poc-tmp` の認証済み、Docker が使えること。
# ============================================================

PROFILE="${AWS_PROFILE:-blog-poc-tmp}"
REGION="${AWS_REGION:-ap-northeast-1}"
TAG="${IMAGE_TAG:-v1}"

cd "$(dirname "$0")/.." # poc/
TF_DIR="terraform"

# variant -> ビルドコンテキスト
declare -A DIRS=([std]="variants/std-runtime" [sdk]="variants/sdk-runtime")

tf_out() { terraform -chdir="$TF_DIR" output -json "$1" | python3 -c "import sys,json;print(json.load(sys.stdin)['$2'])"; }

echo "=== 0. 認証情報を環境変数へ展開（Terraform 用）==="
eval "$(aws configure export-credentials --profile "$PROFILE" --format env)"
export AWS_REGION="$REGION"

echo "=== 1. ECR リポジトリを作成 ==="
terraform -chdir="$TF_DIR" init -input=false
terraform -chdir="$TF_DIR" apply -input=false -auto-approve -target=aws_ecr_repository.this

declare -A REPO
REGISTRY=""
for v in std sdk; do
  REPO[$v]="$(tf_out ecr_repository_urls "$v")"
  REGISTRY="${REPO[$v]%/*}"
done

echo "=== 2. ECR ログイン ==="
aws ecr get-login-password --region "$REGION" | docker login --username AWS --password-stdin "$REGISTRY"

echo "=== 3. 各バリアントをビルド & push（arm64 / scratch）==="
for v in std sdk; do
  echo "--- build: $v ---"
  docker build --platform linux/arm64 -t "${REPO[$v]}:${TAG}" "${DIRS[$v]}"
  docker push "${REPO[$v]}:${TAG}"
done

echo "=== イメージサイズ（docker ローカル）==="
for v in std sdk; do
  docker image ls "${REPO[$v]}:${TAG}" --format "$v: {{.Size}}"
done

echo "=== 4. Lambda をデプロイ ==="
terraform -chdir="$TF_DIR" apply -input=false -auto-approve

echo "=== 5. invoke ==="
for v in std sdk; do
  func="$(tf_out function_names "$v")"
  echo "--- $v ($func) ---"
  aws lambda invoke \
    --region "$REGION" --function-name "$func" \
    --payload '{}' --cli-binary-format raw-in-base64-out \
    "/tmp/lambda-out-$v.json" >"/tmp/lambda-meta-$v.json"
  cat "/tmp/lambda-meta-$v.json"
  echo
  cat "/tmp/lambda-out-$v.json"
  echo
done
