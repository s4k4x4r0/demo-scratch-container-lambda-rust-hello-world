#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# コールドスタート（Init Duration）を std / sdk で複数回計測する。
#
# 強制的にコールドスタートさせるため、毎回 update-function-configuration で
# 環境変数を書き換える（= 新しい実行環境が起動する）。
# 計測値は invoke の Tail ログ（REPORT 行）から拾う。
#
# 使い方: ./scripts/measure-coldstart.sh [回数(既定5)]
# ============================================================

PROFILE="${AWS_PROFILE:-blog-poc-tmp}"
REGION="${AWS_REGION:-ap-northeast-1}"
PROJECT="${PROJECT:-smallest-lambda-poc}"
N="${1:-5}"

eval "$(aws configure export-credentials --profile "$PROFILE" --format env)"
export AWS_REGION="$REGION"

for v in std sdk; do
  func="${PROJECT}-${v}"
  echo "### ${v} (${func})"
  for i in $(seq 1 "$N"); do
    # 環境変数を変えて実行環境を作り直す → 次の invoke は必ずコールドスタート
    aws lambda update-function-configuration \
      --region "$REGION" --function-name "$func" \
      --environment "Variables={COLD=${i}-${RANDOM}}" >/dev/null
    aws lambda wait function-updated --region "$REGION" --function-name "$func"

    log="$(aws lambda invoke \
      --region "$REGION" --function-name "$func" \
      --payload '{}' --cli-binary-format raw-in-base64-out \
      --log-type Tail --query LogResult --output text \
      /tmp/cold-out.json | base64 -d)"
    echo "$log" | grep -oE "Init Duration: [0-9.]+ ms|Duration: [0-9.]+ ms" | paste -sd '  ' -
  done
done
