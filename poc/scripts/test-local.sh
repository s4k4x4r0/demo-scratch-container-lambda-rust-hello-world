#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# ローカルで Lambda Runtime API を再現して動作確認する。
# aws-lambda-rie がバイナリを直接 exec し、:8080 でエミュレートする。
# （scratch イメージ自体には RIE を含めないので、ここではバイナリを直接動かす）
#
# 使い方: ./scripts/test-local.sh [std-runtime|sdk-runtime]   （既定: std-runtime）
# ============================================================

VARIANT="${1:-std-runtime}"

cd "$(dirname "$0")/../variants/${VARIANT}"
# shellcheck disable=SC1091
. "$HOME/.cargo/env"

cargo build --release --target aarch64-unknown-linux-musl
BOOT="$(pwd)/target/aarch64-unknown-linux-musl/release/bootstrap"

aws-lambda-rie "$BOOT" >/tmp/rie.log 2>&1 &
RIE_PID=$!
trap 'kill "$RIE_PID" 2>/dev/null || true' EXIT
sleep 2

echo "=== invoke (${VARIANT}) ==="
curl -s -XPOST "http://localhost:8080/2015-03-31/functions/function/invocations" \
  -d '{"hello":"world"}'
echo
echo "=== RIE ログ ==="
cat /tmp/rie.log
