#!/bin/bash
set -euo pipefail 

# Inject devops ssh-key 
DEVOPS_PUBKEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIK09W/tn8sF8ghotn/Vm+KQi5jPK9WPbqENLhRAgdzTE"
grep -qxF "$DEVOPS_PUBKEY" /home/vagrant/.ssh/authorized_keys || echo "$DEVOPS_PUBKEY" >> /home/vagrant/.ssh/authorized_keys


# # Lokaal: afhankelijkheden die in productie al aanwezig zijn
# apt-get update && apt-get install -y python3-debian
# id vicuser &>/dev/null || useradd -m vicuser


# # Helper: build the app image from the synced dev repo and run it like the deploy job does
# cat > /usr/local/bin/deploy-local <<'EOF'
# #!/bin/bash
# set -euo pipefail
# SRC=/rise-src
# IMAGE=rise:local
# NAME=rise-local
# ENV_FILE=/opt/rise/.env

# [ -f "$SRC/Dockerfile" ] || { echo "ERROR: $SRC/Dockerfile not found. Set RISE_DEV_REPO and run 'vagrant reload devops-local'" >&2; exit 1; }
# sudo test -f "$ENV_FILE" || { echo "ERROR: $ENV_FILE missing. Run the playbook first" >&2; exit 1; }

# BRANCH=$(git -c safe.directory='*' -C "$SRC" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")
# echo "Building $IMAGE from $SRC (branch: $BRANCH)"
# sudo docker build -t "$IMAGE" "$SRC"

# sudo docker rm -f "$NAME" >/dev/null 2>&1 || true
# sudo docker volume create rise-logs-local >/dev/null
# sudo docker run -d --name "$NAME" --restart unless-stopped \
#   --env-file "$ENV_FILE" -p 80:8080 -v rise-logs-local:/app/Logs "$IMAGE"

# sleep 5
# if sudo docker ps --filter "name=^/${NAME}$" --filter "status=running" | grep -q "$NAME"; then
#   echo "OK: app running on http://10.11.2.112 (branch: $BRANCH)"
# else
#   echo "ERROR: container did not start, logs:" >&2
#   sudo docker logs "$NAME"
#   exit 1
# fi
# EOF
# chmod +x /usr/local/bin/deploy-local