FROM alpine:3.24.4 AS build

# Install Zig
ARG ZIG_VER=0.17.0
RUN wget https://ziglang.org/download/${ZIG_VER}/zig-$(uname -m)-linux-${ZIG_VER}.tar.xz && \
    tar -xf zig-*.tar.xz && \
    rm zig-*.tar.xz && \
    mv zig-*/ /opt/zig && \
    ln -s /opt/zig/zig /usr/local/bin/zig

# Build App
WORKDIR /build

# Node Deps
RUN apk add --no-cache nodejs npm curl
COPY site/package.json site/package-lock.json ./site/
RUN cd site && npm ci

# Ziex CLI
COPY build.zig build.zig.zon README.md ./
COPY src ./src
COPY pkg ./pkg
COPY templates ./templates

COPY site/build.zig site/build.zig.zon ./site/
RUN cd site && zig build --fetch=needed

# App
COPY site/build ./site/build
COPY site/app ./site/app
COPY site/component ./site/component
COPY pkg/ui ./pkg/ui
COPY bench/ziex/app/pages/js-framework-benchmark/csr ./bench/ziex/app/pages/js-framework-benchmark/csr
RUN cd site && zig build zx -- build --release=safe --build-args="-Dcpu=baseline"

# Run App
FROM alpine:3.24.4

WORKDIR /app
COPY --from=build /build/site/zig-out/bin/ziex_dev /app/ziex_dev
COPY --from=build /build/site/zig-out/static /app/static

ENTRYPOINT ["/app/ziex_dev"]