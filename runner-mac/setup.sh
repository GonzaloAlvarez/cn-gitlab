#!/bin/bash
# cn-gitlab/runner-mac/setup.sh — install (or converge) a GitLab runner on a
# Mac that builds what vulcan's Linux runners cannot (Xcode, the iOS
# Simulator). Run ON THAT MAC, as the user who is logged in at its console,
# after the runner's token is in place:
#
#   on the operator Mac:  scripts/project-bootstrap.sh <group>/<project> --runner <name> --runner-tags <tags>
#                         kauket add <host>.gitlab_runner_env ./runner-<name>.env --dest '~/.gitlab-runner/runner.env' --mode 0600
#   on this Mac:          kauket get <host>.gitlab_runner_env && runner-mac/setup.sh
#
# What it does (idempotent):
#   1. downloads the pinned gitlab-runner binary to ~/.local/bin (checksum
#      verified; keep the version at GitLab's minor, see README "Upgrading")
#   2. renders ~/.gitlab-runner/config.toml (0600) from the template and
#      ~/.gitlab-runner/runner.env
#   3. installs the LaunchAgent lab.gn.gitlab-runner and (re)starts it in the
#      login session
#   4. `gitlab-runner verify`
#
#   runner-mac/setup.sh --remove   stops the agent and removes the binary,
#                                  the agent and the configuration (not ~/ci)
#
# macOS ships bash 3.2: nothing here needs more.
set -euo pipefail
cd "$(dirname "$0")"

VERSION=19.6.2
SHA256=5aee4f73724f0b37e9b2fefaf18ec23b97d6651d22e5031314600927f0275112   # binaries/gitlab-runner-darwin-arm64
URL="https://gitlab-runner-downloads.s3.amazonaws.com/v$VERSION/binaries/gitlab-runner-darwin-arm64"

BIN="$HOME/.local/bin/gitlab-runner"
CONF_DIR="$HOME/.gitlab-runner"
ENV_FILE="$CONF_DIR/runner.env"
LABEL=lab.gn.gitlab-runner
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"

log() { printf '\n[runner-mac] %s\n' "$*"; }
die() { printf '[FAIL] %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || die "this is for macOS"
[ "$(uname -m)" = arm64 ] || die "the pinned binary is for Apple silicon"

loaded() { launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; }
# `bootout` returns before the runner has ended (it first finishes or gives up
# its job), and launchd refuses to load the agent again until it has
# ("Bootstrap failed: 5: Input/output error"): wait for it to be gone.
stop_agent() {
  loaded || return 0
  launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
  local i=0
  while loaded && [ "$i" -lt 90 ]; do sleep 1; i=$((i + 1)); done
  ! loaded || die "the agent did not stop within 90 s"
}

if [ "${1:-}" = --remove ]; then
  stop_agent
  rm -f "$PLIST" "$BIN" "$CONF_DIR/config.toml" "$ENV_FILE"
  echo "removed the agent, the binary and the configuration; ~/ci (builds) is left"
  exit 0
fi

[ -r "$ENV_FILE" ] || die "$ENV_FILE is missing (kauket get <host>.gitlab_runner_env)"
RUNNER_NAME=""; GITLAB_URL=""; RUNNER_TOKEN=""
while IFS='=' read -r key value; do
  case "$key" in
    RUNNER_NAME) RUNNER_NAME="$value" ;;
    GITLAB_URL) GITLAB_URL="$value" ;;
    RUNNER_TOKEN) RUNNER_TOKEN="$value" ;;
  esac
done < "$ENV_FILE"
[ -n "$RUNNER_NAME" ] && [ -n "$GITLAB_URL" ] && [ -n "$RUNNER_TOKEN" ] || die "$ENV_FILE needs RUNNER_NAME, GITLAB_URL and RUNNER_TOKEN"

# The canonical name carries a step-ca certificate on the LAN.
curl -sS -m 15 -o /dev/null "$GITLAB_URL/users/sign_in" \
  || die "$GITLAB_URL does not verify with this Mac's system trust (is the homelab root in the System keychain?)"

# The agent is restarted only when something it was started from has changed:
# a restart ends a job that is running.
RESTART=0

# ── 1. the binary
have=""
[ -x "$BIN" ] && have="$(shasum -a 256 "$BIN" | cut -d' ' -f1)"
if [ "$have" != "$SHA256" ]; then
  RESTART=1
  log "downloading gitlab-runner $VERSION"
  mkdir -p "$(dirname "$BIN")"
  tmp="$(mktemp)"
  curl -sSfL -m 300 -o "$tmp" "$URL"
  got="$(shasum -a 256 "$tmp" | cut -d' ' -f1)"
  [ "$got" = "$SHA256" ] || { rm -f "$tmp"; die "checksum mismatch for $URL"; }
  chmod 0755 "$tmp"
  stop_agent
  mv "$tmp" "$BIN"
fi
echo "  gitlab-runner $("$BIN" --version | sed -n 's/^Version: *//p')"

# ── 2. configuration (never printed)
mkdir -p "$CONF_DIR" "$HOME/ci/builds" "$HOME/ci/cache" "$HOME/Library/Logs" "$(dirname "$PLIST")"
chmod 0700 "$CONF_DIR"
render() {  # render TEMPLATE -> stdout, replacing ${NAME} for the four names below
  RUNNER_NAME="$RUNNER_NAME" GITLAB_URL="$GITLAB_URL" RUNNER_TOKEN="$RUNNER_TOKEN" \
    /usr/bin/python3 -c 'import os, sys
text = open(sys.argv[1]).read()
for name in ("RUNNER_NAME", "GITLAB_URL", "RUNNER_TOKEN", "HOME"):
    text = text.replace("${%s}" % name, os.environ[name])
sys.stdout.write(text)' "$1"
}
# The runner re-reads config.toml by itself; the file is replaced only when
# its content changes.
( umask 077; render config.toml.tmpl > "$CONF_DIR/config.toml.new" )
if cmp -s "$CONF_DIR/config.toml.new" "$CONF_DIR/config.toml" 2>/dev/null; then rm -f "$CONF_DIR/config.toml.new"
else mv "$CONF_DIR/config.toml.new" "$CONF_DIR/config.toml"; echo "  config.toml updated"; fi
render gitlab-runner.plist.tmpl > "$PLIST.new"
if cmp -s "$PLIST.new" "$PLIST" 2>/dev/null; then rm -f "$PLIST.new"
else mv "$PLIST.new" "$PLIST"; RESTART=1; fi

# ── 3. the agent, in the login session
if loaded && [ "$RESTART" = 0 ]; then
  echo "  the agent is running and nothing it was started from changed: left alone"
else
  log "starting $LABEL in $DOMAIN"
  stop_agent
  started=0
  for attempt in 1 2 3 4 5; do
    if launchctl bootstrap "$DOMAIN" "$PLIST" 2>/dev/null; then started=1; break; fi
    sleep 3
  done
  [ "$started" = 1 ] \
    || die "could not start the agent in the login session. Is $(id -un) logged in at this Mac's screen? If so, run in Terminal there:  launchctl bootstrap $DOMAIN $PLIST"
fi

# ── 4. verify
sleep 3
if "$BIN" verify --config "$CONF_DIR/config.toml" 2>&1 | grep -q 'is valid'; then
  echo "  GitLab accepts the runner's token"
else
  die "GitLab does not accept the runner's token (was the runner rotated or deleted? see ~/Library/Logs/gitlab-runner.log)"
fi
launchctl print "$DOMAIN/$LABEL" 2>/dev/null | sed -n 's/^[[:space:]]*\(state = .*\)/  agent \1/p' | head -n 1
echo "  log: ~/Library/Logs/gitlab-runner.log"
