#!/usr/bin/env python3
"""GitHub -> GitLab mirror for cn-gitlab (stdlib + git only).

One run: list the owner's GitHub repositories, keep those carrying a `dev-*`
topic (thoth's rule), make sure each has a private project in the GitLab group
named after the topic (dev-cloudnet -> cloudnet/), and push branches and tags
for every repository whose `pushed_at` changed since the last run. A full
pass over all repositories happens once a day as a safety net.

Contract while GitHub is primary: the GitLab copy is overwritten. Branches and
tags that exist only in GitLab are deleted, force-pushes propagate. To stop
mirroring one project (it became GitLab-primary), add the topic
`gitlab-primary` to the GitLab project. Nothing is ever deleted in GitLab:
repositories that lose their topic or disappear from GitHub are only counted.

Environment:
  GITHUB_OWNER, GITHUB_TOKEN      owner login and a read-only token. Without a
                                  token only PUBLIC repositories are mirrored
                                  (anonymous API, 60 calls per hour)
  GITLAB_URL, GITLAB_MIRROR_TOKEN GitLab base URL and the mirror-bot token
  MIRROR_GROUP_OWNERS             comma-separated GitLab usernames added as
                                  Owner to the groups the mirror creates
  MIRROR_DATA_DIR (/data)         bare caches + state.json
  MIRROR_TEXTFILE_DIR (/textfile) Prometheus textfile metrics
  MIRROR_FULL_RESYNC_SECONDS (86400)

Usage: github_mirror.py [--only name[,name...]] [--dry-run]
Exit: 0 ok, 1 some repositories failed, 2 not configured, 3 an API was unreachable.
"""
import argparse
import base64
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

TOPIC_RE = re.compile(r"^dev-([a-z0-9][a-z0-9-]*)$")  # same rule as thoth
PRIMARY_TOPIC = "gitlab-primary"
REFSPECS = ["+refs/heads/*:refs/heads/*", "+refs/tags/*:refs/tags/*"]
GIT_TIMEOUT = 900


def log(msg):
    print(time.strftime("%Y-%m-%dT%H:%M:%S%z"), msg, flush=True)


class ApiError(Exception):
    def __init__(self, status, url, body=""):
        super().__init__(f"HTTP {status} for {url}: {body[:300]}")
        self.status = status


class Unreachable(Exception):
    pass


def http(method, url, headers, data=None, timeout=60):
    """Return (status, parsed JSON or None, response headers). Raises ApiError on >= 400."""
    body = None
    headers = dict(headers)
    if data is not None:
        body = json.dumps(data).encode()
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=body, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
            return resp.status, (json.loads(raw) if raw.strip() else None), resp.headers
    except urllib.error.HTTPError as e:
        raise ApiError(e.code, url, e.read().decode(errors="replace")) from None
    except (urllib.error.URLError, TimeoutError, ConnectionError) as e:
        raise Unreachable(f"{url}: {e}") from None


# ── pure helpers ─────────────────────────────────────────────────────────────
def topic_groups(topics):
    """Group names for a repo's topics: the dev-* suffixes, sorted."""
    return sorted(m.group(1) for m in (TOPIC_RE.match(t) for t in topics or []) if m)


def project_path(name):
    """A GitHub repository name as a valid GitLab project path."""
    path = re.sub(r"[^A-Za-z0-9_.-]", "-", name).lstrip("-")
    for suffix in (".git", ".atom"):
        if path.lower().endswith(suffix):
            path = path[: -len(suffix)] + "-" + suffix[1:]
    return path or "repo"


def parse_refs(text):
    """`<sha> <ref>` / `<ref> <sha>` lines -> {ref: sha}, peeled tag lines dropped."""
    refs = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) != 2:
            continue
        a, b = parts
        ref, sha = (a, b) if a.startswith("refs/") else (b, a)
        if ref.endswith("^{}"):
            continue
        refs[ref] = sha
    return refs


def parse_time(value):
    """Best-effort timestamp parsing for token expiry values; None if unknown."""
    if not value:
        return None
    value = value.strip()
    for fmt in ("%Y-%m-%d %H:%M:%S %Z", "%Y-%m-%d %H:%M:%S %z", "%Y-%m-%dT%H:%M:%S%z", "%Y-%m-%d"):
        try:
            t = time.strptime(value.replace("Z", "+0000") if fmt.endswith("%z") else value, fmt)
            import calendar
            off = getattr(t, "tm_gmtoff", 0) or 0
            return int(calendar.timegm(t) - off)
        except ValueError:
            continue
    return None


# ── API clients ──────────────────────────────────────────────────────────────
class GitHub:
    def __init__(self, owner, token, api="https://api.github.com"):
        self.owner, self.token, self.api = owner, token, api.rstrip("/")
        self.rate_remaining = None
        self.token_expiry = None

    def _headers(self):
        h = {"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28",
             "User-Agent": "cn-gitlab-mirror"}
        if self.token:
            h["Authorization"] = f"Bearer {self.token}"
        return h

    def list_repos(self):
        repos, page = [], 1
        while True:
            if self.token:   # everything the owner has, private included
                url = f"{self.api}/user/repos?affiliation=owner&per_page=100&page={page}"
            else:            # anonymous: public repositories only
                url = f"{self.api}/users/{self.owner}/repos?type=owner&per_page=100&page={page}"
            _, data, headers = http("GET", url, self._headers())
            self.rate_remaining = headers.get("x-ratelimit-remaining") or self.rate_remaining
            self.token_expiry = parse_time(headers.get("github-authentication-token-expiration")) or self.token_expiry
            if not data:
                break
            repos += [r for r in data if r["owner"]["login"].lower() == self.owner.lower()]
            page += 1
        return repos

    def git_url(self, repo):
        return repo["clone_url"]

    def git_config(self):
        if not self.token:
            return []
        cred = base64.b64encode(f"x-access-token:{self.token}".encode()).decode()
        return [("http.https://github.com/.extraheader", f"Authorization: Basic {cred}")]


class GitLab:
    def __init__(self, url, token):
        self.url, self.token = url.rstrip("/"), token
        self.api = f"{self.url}/api/v4"
        self.username = None

    def _call(self, method, path, data=None):
        # Always build URLs here: GitLab answers with its canonical https URLs
        # (Link headers, web_url), which are not reachable from this container.
        return http(method, f"{self.api}{path}", {"PRIVATE-TOKEN": self.token, "User-Agent": "cn-gitlab-mirror"}, data)[1]

    def _get_or_none(self, path):
        try:
            return self._call("GET", path)
        except ApiError as e:
            if e.status == 404:
                return None
            raise

    @staticmethod
    def _enc(s):
        return urllib.parse.quote(str(s), safe="")

    def whoami(self):
        me = self._call("GET", "/user")
        self.username = me["username"]
        return me

    def token_expiry(self):
        info = self._get_or_none("/personal_access_tokens/self") or {}
        return parse_time(info.get("expires_at"))

    def get_group(self, path):
        return self._get_or_none(f"/groups/{self._enc(path)}?with_projects=false")

    def create_group(self, name, path):
        return self._call("POST", "/groups", {
            "name": name, "path": path, "visibility": "private",
            # Mirrors must be able to force-push and to delete the default
            # branch's protection when upstream rewrites history.
            "default_branch_protection_defaults": {
                "allowed_to_push": [{"access_level": 40}], "allow_force_push": True,
                "allowed_to_merge": [{"access_level": 40}], "developer_can_initial_push": False},
        })

    def add_group_owner(self, group_id, username):
        users = self._call("GET", f"/users?username={self._enc(username)}") or []
        if not users:
            return False
        try:
            self._call("POST", f"/groups/{group_id}/members", {"user_id": users[0]["id"], "access_level": 50})
        except ApiError as e:
            if e.status != 409:  # already a member
                raise
        return True

    def get_project(self, ident):
        return self._get_or_none(f"/projects/{self._enc(ident)}")

    def create_project(self, namespace_id, name, path, description, topics):
        return self._call("POST", "/projects", {
            "name": name, "path": path, "namespace_id": namespace_id, "visibility": "private",
            "description": description, "topics": topics, "initialize_with_readme": False,
            "lfs_enabled": False, "auto_devops_enabled": False})

    def update_project(self, project_id, **fields):
        return self._call("PUT", f"/projects/{project_id}", fields)

    def transfer_project(self, project_id, namespace):
        return self._call("PUT", f"/projects/{project_id}/transfer", {"namespace": namespace})

    def protected_branches(self, project_id):
        return [b["name"] for b in (self._call("GET", f"/projects/{project_id}/protected_branches?per_page=100") or [])]

    def unprotect_branch(self, project_id, branch):
        try:
            self._call("DELETE", f"/projects/{project_id}/protected_branches/{self._enc(branch)}")
        except ApiError as e:
            if e.status != 404:
                raise

    def git_url(self, project):
        return f"{self.url}/{project['path_with_namespace']}.git"

    def git_config(self):
        cred = base64.b64encode(f"{self.username or 'mirror-bot'}:{self.token}".encode()).decode()
        return [(f"http.{self.url}/.extraheader", f"Authorization: Basic {cred}")]


# ── mirror ───────────────────────────────────────────────────────────────────
class Mirror:
    def __init__(self, github, gitlab, data_dir, group_owners=(), full_resync=86400, dry_run=False, now=time.time):
        self.gh, self.gl = github, gitlab
        self.data = Path(data_dir)
        self.repos_dir = self.data / "repos"
        self.state_file = self.data / "state.json"
        self.group_owners = [g for g in group_owners if g]
        self.full_resync, self.dry_run, self.now = full_resync, dry_run, now
        self.state = {"repos": {}, "groups": {}, "last_full_sync": 0}
        if self.state_file.exists():
            self.state.update(json.loads(self.state_file.read_text()))
        self.stats = dict(tracked=0, synced=0, unchanged=0, failed=0, skipped_primary=0, orphaned=0,
                          multi_topic=0, lfs=0, created=0, transferred=0, renamed=0)
        self.owners_missing = []

    # git ---------------------------------------------------------------------
    def git(self, *args, cwd=None, check=True):
        env = os.environ.copy()
        env["GIT_TERMINAL_PROMPT"] = "0"
        # Credentials go in through the environment, never on a command line
        # and never into the cached repository's config.
        cfg = list(self.gh.git_config()) + list(self.gl.git_config())
        env["GIT_CONFIG_COUNT"] = str(len(cfg))
        for i, (k, v) in enumerate(cfg):
            env[f"GIT_CONFIG_KEY_{i}"], env[f"GIT_CONFIG_VALUE_{i}"] = k, v
        p = subprocess.run(["git", *args], cwd=cwd, env=env, capture_output=True, text=True, timeout=GIT_TIMEOUT)
        if check and p.returncode != 0:
            raise RuntimeError(f"git {args[0]} failed ({p.returncode}): {(p.stderr or p.stdout).strip()[-600:]}")
        return p

    def local_refs(self, cache):
        out = self.git("for-each-ref", "--format=%(refname) %(objectname)", "refs/heads", "refs/tags", cwd=cache).stdout
        return parse_refs(out)

    def remote_refs(self, cache, url):
        out = self.git("ls-remote", url, "refs/heads/*", "refs/tags/*", cwd=cache).stdout
        return parse_refs(out)

    # GitLab objects ----------------------------------------------------------
    def ensure_group(self, topic):
        """Group for a topic; created on first use. Returns the group dict."""
        known = self.state["groups"].get(topic)
        group = self.gl.get_group(known["path"] if known else topic)
        if group is None and not known:
            if self.dry_run:
                log(f"  would create group {topic}/")
                return {"id": None, "full_path": topic}
            try:
                group = self.gl.create_group(topic, topic)
            except ApiError as e:
                if e.status != 400:
                    raise
                # e.g. a reserved or taken path: fall back to the full topic name
                group = self.gl.get_group(f"dev-{topic}") or self.gl.create_group(topic, f"dev-{topic}")
            log(f"  created group {group['full_path']}/")
        if group is None:
            raise RuntimeError(f"group for topic {topic} recorded as {known['path']} but missing in GitLab")
        # Owners are added by ensure_group_owners(), once per run for all groups.
        self.state["groups"][topic] = {"id": group["id"], "path": group["full_path"],
                                       "owners": list((known or {}).get("owners", []))}
        return group

    def ensure_group_owners(self):
        """Make the configured accounts Owner of every mirror group.

        Runs on every pass and for every group, not only when one of a group's
        repositories changes: the groups are private, so an account that is
        not a member sees none of the mirrored projects, and the operator's
        account only exists after its first sign-in. A name that GitLab does
        not know is reported on every run (and in the metrics) instead of
        being skipped silently: it is usually a wrong name, since a GitLab
        account created by an OIDC sign-in is named after the Authentik
        username, not after a host account.
        """
        self.owners_missing = []
        if self.dry_run:
            return
        for g in self.state["groups"].values():
            owners = g.setdefault("owners", [])
            for owner in self.group_owners:
                if owner in owners or owner in self.owners_missing:
                    continue
                if self.gl.add_group_owner(g["id"], owner):
                    owners.append(owner)
                    log(f"  {owner} is now an owner of {g['path']}/")
                else:
                    self.owners_missing.append(owner)
        for owner in self.owners_missing:
            log(f"WARNING: MIRROR_GROUP_OWNERS names '{owner}' but GitLab has no such user: nobody but the mirror bot "
                f"can see the mirrored projects until an existing account is named (the GitLab username; for an "
                f"Authentik sign-in that is the Authentik username).")

    def ensure_project(self, repo, rec, topic):
        """Find or create the project; follow a GitHub rename or a topic change."""
        group = self.ensure_group(topic)
        path = project_path(repo["name"])
        topics = sorted(set(repo.get("topics") or []))
        desc = (repo.get("description") or "")[:1800]
        note = f"Mirror of github.com/{self.gh.owner}/{repo['name']} (GitHub is primary; do not push here)."
        description = f"{desc}\n\n{note}".strip() if desc else note

        project = self.gl.get_project(rec["project_id"]) if rec.get("project_id") else None
        if project is None:
            project = self.gl.get_project(f"{group['full_path']}/{path}")
        if project is None:
            if self.dry_run:
                log(f"  would create project {group['full_path']}/{path}")
                return None
            project = self.gl.create_project(group["id"], repo["name"], path, description, topics)
            self.stats["created"] += 1
            log(f"  created project {project['path_with_namespace']}")
        if self.dry_run:
            return project
        if project["path"] != path:  # renamed on GitHub
            project = self.gl.update_project(project["id"], name=repo["name"], path=path)
            self.stats["renamed"] += 1
            log(f"  renamed to {project['path_with_namespace']}")
        if project["namespace"]["full_path"] != group["full_path"]:  # topic changed
            try:
                project = self.gl.transfer_project(project["id"], group["full_path"])
                self.stats["transferred"] += 1
                log(f"  transferred to {project['path_with_namespace']}")
            except ApiError as e:
                # e.g. the project holds container images. Keep mirroring where it is.
                log(f"  WARNING: cannot move {project['path_with_namespace']} to {group['full_path']}/: {e}")
        if PRIMARY_TOPIC in (project.get("topics") or []):
            return project
        if sorted(project.get("topics") or []) != topics or (project.get("description") or "") != description:
            project = self.gl.update_project(project["id"], topics=topics, description=description)
        return project

    # one repository ----------------------------------------------------------
    def sync_repo(self, repo, rec, topic):
        project = self.ensure_project(repo, rec, topic)
        if project is None:
            return "dry-run"
        rec["project_id"] = project["id"]
        rec["path"] = project["path_with_namespace"]
        if PRIMARY_TOPIC in (project.get("topics") or []):
            return "primary"
        if self.dry_run:
            log(f"  would sync {repo['name']} -> {project['path_with_namespace']}")
            return "dry-run"

        cache = self.repos_dir / f"{repo['id']}.git"
        if not cache.exists():
            cache.parent.mkdir(parents=True, exist_ok=True)
            self.git("init", "--quiet", "--bare", str(cache))
        self.git("fetch", "--quiet", "--prune", "--force", "--no-tags", self.gh.git_url(repo), *REFSPECS, cwd=cache)
        local = self.local_refs(cache)
        if not local:
            return "empty"

        dst = self.gl.git_url(project)
        self.git("push", "--quiet", "--force", dst, *REFSPECS, cwd=cache)

        # Default branch follows GitHub (needs the branch to exist, hence after the push).
        want = repo.get("default_branch")
        if want and f"refs/heads/{want}" in local:
            current = (self.gl.get_project(project["id"]) or {}).get("default_branch")
            if current != want:
                self.gl.update_project(project["id"], default_branch=want)
                log(f"  default branch {current} -> {want}")

        remote = self.remote_refs(cache, dst)
        stale = sorted(set(remote) - set(local))
        if stale:
            # A protected branch cannot be deleted by a push: lift the
            # protection of branches that no longer exist upstream first.
            gone = {r[len("refs/heads/"):] for r in stale if r.startswith("refs/heads/")}
            for branch in self.gl.protected_branches(project["id"]):
                if branch in gone:
                    self.gl.unprotect_branch(project["id"], branch)
            self.git("push", "--quiet", "--force", "--prune", dst, *REFSPECS, cwd=cache)
            remote = self.remote_refs(cache, dst)
        if remote != local:
            diff = sorted(set(remote.items()) ^ set(local.items()))[:5]
            raise RuntimeError(f"refs differ after push: {diff}")

        if want and f"refs/heads/{want}" in local:
            attrs = self.git("show", f"refs/heads/{want}:.gitattributes", cwd=cache, check=False)
            rec["lfs"] = attrs.returncode == 0 and "filter=lfs" in attrs.stdout
        return "synced"

    # one run -----------------------------------------------------------------
    def run(self, only=None):
        now = int(self.now())
        full = now - int(self.state.get("last_full_sync", 0)) >= self.full_resync
        repos = self.gh.list_repos()
        tagged = {}
        for repo in repos:
            groups = topic_groups(repo.get("topics"))
            if groups and (not only or repo["name"] in only):
                tagged[str(repo["id"])] = (repo, groups)
        log(f"{len(repos)} repositories on GitHub, {len(tagged)} with a dev-* topic{' (full pass)' if full else ''}")

        for rid, (repo, groups) in sorted(tagged.items(), key=lambda kv: kv[1][0]["name"].lower()):
            rec = self.state["repos"].setdefault(rid, {})
            rec.pop("orphaned_since", None)
            self.stats["tracked"] += 1
            if len(groups) > 1:
                self.stats["multi_topic"] += 1
            changed = (full or not rec.get("project_id") or rec.get("error")
                       or rec.get("pushed_at") != repo.get("pushed_at")
                       or rec.get("name") != repo["name"] or rec.get("group") != groups[0]
                       or rec.get("default_branch") != repo.get("default_branch")
                       or rec.get("topics") != sorted(repo.get("topics") or [])
                       or rec.get("description") != (repo.get("description") or ""))
            if not changed:
                self.stats["unchanged"] += 1
                if rec.get("primary"):
                    self.stats["skipped_primary"] += 1
                continue
            try:
                result = self.sync_repo(repo, rec, groups[0])
            except Unreachable:
                raise
            except Exception as e:  # one repository must not stop the others
                rec["error"] = str(e)[:500]
                self.stats["failed"] += 1
                log(f"FAILED {repo['name']}: {e}")
                continue
            if result == "dry-run":
                continue
            rec.update(name=repo["name"], group=groups[0], pushed_at=repo.get("pushed_at"),
                       default_branch=repo.get("default_branch"), topics=sorted(repo.get("topics") or []),
                       description=repo.get("description") or "", last_synced=now, primary=(result == "primary"))
            rec.pop("error", None)
            if result == "primary":
                self.stats["skipped_primary"] += 1
            else:
                self.stats["synced"] += 1
            log(f"{result:7s} {repo['name']} -> {rec.get('path')}")

        if not only:
            for rid, rec in self.state["repos"].items():
                if rid not in tagged:
                    rec.setdefault("orphaned_since", now)
                    self.stats["orphaned"] += 1
            if full and not self.stats["failed"] and not self.dry_run:
                self.state["last_full_sync"] = now
        self.stats["lfs"] = sum(1 for rid, r in self.state["repos"].items() if r.get("lfs") and rid in tagged)
        self.ensure_group_owners()
        if not self.dry_run:
            self.save_state()
        return self.stats

    def save_state(self):
        self.data.mkdir(parents=True, exist_ok=True)
        tmp = self.state_file.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.state, indent=1, sort_keys=True))
        tmp.replace(self.state_file)


# ── metrics ──────────────────────────────────────────────────────────────────
def write_metrics(directory, status, stats=None, started=None, gh=None, gitlab_expiry=None, last_success=None,
                  owners_missing=None):
    """status: 0 ok, 1 repositories failed, 2 not configured, 3 API unreachable."""
    d = Path(directory)
    if not d.is_dir():
        return
    now = int(time.time())
    lines = [
        "# HELP github_mirror_last_run_timestamp_seconds Unix time the mirror last ran.",
        "# TYPE github_mirror_last_run_timestamp_seconds gauge",
        f"github_mirror_last_run_timestamp_seconds {now}",
        "# HELP github_mirror_last_run_status 0 ok, 1 some repositories failed, 2 not configured, 3 an API was unreachable.",
        "# TYPE github_mirror_last_run_status gauge",
        f"github_mirror_last_run_status {status}",
    ]
    if last_success:
        lines += ["# HELP github_mirror_last_success_timestamp_seconds Unix time of the last run in which every repository synced.",
                  "# TYPE github_mirror_last_success_timestamp_seconds gauge",
                  f"github_mirror_last_success_timestamp_seconds {last_success}"]
    if started:
        lines += ["# HELP github_mirror_run_duration_seconds Duration of the last run.",
                  "# TYPE github_mirror_run_duration_seconds gauge",
                  f"github_mirror_run_duration_seconds {now - int(started)}"]
    if stats:
        lines += ["# HELP github_mirror_repos Repositories by state in the last run.", "# TYPE github_mirror_repos gauge"]
        lines += [f'github_mirror_repos{{state="{k}"}} {v}' for k, v in sorted(stats.items())]
    if gh is not None and gh.rate_remaining is not None:
        lines += ["# HELP github_mirror_github_rate_limit_remaining GitHub API calls left in the current window.",
                  "# TYPE github_mirror_github_rate_limit_remaining gauge",
                  f"github_mirror_github_rate_limit_remaining {gh.rate_remaining}"]
    if gh is not None and hasattr(gh, "token"):
        lines += ["# HELP github_mirror_github_authenticated 1 with a GitHub token (private repositories included), 0 when anonymous (public only).",
                  "# TYPE github_mirror_github_authenticated gauge",
                  f"github_mirror_github_authenticated {1 if gh.token else 0}"]
    expiries = {"github": getattr(gh, "token_expiry", None), "gitlab": gitlab_expiry}
    if any(expiries.values()):
        lines += ["# HELP github_mirror_token_expiry_timestamp_seconds Unix time at which a mirror token expires.",
                  "# TYPE github_mirror_token_expiry_timestamp_seconds gauge"]
        lines += [f'github_mirror_token_expiry_timestamp_seconds{{token="{k}"}} {v}' for k, v in expiries.items() if v]
    if owners_missing is not None:
        lines += ["# HELP github_mirror_group_owners_missing Accounts named in MIRROR_GROUP_OWNERS that GitLab does not know.",
                  "# TYPE github_mirror_group_owners_missing gauge",
                  f"github_mirror_group_owners_missing {len(owners_missing)}"]
    tmp = d / ".github_mirror.prom.tmp"
    tmp.write_text("\n".join(lines) + "\n")
    os.chmod(tmp, 0o644)
    tmp.replace(d / "github_mirror.prom")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--only", help="comma-separated repository names (pilot runs)")
    ap.add_argument("--dry-run", action="store_true", help="show what would be created or synced; change nothing")
    args = ap.parse_args(argv)

    env = os.environ.get
    textfile = env("MIRROR_TEXTFILE_DIR", "/textfile")
    data_dir = env("MIRROR_DATA_DIR", "/data")
    success_file = Path(data_dir) / "last_success"
    last_success = int(success_file.read_text().strip()) if success_file.exists() else None
    missing = [k for k in ("GITHUB_OWNER", "GITLAB_URL", "GITLAB_MIRROR_TOKEN") if not env(k)]
    if missing:
        log(f"not configured: {', '.join(missing)} missing (see README: bootstrap and tokens)")
        write_metrics(textfile, 2, last_success=last_success)
        return 2

    started = time.time()
    gh = GitHub(env("GITHUB_OWNER"), env("GITHUB_TOKEN") or "")
    if not gh.token:
        log("no GITHUB_TOKEN: mirroring PUBLIC repositories only")
    gl = GitLab(env("GITLAB_URL"), env("GITLAB_MIRROR_TOKEN"))
    try:
        me = gl.whoami()
        expiry = gl.token_expiry()
        mirror = Mirror(gh, gl, data_dir, group_owners=env("MIRROR_GROUP_OWNERS", "").split(","),
                        full_resync=int(env("MIRROR_FULL_RESYNC_SECONDS", "86400")), dry_run=args.dry_run)
        log(f"mirroring github.com/{gh.owner} -> {gl.url} as {me['username']}")
        stats = mirror.run(only=set(args.only.split(",")) if args.only else None)
    except (Unreachable, ApiError) as e:
        log(f"aborted: {e}")
        write_metrics(textfile, 3, started=started, gh=gh, last_success=last_success)
        return 3
    status = 1 if stats["failed"] else 0
    if status == 0 and not args.dry_run and not args.only:
        last_success = int(time.time())
        success_file.write_text(str(last_success))
    if not args.dry_run:
        write_metrics(textfile, status, stats, started, gh, expiry, last_success, mirror.owners_missing)
    log("done: " + ", ".join(f"{k}={v}" for k, v in stats.items() if v))
    return status


if __name__ == "__main__":
    sys.exit(main())
