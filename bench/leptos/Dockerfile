FROM rust:1.100.1-trixie AS builder
ENV CARGO_BUILD_LOCKED=1

# cargo-binstall, then cargo-leptos for this machine's own target (no emulated fallback).
# cargo-leptos downloads matching wasm-bindgen and wasm-opt itself.
RUN curl -L --proto '=https' --tlsv1.2 -sSf https://raw.githubusercontent.com/cargo-bins/cargo-binstall/main/install-from-binstall-release.sh | bash
RUN cargo binstall cargo-leptos@0.3.13 --targets "$(rustc -vV | sed -n 's/^host: //p')" -y
RUN rustup target add wasm32-unknown-unknown

WORKDIR /app
COPY src src
COPY Cargo.toml Cargo.toml
COPY Cargo.lock Cargo.lock

RUN cargo leptos build --release -vv
RUN strip target/release/leptos-ssr

FROM debian:trixie-slim AS runtime
RUN apt-get update && apt-get install -y --no-install-recommends curl && rm -rf /var/lib/apt/lists/*
WORKDIR /app

COPY --from=builder /app/target/release/leptos-ssr /app/
COPY --from=builder /app/target/site /app/site
COPY --from=builder /app/Cargo.toml /app/

ENV RUST_LOG="info"
ENV LEPTOS_ENV="PROD"
ENV LEPTOS_SITE_ADDR="0.0.0.0:3000"
ENV LEPTOS_SITE_ROOT="site"
EXPOSE 3000

CMD ["/app/leptos-ssr"]
