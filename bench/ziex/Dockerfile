FROM debian:bookworm-slim AS build

# Setup Zig
ARG ZIG_VER=0.17.0
RUN apt-get update && apt-get install -y --no-install-recommends wget ca-certificates xz-utils
RUN wget https://ziglang.org/download/${ZIG_VER}/zig-$(uname -m)-linux-${ZIG_VER}.tar.xz && \
    tar -xf zig-*.tar.xz && \
    rm zig-*.tar.xz && \
    mv zig-*/ /opt/zig && \
    ln -s /opt/zig/zig /usr/local/bin/zig

WORKDIR /build

# Ziex
COPY build.zig build.zig.zon README.md ./
COPY src/ src/
COPY vendor/ vendor/
COPY pkg/ pkg/
COPY templates/Template.zig templates/Template.zig
COPY templates/_base templates/_base
COPY templates/_docker templates/_docker

# App
COPY ./bench/ziex/build.zig bench/ziex/build.zig.zon ./bench/ziex/
RUN cd bench/ziex && zig build --fetch

COPY ./bench/ziex/app ./bench/ziex/app
RUN cd bench/ziex && zig build --release=fast -Dcpu=baseline -Dtarget=$(uname -m)-linux-musl

# Run app
FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends curl && rm -rf /var/lib/apt/lists/*
WORKDIR /app

COPY --from=build /build/bench/ziex/zig-out/bin /app
COPY --from=build /build/bench/ziex/zig-out/static /app/static

ENTRYPOINT ["/app/ziex_app"]