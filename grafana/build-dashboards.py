#!/usr/bin/env python3
"""Generate the GitLab dashboard for the VPS Grafana (grafana.lab.gn.al).

    ./grafana/build-dashboards.py [path/to/cn-root-docker]

Writes grafana/dist/gitlab.json and, when a cn-root-docker checkout is found
(default: ../cn-root-docker next to this repo), copies it to
tailnet/grafana/provisioning/dashboards/gitlab.json there (uid: gitlab; keep
it stable). Nothing on vulcan consumes it.

Where the numbers come from (all on the VPS plane, stack="cn-gitlab"):
  - job `gitlab`: federation of an allowlist from GitLab's bundled Prometheus
    (gitlab.ts.gn.al:9090/federate). The source `job` label is kept, so
    job="nginx", "postgres", "gitlab-runner" ... are GitLab's own scrape jobs.
    A panel that shows "No data" for a federated metric usually means the
    metric is missing from `match[]` in
    cn-root-docker/tailnet/prometheus/prometheus.yml: add it there, not here.
  - job `gitlab-textfile`: github_mirror_* (mirror loop), gitlab_backup_*,
    gitlab_restore_test_*, gitlab_update_* (scripts/).
  - job `blackbox-tailnet-http`: probes of the canonical URLs.
  - Loki: {stack="cn-gitlab"}.
The host itself (CPU, disks, SMART) is on the other plane: dashboard
"vulcan.lan overview" on grafana.kaiser.lan (cn-vulcan/grafana).
Thresholds follow the alert group cn-gitlab in cn-root-docker's alerts.yml.
"""
import json, pathlib, sys

ROOT = pathlib.Path(__file__).resolve().parent
PROM = {"type": "prometheus", "uid": "prometheus"}
LOKI = {"type": "loki", "uid": "loki"}
S = 'stack="cn-gitlab"'
WEB = 'instance="https://gitlab.lab.gn.al/users/sign_in"'
REG = 'instance="https://registry.lab.gn.al/v2/"'
PROBES = 'instance=~"https://(gitlab|registry)\\\\.lab\\\\.gn\\\\.al/.*"'
DAY = 86400

GREEN = [{"color": "green", "value": None}]
BLUE = [{"color": "blue", "value": None}]
BAD0 = [{"color": "red", "value": None}, {"color": "green", "value": 1}]
BAD1 = [{"color": "green", "value": None}, {"color": "red", "value": 1}]
WARN1 = [{"color": "green", "value": None}, {"color": "orange", "value": 1}]


def vmap(**pairs):
    """Value mappings: vmap(**{"0": ("DOWN", "red"), "1": ("UP", "green")})."""
    return [{"type": "value", "options": {k: {"text": t, "color": c} for k, (t, c) in pairs.items()}}]


UPDOWN = vmap(**{"0": ("DOWN", "red"), "1": ("UP", "green")})


def older_than(warn, crit):
    return [{"color": "green", "value": None}, {"color": "orange", "value": warn}, {"color": "red", "value": crit}]


def less_than(crit, warn):
    return [{"color": "red", "value": None}, {"color": "orange", "value": crit}, {"color": "green", "value": warn}]


def q(expr, legend=None, ref="A", instant=False):
    t = {"datasource": PROM, "expr": expr, "refId": ref}
    if legend:
        t["legendFormat"] = legend
    if instant:
        t["instant"] = True
    return t


def row(pid, title, y):
    return {"id": pid, "type": "row", "title": title, "collapsed": False,
            "gridPos": {"x": 0, "y": y, "w": 24, "h": 1}, "panels": []}


def stat(pid, title, targets, x, y, w, h, unit=None, thresholds=None, decimals=None, mappings=None,
         color_mode="value", text_mode="auto", desc=None):
    fc = {"unit": unit} if unit else {}
    if decimals is not None:
        fc["decimals"] = decimals
    fc["thresholds"] = {"mode": "absolute", "steps": thresholds or GREEN}
    if mappings:
        fc["mappings"] = mappings
    panel = {"id": pid, "type": "stat", "title": title, "datasource": PROM, "targets": targets,
             "gridPos": {"x": x, "y": y, "w": w, "h": h},
             "fieldConfig": {"defaults": fc, "overrides": []},
             "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False},
                         "colorMode": color_mode, "graphMode": "none", "textMode": text_mode, "orientation": "auto"}}
    if desc:
        panel["description"] = desc
    return panel


def ts(pid, title, targets, x, y, w, h, unit=None, min_=None, max_=None, stack=False, thresholds=None,
       decimals=None, desc=None):
    fc = {"custom": {"lineWidth": 1, "fillOpacity": 10, "showPoints": "never"}}
    if stack:
        fc["custom"]["stacking"] = {"mode": "normal", "group": "A"}
    if unit:
        fc["unit"] = unit
    if decimals is not None:
        fc["decimals"] = decimals
    if min_ is not None:
        fc["min"] = min_
    if max_ is not None:
        fc["max"] = max_
    if thresholds:
        fc["thresholds"] = {"mode": "absolute", "steps": thresholds}
        fc["custom"]["thresholdsStyle"] = {"mode": "line"}
    panel = {"id": pid, "type": "timeseries", "title": title, "datasource": PROM, "targets": targets,
             "gridPos": {"x": x, "y": y, "w": w, "h": h},
             "fieldConfig": {"defaults": fc, "overrides": []},
             "options": {"legend": {"displayMode": "list", "placement": "bottom", "showLegend": True},
                         "tooltip": {"mode": "multi", "sort": "desc"}}}
    if desc:
        panel["description"] = desc
    return panel


def logs(pid, title, expr, x, y, w, h):
    return {"id": pid, "type": "logs", "title": title, "datasource": LOKI,
            "targets": [{"datasource": LOKI, "expr": expr, "refId": "A"}],
            "gridPos": {"x": x, "y": y, "w": w, "h": h},
            "options": {"showTime": True, "wrapLogMessage": True, "sortOrder": "Descending",
                        "dedupStrategy": "none", "enableLogDetails": True, "prettifyLogMessage": False}}


def gitlab():
    p = []
    y = 0
    # ── at a glance ──────────────────────────────────────────────────────
    p.append(row(1, "At a glance", y)); y += 1
    p.append(stat(2, "GitLab (tailnet)", [q(f'probe_success{{{WEB}}}')], 0, y, 3, 4, mappings=UPDOWN, thresholds=BAD0,
                  desc="Blackbox probe of https://gitlab.lab.gn.al/users/sign_in from the VPS, through traefik-lab and the ts-gitlab sidecar."))
    p.append(stat(3, "Registry (tailnet)", [q(f'probe_success{{{REG}}}')], 3, y, 3, 4, mappings=UPDOWN, thresholds=BAD0))
    p.append(stat(4, "Metrics federation", [q(f'up{{{S},job="gitlab"}}')], 6, y, 3, 4, mappings=UPDOWN, thresholds=BAD0,
                  desc="The VPS scraping GitLab's bundled Prometheus. DOWN while GitLab restarts or the sidecar is away; "
                       "every panel fed by GitLab's own metrics is then empty."))
    p.append(stat(5, "Components down",
                  [q(f'count(up{{{S},job!~"gitlab|gitlab-textfile"}} == 0) or vector(0)')], 9, y, 3, 4, thresholds=BAD1,
                  desc="GitLab's internal scrape targets (rails, sidekiq, gitaly, workhorse, nginx, postgres, redis, runner) that are down. "
                       "See \"Component status\" at the bottom."))
    p.append(stat(6, "GitLab version", [q(f'gitlab_build_info{{{S},job="gitlab-workhorse"}}', "{{version}}", instant=True)],
                  12, y, 3, 4, text_mode="name", thresholds=BLUE))
    p.append(stat(7, "Projects", [q(f'sum(gitlab_database_rows{{{S},query_name="projects"}})')], 15, y, 3, 4, thresholds=BLUE))
    p.append(stat(8, "Runner", [q(f'up{{{S},job="gitlab-runner"}}')], 18, y, 3, 4, mappings=UPDOWN, thresholds=BAD0,
                  desc="The gitlab-runner process (both runners: vulcan-default and vulcan-docker-build)."))
    p.append(stat(9, "CI jobs running", [q(f'sum(gitlab_runner_jobs{{{S},state!="idle"}}) or vector(0)')], 21, y, 3, 4, thresholds=BLUE))
    y += 4
    p.append(stat(10, "Mirror: last run",
                  [q(f'github_mirror_last_run_status{{{S}}}')], 0, y, 3, 4, thresholds=WARN1,
                  mappings=vmap(**{"0": ("OK", "green"), "1": ("SOME FAILED", "red"),
                                   "2": ("NOT CONFIGURED", "orange"), "3": ("API UNREACHABLE", "red")})))
    p.append(stat(11, "Mirror: since last full sync",
                  [q(f'time() - github_mirror_last_success_timestamp_seconds{{{S}}}')], 3, y, 3, 4, unit="s", decimals=0,
                  thresholds=older_than(1800, 3600),
                  desc="Time since a run in which every repository synced. The loop runs every 10 minutes; GitLabMirrorStale fires at 1 hour."))
    p.append(stat(12, "Mirror: repos tracked", [q(f'github_mirror_repos{{{S},state="tracked"}}')], 6, y, 3, 4, thresholds=BLUE))
    p.append(stat(13, "Mirror: scope", [q(f'github_mirror_github_authenticated{{{S}}}')], 9, y, 3, 4, thresholds=WARN1,
                  mappings=vmap(**{"0": ("PUBLIC ONLY", "orange"), "1": ("ALL REPOS", "green")}),
                  desc="PUBLIC ONLY = no GitHub token (GITHUB_MIRROR_TOKEN in vulcan.cn_gitlab_env): private repositories are not mirrored "
                       "and the anonymous API limit is 60 calls an hour."))
    p.append(stat(14, "Backup: age", [q(f'time() - gitlab_backup_last_success_timestamp_seconds{{{S}}}')], 12, y, 3, 4,
                  unit="s", decimals=1, thresholds=older_than(30 * 3600, 36 * 3600),
                  desc="Nightly gitlab-backup (02:00). GitLabBackupStale fires at 36 hours."))
    p.append(stat(15, "Backup: size", [q(f'gitlab_backup_size_bytes{{{S}}}')], 15, y, 3, 4, unit="bytes", decimals=1, thresholds=BLUE))
    p.append(stat(16, "Restore drill: age", [q(f'time() - gitlab_restore_test_last_success_timestamp_seconds{{{S}}}')], 18, y, 3, 4,
                  unit="s", decimals=0, thresholds=older_than(90 * DAY, 180 * DAY),
                  desc="Last successful scripts/restore-test.sh (run by hand)."))
    p.append(stat(17, "Updates", [q(f'max(gitlab_update_patch_available{{{S}}}) + 2 * max(gitlab_update_minor_available{{{S}}})')],
                  21, y, 3, 4, thresholds=WARN1,
                  mappings=vmap(**{"0": ("UP TO DATE", "green"), "1": ("PATCH", "orange"),
                                   "2": ("MINOR", "blue"), "3": ("PATCH + MINOR", "orange")}),
                  desc="scripts/update-check.sh, daily at 06:30. GitLab is pinned and Watchtower leaves it alone: upgrade with scripts/upgrade.sh."))
    y += 4

    # ── traffic ──────────────────────────────────────────────────────────
    p.append(row(20, "Traffic (GitLab's bundled nginx)", y)); y += 1
    p.append(ts(21, "Requests by status class",
                [q(f'sum by (code) (rate(nginx_vts_server_requests_total{{{S},host="*",code!="total"}}[5m]))', "{{code}}")],
                0, y, 12, 8, unit="reqps", min_=0, stack=True,
                desc="All three names (gitlab, registry, pages). Includes the probes and the runners' job polling, so it is never zero."))
    p.append(ts(22, "Requests by site",
                [q(f'sum by (host) (rate(nginx_vts_server_requests_total{{{S},host!~"\\\\*|localhost",code!="total"}}[5m]))', "{{host}}")],
                12, y, 8, 8, unit="reqps", min_=0))
    p.append(ts(23, "Server errors (5xx)",
                [q(f'sum(rate(nginx_vts_server_requests_total{{{S},host="*",code="5xx"}}[5m]))'
                   f' / sum(rate(nginx_vts_server_requests_total{{{S},host="*",code!="total"}}[5m])) * 100', "5xx share")],
                20, y, 4, 8, unit="percent", min_=0, decimals=1))
    y += 8

    # ── application ──────────────────────────────────────────────────────
    p.append(row(30, "Application", y)); y += 1
    p.append(ts(31, "Puma (web) threads",
                [q(f'sum(puma_active_connections{{{S}}})', "busy"),
                 q(f'sum(puma_queued_connections{{{S}}})', "queued (waiting for a thread)", ref="B"),
                 q(f'sum(puma_max_threads{{{S}}})', "capacity", ref="C")],
                0, y, 8, 7, unit="short", min_=0,
                desc="Queued above zero for long means the web tier is saturated (2 workers on this host)."))
    p.append(ts(32, "Sidekiq (background jobs)",
                [q(f'sum(sidekiq_running_jobs{{{S}}})', "running"),
                 q(f'sum(sidekiq_queue_size{{{S}}})', "queued", ref="B"),
                 q(f'max(sidekiq_concurrency{{{S}}})', "capacity", ref="C")],
                8, y, 8, 7, unit="short", min_=0))
    p.append(ts(33, "Sidekiq throughput",
                [q(f'sum(rate(sidekiq_jobs_processed_total{{{S}}}[5m])) * 60', "processed / min"),
                 q(f'sum(rate(sidekiq_jobs_failed_total{{{S}}}[5m])) * 60', "failed / min", ref="B"),
                 q(f'max(sidekiq_queue_latency_seconds{{{S}}})', "oldest queued job (s)", ref="C")],
                16, y, 8, 7, unit="short", min_=0, decimals=1))
    y += 7
    p.append(ts(34, "Memory by component",
                [q(f'sum by (job) (ruby_process_resident_memory_bytes{{{S}}})', "{{job}}"),
                 q(f'sum by (job) (process_resident_memory_bytes{{{S}}})', "{{job}}", ref="B")],
                0, y, 12, 8, unit="bytes", min_=0, stack=True,
                desc="gitlab-rails = Puma master + workers; gitlab-sidekiq; then the Go and C services. The host has 62 GB."))
    p.append(ts(35, "CPU by component",
                [q(f'sum by (job) (rate(ruby_process_cpu_seconds_total{{{S}}}[5m]))', "{{job}}"),
                 q(f'sum by (job) (rate(process_cpu_seconds_total{{{S}}}[5m]))', "{{job}}", ref="B")],
                12, y, 12, 8, unit="short", min_=0, stack=True, decimals=2,
                desc="CPU cores in use (1 = one core busy). CI job containers are not included: they run in the separate CI daemon; "
                     "see the host dashboard on grafana.kaiser.lan."))
    y += 8
    dbs = 'datname=~"gitlabhq_production|registry"'
    p.append(ts(36, "PostgreSQL database size", [q(f'pg_database_size_bytes{{{S},{dbs}}}', "{{datname}}")],
                0, y, 8, 7, unit="bytes", min_=0))
    p.append(ts(37, "PostgreSQL connections", [q(f'pg_stat_database_numbackends{{{S},{dbs}}}', "{{datname}}")],
                8, y, 8, 7, unit="short", min_=0))
    p.append(ts(38, "Redis",
                [q(f'redis_memory_used_bytes{{{S}}} / 1024 / 1024', "memory (MiB)"),
                 q(f'redis_connected_clients{{{S}}}', "clients", ref="B")],
                16, y, 8, 7, unit="short", min_=0, decimals=0))
    y += 7

    # ── CI ───────────────────────────────────────────────────────────────
    p.append(row(40, "CI (gitlab-runner on the dedicated CI daemon)", y)); y += 1
    p.append(ts(41, "Jobs running per runner",
                [q(f'sum by (runner_name) (gitlab_runner_jobs{{{S},state!="idle"}})', "{{runner_name}}"),
                 q(f'max(gitlab_runner_concurrent{{{S}}})', "limit (concurrent)", ref="B")],
                0, y, 8, 7, unit="short", min_=0, decimals=0,
                desc="Only the limit line is drawn while no job runs."))
    p.append(ts(42, "Jobs started (per hour)",
                [q(f'sum by (runner_name) (increase(gitlab_runner_jobs_total{{{S}}}[1h]))', "{{runner_name}}")],
                8, y, 8, 7, unit="short", min_=0, decimals=0))
    p.append(ts(43, "Average job duration",
                [q(f'sum by (runner_name) (increase(gitlab_runner_job_duration_seconds_sum{{{S}}}[1h]))'
                   f' / sum by (runner_name) (increase(gitlab_runner_job_duration_seconds_count{{{S}}}[1h]))', "{{runner_name}}")],
                16, y, 8, 7, unit="s", min_=0,
                desc="Over the last hour; empty for hours without a finished job."))
    y += 7
    p.append(ts(44, "Failed jobs (per hour, by reason)",
                [q(f'sum by (failure_reason) (increase(gitlab_runner_failed_jobs_total{{{S}}}[1h]))', "{{failure_reason}}")],
                0, y, 8, 6, unit="short", min_=0, decimals=0,
                desc="Empty until a job has failed since the runner started. script_failure is the job's own script; "
                     "runner_system_failure points at the runner or the CI daemon."))
    p.append(ts(45, "Runner log errors (per hour)",
                [q(f'sum by (level) (increase(gitlab_runner_errors_total{{{S},level!="warning"}}[1h]))', "{{level}}")],
                8, y, 8, 6, unit="short", min_=0, decimals=0))
    p.append(stat(46, "Stale builds", [q(f'max(ci_stale_builds{{{S}}})')], 16, y, 4, 6, thresholds=WARN1,
                  desc="Jobs GitLab considers stuck (pending or running without progress)."))
    p.append(stat(47, "Runner version", [q(f'gitlab_runner_version_info{{{S}}}', "{{version}}", instant=True)], 20, y, 4, 6,
                  text_mode="name", thresholds=BLUE,
                  desc="Kept on GitLab's minor version by scripts/upgrade.sh."))
    y += 6

    # ── mirror ───────────────────────────────────────────────────────────
    p.append(row(50, "GitHub mirror", y)); y += 1
    p.append(ts(51, "Repositories in the last run",
                [q(f'github_mirror_repos{{{S},state=~"tracked|unchanged|synced"}}', "{{state}}")],
                0, y, 8, 7, unit="short", min_=0, decimals=0,
                desc="tracked = repos with a dev-* topic; unchanged = refs already identical; synced = pushed in that run."))
    p.append(ts(52, "Exceptions in the last run",
                [q(f'github_mirror_repos{{{S},state!~"tracked|unchanged|synced"}}', "{{state}}")],
                8, y, 8, 7, unit="short", min_=0, decimals=0,
                desc="failed raises GitLabMirrorFailures. orphaned = a GitLab project whose GitHub repo lost its topic or is gone "
                     "(never deleted automatically). skipped_primary = projects flipped to GitLab-primary (topic gitlab-primary)."))
    p.append(ts(53, "Run duration", [q(f'github_mirror_run_duration_seconds{{{S}}}', "seconds")], 16, y, 4, 7, unit="s", min_=0))
    p.append(ts(54, "GitHub API calls left", [q(f'github_mirror_github_rate_limit_remaining{{{S}}}', "remaining")],
                20, y, 4, 7, unit="short", min_=0, decimals=0,
                desc="Per hourly window: 60 anonymous, 5000 with a token. At zero the run reports API UNREACHABLE and retries."))
    y += 7
    p.append(stat(55, "Mirror tokens expire in",
                  [q(f'github_mirror_token_expiry_timestamp_seconds{{{S}}} - time()', "{{token}}")], 0, y, 8, 4,
                  unit="s", decimals=0, text_mode="value_and_name", thresholds=less_than(14 * DAY, 30 * DAY),
                  desc="gitlab = the mirror-bot access token (rotate with scripts/bootstrap.sh); github appears once a GitHub token "
                       "with an expiry is set. GitLabMirrorTokenExpiring fires at 30 days."))
    p.append(stat(56, "Since last run", [q(f'time() - github_mirror_last_run_timestamp_seconds{{{S}}}')], 8, y, 4, 4,
                  unit="s", decimals=0, thresholds=older_than(1200, 3600)))
    p.append(stat(57, "Failed", [q(f'github_mirror_repos{{{S},state="failed"}}')], 12, y, 4, 4, thresholds=BAD1))
    p.append(stat(58, "Orphaned", [q(f'github_mirror_repos{{{S},state="orphaned"}}')], 16, y, 4, 4, thresholds=WARN1))
    p.append(stat(59, "GitLab-primary (not mirrored)", [q(f'github_mirror_repos{{{S},state="skipped_primary"}}')], 20, y, 4, 4,
                  thresholds=BLUE))
    y += 4

    # ── backups and updates ──────────────────────────────────────────────
    p.append(row(60, "Backups and updates", y)); y += 1
    p.append(ts(61, "Backup size", [q(f'gitlab_backup_size_bytes{{{S}}}', "nightly backup")], 0, y, 8, 6, unit="bytes", min_=0,
                desc="Database + repositories + uploads + Pages; registry images, CI artifacts and packages are skipped by design. "
                     "Weekly copy to S3 and the NAS (offen, Sunday 04:00)."))
    p.append(ts(62, "Backup duration", [q(f'gitlab_backup_duration_seconds{{{S}}}', "seconds")], 8, y, 8, 6, unit="s", min_=0))
    p.append(stat(63, "Newer patch", [q(f'gitlab_update_patch_available{{{S}}} == 1', "{{latest}}", instant=True)], 16, y, 4, 6,
                  text_mode="name", thresholds=[{"color": "orange", "value": None}],
                  desc="The newest patch release of the pinned minor, when there is one. \"No data\" = up to date."))
    p.append(stat(64, "Since update check", [q(f'time() - gitlab_update_check_timestamp_seconds{{{S}}}')], 20, y, 4, 6,
                  unit="s", decimals=0, thresholds=older_than(2 * DAY, 4 * DAY)))
    y += 6

    # ── reachability ─────────────────────────────────────────────────────
    p.append(row(70, "Reachability and certificates (tailnet side)", y)); y += 1
    p.append(ts(71, "Probe duration", [q(f'probe_duration_seconds{{{PROBES}}}', "{{instance}}")], 0, y, 12, 6, unit="s", min_=0))
    p.append(stat(72, "Certificate expires in", [q(f'probe_ssl_earliest_cert_expiry{{{PROBES}}} - time()', "{{instance}}")],
                  12, y, 12, 6, unit="s", decimals=0, text_mode="value_and_name", thresholds=less_than(7 * DAY, 21 * DAY),
                  desc="The Let's Encrypt wildcard on traefik-lab. The LAN side (step-ca leaves on vulcan's traefik-lan) is probed from kaiser."))
    y += 6
    p.append(stat(73, "Component status", [q(f'up{{{S},job!="gitlab-textfile"}}', "{{job}}")], 0, y, 24, 5,
                  mappings=UPDOWN, thresholds=BAD0, text_mode="value_and_name",
                  desc="gitlab = the federation scrape itself; the others are GitLab's own scrape targets as its bundled Prometheus sees them."))
    y += 5

    # ── logs ─────────────────────────────────────────────────────────────
    p.append(row(80, "Logs (VPS Loki)", y)); y += 1
    p.append(logs(81, "GitHub mirror", '{stack="cn-gitlab", app="github-mirror"}', 0, y, 12, 10))
    p.append(logs(82, "Errors across the stack", '{stack="cn-gitlab", app!="github-mirror"} |~ "(?i)(error|fatal|panic)"', 12, y, 12, 10))
    y += 10
    return {
        "annotations": {"list": []}, "editable": True, "graphTooltip": 1, "links": [],
        "panels": p, "refresh": "1m", "schemaVersion": 39,
        "tags": ["homelab", "cn-gitlab", "gitlab"],
        "templating": {"list": []}, "time": {"from": "now-6h", "to": "now"},
        "timezone": "browser", "title": "GitLab (cn-gitlab)", "uid": "gitlab", "version": 1,
    }


def write(path, obj):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, indent=2, sort_keys=False) + "\n")
    print("wrote", path, f"({len(obj['panels'])} panels)")


if __name__ == "__main__":
    dash = gitlab()
    ids = [x["id"] for x in dash["panels"]]
    assert len(ids) == len(set(ids)), "duplicate panel ids"
    for x in dash["panels"]:
        g = x["gridPos"]
        assert g["x"] + g["w"] <= 24, f"panel {x['id']} overflows the 24-column grid"
    write(ROOT / "dist/gitlab.json", dash)
    vps = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT.parent.parent / "cn-root-docker"
    target = vps / "tailnet/grafana/provisioning/dashboards"
    if target.is_dir():
        write(target / "gitlab.json", dash)
    else:
        print(f"note: {target} not found — copy grafana/dist/gitlab.json there by hand")
