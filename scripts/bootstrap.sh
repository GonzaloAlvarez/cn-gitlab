#!/usr/bin/env bash
# cn-gitlab/scripts/bootstrap.sh — one-time GitLab setup. Run on the OPERATOR
# MAC (the Kauket owner), after GitLab's first boot on vulcan:
#   ./scripts/bootstrap.sh            # first time
#   ./scripts/bootstrap.sh --rotate   # mint new tokens, revoke the old ones
#
# It runs here and not on vulcan because the tokens GitLab mints must go into
# Kauket, and only this machine writes to the store. Secrets only ever flow
# Mac -> host: nothing is read back from the host.
#
#   1. creates a short-lived admin token for `root` through one rails-runner
#      call on vulcan (the token value is generated here and sent on stdin)
#   2. instance settings: sign-up off, Auto DevOps off, new projects and
#      groups private, `public` visibility restricted
#   3. user `mirror-bot` + its token (api, write_repository; 364 days) for the
#      GitHub mirror
#   4. two instance runners: `vulcan-default` (untagged jobs) and
#      `vulcan-docker-build` (only jobs tagged docker-build)
#   5. writes ./tokens.env (0600), revokes the admin token from step 1
# Then put tokens.env in Kauket and install it on vulcan (printed at the end).
#
# Away from home: SSH_OPTS='-o ProxyCommand=nc\ -x\ 127.0.0.1:1055\ %h\ %p'
#                 CURL_OPTS='--socks5-hostname 127.0.0.1:1055'
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

ROTATE=0
case "${1:-}" in
  "") ;;
  --rotate) ROTATE=1 ;;
  -h|--help) sed -n '/^#!/d; /^[^#]/q; s/^# \{0,1\}//p' "$0"; exit 0 ;;
  *) echo "unknown argument: $1 (try --help)" >&2; exit 2 ;;
esac

GITLAB_URL="${GITLAB_URL:-https://gitlab.lab.gn.al}"
VULCAN_SSH="${VULCAN_SSH:-gonzalo@vulcan.lan}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/gonzalo_main_private_key.pem}"
PKI_ROOT_URL="${PKI_ROOT_URL:-http://pki.lan/cert/ca.crt}"
BOT_USER=mirror-bot
OUT=tokens.env

log() { printf '\n\033[1;36m[bootstrap]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }
py()  { python3 -c "$@"; }

[[ ! -e "$OUT" ]] || die "$OUT already exists here. Put it in Kauket and delete it, or remove it before re-running."
for c in curl python3 ssh openssl; do command -v "$c" >/dev/null || die "$c is required"; done

TMP="$(mktemp -d)"; chmod 0700 "$TMP"
trap 'rm -rf "$TMP"' EXIT

# ── TLS: the LAN copy carries a step-ca leaf, the tailnet copy a Let's Encrypt one
read -r -a CURL_EXTRA <<< "${CURL_OPTS:-}"
CURL=(curl -sS -m 60 "${CURL_EXTRA[@]}")
if ! "${CURL[@]}" -o /dev/null "$GITLAB_URL/users/sign_in" 2>/dev/null; then
  curl -sSf -m 15 "$PKI_ROOT_URL" -o "$TMP/root_ca.crt" 2>/dev/null \
    || die "$GITLAB_URL does not verify with the system CAs and the step-ca root could not be fetched from $PKI_ROOT_URL"
  CURL+=(--cacert "$TMP/root_ca.crt")
  "${CURL[@]}" -o /dev/null "$GITLAB_URL/users/sign_in" || die "cannot reach $GITLAB_URL (is GitLab up? right network?)"
fi

# ── 1. short-lived admin token, generated here, installed through rails runner
BOOT="$(openssl rand -hex 24)"
printf 'PRIVATE-TOKEN: %s\n' "$BOOT" > "$TMP/auth.hdr"
log "creating a temporary admin token on $VULCAN_SSH (rails runner takes about a minute)"
read -r -a SSH_EXTRA <<< "${SSH_OPTS:-}"
# The heredoc is expanded HERE on purpose: the token is generated on this machine.
# shellcheck disable=SC2087
ssh -o BatchMode=yes -i "$SSH_KEY" "${SSH_EXTRA[@]}" "$VULCAN_SSH" \
  'docker exec -i cn-gitlab-gitlab-1 gitlab-rails runner -' <<RUBY || die "could not create the bootstrap token"
u = User.find_by_username!('root')
u.personal_access_tokens.where(name: 'cn-gitlab-bootstrap').find_each(&:revoke!)
t = u.personal_access_tokens.create(name: 'cn-gitlab-bootstrap', scopes: ['api', 'admin_mode'], expires_at: 2.days.from_now)
t.set_token('${BOOT}')
t.save!
puts 'bootstrap token ready'
RUBY

api() {  # api METHOD PATH [JSON-BODY] -> body on stdout; dies on an HTTP error
  local method="$1" path="$2" body="${3:-}" code
  local args=(-X "$method" -H "@$TMP/auth.hdr" -o "$TMP/resp" -w '%{http_code}')
  [[ -z "$body" ]] || args+=(-H 'Content-Type: application/json' -d "$body")
  code="$("${CURL[@]}" "${args[@]}" "$GITLAB_URL/api/v4$path")"
  [[ "$code" =~ ^2 ]] || die "$method $path -> HTTP $code: $(head -c 300 "$TMP/resp")"
  cat "$TMP/resp"
}
revoke_boot() { "${CURL[@]}" -X DELETE -H "@$TMP/auth.hdr" -o /dev/null "$GITLAB_URL/api/v4/personal_access_tokens/self" || true; }
trap 'revoke_boot; rm -rf "$TMP"' EXIT

version="$(api GET /version | py 'import json,sys; print(json.load(sys.stdin)["version"])')"
log "connected to GitLab $version at $GITLAB_URL"

# ── 2. instance settings
log "instance settings: sign-up off, Auto DevOps off, private by default"
api PUT /application/settings '{"signup_enabled": false, "auto_devops_enabled": false,
  "default_project_visibility": "private", "default_group_visibility": "private",
  "restricted_visibility_levels": ["public"]}' >/dev/null

# ── 3. mirror-bot and its token
uid="$(api GET "/users?username=$BOT_USER" | py 'import json,sys; d=json.load(sys.stdin); print(d[0]["id"] if d else "")')"
if [[ -z "$uid" ]]; then
  log "creating user $BOT_USER"
  uid="$(api POST /users "{\"username\": \"$BOT_USER\", \"name\": \"GitHub mirror\",
    \"email\": \"$BOT_USER@${GITLAB_URL#https://}\", \"force_random_password\": true,
    \"skip_confirmation\": true, \"can_create_group\": true, \"projects_limit\": 100000}" \
    | py 'import json,sys; print(json.load(sys.stdin)["id"])')"
fi
old_tokens="$(api GET "/personal_access_tokens?user_id=$uid&revoked=false&per_page=100" \
  | py 'import json,sys; print(" ".join(str(t["id"]) for t in json.load(sys.stdin) if t["name"]=="github-mirror" and t.get("active")))')"
runners="$(api GET '/runners/all?type=instance_type&per_page=100' \
  | py 'import json,sys; print(" ".join(str(r["id"]) for r in json.load(sys.stdin) if r.get("description") in ("vulcan-default","vulcan-docker-build")))')"
if [[ -n "$old_tokens$runners" ]] && (( ! ROTATE )); then
  die "already bootstrapped (mirror token ids: ${old_tokens:-none}; runner ids: ${runners:-none}).
       The tokens are in Kauket as vulcan.cn_gitlab_tokens_env. Use --rotate to revoke them and mint new ones."
fi
for id in $old_tokens; do api DELETE "/personal_access_tokens/$id" >/dev/null; echo "  revoked mirror token $id"; done
for id in $runners;    do api DELETE "/runners/$id" >/dev/null;                echo "  deleted runner $id"; done

expires="$(py 'import datetime; print((datetime.date.today()+datetime.timedelta(days=364)).isoformat())')"
log "minting the $BOT_USER token (expires $expires)"
mirror_token="$(api POST "/users/$uid/personal_access_tokens" \
  "{\"name\": \"github-mirror\", \"scopes\": [\"api\", \"write_repository\"], \"expires_at\": \"$expires\"}" \
  | py 'import json,sys; print(json.load(sys.stdin)["token"])')"

# ── 4. runners
new_runner() {  # new_runner DESCRIPTION RUN_UNTAGGED TAGS
  api POST /user/runners "{\"runner_type\": \"instance_type\", \"description\": \"$1\",
    \"run_untagged\": $2, \"tag_list\": \"$3\", \"locked\": false, \"access_level\": \"not_protected\"}" \
    | py 'import json,sys; print(json.load(sys.stdin)["token"])'
}
log "creating the two instance runners"
runner_default="$(new_runner vulcan-default true '')"
runner_build="$(new_runner vulcan-docker-build false docker-build)"

# ── 5. write the tokens, drop the admin token
( umask 077
  cat > "$OUT" <<ENV
# cn-gitlab — tokens minted by GitLab itself (scripts/bootstrap.sh, $(date +%F)).
# Kauket: vulcan.cn_gitlab_tokens_env -> /home/gonzalo/cn-gitlab/tokens.env (0600)
# mirror-bot personal access token (api, write_repository); expires $expires
GITLAB_MIRROR_TOKEN=$mirror_token
# runner authentication tokens (runner/config.toml is rendered from these)
RUNNER_TOKEN_DEFAULT=$runner_default
RUNNER_TOKEN_BUILD=$runner_build
ENV
)
revoke_boot
trap 'rm -rf "$TMP"' EXIT
log "wrote $OUT and revoked the temporary admin token"

cat <<NEXT

Next, on this Mac:
  kauket add vulcan.cn_gitlab_tokens_env ./$OUT --dest /home/gonzalo/cn-gitlab/tokens.env --mode 0600$( (( ROTATE )) && echo ' --force')
  rm ./$OUT
Then on vulcan:
  cd ~/cn-gitlab && kauket get vulcan.cn_gitlab_tokens_env$( (( ROTATE )) && echo ' --force') && ./setup.sh
The mirror token expires on $expires; the MirrorTokenExpiring alert fires 30 days before.
NEXT
