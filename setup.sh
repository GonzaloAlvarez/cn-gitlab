#!/usr/bin/env bash
# cn-gitlab — idempotent bring-up on vulcan.lan.
#
# Secrets come from Kauket (vulcan.cn_gitlab_env -> .env, and later
# vulcan.cn_gitlab_tokens_env -> tokens.env); this script never generates
# them. It brings up whatever the installed secrets allow, so the same command
# is used at every stage of the first install:
#   .env only                     GitLab on the LAN (+ offen backup, mirror idle)
#   + GITLAB_AUTHKEY in .env      the tailnet sidecar and its helpers
#   + tokens.env (bootstrap.sh)   the CI daemon and runners; the mirror starts syncing
# It:
#   1. checks the host (address, Docker on the SSD, /srv/ci mounted)
#   2. fetches the step-ca root once
#   3. renders promtail/promtail.yml and, with tokens.env, runner/config.toml
#   4. `docker compose up -d` for the services that can run
#   5. applies config that changed since the last run: recreates containers
#      with single-file mounts, and runs `gitlab-ctl reconfigure` when
#      omnibus/gitlab.rb changed
#
#   kauket get vulcan.cn_gitlab_env
#   ./setup.sh [--no-wait]
#   amun docker                    # resiliency units + cron jobs (first time)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

WAIT=1
case "${1:-}" in
  "") ;;
  --no-wait) WAIT=0 ;;
  -h|--help) sed -n '/^#!/d; /^[^#]/q; s/^# \{0,1\}//p' "$0"; exit 0 ;;
  *) echo "unknown argument: $1 (try --help)" >&2; exit 2 ;;
esac

log()  { printf '\n\033[1;36m[setup]\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33mNOTE:\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }
env_get() { grep -hE "^${1}=" "${2:-.env}" 2>/dev/null | head -1 | cut -d= -f2- || true; }
sha() { [[ -f "$1" ]] && sha256sum "$1" | cut -d' ' -f1 || echo none; }
P=cn-gitlab
C=cn-gitlab-gitlab-1

[[ -f .env ]] || die ".env not found. Run: kauket get vulcan.cn_gitlab_env"
for k in VULCAN_IP GITLAB_HOST REGISTRY_HOST PAGES_HOST INFRA_VPS_TAILNET_IP HEADSCALE_DOMAIN TAILNET_DOMAIN \
         GITLAB_ROOT_PASSWORD GITHUB_OWNER TIMEZONE; do
  [[ -n "$(env_get "$k")" ]] || die "$k is empty in .env"
done
VULCAN_IP="$(env_get VULCAN_IP)"

# ── 1. host ─────────────────────────────────────────────────────────────────
ip -4 -o addr show | grep -q " ${VULCAN_IP}/" \
  || die "this host does not own ${VULCAN_IP} (pfSense static mapping + lease renewal first)"
for d in /var/lib/docker /var/lib/containerd /srv/ci; do
  mountpoint -q "$d" || die "$d is not a mountpoint. Run cn-vulcan/scripts/host-boot.sh --apply first."
done
[[ -d /srv/ci/docker ]] || die "/srv/ci/docker is missing. Run cn-vulcan/scripts/host-boot.sh --apply."
docker ps --format '{{.Names}}' | grep -qx cn-vulcan-traefik-lan-1 \
  || warn "cn-vulcan's traefik-lan is not running: nothing will be reachable on the LAN names until it is (cd ~/cn-vulcan && ./setup.sh)"

# ── 2. step-ca root CA ──────────────────────────────────────────────────────
mkdir -p certs data/mirror textfile runner
if [[ ! -s certs/root_ca.crt ]]; then
  PKI="$(env_get PKI_HOST)"; PKI="${PKI:-pki.lan}"
  log "fetching step-ca root CA from http://${PKI}/cert/ca.crt"
  curl -sSf "http://${PKI}/cert/ca.crt" -o certs/root_ca.crt || die "could not fetch root CA"
fi

# ── 3. render ───────────────────────────────────────────────────────────────
log "rendering promtail/promtail.yml"
before_promtail="$(sha promtail/promtail.yml)"
INFRA_VPS_TAILNET_IP="$(env_get INFRA_VPS_TAILNET_IP)" \
  envsubst '${INFRA_VPS_TAILNET_IP}' < promtail/promtail.yml.tmpl > promtail/promtail.yml

CI=0
if [[ -n "$(env_get RUNNER_TOKEN_DEFAULT tokens.env)" && -n "$(env_get RUNNER_TOKEN_BUILD tokens.env)" ]]; then
  CI=1
  log "rendering runner/config.toml"
  ( umask 077
    GITLAB_HOST="$(env_get GITLAB_HOST)" REGISTRY_HOST="$(env_get REGISTRY_HOST)" PAGES_HOST="$(env_get PAGES_HOST)" \
    VULCAN_IP="$VULCAN_IP" RUNNER_TOKEN_DEFAULT="$(env_get RUNNER_TOKEN_DEFAULT tokens.env)" \
    RUNNER_TOKEN_BUILD="$(env_get RUNNER_TOKEN_BUILD tokens.env)" \
      envsubst '${GITLAB_HOST} ${REGISTRY_HOST} ${PAGES_HOST} ${VULCAN_IP} ${RUNNER_TOKEN_DEFAULT} ${RUNNER_TOKEN_BUILD}' \
      < runner/config.toml.tmpl > runner/.config.toml.new )
  # The runner reloads config.toml by itself; keep the file's inode when unchanged.
  if cmp -s runner/.config.toml.new runner/config.toml 2>/dev/null; then rm -f runner/.config.toml.new
  else mv runner/.config.toml.new runner/config.toml; fi
else
  warn "tokens.env has no runner tokens yet: the CI daemon and the runners stay down, the mirror idles (run scripts/bootstrap.sh on the Mac)"
fi

TAILNET=0
if [[ -n "$(env_get GITLAB_AUTHKEY)" ]] || docker volume inspect "${P}_ts_state" >/dev/null 2>&1; then TAILNET=1
else warn "GITLAB_AUTHKEY is empty: the tailnet sidecar and its helpers stay down (GitLab is LAN-only for now)"; fi

# ── 4. up ───────────────────────────────────────────────────────────────────
SERVICES=(gitlab backup github-mirror)
(( TAILNET )) && SERVICES+=(ts-gitlab tailnet-proxy consul-register promtail node-exporter ts-gitlab-watchdog)
(( CI )) && SERVICES+=(ci-docker gitlab-runner)
log "docker compose config --quiet"
docker compose -p "$P" config --quiet
log "docker compose up -d: ${SERVICES[*]}"
if (( TAILNET && CI )); then docker compose -p "$P" up -d --remove-orphans
else docker compose -p "$P" up -d "${SERVICES[@]}"; fi

# ── 5. apply what changed since the last run ────────────────────────────────
declare -A NOW=([tailnet-proxy]="$(sha tailnet-proxy/dynamic.yml)" [promtail]="$(sha promtail/promtail.yml)" [gitlab.rb]="$(sha omnibus/gitlab.rb)")
last() { grep -E "^$1 " .render-hashes 2>/dev/null | awk '{print $2}' || true; }
recreate=()
if (( TAILNET )); then
  [[ -n "$(last tailnet-proxy)" && "$(last tailnet-proxy)" != "${NOW[tailnet-proxy]}" ]] && recreate+=(tailnet-proxy)
  [[ "$before_promtail" != none && "$before_promtail" != "${NOW[promtail]}" ]] && recreate+=(promtail)
fi
if (( ${#recreate[@]} )); then
  log "config changed — recreating: ${recreate[*]}"
  docker compose -p "$P" up -d --force-recreate --no-deps "${recreate[@]}"
fi
RECONFIGURE=0
[[ -n "$(last gitlab.rb)" && "$(last gitlab.rb)" != "${NOW[gitlab.rb]}" ]] && RECONFIGURE=1

ready() { docker exec "$C" curl -fsS -m 10 -o /dev/null http://127.0.0.1/-/readiness 2>/dev/null; }
if (( WAIT )); then
  log "waiting for GitLab (a first boot takes 5-10 minutes; --no-wait skips this)"
  for i in $(seq 1 48); do
    ready && break
    (( i % 6 == 0 )) && echo "  still starting ($((i * 10 / 60)) min) — docker logs -f $C shows the progress"
    sleep 10
  done
fi
if ready; then
  if (( RECONFIGURE )); then
    log "omnibus/gitlab.rb changed — gitlab-ctl reconfigure"
    docker exec "$C" gitlab-ctl reconfigure 2>&1 | grep -iE "deprecat|warn|error|gitlab Reconfigured" || true
  fi
  # Remember what is applied only once GitLab is up, so a changed gitlab.rb is
  # not forgotten when this run could not reconfigure.
  for k in "${!NOW[@]}"; do echo "$k ${NOW[$k]}"; done > .render-hashes
  echo "  GitLab $(docker exec "$C" cat /opt/gitlab/embedded/service/gitlab-rails/VERSION 2>/dev/null) is ready"
else
  warn "GitLab is not ready yet. Check later: docker exec $C curl -fsS http://127.0.0.1/-/readiness ; then re-run ./setup.sh"
fi

G="$(env_get GITLAB_HOST)"
cat <<SUMMARY

cn-gitlab:
  Web:      https://${G}   (LAN: step-ca via cn-vulcan's traefik-lan$( (( TAILNET )) && echo '; tailnet: traefik-lab' || echo '; tailnet: not yet'))
  Git SSH:  ssh://git@${G}:2222/<group>/<project>.git
  Registry: https://$(env_get REGISTRY_HOST)      Pages: https://$(env_get PAGES_HOST)/<group>/<project>
  Break-glass: user root, password GITLAB_ROOT_PASSWORD in Kauket (vulcan.cn_gitlab_env)
  CI: $( (( CI )) && echo 'runners vulcan-default and vulcan-docker-build on the CI daemon' || echo 'not yet (bootstrap.sh)')
Next (first install): scripts/bootstrap.sh on the Mac · amun docker · README "First install".
SUMMARY
