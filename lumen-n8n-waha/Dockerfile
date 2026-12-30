# Combined n8n + WAHA (GOWS) image for a single Altare Docker app.
#
# Route (b): WAHA image as the base + n8n installed from npm in a builder stage.
# Why: devlikeapro/waha:gows is Debian bookworm / glibc with Node 24, ffmpeg,
# libvips and the gows binary (dynamically linked against glibc + libvips).
# Keeping that image intact avoids recreating its apt layers. n8n from npm
# (2.x line, engines node>=24) installs glibc native modules that match.
# NOTE: npm n8n is the 2.x line (latest 2.50.21 at research time); n8n 3.x is
# Docker/source only and is NOT published to npm. See README.md.

ARG WAHA_IMAGE=devlikeapro/waha:gows-2026.10.1
ARG N8N_VERSION=2.50.21

# ---------- builder: install n8n on the same Debian/Node line as WAHA ----------
FROM node:24-bookworm-slim AS n8n-builder
ARG N8N_VERSION
# Build tools are a fallback for native modules without a glibc prebuild
# (sqlite3, isolated-vm, etc.). They stay in the builder stage only.
RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 make g++ ca-certificates \
 && rm -rf /var/lib/apt/lists/*
RUN npm install -g --prefix /opt/n8n "n8n@${N8N_VERSION}" --no-audit --no-fund \
 && /opt/n8n/bin/n8n --version

# ---------- final: WAHA GOWS image + n8n ----------
FROM ${WAHA_IMAGE}

COPY --from=n8n-builder /opt/n8n /opt/n8n
RUN ln -sf /opt/n8n/bin/n8n /usr/local/bin/n8n \
 && mkdir -p /data/n8n-home /data/waha/sessions /data/waha/media \
 && chown -R node:node /data

COPY start-combined.sh /usr/local/bin/start-combined.sh
RUN chmod +x /usr/local/bin/start-combined.sh

# Non-secret defaults. Secrets (WAHA_API_KEY, WAHA_DASHBOARD_PASSWORD,
# WHATSAPP_SWAGGER_PASSWORD, optionally N8N_ENCRYPTION_KEY) are supplied by
# the user in the Altare console and must never be baked into the image.
ENV NODE_ENV=production \
    N8N_PORT=5678 \
    N8N_USER_FOLDER=/data/n8n-home \
    WHATSAPP_DEFAULT_ENGINE=GOWS \
    WHATSAPP_API_PORT=3000 \
    WAHA_GOWS_PATH=/app/gows \
    WAHA_GOWS_SOCKET=/tmp/gows.sock \
    WAHA_LOCAL_STORE_BASE_DIR=/data/waha/sessions \
    WHATSAPP_FILES_FOLDER=/data/waha/media

EXPOSE 5678 3000
VOLUME ["/data"]

# WAHA image already ships tini at /usr/bin/tini.
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/start-combined.sh"]

HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
  CMD curl -fsS http://127.0.0.1:5678/healthz >/dev/null \
   && curl -fsS http://127.0.0.1:3000/ping >/dev/null || exit 1
