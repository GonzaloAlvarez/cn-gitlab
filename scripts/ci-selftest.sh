#!/usr/bin/env bash
# cn-gitlab/scripts/ci-selftest.sh — end-to-end CI check. Run on vulcan:
#   ./scripts/ci-selftest.sh [--keep | --sweep]
#
# Creates a throwaway private project as mirror-bot, pushes four jobs to it and
# waits for the pipeline:
#   plain         untagged job on vulcan-default: clone, name resolution, root CA
#   with-service  a job with a Postgres service container
#   build-image   tagged docker-build: docker build, push to the registry, pull back
#   pages         a Pages deployment (access control applies: the project is private)
# Then checks the image in the registry and the Pages URL, and deletes the
# project (unless --keep). Use it after the first install and after upgrades
# of GitLab, the runner or the CI daemon.
#   --sweep   run nothing: delete self-test projects that earlier runs left
#             behind in mirror-bot's own namespace (--keep, or an interrupted run)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
KEEP=0
SWEEP=0
case "${1:-}" in
  "") ;;
  --keep) KEEP=1 ;;
  --sweep) SWEEP=1 ;;
  -h|--help) sed -n '/^#!/d; /^[^#]/q; s/^# \{0,1\}//p' "$0"; exit 0 ;;
  *) echo "unknown argument: $1 (try --help)" >&2; exit 2 ;;
esac
log() { printf '\n\033[1;36m[ci-selftest]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }
env_get() { grep -hE "^${1}=" "${2:-.env}" 2>/dev/null | head -1 | cut -d= -f2- || true; }
py() { python3 -c "$@"; }

TOKEN="$(env_get GITLAB_MIRROR_TOKEN tokens.env)"
[[ -n "$TOKEN" ]] || die "tokens.env has no GITLAB_MIRROR_TOKEN (run scripts/bootstrap.sh first)"
G="https://$(env_get GITLAB_HOST)"
REG="$(env_get REGISTRY_HOST)"
T="$(mktemp -d)"; chmod 0700 "$T"
printf 'PRIVATE-TOKEN: %s\n' "$TOKEN" > "$T/auth.hdr"
PID=""
# GitLab refuses to delete a project that still holds container registry tags
# (HTTP 400), and the image job pushes one. Delete the tags one by one first:
# that is synchronous, while deleting a whole registry repository is queued
# for a worker that runs every few minutes. Then delete the project, and say
# so when it did not work.
delete_project() {  # <project id or url-encoded path>
  local p="$1" ids id tag code="" i
  ids="$(curl -sS -m 20 -H "@$T/auth.hdr" "$G/api/v4/projects/$p/registry/repositories" \
        | python3 -c 'import json,sys; print(" ".join(str(r["id"]) for r in json.load(sys.stdin)))' 2>/dev/null || true)"
  for id in $ids; do
    for tag in $(curl -sS -m 20 -H "@$T/auth.hdr" "$G/api/v4/projects/$p/registry/repositories/$id/tags?per_page=100" \
                 | python3 -c 'import json,sys; print(" ".join(t["name"] for t in json.load(sys.stdin)))' 2>/dev/null || true); do
      curl -sS -m 30 -X DELETE -H "@$T/auth.hdr" -o /dev/null "$G/api/v4/projects/$p/registry/repositories/$id/tags/$tag" || true
    done
  done
  for i in $(seq 1 12); do
    code="$(curl -sS -m 30 -X DELETE -H "@$T/auth.hdr" -o /dev/null -w '%{http_code}' "$G/api/v4/projects/$p" || true)"
    [[ "$code" =~ ^(202|204|404)$ ]] && { echo "  project deleted"; return 0; }
    [[ "$code" == 400 && -n "$ids" ]] || break   # 400 = GitLab still sees registry tags
    sleep 5
  done
  echo "  WARNING: could not delete the self-test project (HTTP $code): remove it in GitLab, or re-run with --sweep" >&2
  return 1
}
cleanup() {
  if [[ -n "$PID" ]] && (( ! KEEP )); then delete_project "$PID" || true; fi
  rm -rf "$T"
}
trap cleanup EXIT

if (( SWEEP )); then
  log "leftover self-test projects"
  curl -sS -m 30 -H "@$T/auth.hdr" "$G/api/v4/projects?owned=true&search=ci-selftest-&per_page=100" > "$T/left.json"
  # Only this script's own naming, only in a personal namespace, only if not already scheduled for deletion.
  left="$(py 'import json,re,sys
for p in json.load(open(sys.argv[1])):
    if re.fullmatch(r"ci-selftest-\d{8}-\d{6}", p["path"]) and p["namespace"]["kind"] == "user" and not p.get("marked_for_deletion_on"):
        print(p["id"], p["path_with_namespace"])' "$T/left.json")"
  [[ -n "$left" ]] || { echo "  none"; exit 0; }
  rc=0
  while read -r id path; do
    echo "  $path"
    # The README written by this script is the proof that it is a throwaway.
    if curl -sS -m 20 -H "@$T/auth.hdr" "$G/api/v4/projects/$id/repository/files/README.md/raw?ref=main" \
         | grep -q 'CI self-test project created by cn-gitlab/scripts/ci-selftest.sh'; then
      delete_project "$id" || rc=1
    else
      echo "  not a self-test project by its README: left alone"
    fi
  done <<<"$left"
  exit "$rc"
fi
api() {  # api METHOD PATH [JSON]
  local method="$1" path="$2" body="${3:-}" code
  local args=(-sS -m 60 -X "$method" -H "@$T/auth.hdr" -o "$T/resp" -w '%{http_code}')
  [[ -z "$body" ]] || args+=(-H 'Content-Type: application/json' -d "$body")
  code="$(curl "${args[@]}" "$G/api/v4$path")"
  [[ "$code" =~ ^2 ]] || die "$method $path -> HTTP $code: $(head -c 300 "$T/resp")"
  cat "$T/resp"
}

name="ci-selftest-$(date +%Y%m%d-%H%M%S)"
log "creating project $name"
api POST /projects "{\"name\": \"$name\", \"visibility\": \"private\", \"initialize_with_readme\": false}" > "$T/project.json"
PID="$(py 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$T/project.json")"
PATHNS="$(py 'import json,sys; print(json.load(open(sys.argv[1]))["path_with_namespace"])' "$T/project.json")"

mkdir "$T/repo" && cd "$T/repo"
git init -q -b main
cat > README.md <<'EOF'
CI self-test project created by cn-gitlab/scripts/ci-selftest.sh. Safe to delete.
EOF
cat > Dockerfile <<'EOF'
FROM alpine:3.24
RUN echo "built by the cn-gitlab CI self-test" > /selftest.txt
CMD ["cat", "/selftest.txt"]
EOF
cat > index.html <<'EOF'
<!doctype html><title>cn-gitlab CI self-test</title><p>pages ok</p>
EOF
cat > .gitlab-ci.yml <<'EOF'
stages: [test, build, deploy]

plain:
  stage: test
  script:
    - echo "runner $CI_RUNNER_DESCRIPTION"
    - test -f README.md
    - getent hosts "$CI_SERVER_HOST"
    - test -s /etc/step-ca/root_ca.crt
    - if [ -S /var/run/docker.sock ]; then echo "the default runner must not have a docker socket"; exit 1; fi

with-service:
  stage: test
  image: postgres:17-alpine
  services: [postgres:17-alpine]
  variables:
    POSTGRES_PASSWORD: selftest
  script:
    - for i in $(seq 1 30); do pg_isready -h postgres -q && break; sleep 2; done
    - PGPASSWORD=selftest psql -h postgres -U postgres -tAc 'select 1'

build-image:
  stage: build
  tags: [docker-build]
  script:
    - docker info --format 'CI daemon {{.ServerVersion}}'
    - echo "$CI_REGISTRY_PASSWORD" | docker login -u "$CI_REGISTRY_USER" --password-stdin "$CI_REGISTRY"
    - docker build -t "$CI_REGISTRY_IMAGE:selftest" .
    - docker push "$CI_REGISTRY_IMAGE:selftest"
    - docker rmi "$CI_REGISTRY_IMAGE:selftest"
    - docker pull "$CI_REGISTRY_IMAGE:selftest"
    - docker run --rm "$CI_REGISTRY_IMAGE:selftest"

pages:
  stage: deploy
  script:
    - mkdir -p public && cp index.html public/
  artifacts:
    paths: [public]
EOF
git add -A
git -c user.name="ci-selftest" -c user.email="ci-selftest@localhost" commit -q -m "CI self-test"
cred="$(printf 'mirror-bot:%s' "$TOKEN" | base64 | tr -d '\n')"
log "pushing to $G/$PATHNS.git"
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="http.$G/.extraheader" GIT_CONFIG_VALUE_0="Authorization: Basic $cred" \
  git push -q "$G/$PATHNS.git" main
cd - >/dev/null

# A configuration error fails the pipeline at creation with no jobs and no
# trace; ask the linter so the reason is printed here.
api GET "/projects/$PID/ci/lint?ref=main" > "$T/lint.json"
py 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("valid") else "CI config invalid: " + "; ".join(d.get("errors") or ["unknown error"]))' "$T/lint.json" \
  || { KEEP=0; die "the self-test's own .gitlab-ci.yml was rejected by this GitLab version (see above)"; }

log "waiting for the pipeline (up to 20 minutes; the first run pulls images)"
status=""; pipeline=""
for i in $(seq 1 120); do
  api GET "/projects/$PID/pipelines?per_page=1" > "$T/pipes.json"
  pipeline="$(py 'import json,sys; d=json.load(open(sys.argv[1])); print(d[0]["id"] if d else "")' "$T/pipes.json")"
  status="$(py 'import json,sys; d=json.load(open(sys.argv[1])); print(d[0]["status"] if d else "none")' "$T/pipes.json")"
  case "$status" in success|failed|canceled|skipped) break ;; esac
  (( i % 6 == 0 )) && echo "  pipeline ${pipeline:-?}: $status"
  sleep 10
done
[[ -n "$pipeline" ]] || die "no pipeline was created (is CI enabled? is a runner online?)"
api GET "/projects/$PID/pipelines/$pipeline/jobs?per_page=50" > "$T/jobs.json"
py '
import json, sys
for j in sorted(json.load(open(sys.argv[1])), key=lambda j: j["id"]):
    r = (j.get("runner") or {}).get("description", "-")
    print("  %-13s %-9s runner=%-20s %.0fs" % (j["name"], j["status"], r, j.get("duration") or 0))
' "$T/jobs.json"
if [[ "$status" != success ]]; then
  for jid in $(py 'import json,sys; print(" ".join(str(j["id"]) for j in json.load(open(sys.argv[1])) if j["status"]=="failed"))' "$T/jobs.json"); do
    echo "--- trace of failed job $jid (last 25 lines)"; api GET "/projects/$PID/jobs/$jid/trace" | tail -25
  done
  KEEP=1
  die "pipeline $pipeline finished as '$status' (project kept for inspection: $G/$PATHNS)"
fi

log "registry and Pages"
api GET "/projects/$PID/registry/repositories?tags=true" > "$T/reg.json"
py 'import json,sys; d=json.load(open(sys.argv[1])); print("  registry:", [r["location"] + ":" + ",".join(t["name"] for t in r.get("tags", [])) for r in d] or "NO IMAGE FOUND")' "$T/reg.json"
grep -q selftest "$T/reg.json" || die "the image is not in the registry ($REG)"
api GET "/projects/$PID/pages" > "$T/pages.json"
purl="$(py 'import json,sys; print(json.load(open(sys.argv[1]))["url"])' "$T/pages.json")"
pcode="$(curl -s -o /dev/null -m 20 -w '%{http_code} %{redirect_url}' "$purl" || true)"
echo "  pages URL: $purl"
echo "  anonymous request: ${pcode:0:90}"
[[ "$pcode" == 302* && "$pcode" == *"/projects/auth"* ]] || die "a private project's Pages site should redirect an anonymous visitor to sign in"
log "PASS: pipeline $pipeline succeeded, image pushed and pulled, Pages deployed behind access control"
