# syntax=docker/dockerfile:1

# ============================================================
# builder: lambda_runtime ベースラインを static musl にコンパイル
# ============================================================
FROM rust:1.96-slim AS builder

RUN rustup target add aarch64-unknown-linux-musl

WORKDIR /build
COPY Cargo.toml Cargo.lock* ./
COPY src ./src
RUN cargo build --release --target aarch64-unknown-linux-musl

# ============================================================
# runtime: scratch（中身は自作バイナリ1個）
# ============================================================
FROM scratch
COPY --from=builder /build/target/aarch64-unknown-linux-musl/release/bootstrap /bootstrap
ENTRYPOINT ["/bootstrap"]
