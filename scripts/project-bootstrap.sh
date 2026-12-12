#!/usr/bin/env bash
# cn-gitlab/scripts/project-bootstrap.sh — create (or converge) a GitLab-native
# private project: one that lives ONLY here, is not mirrored from GitHub, and
# is built by this instance's CI. Run on the OPERATOR MAC.
#
#   ./scripts/project-bootstrap.sh apps/moboutline
#   ./scripts/project-bootstrap.sh apps/moboutline --variables ./ci-vars.env
#
# What it does (idempotent; safe to re-run):
#   1. creates a short-lived admin token for `root` through one rails-runner
#      call on vulcan (the value is generated here and sent on stdin, never
#      printed) and revokes it on exit — the bootstrap.sh pattern, because the
#      instance keeps no long-lived admin token. It expires in two days as a
#      backstop: GitLab expiry is a DATE in the instance's time zone, and a
#      one-day token minted in the evening is already expired in UTC.
#   2. group <group> (private), with OWNER as Owner
#   3. project <group>/<project>: private, topic `gitlab-primary` (so the GitHub
#      mirror can never adopt it, even if a same-named GitHub repo ever gets a
#      dev-<group> topic), Auto DevOps off, job timeout JOB_TIMEOUT seconds
#   4. protected tag `v*` (protected CI variables reach tag pipelines only for
#      protected tags)
#   5. registers SSH_PUBKEY on OWNER's account when no key is registered that
#      matches it, so `git push ssh://git@<host>:2222/<group>/<project>.git` works
#   6. with --variables FILE: sets every KEY=VALUE line as a protected + masked
#      CI/CD variable of the project (values never printed)
#
# The group must NOT be one the GitHub mirror manages (a `dev-<name>` topic on
# GitHub maps to group <name>: cloudnet, amun, core); the script refuses those.
#
# Env: OWNER (default akadmin), SSH_PUBKEY (default the operator's main key),
#      JOB_TIMEOUT (default 2700), GITLAB_URL, VULCAN_SSH, SSH_KEY, PKI_ROOT_URL,
#      SSH_OPTS / CURL_OPTS for away-from-home runs (see bootstrap.sh).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

TARGET=""
VARS_FILE=""
while (( $# )); do
  case "$1" in
    --variables) VARS_FILE="${2:?--variables needs a file}"; shift 2 ;;
    -h|--help) sed -n '/^#!/d; /^[^#]/q; s/^# \{0,1\}//p' "$0"; exit 0 ;;
    -*) echo "unknown option: $1 (try --help)" >&2; exit 2 ;;
    *) TARGET="$1"; shift ;;
  esac
done

GITLAB_URL="${GITLAB_URL:-https://gitlab.lab.gn.al}"
VULCAN_SSH="${VULCAN_SSH:-gonzalo@vulcan.lan}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/gonzalo_main_private_key.pem}"
PKI_ROOT_URL="${PKI_ROOT_URL:-http://pki.lan/cert/ca.crt}"
OWNER="${OWNER:-akadmin}"
SSH_PUBKEY="${SSH_PUBKEY:-$HOME/.ssh/gonzalo_main_private_key.pem.pub}"
JOB_TIMEOUT="${JOB_TIMEOUT:-2700}"
MIRROR_GROUPS="cloudnet amun core"

log() { printf '\n\033[1;36m[project]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }
py()  { python3 -c "$@"; }

[[ "$TARGET" =~ ^[a-z0-9][a-z0-9_-]*/[a-z0-9][a-z0-9_.-]*$ ]] || die "usage: $0 <group>/<project> [--variables FILE]"
GROUP="${TARGET%%/*}"
PROJECT="${TARGET#*/}"
for g in $MIRROR_GROUPS; do
  [[ "$GROUP" != "$g" ]] || die "group '$GROUP' belongs to the GitHub mirror; pick another group for a GitLab-native project"
done
[[ -z "$VARS_FILE" || -r "$VARS_FILE" ]] || die "cannot read $VARS_FILE"
[[ -r "$SSH_PUBKEY" ]] || die "cannot read $SSH_PUBKEY"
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
  'docker exec -i cn-gitlab-gitlab-1 gitlab-rails runner -' <<RUBY || die "could not create the temporary token"
u = User.find_by_username!('root')
u.personal_access_tokens.where(name: 'cn-gitlab-project-bootstrap').find_each(&:revoke!)
t = u.personal_access_tokens.create(name: 'cn-gitlab-project-bootstrap', scopes: ['api', 'admin_mode'], expires_at: 2.days.from_now)
t.set_token('${BOOT}')
t.save!
puts 'temporary token ready'
RUBY

CODE=""
call() {  # call METHOD PATH [JSON-BODY] -> sets CODE, body in $TMP/resp (never dies)
  local method="$1" path="$2" body="${3:-}"
  local args=(-X "$method" -H "@$TMP/auth.hdr" -o "$TMP/resp" -w '%{http_code}')
  [[ -z "$body" ]] || args+=(-H 'Content-Type: application/json' -d "$body")
  CODE="$("${CURL[@]}" "${args[@]}" "$GITLAB_URL/api/v4$path")"
}
api() {  # api METHOD PATH [JSON-BODY] -> body on stdout; dies on an HTTP error
  call "$@"
  [[ "$CODE" =~ ^2 ]] || die "$1 $2 -> HTTP $CODE: $(head -c 300 "$TMP/resp")"
  cat "$TMP/resp"
}
field() { py 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get(sys.argv[2], "") if isinstance(d, dict) else "")' "$TMP/resp" "$1"; }
revoke_boot() { "${CURL[@]}" -X DELETE -H "@$TMP/auth.hdr" -o /dev/null "$GITLAB_URL/api/v4/personal_access_tokens/self" || true; }
trap 'revoke_boot; rm -rf "$TMP"' EXIT

version="$(api GET /version | py 'import json,sys; print(json.load(sys.stdin)["version"])')"
log "connected to GitLab $version at $GITLAB_URL"

owner_id="$(api GET "/users?username=$OWNER" | py 'import json,sys; d=json.load(sys.stdin); print(d[0]["id"] if d else "")')"
[[ -n "$owner_id" ]] || die "no GitLab user '$OWNER' (accounts are created by the first Authentik sign-in)"

# ── 2. group
call GET "/groups/$GROUP"
if [[ "$CODE" == 404 ]]; then
  log "creating group $GROUP (private)"
  api POST /groups "{\"name\": \"$GROUP\", \"path\": \"$GROUP\", \"visibility\": \"private\"}" >/dev/null
elif [[ ! "$CODE" =~ ^2 ]]; then
  die "GET /groups/$GROUP -> HTTP $CODE"
else
  echo "  ✓ group $GROUP exists"
fi
group_id="$(field id)"
call POST "/groups/$group_id/members" "{\"user_id\": $owner_id, \"access_level\": 50}"
case "$CODE" in
  2*)  echo "  + $OWNER is Owner of $GROUP" ;;
  409) echo "  ✓ $OWNER already a member of $GROUP" ;;
  *)   die "adding $OWNER to $GROUP -> HTTP $CODE: $(head -c 200 "$TMP/resp")" ;;
esac

# ── 3. project
settings="\"visibility\": \"private\", \"topics\": [\"gitlab-primary\"], \"build_timeout\": $JOB_TIMEOUT,
  \"auto_devops_enabled\": false, \"container_registry_access_level\": \"enabled\", \"packages_enabled\": true"
call GET "/projects/$GROUP%2F$PROJECT"
if [[ "$CODE" == 404 ]]; then
  log "creating project $GROUP/$PROJECT (private)"
  api POST /projects "{\"name\": \"$PROJECT\", \"path\": \"$PROJECT\", \"namespace_id\": $group_id, $settings}" >/dev/null
elif [[ ! "$CODE" =~ ^2 ]]; then
  die "GET /projects/$GROUP%2F$PROJECT -> HTTP $CODE"
else
  project_id="$(field id)"
  api PUT "/projects/$project_id" "{$settings}" >/dev/null
  echo "  ✓ project $GROUP/$PROJECT exists (settings converged)"
fi
project_id="$(field id)"
ssh_url="$(field ssh_url_to_repo)"
web_url="$(field web_url)"

# ── 4. protected tag v*
call POST "/projects/$project_id/protected_tags" '{"name": "v*", "create_access_level": 40}'
case "$CODE" in
  2*)      echo "  + protected tag v*" ;;
  409|422) echo "  ✓ protected tag v* already present" ;;
  *)       die "protecting tag v* -> HTTP $CODE: $(head -c 200 "$TMP/resp")" ;;
esac

# ── 5. the owner's SSH key
pub_body="$(awk '{print $2}' "$SSH_PUBKEY")"
has_key="$(api GET "/users/$owner_id/keys?per_page=100" \
  | py 'import json,sys; want=sys.argv[1]; print("yes" if any(k["key"].split()[1]==want for k in json.load(sys.stdin) if len(k["key"].split())>1) else "no")' "$pub_body")"
if [[ "$has_key" == yes ]]; then
  echo "  ✓ $OWNER already has $(basename "$SSH_PUBKEY") registered"
else
  py 'import json,sys; print(json.dumps({"title": sys.argv[1], "key": open(sys.argv[2]).read().strip()}))' \
    "operator-mac $(basename "$SSH_PUBKEY" .pub)" "$SSH_PUBKEY" > "$TMP/key.json"
  code="$("${CURL[@]}" -X POST -H "@$TMP/auth.hdr" -H 'Content-Type: application/json' -d "@$TMP/key.json" \
    -o "$TMP/resp" -w '%{http_code}' "$GITLAB_URL/api/v4/users/$owner_id/keys")"
  [[ "$code" =~ ^2 ]] || die "registering the SSH key -> HTTP $code: $(head -c 200 "$TMP/resp")"
  echo "  + registered $(basename "$SSH_PUBKEY") on $OWNER"
fi

# ── 6. CI/CD variables (protected + masked; values never printed)
if [[ -n "$VARS_FILE" ]]; then
  log "setting CI/CD variables from $VARS_FILE"
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == *=* ]] || die "not KEY=VALUE: ${line%%[= ]*}…"
    key="${line%%=*}"; value="${line#*=}"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "bad variable name: $key"
    py 'import json,sys; print(json.dumps({"key": sys.argv[1], "value": sys.argv[2], "protected": True, "masked": True, "variable_type": "env_var"}))' \
      "$key" "$value" > "$TMP/var.json"
    code="$("${CURL[@]}" -X PUT -H "@$TMP/auth.hdr" -H 'Content-Type: application/json' -d "@$TMP/var.json" \
      -o "$TMP/resp" -w '%{http_code}' "$GITLAB_URL/api/v4/projects/$project_id/variables/$key")"
    if [[ "$code" == 404 ]]; then
      code="$("${CURL[@]}" -X POST -H "@$TMP/auth.hdr" -H 'Content-Type: application/json' -d "@$TMP/var.json" \
        -o "$TMP/resp" -w '%{http_code}' "$GITLAB_URL/api/v4/projects/$project_id/variables")"
      verb="+"
    else
      verb="✓"
    fi
    [[ "$code" =~ ^2 ]] || die "variable $key -> HTTP $code: $(py 'import json,sys; print(json.load(open(sys.argv[1])).get("message",""))' "$TMP/resp" 2>/dev/null | head -c 200)"
    echo "  $verb $key (protected, masked)"
  done < "$VARS_FILE"
fi

revoke_boot
trap 'rm -rf "$TMP"' EXIT
log "done; temporary admin token revoked"

cat <<NEXT

  project : $web_url  (id $project_id)
  clone   : ${ssh_url:-ssh://git@${GITLAB_URL#https://}:2222/$GROUP/$PROJECT.git}
  check   : ssh -T -p 2222 -i ${SSH_PUBKEY%.pub} git@${GITLAB_URL#https://}
NEXT
