#!/bin/bash
# Start n8n (5678) and WAHA GOWS (3000) in one container.
# - Both log to stdout/stderr (Altare console logs).
# - If either process exits, the other is stopped and the container exits
#   with that process's code, so Altare restarts the whole app.
# - SIGTERM/SIGINT are forwarded to both children.
set -u

log() { echo "[combined] $*"; }

# ---- data directories (Altare data folder is mounted at /data) ----
mkdir -p /data/n8n-home /data/waha/sessions /data/waha/media

# Migration shim: the previous lumen-n8n app used data folder
# /home/node/.n8n. If Altare remounts that same data volume at /data, the old
# n8n files (database.sqlite, config, ...) appear directly under /data.
# Move them into the new layout once, without overwriting anything.
if [ -f /data/database.sqlite ] && [ ! -f /data/n8n-home/.n8n/database.sqlite ]; then
  log "migrating legacy n8n data from /data into /data/n8n-home/.n8n"
  mkdir -p /data/n8n-home/.n8n
  for item in database.sqlite database.sqlite-wal database.sqlite-shm config binaryData custom; do
    if [ -e "/data/$item" ] && [ ! -e "/data/n8n-home/.n8n/$item" ]; then
      mv "/data/$item" "/data/n8n-home/.n8n/$item"
    fi
  done
fi
# The entrypoint runs as root (WAHA image default). Hand /data to the node
# user and run both services unprivileged.
if [ "$(id -u)" = "0" ]; then
  chown -R node:node /data 2>/dev/null || true
  RUN_AS=(runuser -u node --)
else
  RUN_AS=()
fi

# ---- WAHA API key handling (mirrors WAHA's own entrypoint.sh) ----
# Accept a plain WAHA_API_KEY / WHATSAPP_API_KEY from the console, keep the
# plain value in WAHA_API_KEY_PLAIN (some WAHA apps need it) and pass the
# sha512 form to WAHA itself.
key="${WHATSAPP_API_KEY:-${WAHA_API_KEY:-}}"
unset WHATSAPP_API_KEY WAHA_API_KEY
if [ -n "$key" ]; then
  case "$key" in
    sha512:*)
      export WAHA_API_KEY="$key"
      ;;
    *)
      export WAHA_API_KEY_PLAIN="${WAHA_API_KEY_PLAIN:-$key}"
      export WAHA_API_KEY="sha512:$(printf %s "$key" | sha512sum | awk '{print $1}')"
      ;;
  esac
fi
unset key

# ---- shared limits ----
# WAHA image sets NODE_OPTIONS=--max-old-space-size=16384, far above the
# Altare team pool. Cap each process explicitly instead.
export UV_THREADPOOL_SIZE="${UV_THREADPOOL_SIZE:-4}"

# ---- start WAHA ----
# IMPORTANT: WAHA resolves its port from PORT first, then WHATSAPP_API_PORT.
# Altare may inject PORT for the app's main port (5678), which would collide
# with n8n. Pin PORT=3000 for the WAHA process only.
# Altare forwards extra-allocation traffic to the allocated port number
# itself (no internal mapping), so WAHA must listen on that port.
# Set WAHA_PORT in the Altare console to the extra allocation number.
WAHA_PORT="${WAHA_PORT:-3000}"
log "starting WAHA (GOWS) on port $WAHA_PORT"
(
  cd /app || exit 1
  exec env \
    PORT="$WAHA_PORT" \
    WHATSAPP_API_PORT="$WAHA_PORT" \
    WHATSAPP_API_HOSTNAME=0.0.0.0 \
    WHATSAPP_DEFAULT_ENGINE="${WHATSAPP_DEFAULT_ENGINE:-GOWS}" \
    NODE_OPTIONS="--max-old-space-size=${WAHA_MAX_OLD_SPACE_MB:-1024} --network-family-autoselection-attempt-timeout=2000" \
    "${RUN_AS[@]}" node dist/main
) &
WAHA_PID=$!

# ---- start n8n ----
# Two image variants share this script:
#  - v3 (Dockerfile.v3): n8n 3.x tree at /usr/local/lib/node_modules/n8n,
#    must run on the side-by-side Node 26 at /opt/node26 (WAHA keeps
#    Node 24). PATH is prefixed so n8n child processes (task runners,
#    npm for community nodes) also resolve Node 26 first.
#  - v2 fallback (Dockerfile): npm n8n 2.x at /opt/n8n on WAHA's Node 24.
if [ -x /opt/node26/bin/node ] && [ -f /usr/local/lib/node_modules/n8n/bin/n8n ]; then
  log "starting n8n 3.x (Node 26) on port 5678"
  (
    exec env \
      PATH="/opt/node26/bin:$PATH" \
      NODE_PATH=/usr/local/lib/node_modules \
      N8N_PORT=5678 \
      N8N_USER_FOLDER="${N8N_USER_FOLDER:-/data/n8n-home}" \
      NODE_OPTIONS="--max-old-space-size=${N8N_MAX_OLD_SPACE_MB:-1536}" \
      "${RUN_AS[@]}" /opt/node26/bin/node /usr/local/lib/node_modules/n8n/bin/n8n start
  ) &
else
  log "starting n8n (npm variant) on port 5678"
  (
    exec env \
      N8N_PORT=5678 \
      N8N_USER_FOLDER="${N8N_USER_FOLDER:-/data/n8n-home}" \
      NODE_OPTIONS="--max-old-space-size=${N8N_MAX_OLD_SPACE_MB:-1536}" \
      "${RUN_AS[@]}" /opt/n8n/bin/n8n start
  ) &
fi
N8N_PID=$!

# ---- signal forwarding ----
shutdown() {
  log "received $1, stopping both processes"
  kill -TERM "$WAHA_PID" "$N8N_PID" 2>/dev/null || true
}
trap 'shutdown TERM' TERM
trap 'shutdown INT' INT

# ---- wait for the first exit, then stop the other ----
set +e
wait -n "$WAHA_PID" "$N8N_PID"
code=$?
set -e
log "a process exited (code=$code); stopping the other"
kill -TERM "$WAHA_PID" "$N8N_PID" 2>/dev/null || true
# Give children a grace period, then force-kill leftovers.
for _ in 1 2 3 4 5 6 7 8 9 10; do
  kill -0 "$WAHA_PID" 2>/dev/null || kill -0 "$N8N_PID" 2>/dev/null || break
  sleep 1
done
kill -KILL "$WAHA_PID" "$N8N_PID" 2>/dev/null || true
wait "$WAHA_PID" 2>/dev/null || true
wait "$N8N_PID" 2>/dev/null || true
log "exiting with code $code"
exit "$code"
