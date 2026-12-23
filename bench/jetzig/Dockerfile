FROM debian:trixie-slim AS build

# Setup Zig
ARG ZIG_VER=0.15.2
RUN apt-get update && apt-get install -y --no-install-recommends wget ca-certificates xz-utils
RUN wget https://ziglang.org/download/${ZIG_VER}/zig-$(uname -m)-linux-${ZIG_VER}.tar.xz && \
    tar -xf zig-*.tar.xz && \
    rm zig-*.tar.xz && \
    mv zig-*/ /opt/zig && \
    ln -s /opt/zig/zig /usr/local/bin/zig

# Build the app
WORKDIR /build

COPY build.zig build.zig.zon ./
RUN zig build --fetch

COPY src/ ./src/
# Jetzig's static route step does not compile at this commit; the app has no static routes
RUN zig build -Doptimize=ReleaseFast -Dcpu=baseline -Dstrip -Denvironment=production -Dbuild_static=false

# Run the app
FROM debian:trixie-slim

COPY --from=build /build/zig-out/bin/jetzig-demo /app/jetzig-demo
# Required in production mode; the benchmark has no sessions to protect
ENV JETZIG_SECRET=jetzig-benchmark-cookie-secret-0
# Log errors only: no other framework logs requests
ENTRYPOINT ["/app/jetzig-demo", "-b", "0.0.0.0", "-p", "3000", "--log-level", "ERROR"]
