"""Weekly scan of the images the cluster runs (run by .github/workflows/image-scan.yml).

1. Image list: platform/image-scan/images.txt (written from the live cluster by
   scripts/list-cluster-images.py) plus every image pinned in this repo's manifests, so a
   Renovate bump is scanned even before the list is refreshed.
2. Each image is scanned with Trivy straight from its registry (nothing is pulled into Docker),
   reporting only HIGH/CRITICAL vulnerabilities that already have a fixed version.
3. A report goes to the run's summary page and to one GitHub issue labelled "image-scan":
   - the issue is opened the first time there are findings,
   - a comment (which emails you) is added only when findings appear that weren't there last
     week, so an unchanged backlog doesn't email you every Monday,
   - the issue is closed when everything is clean.
Images the workflow can't read (private GHCR packages from other repos) are listed as not
scanned instead of failing the run.
"""

import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
LIST = ROOT / "platform" / "image-scan" / "images.txt"
SKIP = re.compile(r"^ghcr\.io/daav817/(virus-scan-|home-lab-hub|meshcentral)")
TRIVY = "aquasec/trivy:0.76.1"
LABEL = "image-scan"
TITLE = "Image scan: fixable HIGH/CRITICAL vulnerabilities in running images"
MARKER = "<!-- image-scan-fingerprints:"


def canonical(image):
    """docker.io/library/postgres:17 and postgres:17 are the same image."""
    return re.sub(r"^docker\.io/(library/)?", "", image)


def load_images():
    images = {}
    for line in LIST.read_text(encoding="utf-8").splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        parts = line.split()
        images[canonical(parts[0])] = {"where": parts[1] if len(parts) > 1 else "", "internet": "internet" in parts[2:]}
    pinned = re.compile(r"""^\s*-?\s*image:\s*["']?([^\s"'#]+)""")
    for path in list((ROOT / "platform").rglob("*.yaml")) + list((ROOT / "k8s").rglob("*.yaml")):
        for line in path.read_text(encoding="utf-8", errors="ignore").splitlines():
            m = pinned.match(line)
            if not m:
                continue
            image = canonical(m.group(1))
            if SKIP.search(image) or "{" in image or (":" not in image.split("/")[-1] and "@" not in image):
                continue
            images.setdefault(image, {"where": f"(pinned in {path.relative_to(ROOT).parts[1]})", "internet": False})
    return images


def scan(image, workdir):
    out = pathlib.Path(workdir) / "r.json"
    if out.exists():
        out.unlink()
    docker_cfg = pathlib.Path.home() / ".docker" / "config.json"
    cmd = ["docker", "run", "--rm", "-v", f"{workdir}:/out", "-v", "trivy-cache:/root/.cache/trivy"]
    if docker_cfg.exists():
        cmd += ["-v", f"{docker_cfg}:/root/.docker/config.json:ro"]
    cmd += [TRIVY, "image", "--quiet", "--image-src", "remote", "--timeout", "20m",
            "--severity", "HIGH,CRITICAL", "--ignore-unfixed", "--format", "json", "--output", "/out/r.json", image]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0 or not out.exists():
        err = (proc.stderr or proc.stdout).strip().splitlines()
        reason = "no access (private image)" if re.search(r"UNAUTHORIZED|DENIED|denied|401|403", proc.stderr or "") else "scan error"
        return None, f"{reason}: {err[-1][:200] if err else 'unknown'}"
    vulns = []
    for result in json.loads(out.read_text()).get("Results") or []:
        for v in result.get("Vulnerabilities") or []:
            vulns.append({
                "id": v["VulnerabilityID"], "severity": v["Severity"], "pkg": v["PkgName"],
                "installed": v.get("InstalledVersion", ""), "fixed": v.get("FixedVersion", ""),
                "title": (v.get("Title") or "")[:120],
            })
    uniq = {(v["id"], v["pkg"], v["installed"]): v for v in vulns}
    return sorted(uniq.values(), key=lambda v: (v["severity"] != "CRITICAL", v["pkg"], v["id"])), None


def repo_of(image):
    """Image name without tag or digest, so a finding that survives an upgrade isn't 'new'."""
    return re.sub(r":[^/]*$", "", image.split("@", 1)[0])


def fingerprint(image, v):
    return hashlib.sha256(f"{repo_of(image)}|{v['id']}|{v['pkg']}".encode()).hexdigest()[:10]


def gh(*args, input=None):
    return subprocess.run(["gh", *args], capture_output=True, text=True, input=input, check=True).stdout


def main():
    images = load_images()
    results = {}
    with tempfile.TemporaryDirectory() as work:
        for i, image in enumerate(sorted(images), 1):
            print(f"[{i}/{len(images)}] {image}", flush=True)
            vulns, error = scan(image, work)
            results[image] = {"vulns": vulns, "error": error}

    def sort_key(image):
        r = results[image]["vulns"] or []
        crit = sum(v["severity"] == "CRITICAL" for v in r)
        return (not images[image]["internet"], -crit, -len(r), image)

    affected = [im for im in sorted(images, key=sort_key) if results[im]["vulns"]]
    errors = [im for im in sorted(images) if results[im]["error"]]
    clean = len(images) - len(affected) - len(errors)
    total = sum(len(results[im]["vulns"]) for im in affected)

    run_url = f"{os.environ.get('GITHUB_SERVER_URL', 'https://github.com')}/{os.environ.get('GITHUB_REPOSITORY', '')}/actions/runs/{os.environ.get('GITHUB_RUN_ID', '')}"
    lines = [
        f"**{len(images)} images scanned:** {clean} clean, {len(affected)} with fixable HIGH/CRITICAL "
        f"vulnerabilities ({total} findings), {len(errors)} not scanned. [Full run]({run_url})",
        "",
        "Internet-facing images come first. Fix by upgrading the image (usually by merging the "
        "Renovate pull request, or bumping the Helm chart / k3s version for chart and system images).",
        "",
    ]
    if affected:
        lines += ["| Image | Where | Internet | Critical | High | Packages |", "|---|---|---|---|---|---|"]
        for im in affected:
            r = results[im]["vulns"]
            crit = sum(v["severity"] == "CRITICAL" for v in r)
            pkgs = sorted({v["pkg"] for v in r})
            pk = ", ".join(pkgs[:5]) + (f" +{len(pkgs) - 5} more" if len(pkgs) > 5 else "")
            lines.append(f"| `{im}` | {images[im]['where']} | {'yes' if images[im]['internet'] else ''} | "
                         f"{crit or ''} | {len(r) - crit or ''} | {pk} |")
        lines.append("")
    if errors:
        lines += ["**Not scanned:**", ""] + [f"- `{im}`: {results[im]['error']}" for im in errors] + [""]

    details = []
    for im in affected:
        details += [f"<details><summary><code>{im}</code> ({len(results[im]['vulns'])})</summary>", "",
                    "| Severity | Package | Installed | Fixed in | ID |", "|---|---|---|---|---|"]
        details += [f"| {v['severity']} | {v['pkg']} | {v['installed']} | {v['fixed']} | {v['id']} |"
                    for v in results[im]["vulns"]]
        details += ["", "</details>", ""]

    summary = "\n".join(lines)
    step_summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if step_summary:
        with open(step_summary, "a", encoding="utf-8") as f:
            f.write("## Weekly image scan\n\n" + summary + "\n" + "\n".join(details) + "\n")
    print(summary)

    if not os.environ.get("GH_TOKEN"):
        return 0

    # --- GitHub issue: open on first findings, comment only on new findings, close when clean ---
    fps = {fingerprint(im, v): (im, v) for im in affected for v in results[im]["vulns"]}
    issues = json.loads(gh("issue", "list", "--label", LABEL, "--state", "open", "--json", "number,body", "--limit", "1"))
    issue = issues[0] if issues else None
    previous = set()
    if issue and MARKER in (issue["body"] or ""):
        previous = set(issue["body"].split(MARKER, 1)[1].split("-->", 1)[0].split())
    body = summary
    if len(body) > 60000:
        body = body[:60000] + "\n\n(Truncated: see the full run.)"
    body += f"\n\n{MARKER} {' '.join(sorted(fps))} -->\n"

    if not fps:
        if issue:
            gh("issue", "comment", str(issue["number"]), "--body", f"All clear this week. {summary}")
            gh("issue", "close", str(issue["number"]))
        return 0

    new = [fps[f] for f in sorted(fps) if f not in previous]
    if not issue:
        subprocess.run(["gh", "label", "create", LABEL, "--color", "B60205", "--description",
                        "Weekly image vulnerability scan"], capture_output=True, text=True)
        gh("issue", "create", "--title", TITLE, "--label", LABEL, "--body-file", "-", input=body)
        return 0
    gh("issue", "edit", str(issue["number"]), "--body-file", "-", input=body)
    if new:
        rows = [f"| `{im}` | {v['severity']} | {v['pkg']} {v['installed']} -> {v['fixed']} | {v['id']} |"
                for im, v in new[:60]]
        more = f"\n\n...and {len(new) - 60} more." if len(new) > 60 else ""
        comment = (f"**{len(new)} new finding(s) since last week.** [Full run]({run_url})\n\n"
                   "| Image | Severity | Package | ID |\n|---|---|---|---|\n" + "\n".join(rows) + more)
        gh("issue", "comment", str(issue["number"]), "--body-file", "-", input=comment)
    return 0


if __name__ == "__main__":
    sys.exit(main())
