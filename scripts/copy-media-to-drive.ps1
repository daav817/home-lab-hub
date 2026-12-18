# Copies the family media (photo, video, music) from the router to a USB drive that lives in the
# fireproof safe: the copy that survives a fire or theft at the router.
#
# Copy only: it adds new files and updates changed ones, and NEVER deletes anything on the drive. A
# mistaken delete on the router (or ransomware) can't spread to it. Files deleted on purpose stay on the
# drive until you remove them by hand. Skips the router's #recycle and @eaDir folders.
#
# Run from the repo root, with the drive plugged in (E: here as an example):
#   powershell -ExecutionPolicy Bypass -File scripts\copy-media-to-drive.ps1 -Drive E:
# The first run copies about 485 GB (several hours over the router's USB/SMB); later runs only copy
# what's new. Then eject the drive and put it back in the safe. A log is kept on the drive.

param(
  [Parameter(Mandatory = $true)][string]$Drive,
  [string]$Router = "SynologyRouter",
  [string[]]$Shares = @("photo", "video", "music")
)
$ErrorActionPreference = "Stop"

$root = (Resolve-Path ($Drive.TrimEnd('\') + "\")).Path
$dest = Join-Path $root "home-media"
if ($root -match '^[A-Za-z]:\\$') {
  $vol = Get-Volume -DriveLetter $root[0]
  if ($vol.DriveType -ne "Removable" -and $vol.DriveType -ne "Fixed") { throw "$root isn't a local drive." }
  if ($root[0] -in 'C', 'W', 'X', 'Y', 'Z') { throw "$root is this PC's system drive or a router share; pick the USB drive." }
}
foreach ($s in $Shares) {
  if (-not (Test-Path "\\$Router\$s")) { throw "Can't reach \\$Router\$s. Check the router and the saved login (cmdkey)." }
}

New-Item -ItemType Directory -Force -Path $dest | Out-Null
$log = Join-Path $dest ("copy-log-" + (Get-Date -Format "yyyy-MM-dd") + ".txt")
$free = (Get-PSDrive -Name $root[0]).Free
Write-Host ("Drive {0}: {1:N0} GB free" -f $root, ($free / 1GB))

$failed = @()
foreach ($s in $Shares) {
  Write-Host "Copying $s ..."
  # /E subfolders incl. empty, no /MIR or /PURGE: nothing on the drive is ever deleted.
  robocopy "\\$Router\$s" (Join-Path $dest $s) /E /COPY:DAT /DCOPY:T /R:2 /W:5 /MT:8 `
    /XD "#recycle" "@eaDir" "#snapshot" /XF "Thumbs.db" "desktop.ini" ".DS_Store" `
    /NP /NDL /NFL /TEE /LOG+:"$log" | Select-Object -Last 14
  # robocopy: 0-7 = success (some files copied/skipped), 8+ = failures.
  if ($LASTEXITCODE -ge 8) { $failed += $s }
}

Write-Host ""
foreach ($s in $Shares) {
  $src = (Get-ChildItem "\\$Router\$s" -Recurse -File -ErrorAction SilentlyContinue |
          Where-Object { $_.FullName -notmatch '\\(#recycle|@eaDir|#snapshot)\\' -and $_.Name -notin 'Thumbs.db','desktop.ini','.DS_Store' }).Count
  $dst = (Get-ChildItem (Join-Path $dest $s) -Recurse -File -ErrorAction SilentlyContinue).Count
  $note = $(if ($dst -lt $src) { "  <-- fewer on the drive: check the log" } else { "" })
  Write-Host ("{0,-6} router {1,7:N0} files   drive {2,7:N0} files{3}" -f $s, $src, $dst, $note)
}
"Copied $(Get-Date -Format o) from \\$Router ($($Shares -join ', '))" | Set-Content (Join-Path $dest "LAST-COPY.txt")

if ($failed) { Write-Host "Some files failed in: $($failed -join ', '). See $log" -ForegroundColor Red; exit 1 }
Write-Host "Done. Log: $log. Eject the drive and put it back in the safe." -ForegroundColor Green
