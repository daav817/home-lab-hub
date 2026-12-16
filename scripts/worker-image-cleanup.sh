#!/usr/bin/env bash
# Makes a worker delete old, unused container images much sooner.
#
# By default Kubernetes keeps every old image until the disk is 85% full, but Longhorn stops
# placing new volume copies once about 75% is used. This setting:
# - starts a cleanup when the disk is over 65% full and stops it at 55% (oldest unused first)
# - also deletes any image that hasn't been used for 7 days (counted from the last k3s restart)
# Images used by a container are never deleted. A deleted image is downloaded again if needed.
#
# It restarts the k3s agent. Running apps keep running, but the node can show "Not ready"
# briefly, so do one worker at a time. If the agent doesn't come back, the change is undone.
#
# Run on worker-01, then on worker-02:  sudo bash worker-image-cleanup.sh
# To undo: delete the file named in CONF below, then: sudo systemctl restart k3s-agent
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then echo "Run this with sudo."; exit 1; fi
case "$(hostname)" in
  worker-01 | worker-02) ;;
  *) echo "This is meant for worker-01 and worker-02 only."; exit 1 ;;
esac

DIR=/var/lib/rancher/k3s/agent/etc/kubelet.conf.d
CONF="$DIR/50-image-cleanup.conf"
if [ ! -f "$DIR/00-k3s-defaults.conf" ]; then
  echo "$DIR/00-k3s-defaults.conf is missing, so k3s may not read this folder. Nothing changed."
  exit 1
fi

# Healthy = the service is up and the kubelet answers, for up to 2 minutes.
wait_healthy() {
  for _ in $(seq 1 24); do
    sleep 5
    if systemctl is-active --quiet k3s-agent &&
      [ "$(curl -fsS -m 3 http://127.0.0.1:10248/healthz 2>/dev/null)" = "ok" ]; then
      return 0
    fi
  done
  return 1
}

if [ "$(curl -fsS -m 3 http://127.0.0.1:10248/healthz 2>/dev/null)" != "ok" ]; then
  echo "The kubelet isn't healthy before the change. Nothing changed."
  exit 1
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

echo "Restarting the k3s agent..."
if systemctl restart k3s-agent && wait_healthy; then
  [ -z "$BACKUP" ] || rm -f "$BACKUP"
  echo "Done. The first cleanup starts within several minutes. Check progress with: df -h /"
else
  echo "The agent didn't come back healthy. Undoing the change."
  if [ -n "$BACKUP" ]; then mv "$BACKUP" "$CONF"; else rm -f "$CONF"; fi
  systemctl restart k3s-agent || true
  if wait_healthy; then echo "Undone; the agent is healthy again."; else
    echo "Still not healthy. Look at: journalctl -u k3s-agent -n 50"
  fi
  exit 1
fi
