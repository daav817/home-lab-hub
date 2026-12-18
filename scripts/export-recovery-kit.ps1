# Disaster-recovery kit: everything needed to rebuild the cluster from the R2 off-site copy if
# every node AND the router are gone. It packs these into one password-protected 7z file:
#
#   sealed-secrets-keys.yaml  every Sealed Secrets key (unlocks the *.sealedsecret.yaml files in git)
#   k3s-server.txt            k3s server token + config (an etcd snapshot can't be restored without the token)
#   offsite-backup.yaml       R2 keys + the rclone crypt password and salt (unlocks the R2 copy)
#   cifs-secret.yaml          router login Longhorn uses for its backup target
#   cloudflare-tunnel.yaml    Cloudflare Tunnel token (public hostnames come back with it)
#   hand-made-secrets.json    every secret made by hand with kubectl (app keys, repo logins, pull secrets)
#   cluster-config/           Argo CD apps, Helm values, MetalLB/Calico/Longhorn settings (not in git)
#   README.txt                what each file is for, and where the rebuild steps are
#
# NOT included, keep it separately: the eBroker backup key (AGE-SECRET-KEY-1...), which never
# touches the cluster. It belongs in KeePassXC plus paper (ebroker-ai/docs/plans/BACKUP_ENCRYPTION.md).
#
# Run it again whenever the "RecoveryKitOutOfDate" alert email arrives (Sealed Secrets makes a new
# key every 30 days, and the kit must hold it). Nothing secret is printed on screen.
#
# Run from the repo root:  powershell -ExecutionPolicy Bypass -File scripts\export-recovery-kit.ps1
# You'll be asked for: a kit password you choose (twice; paste works, each character shows as *),
# then your sudo password on openclaw. The kit password can't contain a double quote (") or end with a
# backslash (\): 7-Zip would store something different from what you'd type later.
# Store the kit password in KeePassXC, and the kit file in at least two places away from the router.

param(
  [string]$OutDir = [Environment]::GetFolderPath("MyDocuments"),
  [string]$ControlPlane = "openclaw"
)
$ErrorActionPreference = "Stop"

$sevenZip = "C:\Program Files\7-Zip\7z.exe"
if (-not (Test-Path $sevenZip)) { throw "7-Zip not found at $sevenZip. Nothing was saved." }

$date = Get-Date -Format "yyyy-MM-dd"
$kit = Join-Path $OutDir "home-lab-recovery-kit-$date.7z"
$work = Join-Path $env:TEMP ("rk-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $work | Out-Null

function Read-KitPassword {
  # PowerShell asks, not 7-Zip: 7-Zip's own prompt shows nothing, asks twice and often drops a paste.
  for ($try = 1; $try -le 3; $try++) {
    $a = Read-Host "  Kit password (paste is fine)" -AsSecureString
    $b = Read-Host "  Same kit password again" -AsSecureString
    $p1 = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($a))
    $p2 = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($b))
    $p1 = $p1.Trim(); $p2 = $p2.Trim()   # a pasted line break or space at the ends isn't part of it
    if ($p1 -ne $p2) { Write-Host "  The two didn't match. Try again." -ForegroundColor Yellow; continue }
    if ($p1.Length -lt 16) { Write-Host "  At least 16 characters, please (yours had $($p1.Length))." -ForegroundColor Yellow; continue }
    if ($p1.Contains('"') -or $p1.EndsWith('\')) {
      Write-Host '  No double quote (") and no backslash (\) at the end, please: generate another one.' -ForegroundColor Yellow; continue
    }
    Write-Host "  OK ($($p1.Length) characters)."
    return $p1
  }
  throw "No kit password set. Nothing was read or saved."
}

function Save-Secret($namespace, $name, $file) {
  $yaml = kubectl get secret $name -n $namespace -o yaml
  if ($LASTEXITCODE -ne 0 -or -not $yaml) { throw "Couldn't read secret $namespace/$name. Nothing was saved." }
  Set-Content -Path (Join-Path $work $file) -Value $yaml -Encoding utf8
  Write-Host "  got $namespace/$name"
}

try {
  Write-Host "Choose the kit password first, and save it in KeePassXC as 'Home lab recovery kit'."
  $kitPassword = Read-KitPassword

  Write-Host "1/4 Reading keys from the cluster"
  $keys = kubectl get secret -n kube-system -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml
  if ($LASTEXITCODE -ne 0) { throw "Couldn't read the Sealed Secrets keys. Nothing was saved." }
  $keyCount = ([regex]::Matches(($keys -join "`n"), "(?m)^- apiVersion: v1")).Count
  if ($keyCount -lt 1) { throw "No Sealed Secrets keys found. Nothing was saved." }
  Set-Content -Path (Join-Path $work "sealed-secrets-keys.yaml") -Value $keys -Encoding utf8
  Write-Host "  got $keyCount Sealed Secrets key(s)"
  Save-Secret "longhorn-system" "offsite-backup" "offsite-backup.yaml"
  Save-Secret "longhorn-system" "cifs-secret" "cifs-secret.yaml"
  Save-Secret "default" "cloudflare-tunnel-token" "cloudflare-tunnel.yaml"

  # Secrets made by hand (kubectl create secret): app passwords and API keys, Argo CD repo logins,
  # GHCR pull secrets, SMTP. They're in neither git nor a Helm chart, so without this file the only
  # copy is inside the etcd snapshots. Skips Helm/Argo/controller-made secrets and certificates that
  # are recreated on install.
  $all = (kubectl get secrets -A -o json | ConvertFrom-Json).items
  if ($LASTEXITCODE -ne 0) { throw "Couldn't list secrets. Nothing was saved." }
  $skipTypes = "kubernetes.io/service-account-token", "helm.sh/release.v1", "bootstrap.kubernetes.io/token", "kubernetes.io/tls"
  $hand = @($all | Where-Object {
    $m = $_.metadata
    ($skipTypes -notcontains $_.type) -and (-not $m.ownerReferences) -and
    (-not ($m.labels -and $m.labels.'app.kubernetes.io/managed-by')) -and
    (-not ($m.annotations -and ($m.annotations.'argocd.argoproj.io/tracking-id' -or $m.annotations.'meta.helm.sh/release-name'))) -and
    ($m.name -notin "argocd-redis", "argocd-initial-admin-secret", "kube-prometheus-stack-admission", "metallb-webhook-cert")
  } | ForEach-Object {
    [ordered]@{ apiVersion = "v1"; kind = "Secret"; type = $_.type; data = $_.data
      metadata = [ordered]@{ name = $_.metadata.name; namespace = $_.metadata.namespace; labels = $_.metadata.labels } }
  })
  if ($hand.Count -lt 10) { throw "Only $($hand.Count) hand-made secrets found (expected about 40). Nothing was saved." }
  ([ordered]@{ apiVersion = "v1"; kind = "List"; items = $hand } | ConvertTo-Json -Depth 10) |
    Set-Content -Path (Join-Path $work "hand-made-secrets.json") -Encoding utf8
  Write-Host "  got $($hand.Count) hand-made secrets (app keys, repo logins, pull secrets, SMTP)"
  $all = $null; $hand = $null

  # Cluster settings that live only in the cluster, not in git: Argo CD Applications, Helm release
  # settings, MetalLB and Calico config, StorageClasses, Longhorn settings. Not secret, but needed to
  # rebuild the platform the same way.
  $cfg = Join-Path $work "cluster-config"
  New-Item -ItemType Directory -Path $cfg | Out-Null
  $kinds = [ordered]@{
    "argocd-applications" = @("applications.argoproj.io", "-n", "argocd")
    "argocd-projects"     = @("appprojects.argoproj.io", "-n", "argocd")
    "metallb"             = @("ipaddresspools.metallb.io,l2advertisements.metallb.io", "-A")
    "calico-installation" = @("installations.operator.tigera.io")
    "storageclasses"      = @("storageclasses")
    "longhorn-settings"   = @("settings.longhorn.io", "-n", "longhorn-system")
  }
  foreach ($k in $kinds.Keys) {
    $args2 = $kinds[$k]
    kubectl get @args2 -o yaml | Set-Content -Path (Join-Path $cfg "$k.yaml") -Encoding utf8
    if ($LASTEXITCODE -ne 0) { throw "Couldn't read $k. Nothing was saved." }
  }
  $releases = helm list -A -o json | ConvertFrom-Json
  foreach ($r in $releases) {
    $v = helm get values $r.name -n $r.namespace -o yaml
    @("# helm release $($r.name), namespace $($r.namespace), chart $($r.chart), app $($r.app_version)") + $v |
      Set-Content -Path (Join-Path $cfg "helm-$($r.name).yaml") -Encoding utf8
  }
  Write-Host "  got cluster settings ($($releases.Count) Helm releases, Argo CD apps, MetalLB, Calico, Longhorn)"

  Write-Host "2/4 Reading the k3s server token from $ControlPlane (needs your sudo password there)"
  $sudo = Read-Host "  sudo password for $ControlPlane" -AsSecureString
  $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sudo))
  $remote = "sudo -S -p '' sh -c 'cat /var/lib/rancher/k3s/server/token; echo; echo == /etc/rancher/k3s/config.yaml; cat /etc/rancher/k3s/config.yaml 2>/dev/null; echo; echo == k3s.service; cat /etc/systemd/system/k3s.service; echo; echo == k3s version; k3s --version'"
  $server = $plain | ssh -o BatchMode=yes $ControlPlane $remote
  $plain = $null
  if ($LASTEXITCODE -ne 0 -or -not ($server -match "^K10")) { throw "Couldn't read the k3s token (wrong sudo password?). Nothing was saved." }
  Set-Content -Path (Join-Path $work "k3s-server.txt") -Value $server -Encoding utf8
  Write-Host "  got the k3s token and server settings"

  @"
Home lab recovery kit, made $date by scripts/export-recovery-kit.ps1 (home-lab-hub repo).

Rebuild steps: docs/disaster-recovery.md in the home-lab-hub repo (GitHub, daav817/home-lab-hub).

sealed-secrets-keys.yaml  kubectl apply -f it in kube-system BEFORE Argo CD syncs, then restart the
                          sealed-secrets controller. Unlocks every *.sealedsecret.yaml in git.
                          Offline: kubeseal --recovery-unseal --recovery-private-key <key.pem> < x.sealedsecret.yaml
k3s-server.txt            The token: install the new control plane with this exact token
                          (--token), or the etcd snapshot restore is refused.
offsite-backup.yaml       R2_* = Cloudflare R2 access; CRYPT_PASSWORD / CRYPT_SALT = the rclone crypt
                          password and salt (base64 here: decode them first). Without these, the R2 copy can't be read.
cifs-secret.yaml          Router login for the Longhorn backup target (k8s-storage-folder).
cloudflare-tunnel.yaml    Token for cloudflared; the public hostnames are set in the Cloudflare dashboard.
cluster-config/           Settings that live only in the cluster: Argo CD Applications and projects, Helm
                          values per release (helm-<name>.yaml, first line = chart version), MetalLB pool,
                          Calico Installation, StorageClasses, Longhorn settings.
hand-made-secrets.json    Every secret made by hand with kubectl (app passwords and API keys, Argo CD repo
                          logins, GHCR pull secrets, SMTP). After the namespaces exist:
                          kubectl apply -f hand-made-secrets.json   (namespaces first: they aren't in it)

Not in this kit: the eBroker backup key (AGE-SECRET-KEY-1...) lives in KeePassXC + paper.
"@ | Set-Content -Path (Join-Path $work "README.txt") -Encoding utf8

  Write-Host "3/4 Packing the kit with your kit password"
  if (Test-Path $kit) { Remove-Item -Force $kit }   # 7-Zip would add to an old file instead of replacing it
  & $sevenZip a -t7z -mhe=on -mx=9 "-p$kitPassword" $kit "$work\*" | Out-Null
  if ($LASTEXITCODE -ne 0) { Remove-Item -Force $kit -ErrorAction SilentlyContinue; throw "7-Zip failed. No kit was made." }
  & $sevenZip t "-p$kitPassword" $kit | Out-Null
  $opens = ($LASTEXITCODE -eq 0)
  # A wrong password must fail. 7-Zip reports that on stderr, which Windows PowerShell would turn into
  # a script-stopping error under "Stop", so relax it for this one call.
  $ErrorActionPreference = "Continue"
  & $sevenZip t "-pnot-the-kit-password" $kit 2>&1 | Out-Null
  $locked = ($LASTEXITCODE -ne 0)
  $ErrorActionPreference = "Stop"
  $kitPassword = $null
  if (-not ($opens -and $locked)) { Remove-Item -Force $kit -ErrorAction SilentlyContinue; throw "The kit didn't check out (opens with your password: $opens, refuses a wrong one: $locked). Removed it; run again." }
  Write-Host "  Checked: it opens with your password and refuses a wrong one."

  Write-Host "4/4 Recording the export date (for the RecoveryKitOutOfDate alert)"
  kubectl delete configmap recovery-kit-exported -n kube-system --ignore-not-found | Out-Null
  # Whole arguments in quotes: unquoted, PowerShell splits --from-literal=exportedAt=(Get-Date) in two.
  $exportedAt = Get-Date -Format o
  kubectl create configmap recovery-kit-exported -n kube-system `
    "--from-literal=exportedAt=$exportedAt" "--from-literal=sealingKeys=$keyCount" | Out-Null
  if ($LASTEXITCODE -ne 0) { Write-Host "  The kit is fine, but recording the date failed: the alert will keep firing. Tell Claude." -ForegroundColor Yellow }

  Write-Host ""
  Write-Host "Kit saved: $kit" -ForegroundColor Green
  Write-Host "Now put copies in at least two places away from the router, for example:" -ForegroundColor Yellow
  Write-Host "  - attached to the 'Home lab recovery kit' entry in KeePassXC (and that .kdbx backed up off this PC)"
  Write-Host "  - Google Drive or another cloud drive (the file is encrypted)"
  Write-Host "  - the USB drive in the fireproof safe"
  Write-Host "Then delete older kits; this one replaces them."
}
finally {
  if (Test-Path $work) {
    Get-ChildItem $work -File | ForEach-Object {
      $len = $_.Length; [IO.File]::WriteAllBytes($_.FullName, (New-Object byte[] $len))
    }
    Remove-Item -Recurse -Force $work
  }
}
