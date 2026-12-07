#!/usr/bin/env bash
# cn-gitlab/scripts/upgrade.sh — deliberate GitLab upgrade. Run on vulcan AFTER
# the new image tag is in docker-compose.yml (edit, commit, push, git pull).
#
#   ./scripts/upgrade.sh            # patch release of the same minor
#   ./scripts/upgrade.sh --yes      # minor or major: confirms you checked the path
#
# What it does, and refuses to skip:
#   1. compares the running version with the tag in docker-compose.yml
#   2. for anything but a patch release, requires --yes: GitLab has REQUIRED
#      upgrade stops, and jumping over one breaks the database. Check
#      https://gitlab-com.gitlab.io/support/toolbox/upgrade-path/ first and
#      step through every stop it lists, one run of this script per stop.
#   3. refuses while batched background migrations of the previous upgrade
#      are still running
#   4. takes a fresh backup (scripts/backup.sh). VG `main` has no free space
#      for a snapshot: the backup is the only way back
#   5. pulls the image, recreates ONLY gitlab, waits until it is ready
# Afterwards: bump gitlab-runner to the same minor, and refresh the Kauket copy
# of gitlab-secrets.json if this was a minor or major upgrade (README).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
C=cn-gitlab-gitlab-1
YES=0
case "${1:-}" in
  "") ;;
  --yes) YES=1 ;;
  -h|--help) sed -n '/^#!/d; /^[^#]/q; s/^# \{0,1\}//p' "$0"; exit 0 ;;
  *) echo "unknown argument: $1 (try --help)" >&2; exit 2 ;;
esac
log() { printf '\n\033[1;36m[upgrade]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

want="$(sed -nE 's#^[[:space:]]*image:[[:space:]]*gitlab/gitlab-ce:([0-9]+\.[0-9]+\.[0-9]+)-ce\.[0-9]+.*#\1#p' docker-compose.yml | head -1)"
[[ -n "$want" ]] || die "could not read the gitlab-ce tag from docker-compose.yml"
have="$(docker inspect -f '{{.Config.Image}}' "$C" 2>/dev/null | sed -nE 's#.*gitlab-ce:([0-9]+\.[0-9]+\.[0-9]+)-ce.*#\1#p')"
[[ -n "$have" ]] || die "$C is not running; start it first (docker compose up -d gitlab)"
log "running $have, docker-compose.yml wants $want"
[[ "$have" != "$want" ]] || { echo "nothing to do"; exit 0; }
[[ "$(printf '%s\n%s\n' "$have" "$want" | sort -V | tail -1)" == "$want" ]] || die "$want is OLDER than $have: GitLab cannot be downgraded. Restore from a backup instead."

if [[ "${have%.*}" != "${want%.*}" ]] && (( ! YES )); then
  die "this is not a patch release (${have%.*} -> ${want%.*}). Check the required stops at
       https://gitlab-com.gitlab.io/support/toolbox/upgrade-path/?current=${have}&target=${want}&distro=docker&edition=ce
       and re-run with --yes for each stop."
fi

log "checking that background migrations have finished"
pending="$(docker exec "$C" gitlab-rails runner -e production 'puts Gitlab::Database::BackgroundMigration::BatchedMigration.queued.count' 2>/dev/null | tail -1 || true)"
[[ "$pending" =~ ^[0-9]+$ ]] || die "could not read the batched background migration count (got '${pending}'). Check Admin > Monitoring > Background migrations by hand."
(( pending == 0 )) || die "$pending batched background migrations are still queued or running. Wait for them (Admin > Monitoring > Background migrations)."

log "backup before the upgrade"
./scripts/backup.sh

log "pulling gitlab/gitlab-ce:${want}-ce.0 and recreating gitlab only"
docker compose -p cn-gitlab pull gitlab
docker compose -p cn-gitlab up -d --no-deps gitlab

log "waiting for GitLab (migrations run now; this can take many minutes)"
for i in $(seq 1 180); do
  if docker exec "$C" curl -fsS -m 10 -o /dev/null http://127.0.0.1/-/readiness 2>/dev/null; then ok=1; break; fi
  (( i % 6 == 0 )) && echo "  still starting ($((i * 10 / 60)) min)"
  sleep 10
done
[[ "${ok:-0}" == 1 ]] || die "GitLab did not become ready in 30 minutes. Look at: docker logs $C | tail -50 ; docker exec $C gitlab-ctl tail"
now="$(docker exec "$C" sh -c 'cat /opt/gitlab/embedded/service/gitlab-rails/VERSION')"
log "GitLab $now is ready"
./scripts/update-check.sh || true

cat <<NEXT

Next:
  * Admin > Monitoring > Background migrations: let them finish before the next upgrade.
  * gitlab-runner: set the image to the same minor in docker-compose.yml, then
      docker compose -p cn-gitlab up -d --no-deps gitlab-runner
  * After a minor or major upgrade, refresh the retained secrets in Kauket
    (README "Retained keys"): new keys can be added to gitlab-secrets.json.
NEXT
