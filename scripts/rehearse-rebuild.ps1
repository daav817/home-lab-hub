# Full-rebuild rehearsal: proves that the recovery kit plus the R2 off-site copy are enough to bring
# the cluster back after every node AND the router are gone. It never uses the cluster or the router:
#
#   1. opens the recovery kit (scripts/export-recovery-kit.ps1)
#   2. unlocks secrets from git with the kit's Sealed Secrets keys, offline (kubeseal --recovery-unseal)
#   3. downloads the newest etcd snapshot from R2 over the internet and decrypts it
#   4. restores it into a throwaway k3s in Docker on this PC, with the kit's token, and checks that
#      the cluster's namespaces, Argo CD apps, Longhorn backup records and Sealed Secrets keys are back
#   5. deletes the throwaway k3s and every unpacked file
#
# The throwaway k3s runs with no agent, so nothing from the real cluster starts (no second tunnel
# connection, no Argo CD syncs, no backup jobs). Takes about 5-10 minutes. Needs Docker Desktop.
#
# Run from the repo root:
#   powershell -ExecutionPolicy Bypass -File scripts\rehearse-rebuild.ps1
# (uses the newest home-lab-recovery-kit-*.7z in Documents; -Kit <path> picks another one)
#
# -TestSnapshot/-TestToken skip the kit and R2 (used to test this script's restore steps).

param(
  [string]$Kit,
  [string]$TestSnapshot,
  [string]$TestToken
)
# Continue, not Stop: Windows PowerShell turns docker's and k3s's normal stderr output into errors.
# Every step checks its exit code and throws on failure instead.
$ErrorActionPreference = "Continue"

$sevenZip = "C:\Program Files\7-Zip\7z.exe"
$kubeseal = Join-Path $PSScriptRoot "..\.tools\kubeseal.exe"
$rcloneImage = "rclone/rclone:1.69.1"
$name = "rebuild-rehearsal"
$work = Join-Path $env:TEMP ("rr-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $work | Out-Null
New-Item -ItemType Directory -Path "$work\snap" | Out-Null
$results = [ordered]@{}
$passed = $false; $failed = @()

function Get-SecretData($file) {
  # The data: block of a "kubectl get secret -o yaml" file, base64-decoded.
  $data = @{}; $inData = $false
  foreach ($line in Get-Content $file) {
    if ($line -match '^data:') { $inData = $true; continue }
    if ($inData -and $line -match '^\s{2}([A-Za-z0-9_.-]+):\s+(\S+)\s*$') {
      $data[$Matches[1]] = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[2])); continue
    }
    if ($inData -and $line -match '^\S') { $inData = $false }
  }
  return $data
}

function Remove-Rehearsal {
  docker rm -f $name 2>$null | Out-Null
  docker volume rm "$name-data" 2>$null | Out-Null
}

try {
  docker info --format "{{.ServerVersion}}" | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Docker isn't running. Start Docker Desktop and run again." }
  Remove-Rehearsal

  if ($TestSnapshot) {
    $snapName = "snapshot" + [IO.Path]::GetExtension($TestSnapshot)
    Copy-Item $TestSnapshot "$work\snap\$snapName"
    Set-Content -Path "$work\token.env" -Value "K3S_TOKEN=$TestToken" -Encoding ascii
    $k3sVersion = "v1.34.6+k3s1"
  }
  else {
    $snapName = "snapshot.zip"
    # Command Prompt passes "$HOME" through literally; expand it here so either window works.
    if ($Kit) { $Kit = $Kit -replace '^\$HOME', $HOME -replace '^%USERPROFILE%', $HOME }
    if ($Kit -and -not [IO.File]::Exists($Kit)) {
      Write-Host "  No file at: $Kit - looking in Documents instead" -ForegroundColor Yellow
      $Kit = $null
    }
    if (-not $Kit) {
      # No -Kit (or a wrong one): use the newest kit in Documents, then in the user folder.
      $Kit = Get-ChildItem ([Environment]::GetFolderPath("MyDocuments")) -Filter "home-lab-recovery-kit-*.7z" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName
      if (-not $Kit) {
        $Kit = Get-ChildItem (Join-Path $env:SystemDrive "Users\$env:USERNAME") -Recurse -Depth 3 -Filter "home-lab-recovery-kit-*.7z" -ErrorAction SilentlyContinue |
          Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName
      }
    }
    if (-not $Kit -or -not (Test-Path $Kit)) { throw "No kit found. Ran as $(whoami) on $env:COMPUTERNAME; looked in $([Environment]::GetFolderPath('MyDocuments')) and C:\Users\$env:USERNAME. Give the kit file: -Kit <path to home-lab-recovery-kit-*.7z>" }
    Write-Host "  Kit: $Kit"

    Write-Host "1/5 Opening the kit"
    $sec = Read-Host "  Kit password (paste is fine)" -AsSecureString
    $kitPassword = ([Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))).Trim()
    & $sevenZip x "-p$kitPassword" -o"$work\kit" $Kit | Out-Null
    $kitPassword = $null
    if ($LASTEXITCODE -ne 0) { throw "The kit didn't open." }
    foreach ($f in "sealed-secrets-keys.yaml", "k3s-server.txt", "offsite-backup.yaml", "cifs-secret.yaml", "cloudflare-tunnel.yaml", "hand-made-secrets.json") {
      if (-not (Test-Path "$work\kit\$f")) { throw "The kit is missing $f." }
    }
    $results["kit has all 6 files"] = "yes"
    $server = Get-Content "$work\kit\k3s-server.txt"
    $token = ($server | Where-Object { $_ -match '^K10' } | Select-Object -First 1)
    if (-not $token) { throw "No k3s token in the kit." }
    # Through an env file: a restore needs --token itself (--token-file is refused), and this keeps it off the command line.
    Set-Content -Path "$work\token.env" -Value "K3S_TOKEN=$token" -Encoding ascii
    $token = $null
    $k3sVersion = (($server | Where-Object { $_ -match '^k3s version (\S+)' } | Select-Object -First 1) -replace '^k3s version (\S+).*', '$1')
    if (-not $k3sVersion) { $k3sVersion = "v1.34.6+k3s1" }

    Write-Host "2/5 Unlocking secrets from git with the kit's keys, offline"
    $sealed = Get-ChildItem -Recurse -Path (Join-Path $PSScriptRoot "..\platform") -Filter "*.sealedsecret.yaml"
    $ok = 0; $failed = @()
    foreach ($s in $sealed) {
      $out = Get-Content $s.FullName -Raw | & $kubeseal --recovery-unseal --recovery-private-key "$work\kit\sealed-secrets-keys.yaml" 2>$null
      if ($LASTEXITCODE -eq 0 -and ($out -join "`n") -match '"data"|^data:') { $ok++ } else { $failed += $s.Name }
      $out = $null
    }
    $results["sealed secrets in git unlocked"] = "$ok of $($sealed.Count)"
    if ($failed) { $results["could NOT unlock"] = ($failed -join ", ") }

    Write-Host "3/5 Downloading the newest etcd snapshot from R2 (over the internet, decrypted on this PC)"
    $r2 = Get-SecretData "$work\kit\offsite-backup.yaml"
    @(
      "RCLONE_CONFIG_R2_TYPE=s3", "RCLONE_CONFIG_R2_PROVIDER=Cloudflare", "RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true",
      "RCLONE_CONFIG_R2_ENDPOINT=$($r2.R2_ENDPOINT)", "RCLONE_CONFIG_R2_ACCESS_KEY_ID=$($r2.R2_ACCESS_KEY_ID)",
      "RCLONE_CONFIG_R2_SECRET_ACCESS_KEY=$($r2.R2_SECRET_ACCESS_KEY)",
      "RCLONE_CONFIG_OFFSITE_TYPE=crypt", "RCLONE_CONFIG_OFFSITE_FILENAME_ENCRYPTION=standard",
      "RCLONE_CONFIG_OFFSITE_DIRECTORY_NAME_ENCRYPTION=true",
      "RCLONE_CONFIG_OFFSITE_REMOTE=r2:$($r2.R2_BUCKET)/home-lab",
      "CRYPT_PASSWORD=$($r2.CRYPT_PASSWORD)", "CRYPT_SALT=$($r2.CRYPT_SALT)"
    ) | Set-Content -Path "$work\kit\rclone.env" -Encoding ascii
    $r2 = $null
    # A script file, not "sh -c <text>": Windows PowerShell 5.1 strips the double quotes from arguments to programs.
    $fetch = @(
      'set -e',
      'export RCLONE_CONFIG_OFFSITE_PASSWORD="$(rclone obscure "$CRYPT_PASSWORD")" RCLONE_CONFIG_OFFSITE_PASSWORD2="$(rclone obscure "$CRYPT_SALT")"',
      'unset CRYPT_PASSWORD CRYPT_SALT',
      'n=$(rclone lsf offsite:etcd --files-only --format tp | sort | tail -1 | cut -d";" -f2)',
      '[ -n "$n" ] || { echo "no etcd snapshot in R2" >&2; exit 1; }',
      'echo "$n"',
      'rclone copyto "offsite:etcd/$n" /snap/snapshot.zip',
      'echo "longhorn files off-site: $(rclone lsf -R --files-only offsite:longhorn | wc -l)"'
    ) -join "`n"
    New-Item -ItemType Directory -Path "$work\sh" | Out-Null
    [IO.File]::WriteAllText("$work\sh\fetch.sh", $fetch + "`n")
    $got = docker run --rm --env-file "$work\kit\rclone.env" -v "${work}\snap:/snap" -v "${work}\sh:/sh:ro" --entrypoint sh $rcloneImage /sh/fetch.sh
    if ($LASTEXITCODE -ne 0) { throw "Couldn't download the etcd snapshot from R2." }
    $results["etcd snapshot from R2"] = $got[0]
    $results["Longhorn backup files in R2"] = ($got[1] -replace '.*: ', '')
  }

  Write-Host "4/5 Restoring it into a throwaway k3s $k3sVersion in Docker"
  $image = "rancher/k3s:" + ($k3sVersion -replace '\+', '-')
  $common = @("--privileged", "--env-file", "$work\token.env", "-v", "$name-data:/var/lib/rancher/k3s", "-v", "${work}\snap:/snap:ro",
              # k3s opens a zipped snapshot under its own snapshot folder (server/db/snapshots + the path given), so mount it there too, writable: it unzips next to the zip.
              "-v", "${work}\snap:/var/lib/rancher/k3s/server/db/snapshots/snap", $image, "server",
              "--disable-agent", "--disable", "traefik,servicelb,metrics-server,local-storage")
  docker run --name "$name" @common "--cluster-reset" "--cluster-reset-restore-path=/snap/$snapName" 2>&1 |
    Select-String -Pattern "restart without --cluster-reset|Managed etcd cluster membership has been reset|fatal|level=fatal|bootstrap data" |
    ForEach-Object { Write-Host "   $($_.Line.Substring(0, [Math]::Min(200, $_.Line.Length)))" }
  $reset = docker logs $name 2>&1 | Out-String
  docker rm -f $name | Out-Null
  if ($reset -notmatch "restart without --cluster-reset") { throw "The snapshot restore did not finish (see the lines above)." }
  $results["etcd restore with the kit's token"] = "passed"

  docker run -d --name "$name" @common | Out-Null
  $ready = $false
  for ($i = 0; $i -lt 60; $i++) {
    Start-Sleep -Seconds 5
    docker exec $name kubectl get --raw /readyz 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) { $ready = $true; break }
  }
  if (-not $ready) { throw "The restored cluster's API didn't come up in 5 minutes." }

  function Get-Count { $n = docker exec $name kubectl @args --no-headers 2>$null; if ($LASTEXITCODE -ne 0) { return "error" }; return @($n | Where-Object { $_ }).Count }
  $results["namespaces"] = Get-Count get namespaces
  $results["Argo CD applications"] = Get-Count get applications.argoproj.io -n argocd
  $results["Longhorn backup records"] = Get-Count get backups.longhorn.io -n longhorn-system
  $results["Sealed Secrets keys"] = Get-Count get secret -n kube-system -l sealedsecrets.bitnami.com/sealed-secrets-key
  $results["secrets (all namespaces)"] = Get-Count get secrets -A
  if (-not $TestSnapshot) {
    $missing = @("argocd", "longhorn-system", "hub", "authentik", "kube-system") | Where-Object {
      docker exec $name kubectl get namespace $_ 2>$null | Out-Null; $LASTEXITCODE -ne 0 }
    $results["key namespaces back"] = $(if ($missing) { "MISSING: " + ($missing -join ", ") } else { "yes" })
    # Counts must be real numbers above 0: "error" means kubectl failed and must not pass.
    $counted = { param($k) ($results[$k] -is [int]) -and ($results[$k] -gt 0) }
    $passed = (-not $missing) -and (-not $failed) -and (& $counted "Argo CD applications") -and
              (& $counted "Sealed Secrets keys") -and (& $counted "Longhorn backup records")
  }
  else { $passed = $true }
}
finally {
  Write-Host "5/5 Cleaning up"
  Remove-Rehearsal
  if (Test-Path $work) {
    Get-ChildItem $work -Recurse -File | ForEach-Object { [IO.File]::WriteAllBytes($_.FullName, (New-Object byte[] $_.Length)) }
    Remove-Item -Recurse -Force $work
  }
  Write-Host ""
  Write-Host "Results:" -ForegroundColor Cyan
  $results.GetEnumerator() | ForEach-Object { Write-Host ("  {0,-34} {1}" -f $_.Key, $_.Value) }
  if ($passed) { Write-Host "REHEARSAL PASSED: the kit and R2 are enough to rebuild." -ForegroundColor Green }
  else { Write-Host "REHEARSAL FAILED: fix what's listed above before relying on the kit." -ForegroundColor Red }
}
