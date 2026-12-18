# Disaster recovery: rebuilding the home lab from nothing

Written 2026-12-18 after the disaster-recovery audit. Keep a copy of this page with the recovery kit:
if the house is lost, this repo on GitHub is where you'll read it (phone or any computer).

## What survives what

| Copy | Where | Lost in a house fire or theft? | Holds |
|---|---|---|---|
| Live volumes (2–3 replicas) | the three nodes | yes | everything running |
| Longhorn backups, 14 nights | router `k8s-storage-folder` | yes | the 18 `critical-data` volumes |
| **Off-site copy** | Cloudflare R2 `home-lab-backups/home-lab`, rclone crypt | **no** | the router's backup store, plus 30 days of etcd snapshots |
| **Locked weekly copy** | R2 `vault/<date>/`, bucket lock 28 days | **no**, and it can't be deleted even with the cluster's R2 key | the backup store + etcd, every Sunday, up to 5 copies (4 weeks back) |
| **Recovery kit** (`home-lab-recovery-kit-<date>.7z`) | KeePassXC attachment, cloud drive, USB in the safe | **no** | every key and setting that isn't in git (below) |
| Code and manifests | GitHub | no | every app and platform manifest, sealed secrets |
| Photos, video, music | router drive 1 + `media-backup` on drive 2 | yes | the family media |
| **Media drive** | USB drive in the fireproof safe | no (see the note at the end) | copy of photo/video/music |

Data loss after a total loss (RPO): up to one day for databases (the 3:30 backup, then the 5:30 off-site
copy). Time to rebuild (RTO): about half a day for the platform, then 5–15 minutes per volume.

### What must be in hand before you start

1. **The recovery kit** and **its password** (KeePassXC entry "Home lab recovery kit").
2. **KeePassXC itself**: the `.kdbx` file must also be kept somewhere other than this PC and the router.
3. **The eBroker backup key** (`AGE-SECRET-KEY-1…`, KeePassXC + paper). The kit doesn't hold it, by design.
4. Logins: GitHub (daav817), Cloudflare (tunnel hostnames, R2), Google (admin@energiapower.llc), Resend.

What the kit holds (made by `scripts/export-recovery-kit.ps1`):

| File | What it's for |
|---|---|
| `sealed-secrets-keys.yaml` | every Sealed Secrets key: unlocks the `*.sealedsecret.yaml` files in git |
| `k3s-server.txt` | k3s server token, `config.yaml`, the `k3s.service` install flags, the k3s version. **An etcd snapshot can't be restored without this token** (tested: "bootstrap data already found and encrypted with different token") |
| `offsite-backup.yaml` | R2 keys + the rclone crypt password and salt: without them the R2 copy is unreadable |
| `cifs-secret.yaml` | router login for the Longhorn backup target |
| `cloudflare-tunnel.yaml` | cloudflared tunnel token |
| `hand-made-secrets.json` | the ~40 secrets made by hand: app keys (Energia, Petros, Investco, GodsEye, pdf-edit, energia-website), Argo CD repo logins, GHCR pull secrets, Alertmanager SMTP, Grafana admin |
| `cluster-config/` | settings that exist only in the cluster: Argo CD Applications, Helm values and chart versions, MetalLB pool, Calico Installation, StorageClasses, Longhorn settings |

## Scenario 1: one node dies

Nothing to restore. Volumes have 2–3 replicas and Longhorn rebuilds them on the remaining nodes
(`longhorn-single` volumes, Frigate recordings only, are lost with their node, by design). Reinstall
the node with the same name and IP, join it with the token from `k3s-server.txt`
(`K3S_URL=https://192.168.1.100:6443`), and Longhorn uses it again.

## Scenario 2: the control plane (openclaw) dies, workers are fine

The workers still hold the volume data; only the cluster's state (etcd) is gone.

1. Reinstall Ubuntu 24.04 on the replacement, IP 192.168.1.100, then install k3s with the **same version and
   flags** as in `k3s-server.txt` (`--node-name=openclaw`, no bundled Traefik/ServiceLB, Calico CNI) and the
   **same token**.
2. Stop k3s, copy the newest etcd snapshot from R2 (see "Getting files from R2" below), and restore:
   `sudo k3s server --cluster-reset --cluster-reset-restore-path=<snapshot.zip> --token <token>`.
   When it says "restart without --cluster-reset", start the service normally: `sudo systemctl start k3s`.
3. Everything returns as it was at the snapshot (twice a day: 00:00 and 12:00 ET). The workers rejoin by themselves.

`scripts/rehearse-rebuild.ps1` performs this restore against a throwaway k3s in Docker.

## Scenario 3: everything is gone (nodes and router)

Build fresh and let GitOps put the apps back; restore data from R2. The etcd snapshot is only a
reference here, because the old cluster's volumes no longer exist on any disk.

### 1. Hardware and k3s

- Three machines, Ubuntu 24.04, IPs .100 (control plane `openclaw`), .101, .102 (MetalLB uses .240–.250,
  so keep DHCP at .2–.239). Swap off.
- Install k3s on the control plane with the flags in `k3s-server.txt` (same version; a new token is fine on
  a fresh cluster, but reusing the old one keeps old snapshots restorable). Join the workers.
- Calico: Tigera operator v1.40.2 (Calico v3.31.2), then the Installation from `cluster-config/calico-installation.yaml`
  (pod CIDR 10.42.0.0/16, VXLANCrossSubnet).
- MetalLB v0.14.8, then `cluster-config/metallb.yaml` (pool `lan-pool`, 192.168.1.240–250). The apps keep their
  fixed IPs (Traefik .243, energia .241, website .242, petros .240, godseye .244), so Cloudflare needs no change.

### 2. Keys first

```powershell
kubectl apply -f sealed-secrets-keys.yaml      # BEFORE the Sealed Secrets controller starts
```

Then install Sealed Secrets (`kubectl apply -f platform/sealed-secrets/argocd-application.yaml` once Argo CD
exists), or by Helm (chart in that file). It picks up the old keys, so every sealed secret in git unlocks.

### 3. Storage and the backup store

1. Longhorn 1.11.1 by Helm with `platform/longhorn/values.yaml`.
2. A new place for the backup store: a new router or NAS share (SMB 2+, like `k8s-storage-folder`), or any
   NFS/SMB share on the LAN.
3. Copy the backup store back from R2 into that share (about 2.4 GiB, minutes; see "Getting files from R2").
4. Point Longhorn at it: `platform/longhorn-backup/manifests/backup-target.yaml` (change the address if it's
   not `cifs://192.168.1.1/k8s-storage-folder`) and `cifs-secret.yaml` from the kit for the login.
   Longhorn lists every backed-up volume under Backup.

### 4. Argo CD, then secrets

1. Argo CD v3.3.8 in `argocd` (server-side apply of the upstream `install.yaml`), Argo CD Image Updater v1.1.1.
2. Create the namespaces, then the hand-made secrets:
   ```powershell
   (Get-Content hand-made-secrets.json | ConvertFrom-Json).items.metadata.namespace | Sort-Object -Unique |
     ForEach-Object { kubectl create namespace $_ }
   kubectl apply -f hand-made-secrets.json
   ```
   This includes the Argo CD repo logins, so Argo CD can read the private repos.

### 5. Restore data before the apps start

For each volume under Longhorn > Backup (the 18 `critical-data` volumes): **Restore Latest Backup**, tick
**Use Previous Name**, then on the restored volume **Create PV/PVC** with **Use Previous PVC** (same
namespace and name). The apps then find their old PVCs instead of making empty ones.
Do this before step 6, or a StatefulSet makes an empty volume first (delete it and redo the restore).

Special cases:
- **eBroker**: its raw database volume isn't backed up; restore from the encrypted dump. After
  `ebroker-backups` is restored, use `ebroker-ai/scripts/ops/backup-drill.mjs --from <folder>` with the age
  key (from KeePassXC), or `age -d -i key.txt ebroker-<time>.dump.age | pg_restore`, and the documents archive
  back into SeaweedFS.
- **Petros**: the database lives in Supabase (hosted); `default/petros-backups` holds the nightly export if
  Supabase is the thing that's gone.
- **Investco**: `investco-postgres-pvc` is restored as a volume; its own dumps volume isn't needed.

### 6. Apps

```powershell
kubectl apply -f cluster-config/argocd-applications.yaml
```
(or apply each repo's `argocd-application.yaml`). Install the Helm-only platform pieces with the values in
`cluster-config/helm-*.yaml` (the first line of each names the chart version): Traefik, kube-prometheus-stack,
Loki, Promtail; the repo copies are in `platform/traefik`, `platform/loki`.
cloudflared comes back with its token, and the public hostnames resume.

### 7. Check

- Hub > Manage > Backups shows every volume; click **Back up now** once.
- Run `scripts/restore-test.ps1` and `scripts/restore-test-energia.ps1`.
- Next morning: the 3:30 backup and 5:30 off-site emails are quiet; run `scripts/export-recovery-kit.ps1`
  again (the new cluster has new keys).

## Getting files from R2 without the cluster

From any PC with Docker, using `offsite-backup.yaml` from the kit (decode its base64 values first):

```sh
docker run --rm -it -v "$PWD/restore:/data" \
  -e RCLONE_CONFIG_R2_TYPE=s3 -e RCLONE_CONFIG_R2_PROVIDER=Cloudflare -e RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true \
  -e RCLONE_CONFIG_R2_ENDPOINT=<R2_ENDPOINT> -e RCLONE_CONFIG_R2_ACCESS_KEY_ID=<id> -e RCLONE_CONFIG_R2_SECRET_ACCESS_KEY=<secret> \
  -e RCLONE_CONFIG_OFFSITE_TYPE=crypt -e RCLONE_CONFIG_OFFSITE_REMOTE=r2:home-lab-backups/home-lab \
  -e RCLONE_CONFIG_OFFSITE_FILENAME_ENCRYPTION=standard -e RCLONE_CONFIG_OFFSITE_DIRECTORY_NAME_ENCRYPTION=true \
  --entrypoint sh rclone/rclone:1.69.1 -c '
    export RCLONE_CONFIG_OFFSITE_PASSWORD=$(rclone obscure "<CRYPT_PASSWORD>") RCLONE_CONFIG_OFFSITE_PASSWORD2=$(rclone obscure "<CRYPT_SALT>")
    rclone lsf offsite:                        # longhorn/  longhorn-replaced/  etcd/  vault/
    # If longhorn/ was wiped or encrypted by an attacker, use the newest clean locked copy instead:
    #   rclone lsf offsite:vault   then   rclone copy offsite:vault/<date>/longhorn /data/k8s-storage-folder
    rclone copy offsite:longhorn /data/k8s-storage-folder --progress   # the whole Longhorn backup store
    rclone copy offsite:etcd /data/etcd --max-age 48h                  # recent etcd snapshots'
```

Then copy `restore/k8s-storage-folder` onto the new share. `scripts/rehearse-rebuild.ps1` contains a
working, scripted version of the etcd download.

## Keeping this working

| When | What | How |
|---|---|---|
| "RecoveryKitOutOfDate" email (about monthly, when Sealed Secrets rotates its key) | new kit | `scripts/export-recovery-kit.ps1`, replace the stored copies |
| "RecoveryKitOld" email (90 days), or after adding a hand-made secret | new kit + rehearsal | `scripts/export-recovery-kit.ps1`, then `scripts/rehearse-rebuild.ps1 -Kit <file>` |
| Every 3 months | off-site restore test | `kubectl apply -f scripts/offsite-restore-test.yaml` (ends `RESTORE-TEST-PASSED`) |
| Every 3 months | bucket lock test | `kubectl apply -f scripts/vault-lock-test.yaml` (ends `LOCK-TEST-PASSED`) |
| Every 3 months | database restore tests | `scripts/restore-test.ps1`, `scripts/restore-test-energia.ps1`, eBroker `backup-drill.mjs` |
| Monthly, or after a big photo import | media drive | `scripts/copy-media-to-drive.ps1`, back in the safe |
| Daily, automatic | backups, off-site copy | emails only on failure: LonghornBackupFailed/Overdue, OffsiteBackupOverdue |

Note on the safe: most fireproof safes are rated for paper (they keep the inside below about 177 °C). Hard
drives and USB drives need a **data/media-rated** safe (below about 52 °C), or the drive in a sealed
bag inside a media-rated box. An SSD tolerates heat better than a spinning drive.
