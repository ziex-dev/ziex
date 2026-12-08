FROM oven/bun:1.4.5 AS base
WORKDIR /app

FROM base AS deps
COPY package.json bun.lock ./
RUN bun install --frozen-lockfile

FROM base AS builder
COPY --from=deps /app/node_modules ./node_modules
COPY . .
ENV NODE_ENV=production
RUN bun run build

# Nitro bundles the server and its dependencies into .output
FROM oven/bun:1.4.5-slim AS runner
RUN apt-get update && apt-get install -y --no-install-recommends curl && rm -rf /var/lib/apt/lists/*
WORKDIR /app

COPY --from=builder --chown=bun:bun /app/.output ./.output

USER bun
EXPOSE 3000

ENV NODE_ENV=production \
    PORT=3000 \
    HOST="0.0.0.0"

CMD ["bun", ".output/server/index.mjs"]
