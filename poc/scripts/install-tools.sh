#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# PoC「世界一小さいDockerベースイメージ」で使うツールを導入する。
# devcontainer の post-create.sh から呼ばれる（冪等。再実行しても安全）。
#
# 導入物:
#   - Rust + <arch>-unknown-linux-musl ターゲット … scratch 用の静的バイナリをビルド
#   - Terraform                                   … ECR / Lambda / IAM をデプロイ
#   - aws-lambda-rie                              … ローカルで Lambda 動作を確認
#
# Docker CLI は devcontainer feature (docker-outside-of-docker) が導入する。
# AWS CLI v2 は devcontainer の Dockerfile で導入済み。
# ============================================================

TERRAFORM_VERSION=1.9.8
ARCH="$(uname -m)" # aarch64 / x86_64

case "$ARCH" in
  aarch64) TF_ARCH=arm64; RIE_ARCH=arm64 ;;
  x86_64)  TF_ARCH=amd64; RIE_ARCH=x86_64 ;;
  *) echo "未対応のアーキテクチャ: $ARCH" >&2; exit 1 ;;
esac

# --- Rust（rustup, minimal）+ musl ターゲット ---
if [ ! -x "$HOME/.cargo/bin/rustc" ] && ! command -v rustc >/dev/null 2>&1; then
  echo "[install-tools] Rust を導入します"
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
    | sh -s -- -y --profile minimal --default-toolchain stable
fi
# shellcheck disable=SC1091
. "$HOME/.cargo/env"
rustup target add "${ARCH}-unknown-linux-musl"

# --- Terraform ---
if ! command -v terraform >/dev/null 2>&1; then
  echo "[install-tools] Terraform ${TERRAFORM_VERSION} を導入します"
  tmp="$(mktemp -d)"
  curl -sSLo "$tmp/tf.zip" \
    "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_${TF_ARCH}.zip"
  sudo unzip -o "$tmp/tf.zip" -d /usr/local/bin
  rm -rf "$tmp"
fi

# --- aws-lambda-rie（ローカル動作確認用）---
if [ ! -x /usr/local/bin/aws-lambda-rie ]; then
  echo "[install-tools] aws-lambda-rie を導入します"
  tmp="$(mktemp -d)"
  curl -sSLo "$tmp/aws-lambda-rie" \
    "https://github.com/aws/aws-lambda-runtime-interface-emulator/releases/latest/download/aws-lambda-rie-${RIE_ARCH}"
  chmod +x "$tmp/aws-lambda-rie"
  sudo mv "$tmp/aws-lambda-rie" /usr/local/bin/aws-lambda-rie
  rm -rf "$tmp"
fi

echo "[install-tools] 完了: $(rustc --version), $(terraform version | head -1), aws-lambda-rie OK"
