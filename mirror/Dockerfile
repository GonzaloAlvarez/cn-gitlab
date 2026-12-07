# cn-gitlab github-mirror — a tiny image with git and python3. The script is
# NOT baked in: ./mirror is bind-mounted at /app, so a `git pull` of this repo
# is picked up by the next run without a rebuild. Built locally by
# `docker compose build github-mirror` (labelled out of Watchtower).
FROM alpine:3.24
RUN apk add --no-cache git python3 ca-certificates
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
# One run every MIRROR_INTERVAL seconds. A failed run never ends the loop:
# the outcome is in the textfile metrics and the next run retries.
CMD ["/bin/sh", "-c", "while true; do python3 /app/github_mirror.py || true; sleep \"${MIRROR_INTERVAL:-600}\"; done"]
