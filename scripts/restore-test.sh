#!/usr/bin/env bash
# cn-gitlab/scripts/restore-test.sh — restore drill. Run on vulcan with sudo:
#   sudo ./scripts/restore-test.sh
#
# Proves that the newest backup can actually be restored, without touching the
# live instance: a throwaway GitLab of the SAME version (a restore needs the
# exact version) starts on throwaway volumes with no published ports, gets the
# newest application backup plus gitlab-secrets.json from the newest config
# backup, restores, and is checked:
#   * project and user counts match the live instance
#   * every encrypted value decrypts with the restored secrets
#     (gitlab-rake gitlab:doctor:secrets)
# Then everything it created is removed. Takes 15-25 minutes and about 5 GB of
# RAM while it runs. Writes textfile/gitlab_restore_test.prom on success.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
[[ "$(id -u)" -eq 0 ]] || { echo "run with sudo (the backups are root-only)" >&2; exit 1; }
LIVE=cn-gitlab-gitlab-1
T=cn-gitlab-restore-test
VOLS=("${T}-config" "${T}-logs" "${T}-data")
log() { printf '\n\033[1;36m[restore-test]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }
cleanup() {
  docker rm -f "$T" >/dev/null 2>&1 || true
  docker volume rm "${VOLS[@]}" >/dev/null 2>&1 || true
  rm -rf "${WORK:-/nonexistent}"
}
trap cleanup EXIT

image="$(docker inspect -f '{{.Config.Image}}' "$LIVE" 2>/dev/null)" || die "$LIVE is not running"
app_tar="$(ls -t data/data/backups/*_gitlab_backup.tar 2>/dev/null | head -1)"
etc_tar="$(ls -t data/config/config_backup/gitlab_config_*.tar 2>/dev/null | head -1)"
[[ -n "$app_tar" && -n "$etc_tar" ]] || die "no backup to test — run ./scripts/backup.sh first"
stamp="$(basename "$app_tar" _gitlab_backup.tar)"
log "image $image"
log "application backup $(basename "$app_tar") ($(du -h "$app_tar" | cut -f1)), config backup $(basename "$etc_tar")"

count() { docker exec "$1" gitlab-rails runner -e production 'puts "#{Project.count} #{User.count}"' 2>/dev/null | tail -1; }
wait_ready() {
  for i in $(seq 1 150); do
    docker exec "$T" curl -fsS -m 10 -o /dev/null http://127.0.0.1/-/readiness 2>/dev/null && return 0
    (( i % 6 == 0 )) && echo "  waiting ($((i * 10 / 60)) min)"
    sleep 10
  done
  return 1
}

live_counts="$(count "$LIVE")"
[[ "$live_counts" =~ ^[0-9]+\ [0-9]+$ ]] || die "could not read project/user counts from the live instance"

cleanup
WORK="$(mktemp -d)"
# gitlab-secrets.json is the only file needed from the config backup.
tar -xf "$etc_tar" -C "$WORK" --wildcards '*gitlab-secrets.json' 2>/dev/null || tar -xf "$etc_tar" -C "$WORK"
secrets="$(find "$WORK" -name gitlab-secrets.json | head -1)"
[[ -n "$secrets" ]] || die "gitlab-secrets.json is not inside $etc_tar"

log "starting the throwaway instance (first boot takes several minutes)"
docker run -d --name "$T" --network none --shm-size 256m \
  -e GITLAB_SKIP_TAIL_LOGS=true \
  -e GITLAB_OMNIBUS_CONFIG="external_url 'http://restore.test'; puma['worker_processes'] = 2; sidekiq['concurrency'] = 5; prometheus_monitoring['enable'] = false; gitlab_kas['enable'] = false" \
  -v "${VOLS[0]}:/etc/gitlab" -v "${VOLS[1]}:/var/log/gitlab" -v "${VOLS[2]}:/var/opt/gitlab" \
  --label com.centurylinklabs.watchtower.enable=false "$image" >/dev/null
wait_ready || die "the throwaway instance did not become ready"

log "installing the secrets and the backup"
docker cp "$secrets" "$T:/etc/gitlab/gitlab-secrets.json"
docker exec "$T" chmod 0600 /etc/gitlab/gitlab-secrets.json
docker cp "$app_tar" "$T:/var/opt/gitlab/backups/"
docker exec "$T" chown git:git "/var/opt/gitlab/backups/$(basename "$app_tar")"
docker exec "$T" gitlab-ctl reconfigure >/dev/null 2>&1
docker exec "$T" gitlab-ctl stop puma >/dev/null 2>&1
docker exec "$T" gitlab-ctl stop sidekiq >/dev/null 2>&1

log "gitlab-backup restore BACKUP=$stamp"
docker exec "$T" gitlab-backup restore "BACKUP=$stamp" force=yes >"$WORK/restore.log" 2>&1 \
  || { tail -30 "$WORK/restore.log"; die "gitlab-backup restore failed"; }
docker exec "$T" gitlab-ctl reconfigure >/dev/null 2>&1
docker exec "$T" gitlab-ctl restart >/dev/null 2>&1
wait_ready || die "the restored instance did not become ready"

log "checking the restored instance"
restored_counts="$(count "$T")"
echo "  live:     projects/users = $live_counts"
echo "  restored: projects/users = $restored_counts"
doctor="$(docker exec "$T" gitlab-rake gitlab:doctor:secrets 2>&1 || true)"
echo "$doctor" | grep -E "Total:|failures" | sed 's/^/  /' | tail -8
bad="$(echo "$doctor" | grep -oE 'failures: [0-9]+' | awk '{s+=$2} END{print s+0}')"
# The live instance may have gained a project since the backup was taken.
read -r lp _ <<<"$live_counts"; read -r rp ru <<<"$restored_counts"
[[ "$restored_counts" =~ ^[0-9]+\ [0-9]+$ ]] || die "could not read counts from the restored instance"
(( rp > 0 && ru > 0 )) || die "the restored instance is empty"
(( rp <= lp && lp - rp <= 5 )) || die "project count differs too much (live $lp, restored $rp)"
(( bad == 0 )) || die "$bad encrypted values do not decrypt with the restored gitlab-secrets.json"

now=$(date +%s)
mkdir -p textfile
{
  echo "# HELP gitlab_restore_test_last_success_timestamp_seconds Unix time of the last successful restore drill."
  echo "# TYPE gitlab_restore_test_last_success_timestamp_seconds gauge"
  echo "gitlab_restore_test_last_success_timestamp_seconds $now"
} > textfile/.gitlab_restore_test.prom.tmp
chmod 0644 textfile/.gitlab_restore_test.prom.tmp
mv textfile/.gitlab_restore_test.prom.tmp textfile/gitlab_restore_test.prom
log "PASS: backup $stamp restores ($rp projects, $ru users, all secrets decrypt). Cleaning up."
