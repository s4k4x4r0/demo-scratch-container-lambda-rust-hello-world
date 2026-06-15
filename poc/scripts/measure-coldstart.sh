#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# コールドスタート（Init Duration）を複数回計測して統計値を出す。
#
# 強制的にコールドスタートさせるため、毎回 update-function-configuration で
# 環境変数を書き換える（= 新しい実行環境が起動する）。
# 計測値は invoke の Tail ログ（REPORT 行）から拾う。
#
# 使い方:
#   ./scripts/measure-coldstart.sh [回数(既定20)] [関数名...]
#   関数名を省略すると ${PROJECT}-std と ${PROJECT}-sdk を計測する。
# ============================================================

PROFILE="${AWS_PROFILE:-blog-poc-tmp}"
REGION="${AWS_REGION:-ap-northeast-1}"
PROJECT="${PROJECT:-smallest-lambda-poc}"
N="${1:-20}"
shift || true
FUNCS=("$@")
if [ "${#FUNCS[@]}" -eq 0 ]; then
  FUNCS=("${PROJECT}-std" "${PROJECT}-sdk")
fi

eval "$(aws configure export-credentials --profile "$PROFILE" --format env)"
export AWS_REGION="$REGION"

measure() {
  local func="$1"
  local vals=()
  for i in $(seq 1 "$N"); do
    # 環境変数を変えて実行環境を作り直す → 次の invoke は必ずコールドスタート
    aws lambda update-function-configuration \
      --region "$REGION" --function-name "$func" \
      --environment "Variables={COLD=${i}-${RANDOM}}" >/dev/null
    aws lambda wait function-updated --region "$REGION" --function-name "$func"

    v="$(aws lambda invoke \
      --region "$REGION" --function-name "$func" \
      --payload '{}' --cli-binary-format raw-in-base64-out \
      --log-type Tail --query LogResult --output text \
      /tmp/cold-out.json | base64 -d \
      | grep -oE "Init Duration: [0-9.]+" | grep -oE "[0-9.]+")"
    vals+=("$v")
    printf '.' >&2
  done
  printf '\n' >&2
  printf '%s\n' "${vals[@]}" | python3 -c '
import sys, statistics as st
xs = [float(l) for l in sys.stdin if l.strip()]
print(f"  n={len(xs)}  min={min(xs):.2f}  median={st.median(xs):.2f}  mean={st.mean(xs):.2f}  max={max(xs):.2f}  stdev={st.pstdev(xs):.2f}  (ms)")
print("  raw: " + " ".join(f"{x:.2f}" for x in xs))
'
}

for func in "${FUNCS[@]}"; do
  echo "### ${func} (Init Duration, n=${N})"
  measure "$func"
done
