#!/usr/bin/env bash
# cn-gitlab/scripts/ci-prune.sh — weekly cleanup of the CI Docker daemon.
# Run as root by cron (resiliency.yml), or by hand.
#
# The CI daemon keeps its images, build cache and stopped job containers on
# /srv/ci so builds start warm. This removes what has not been used for a
# week. Named volumes (the runner's per-project caches) are kept; only
# anonymous volumes go. The host's own Docker daemon is not touched.
set -euo pipefail
C=cn-gitlab-ci-docker-1
UNTIL="${CI_PRUNE_UNTIL:-168h}"
[[ "$(docker inspect -f '{{.State.Running}}' "$C" 2>/dev/null || true)" == "true" ]] || { echo "[ci-prune] $C is not running"; exit 0; }
echo "[ci-prune] $(date +%FT%T%z) before: $(docker exec "$C" df -h /var/lib/docker | awk 'NR==2{print $3" used, "$4" free"}')"
docker exec "$C" docker system prune --all --force --filter "until=$UNTIL" | tail -1
docker exec "$C" docker volume prune --force | tail -1
echo "[ci-prune] after:  $(docker exec "$C" df -h /var/lib/docker | awk 'NR==2{print $3" used, "$4" free"}')"
