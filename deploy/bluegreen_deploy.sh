#!/usr/bin/env bash
set -euo pipefail

APP_DIR="/opt/project001"
REPO_URL="git@github.com:EducationFoundationSLC/Project-001.git"   # adjust if needed
GIT_CACHE="$APP_DIR/.git-cache"
ACTIVE_FILE="$APP_DIR/shared/active_slot"

SHARED_MP4="$APP_DIR/shared/Cashmere.MP4"

SLOT1="build1"
SLOT2="build2"

# --- Branch handling ---------------------------------------------------------
BRANCH="${1:-main}"

log() {
  echo "[deploy] $*"
}

fail() {
  log "ERROR: $*" >&2
  exit 1
}

exec 9< "$APP_DIR"
flock -n 9 || fail "Another deployment or the boot slot selector holds the lock."

log "Deploying branch: ${BRANCH}"

# --- Determine current and next slot -----------------------------------------
ACTIVE_SLOT="$(cat "$ACTIVE_FILE")" || fail "Cannot read $ACTIVE_FILE."

case "$ACTIVE_SLOT" in
  "$SLOT1") NEXT_SLOT="$SLOT2"; OLD_FRONTEND_PORT=3001; OLD_BACKEND_PORT=8001 ;;
  "$SLOT2") NEXT_SLOT="$SLOT1"; OLD_FRONTEND_PORT=3002; OLD_BACKEND_PORT=8002 ;;
  *) fail "$ACTIVE_FILE must contain build1 or build2." ;;
esac

log "Active slot: $ACTIVE_SLOT"
log "Next slot:   ${NEXT_SLOT}"

NEXT_ROOT="$APP_DIR/$NEXT_SLOT"

# Ports per slot
if [[ "$NEXT_SLOT" == "$SLOT1" ]]; then
  FRONTEND_PORT=3001
  BACKEND_PORT=8001
else
  FRONTEND_PORT=3002
  BACKEND_PORT=8002
fi

# --- Ensure git cache --------------------------------------------------------
if [[ ! -d "$GIT_CACHE" ]]; then
  log "Creating git cache at $GIT_CACHE"
  git clone --bare "$REPO_URL" "$GIT_CACHE"
else
  log "Updating git cache"
  git --git-dir="$GIT_CACHE" fetch origin
fi

log "Updating git cache (and forcing branch ref to match origin)"
git --git-dir="$GIT_CACHE" fetch --prune origin "+refs/heads/${BRANCH}:refs/heads/${BRANCH}"

# Make sure the branch exists in the cache
if ! git --git-dir="$GIT_CACHE" show-ref --verify --quiet "refs/heads/${BRANCH}"; then
  log "Branch ${BRANCH} not found locally, trying to fetch it"
  git --git-dir="$GIT_CACHE" fetch origin "${BRANCH}:${BRANCH}" || {
    echo "[deploy] ERROR: branch '${BRANCH}' not found on remote."
    exit 1
  }
fi

# Checkout BRANCH into NEXT_ROOT
log "Syncing branch '${BRANCH}' into $NEXT_ROOT"
mkdir -p "$NEXT_ROOT"
git --git-dir="$GIT_CACHE" --work-tree="$NEXT_ROOT" checkout -f "$BRANCH"

# # --- Build frontend ----------------------------------------------------------
log "Building frontend for $NEXT_SLOT"
cd "$NEXT_ROOT/webapp/frontend"

# Install ALL deps (including devDependencies needed for the build:
# typescript, eslint, @types/*, etc.)
if [[ -f package-lock.json ]]; then
  log 'Attempting npm ci (fast, locked install)...'
  if ! npm ci 2>&1; then
    log 'npm ci failed (lock file likely out of sync). Falling back to npm install...'
    npm install
  fi
else
  npm install
fi

npm run build

# Prune devDependencies after build to keep the deployment slim
log "Pruning devDependencies after build"
npm prune --omit=dev

# --- Setup backend venv & deps -----------------------------------------------
log "Setting up backend venv for $NEXT_SLOT"
cd "$NEXT_ROOT/webapp/backend"

if [[ ! -d venv ]]; then
  python3 -m venv venv
fi

# shellcheck source=/dev/null
source venv/bin/activate
pip install --upgrade pip
pip install -r requirements.txt
deactivate

# --- Link shared media into NEXT_ROOT ----------------------------------------
log "Linking shared media into $NEXT_SLOT"

if [[ ! -f "$SHARED_MP4" ]]; then
  echo "[deploy] ERROR: shared file not found: $SHARED_MP4"
  exit 1
fi

# Choose where the symlink should live inside the build.
# Option A: in the build root:
LINK_PATH="$NEXT_ROOT/Cashmere.MP4"

# Option B (common): in frontend public/ so it can be served as /Cashmere.MP4
# LINK_PATH="$NEXT_ROOT/webapp/frontend/public/Cashmere.MP4"

mkdir -p "$(dirname "$LINK_PATH")"
ln -sfn "$SHARED_MP4" "$LINK_PATH"

log "Symlink created: $LINK_PATH -> $SHARED_MP4"


# # --- Restart services for NEXT_SLOT ------------------------------------------
log "Reloading systemd units"
sudo systemctl daemon-reload

stop_slot_services() {
  local unit state
  sudo systemctl stop "$@" || fail "Failed to stop: $*."
  for unit in "$@"; do
    state="$(systemctl show --property=ActiveState --value "$unit")" ||
      fail "Could not verify shutdown of $unit."
    [[ "$state" == inactive ]] || fail "$unit did not stop (state: $state)."
  done
}

wait_for_listeners_to_stop() {
  local filter=$1 description=$2 elapsed listeners
  for ((elapsed = 0; elapsed <= 30; elapsed++)); do
    listeners="$(ss -H -ltn "$filter")" || fail "Could not check $description."
    if [[ -z "$listeners" ]]; then
      return 0
    fi
    if (( elapsed < 30 )); then sleep 1; fi
  done
  fail "Still listening after 30 seconds: $description. Not starting $NEXT_SLOT."
}

# Verify the shared IPC port before taking down the old slot's web services.
log "Stopping tracking for $ACTIVE_SLOT and checking IPC port 9002"
stop_slot_services "project001-tracking@$ACTIVE_SLOT.service"
wait_for_listeners_to_stop "sport = :9002" "tracking port 9002"

log "Stopping frontend and backend for $ACTIVE_SLOT"
stop_slot_services "project001-frontend@$ACTIVE_SLOT.service" "project001-backend@$ACTIVE_SLOT.service"
wait_for_listeners_to_stop "( sport = :$OLD_FRONTEND_PORT or sport = :$OLD_BACKEND_PORT )" \
  "prior-slot web ports $OLD_FRONTEND_PORT or $OLD_BACKEND_PORT"

log "Starting/restarting tracking, backend, frontend for $NEXT_SLOT"
sudo systemctl restart "project001-tracking@${NEXT_SLOT}"
sudo systemctl restart "project001-backend@${NEXT_SLOT}"
sudo systemctl restart "project001-frontend@${NEXT_SLOT}"

# # --- Update Nginx upstreams --------------------------------------------------
log "Updating Nginx upstreams to point to $NEXT_SLOT"

sudo tee /etc/nginx/conf.d/project001-upstreams.conf >/dev/null <<EOF
upstream frontend_active { server 127.0.0.1:${FRONTEND_PORT}; }
upstream backend_active  { server 127.0.0.1:${BACKEND_PORT}; }

map \$http_upgrade \$connection_upgrade {
    default upgrade;
    ''      close;
}
EOF

sudo nginx -t
sudo systemctl reload nginx

# --- Record new active slot --------------------------------------------------
echo "$NEXT_SLOT" | sudo tee "$ACTIVE_FILE" >/dev/null
log "Deployment complete. Active slot is now $NEXT_SLOT (branch: ${BRANCH})"
