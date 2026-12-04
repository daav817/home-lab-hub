#!/usr/bin/env bash
# Scans one container image for known vulnerabilities with Trivy and fails if any HIGH or
# CRITICAL finding has a fix available (findings with no fix yet are ignored: nothing to do).
#
#   scripts/trivy-scan.sh <image>
#
# <image> is a local Docker image (e.g. one built with `load: true`) or a registry reference,
# which is pulled first (log in to GHCR beforehand for private images). In GitHub Actions each
# finding becomes an error annotation and a table is added to the run's summary page.
set -euo pipefail

TRIVY_IMAGE="aquasec/trivy:0.76.1"
img="${1:?usage: trivy-scan.sh <image>}"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

if ! docker image inspect "$img" >/dev/null 2>&1; then
  docker pull --quiet "$img" >/dev/null
fi
docker save "$img" -o "$work/image.tar"

docker run --rm -v "$work:/scan" -v trivy-cache:/root/.cache/trivy "$TRIVY_IMAGE" \
  image --quiet --input /scan/image.tar --severity HIGH,CRITICAL --ignore-unfixed \
  --format json --output /scan/trivy.json

count="$(jq '[.Results[]?.Vulnerabilities[]?] | length' "$work/trivy.json")"

if [ "$count" -eq 0 ]; then
  echo "Trivy: no fixable HIGH/CRITICAL vulnerabilities in $img"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    echo "### ✅ \`$img\`: no fixable HIGH/CRITICAL vulnerabilities" >> "$GITHUB_STEP_SUMMARY"
  fi
  exit 0
fi

echo "Trivy: $count fixable HIGH/CRITICAL vulnerabilities in $img"
jq -r --arg img "$img" '.Results[]? | .Target as $t | .Vulnerabilities[]? |
  "::error title=\(.VulnerabilityID) in \($img)::\(.PkgName) \(.InstalledVersion) -> \(.FixedVersion) (\(.Severity)) in \(.PkgPath // $t)"' \
  "$work/trivy.json"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### ❌ \`$img\`: $count fixable HIGH/CRITICAL vulnerabilities"
    echo
    echo "| Severity | Package | Installed | Fixed in | ID | Where |"
    echo "|---|---|---|---|---|---|"
    jq -r '.Results[]? | .Target as $t | .Vulnerabilities[]? |
      "| \(.Severity) | \(.PkgName) | \(.InstalledVersion) | \(.FixedVersion) | \(.VulnerabilityID) | \(.PkgPath // $t) |"' \
      "$work/trivy.json" | sort -u
    echo
  } >> "$GITHUB_STEP_SUMMARY"
fi
exit 1
