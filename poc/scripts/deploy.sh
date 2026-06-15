#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# scratch コンテナイメージをビルドして ECR に push し、
# Terraform で Lambda をデプロイして invoke する。
#
# 前提: aws-access スキルで `--profile blog-poc-tmp` の認証済みであること。
#       Docker (docker-outside-of-docker) が使えること。
# ============================================================

PROFILE="${AWS_PROFILE:-blog-poc-tmp}"
REGION="${AWS_REGION:-ap-northeast-1}"
TAG="${IMAGE_TAG:-v1}"

cd "$(dirname "$0")/.." # poc/
TF_DIR="terraform"

echo "=== 0. 認証情報を環境変数へ展開（Terraform 用）==="
# Cursor の `aws login` プロファイルを Terraform/標準SDK が読める env に変換する
eval "$(aws configure export-credentials --profile "$PROFILE" --format env)"
export AWS_REGION="$REGION"

echo "=== 1. ECR リポジトリを作成（イメージ push 先が必要）==="
terraform -chdir="$TF_DIR" init -input=false
terraform -chdir="$TF_DIR" apply -input=false -auto-approve -target=aws_ecr_repository.this

REPO_URL="$(terraform -chdir="$TF_DIR" output -raw ecr_repository_url)"
REGISTRY="${REPO_URL%/*}"

echo "=== 2. ECR ログイン ==="
aws ecr get-login-password --profile "$PROFILE" --region "$REGION" \
  | docker login --username AWS --password-stdin "$REGISTRY"

echo "=== 3. arm64 / scratch イメージをビルド & push ==="
docker build --platform linux/arm64 -t "${REPO_URL}:${TAG}" .
docker push "${REPO_URL}:${TAG}"

echo "=== イメージサイズ ==="
docker image ls "${REPO_URL}:${TAG}" --format '{{.Repository}}:{{.Tag}}  {{.Size}}'

echo "=== 4. Lambda をデプロイ ==="
terraform -chdir="$TF_DIR" apply -input=false -auto-approve

echo "=== 5. invoke ==="
FUNC="$(terraform -chdir="$TF_DIR" output -raw function_name)"
aws lambda invoke \
  --profile "$PROFILE" --region "$REGION" \
  --function-name "$FUNC" \
  --payload '{}' --cli-binary-format raw-in-base64-out \
  /tmp/lambda-out.json >/tmp/lambda-invoke-meta.json
echo "--- メタ ---"; cat /tmp/lambda-invoke-meta.json; echo
echo "--- レスポンス ---"; cat /tmp/lambda-out.json; echo
