# Tayyem Deploy panel: the web UI and API, plus git and the Docker CLI it uses to build apps.
# The build stage runs on the build machine's own architecture: its output (JavaScript and the web
# UI) is the same everywhere, so the arm64 image doesn't need a slow emulated npm build.
FROM --platform=$BUILDPLATFORM node:24-alpine AS build
WORKDIR /app
COPY panel/package.json panel/package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY panel/ ./
# cpu-features is an optional native add-on (via dockerode → ssh2) compiled for the build machine;
# ssh2 works without it, so drop it rather than ship the wrong architecture.
RUN npm run build && npm prune --omit=dev --no-audit --no-fund && rm -rf node_modules/cpu-features

FROM node:24-alpine
LABEL org.opencontainers.image.source="https://github.com/tayyemibraheem/tayyem-deploy" \
      org.opencontainers.image.description="Tayyem Deploy: deploy apps to your own server from a web page" \
      org.opencontainers.image.url="https://services.tayyem.dev/deploy"
RUN apk add --no-cache git docker-cli docker-cli-buildx tini ca-certificates
WORKDIR /app
COPY --from=build /app/package.json ./
COPY --from=build /app/node_modules ./node_modules
COPY --from=build /app/dist ./dist
COPY --from=build /app/src/server ./src/server
COPY host/ ./host/
RUN rm -f src/server/*.test.ts
ARG VERSION=0.2.0
ENV NODE_ENV=production TDP_DATA_DIR=/data TDP_VERSION=${VERSION}
EXPOSE 3000
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s CMD wget -qO- http://127.0.0.1:3000/api/state >/dev/null || exit 1
ENTRYPOINT ["/sbin/tini", "--"]
CMD ["node", "--disable-warning=ExperimentalWarning", "src/server/index.ts"]
