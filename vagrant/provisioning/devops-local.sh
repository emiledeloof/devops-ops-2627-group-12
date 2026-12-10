#!/bin/bash
set -euo pipefail 

# Inject devops ssh-key 
DEVOPS_PUBKEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK09W/tn8sF8ghotn/Vm+KQi5jPK9WPbqENLhRAgdzTE"
grep -qxF "$DEVOPS_PUBKEY" /home/vagrant/.ssh/authorized_keys || echo "$DEVOPS_PUBKEY" >> /home/vagrant/.ssh/authorized_keys


# --- Local environment: Rise via docker-compose.local.yml from the dev repo (no Kubernetes locally) ---

# Docker from the official repo (same as the docker role), incl. the compose plugin
if ! command -v docker >/dev/null; then
  apt-get update
  apt-get install -y ca-certificates curl
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  tee /etc/apt/sources.list.d/docker.sources >/dev/null <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi

# Local env file for docker-compose.local.yml (created once, random DB password, never in git)
install -d -m 0750 /opt/rise-local
if [ ! -f /opt/rise-local/.env ]; then
  (
    umask 077
    cat > /opt/rise-local/.env <<EOF
POSTGRES_DB=rise
POSTGRES_USER=rise
POSTGRES_PASSWORD=$(openssl rand -hex 16)
APP_PORT=80
APP_SEED=true
STRIPE_SECRET_KEY=
STRIPE_WEBHOOK_SECRET=
STRIPE_SUCCESS_URL=http://10.11.2.112/booking/confirmation?session_id={CHECKOUT_SESSION_ID}
STRIPE_CANCEL_URL=http://10.11.2.112/payment/cancel
EOF
  )
fi

# Helper: deploy-local [up|down|reset|logs|ps]
cat > /usr/local/bin/deploy-local <<'EOF'
#!/bin/bash
set -euo pipefail
SRC=/rise-src
COMPOSE="$SRC/docker-compose.local.yml"
ENV_FILE=/opt/rise-local/.env

[ -f "$COMPOSE" ] || { echo "ERROR: $COMPOSE not found. Set RISE_DEV_REPO and run 'vagrant reload devops-local'" >&2; exit 1; }
# Written by ansible/local (role local_app_logging): sets Loki__Url for the app.
LOKI_OVERRIDE=/opt/rise-local/docker-compose.loki.yml
EXTRA=()
# sudo: /opt/rise-local is root-only (0750), a plain test as vagrant never sees the file.
sudo test -f "$LOKI_OVERRIDE" && EXTRA=(-f "$LOKI_OVERRIDE")
dc() { sudo docker compose -f "$COMPOSE" "${EXTRA[@]}" --env-file "$ENV_FILE" "$@"; }

case "${1:-up}" in
  up)
    BRANCH=$(git -c safe.directory='*' -C "$SRC" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")
    echo "Building and starting Rise from $SRC (branch: $BRANCH)"
    dc up -d --build --wait
    echo "OK: http://10.11.2.112 (branch: $BRANCH)"
    ;;
  down)  dc down ;;
  reset) dc down -v ;;
  logs)  dc logs -f --tail 50 app ;;
  ps)    dc ps ;;
  *) echo "Usage: deploy-local [up|down|reset|logs|ps]" >&2; exit 2 ;;
esac
EOF
chmod +x /usr/local/bin/deploy-local