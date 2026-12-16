#!/usr/bin/env bash
# Makes a cluster machine delete old, unused container images much sooner.
#
# By default Kubernetes keeps every old image until the disk is 85% full, but Longhorn stops
# placing new volume copies once about 75% is used. This setting:
# - starts a cleanup when the disk is over 65% full, aiming for 55% (oldest unused first). It can
#   remove every unused image, because Kubernetes underestimates how much space each one takes.
# - also deletes any image that hasn't been used for 7 days (counted from the last k3s restart)
# Images used by a container are never deleted. A deleted image is downloaded again if needed.
#
# It restarts k3s. Running apps keep running, but the node can show "Not ready" briefly, so do
# one machine at a time. If k3s doesn't come back healthy, the change is undone.
# On openclaw (the control plane) the Kubernetes API is also down during the restart, so a
# cluster snapshot is saved first.
#
# Run on each machine:  sudo bash node-image-cleanup.sh
# To undo: delete the file named in CONF below, then restart the service named in SERVICE.
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then echo "Run this with sudo."; exit 1; fi
case "$(hostname)" in
  worker-01 | worker-02) SERVICE=k3s-agent ;;
  dg-NUC6i5SYK) SERVICE=k3s ;; # openclaw
  *) echo "This is meant for openclaw, worker-01 and worker-02 only."; exit 1 ;;
esac

DIR=/var/lib/rancher/k3s/agent/etc/kubelet.conf.d
CONF="$DIR/50-image-cleanup.conf"
if [ ! -f "$DIR/00-k3s-defaults.conf" ]; then
  echo "$DIR/00-k3s-defaults.conf is missing, so k3s may not read this folder. Nothing changed."
  exit 1
fi

# Healthy = the service is up, the kubelet answers and, on openclaw, the Kubernetes API is ready.
healthy() {
  systemctl is-active --quiet "$SERVICE" || return 1
  [ "$(curl -fsS -m 3 http://127.0.0.1:10248/healthz 2>/dev/null)" = "ok" ] || return 1
  if [ "$SERVICE" = k3s ]; then
    [ "$(k3s kubectl get --raw /readyz --request-timeout=5s 2>/dev/null)" = "ok" ] || return 1
  fi
}

# Waits up to 5 minutes.
wait_healthy() {
  for _ in $(seq 1 60); do
    sleep 5
    if healthy; then return 0; fi
  done
  return 1
}

if ! healthy; then
  echo "$SERVICE isn't healthy before the change. Nothing changed."
  exit 1
fi

if [ "$SERVICE" = k3s ]; then
  echo "Saving a cluster snapshot first..."
  k3s etcd-snapshot save --name before-image-cleanup
fi

BACKUP=""
if [ -f "$CONF" ]; then
  BACKUP=$(mktemp)
  cp "$CONF" "$BACKUP"
fi

echo "Disk before:"
df -h /

cat > "$CONF" <<'EOF'
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
imageGCHighThresholdPercent: 65
imageGCLowThresholdPercent: 55
imageMaximumGCAge: 168h
EOF
chmod 0600 "$CONF"

echo "Restarting $SERVICE..."
if systemctl restart "$SERVICE" && wait_healthy; then
  [ -z "$BACKUP" ] || rm -f "$BACKUP"
  echo "Done. The first cleanup starts within several minutes. Check progress with: df -h /"
else
  echo "$SERVICE didn't come back healthy. Undoing the change."
  if [ -n "$BACKUP" ]; then mv "$BACKUP" "$CONF"; else rm -f "$CONF"; fi
  systemctl restart "$SERVICE" || true
  if wait_healthy; then echo "Undone; $SERVICE is healthy again."; else
    echo "Still not healthy. Look at: journalctl -u $SERVICE -n 50"
  fi
  exit 1
fi
