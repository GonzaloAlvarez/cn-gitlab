#!/usr/bin/env bash
# cn-gitlab/scripts/backup.sh — application-consistent GitLab backup.
# Run nightly as root by cron (resiliency.yml), or by hand: sudo ./scripts/backup.sh
#
#   1. gitlab-backup create     database + repositories + uploads, LFS, Pages,
#                               CI secure files, into data/data/backups/
#      SKIPPED on purpose:      registry (image blobs), artifacts, packages —
#                               large and rebuildable by CI
#   2. gitlab-ctl backup-etc    /etc/gitlab (gitlab-secrets.json, SSH host keys)
#                               into data/config/config_backup/
# Both keep one week locally (gitlab.rb backup_keep_time). The weekly offen
# container ships the two directories to S3 and the NAS. A backup is useless
# without gitlab-secrets.json: it is also retained in Kauket (README).
#
# Writes textfile/gitlab_backup.prom for the BackupStale alert.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
C=cn-gitlab-gitlab-1
SKIP="${GITLAB_BACKUP_SKIP:-registry,artifacts,packages}"
log() { printf '[backup] %s %s\n' "$(date +%FT%T%z)" "$*"; }

[[ "$(docker inspect -f '{{.State.Running}}' "$C" 2>/dev/null || true)" == "true" ]] || { log "FAILED: $C is not running"; exit 1; }

start=$(date +%s)
log "gitlab-backup create SKIP=$SKIP"
docker exec "$C" gitlab-backup create "SKIP=$SKIP" CRON=1
log "gitlab-ctl backup-etc"
docker exec "$C" gitlab-ctl backup-etc --delete-old-backups >/dev/null
end=$(date +%s)

# Newest application archive: name and size, as seen inside the container.
latest="$(docker exec "$C" sh -c 'ls -t /var/opt/gitlab/backups/*_gitlab_backup.tar 2>/dev/null | head -1')"
[[ -n "$latest" ]] || { log "FAILED: no *_gitlab_backup.tar found after the run"; exit 1; }
size="$(docker exec "$C" stat -c %s "$latest")"

mkdir -p textfile
{
  echo "# HELP gitlab_backup_last_success_timestamp_seconds Unix time of the last successful gitlab-backup + backup-etc run."
  echo "# TYPE gitlab_backup_last_success_timestamp_seconds gauge"
  echo "gitlab_backup_last_success_timestamp_seconds $end"
  echo "# HELP gitlab_backup_duration_seconds Duration of the last successful backup run."
  echo "# TYPE gitlab_backup_duration_seconds gauge"
  echo "gitlab_backup_duration_seconds $((end - start))"
  echo "# HELP gitlab_backup_size_bytes Size of the newest application backup archive."
  echo "# TYPE gitlab_backup_size_bytes gauge"
  echo "gitlab_backup_size_bytes $size"
} > textfile/.gitlab_backup.prom.tmp
chmod 0644 textfile/.gitlab_backup.prom.tmp
mv textfile/.gitlab_backup.prom.tmp textfile/gitlab_backup.prom
log "done in $((end - start))s: $(basename "$latest") ($size bytes)"
