# syntax=docker/dockerfile:1

# ============================================================
# builder: Rust を static musl バイナリにコンパイルする
# ============================================================
FROM rust:1.96-slim AS builder

# arm64 静的バイナリ用ターゲット。純 Rust（C 依存なし）なので
# rustup 同梱の self-contained リンクで musl-gcc は不要。
RUN rustup target add aarch64-unknown-linux-musl

WORKDIR /build
COPY Cargo.toml ./
COPY src ./src
RUN cargo build --release --target aarch64-unknown-linux-musl

# ============================================================
# runtime: 世界一小さいベースイメージ = scratch（空・0バイト）
# 中身は自作 Runtime API バイナリ 1 個だけ
# ============================================================
FROM scratch
COPY --from=builder /build/target/aarch64-unknown-linux-musl/release/bootstrap /bootstrap
ENTRYPOINT ["/bootstrap"]
