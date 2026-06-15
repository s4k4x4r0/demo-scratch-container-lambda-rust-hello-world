#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# ローカルで Lambda Runtime API を再現して動作確認する。
# aws-lambda-rie がバイナリを直接 exec し、:8080 でエミュレートする。
# （scratch イメージ自体には RIE を含めないので、ここではバイナリを直接動かす）
# ============================================================

cd "$(dirname "$0")/.." # poc/
# shellcheck disable=SC1091
. "$HOME/.cargo/env"

cargo build --release --target aarch64-unknown-linux-musl
BOOT="$(pwd)/target/aarch64-unknown-linux-musl/release/bootstrap"

aws-lambda-rie "$BOOT" >/tmp/rie.log 2>&1 &
RIE_PID=$!
trap 'kill "$RIE_PID" 2>/dev/null || true' EXIT
sleep 2

echo "=== invoke ==="
curl -s -XPOST "http://localhost:8080/2015-03-31/functions/function/invocations" \
  -d '{"hello":"world"}'
echo
echo "=== RIE ログ ==="
cat /tmp/rie.log
