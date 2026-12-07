#!/usr/bin/env bash
# cn-gitlab/scripts/update-check.sh — is a newer GitLab CE image available?
# Run daily as root by cron (resiliency.yml), or by hand.
#
# GitLab is pinned and never touched by Watchtower (it migrates on boot and
# has required upgrade stops), so nothing else would say that the pin is
# stale. This compares the tag in docker-compose.yml with Docker Hub and
# writes textfile/gitlab_update.prom:
#   gitlab_update_patch_available{current,latest}  1 when a newer patch of the
#                                                   SAME minor exists (security fixes)
#   gitlab_update_minor_available{current,latest}  1 when a newer minor/major exists
# Upgrading is scripts/upgrade.sh (README "Upgrading").
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
current="$(sed -nE 's#^[[:space:]]*image:[[:space:]]*gitlab/gitlab-ce:([0-9]+\.[0-9]+\.[0-9]+)-ce\.[0-9]+.*#\1#p' docker-compose.yml | head -1)"
[[ -n "$current" ]] || { echo "[update-check] could not read the gitlab-ce tag from docker-compose.yml" >&2; exit 1; }
mkdir -p textfile
python3 - "$current" textfile <<'PY'
import json, os, re, sys, time, urllib.request

current, outdir = sys.argv[1], sys.argv[2]
cur = tuple(int(x) for x in current.split("."))
versions = set()
url = "https://hub.docker.com/v2/repositories/gitlab/gitlab-ce/tags?page_size=100&ordering=last_updated"
for _ in range(3):  # the newest 300 tags cover every supported minor
    with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "cn-gitlab-update-check"}), timeout=30) as r:
        page = json.load(r)
    for t in page.get("results", []):
        m = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)-ce\.\d+", t["name"])
        if m:
            versions.add(tuple(int(x) for x in m.groups()))
    url = page.get("next")
    if not url:
        break
if not versions:
    sys.exit("[update-check] Docker Hub returned no gitlab-ce version tags")
fmt = lambda v: ".".join(map(str, v))
patch = max([v for v in versions if v[:2] == cur[:2]] or [cur])
newest = max(versions | {cur})
lines = [
    "# HELP gitlab_update_patch_available 1 when Docker Hub has a newer patch release of the running minor.",
    "# TYPE gitlab_update_patch_available gauge",
    f'gitlab_update_patch_available{{current="{current}",latest="{fmt(patch)}"}} {int(patch > cur)}',
    "# HELP gitlab_update_minor_available 1 when Docker Hub has a newer minor or major release.",
    "# TYPE gitlab_update_minor_available gauge",
    f'gitlab_update_minor_available{{current="{current}",latest="{fmt(newest)}"}} {int(newest[:2] > cur[:2])}',
    "# HELP gitlab_update_check_timestamp_seconds Unix time of the last successful update check.",
    "# TYPE gitlab_update_check_timestamp_seconds gauge",
    f"gitlab_update_check_timestamp_seconds {int(time.time())}",
]
tmp = os.path.join(outdir, ".gitlab_update.prom.tmp")
with open(tmp, "w") as f:
    f.write("\n".join(lines) + "\n")
os.chmod(tmp, 0o644)
os.replace(tmp, os.path.join(outdir, "gitlab_update.prom"))
print(f"[update-check] running {current}; newest patch {fmt(patch)}; newest release {fmt(newest)}")
PY
