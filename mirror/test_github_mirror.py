#!/usr/bin/env python3
"""Tests for github_mirror.py: real git over local bare repositories, with
in-memory stand-ins for the GitHub and GitLab APIs.

    python3 mirror/test_github_mirror.py

The GitLab stand-in rejects the deletion of a protected or default branch
through a pre-receive hook, the way GitLab does, so the ordering of
"push, move the default branch, lift stale protections, prune" is exercised.
"""
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import github_mirror as gm  # noqa: E402

GIT_ENV = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
           "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com", "GIT_CONFIG_GLOBAL": "/dev/null"}

HOOK = """#!/bin/sh
# Stand-in for GitLab: protected branches and the default branch cannot be deleted.
zero=0000000000000000000000000000000000000000
while read old new ref; do
  [ "$new" = "$zero" ] || continue
  name=${ref#refs/heads/}
  if grep -qxF "$name" protected 2>/dev/null || [ "$name" = "$(cat default 2>/dev/null)" ]; then
    echo "GitLab: cannot delete protected or default branch $name" >&2; exit 1
  fi
done
"""


def sh(*args, cwd):
    return subprocess.run(args, cwd=cwd, env=GIT_ENV, check=True, capture_output=True, text=True).stdout.strip()


class FakeGitHub:
    owner = "Owner"
    rate_remaining = "4999"
    token_expiry = None

    def __init__(self):
        self.repos = []

    def list_repos(self):
        return [dict(r) for r in self.repos]

    def git_url(self, repo):
        return repo["clone_url"]

    def git_config(self):
        return []


class FakeGitLab:
    url = "http://gitlab.test"
    username = "mirror-bot"

    def __init__(self, root):
        self.root = Path(root)
        self.groups, self.projects, self.next_id = {}, {}, 1
        self.reserved = set()
        self.users = {"gonzalo"}
        self.calls = []

    def _id(self):
        self.next_id += 1
        return self.next_id

    def _bare(self, pid):
        return self.root / f"{pid}.git"

    def _write_guards(self, p):
        bare = self._bare(p["id"])
        (bare / "protected").write_text("\n".join(sorted(p["_protected"])) + "\n")
        (bare / "default").write_text((p["default_branch"] or "") + "\n")

    def _refresh(self, p):
        """GitLab picks and protects a default branch on the first push."""
        heads = sh("git", "for-each-ref", "--format=%(refname:short)", "refs/heads", cwd=self._bare(p["id"])).split()
        if p["default_branch"] is None and heads:
            p["default_branch"] = "main" if "main" in heads else sorted(heads)[0]
            p["_protected"].add(p["default_branch"])
            self._write_guards(p)
        return {k: v for k, v in p.items() if not k.startswith("_")}

    def get_group(self, path):
        return self.groups.get(path.split("?")[0])

    def create_group(self, name, path):
        if path in self.reserved:
            raise gm.ApiError(400, "groups", "path is reserved")
        g = {"id": self._id(), "full_path": path, "name": name}
        self.groups[path] = g
        self.calls.append(("create_group", path))
        return g

    def add_group_owner(self, group_id, username):
        if username not in self.users:
            return False
        self.calls.append(("add_owner", group_id, username))
        return True

    def get_project(self, ident):
        for p in self.projects.values():
            if ident == p["id"] or ident == p["path_with_namespace"]:
                return self._refresh(p)
        return None

    def create_project(self, namespace_id, name, path, description, topics):
        group = next(g for g in self.groups.values() if g["id"] == namespace_id)
        p = {"id": self._id(), "name": name, "path": path, "namespace": {"full_path": group["full_path"]},
             "path_with_namespace": f"{group['full_path']}/{path}", "description": description,
             "topics": list(topics), "default_branch": None, "_protected": set()}
        self.projects[p["id"]] = p
        bare = self._bare(p["id"])
        sh("git", "init", "--quiet", "--bare", str(bare), cwd=self.root)
        hook = bare / "hooks" / "pre-receive"
        hook.write_text(HOOK)
        hook.chmod(0o755)
        self._write_guards(p)
        self.calls.append(("create_project", p["path_with_namespace"]))
        return self._refresh(p)

    def update_project(self, project_id, **fields):
        p = self.projects[project_id]
        p.update(fields)
        p["path_with_namespace"] = f"{p['namespace']['full_path']}/{p['path']}"
        if "default_branch" in fields:  # GitLab moves the repository's HEAD with it
            sh("git", "symbolic-ref", "HEAD", f"refs/heads/{fields['default_branch']}", cwd=self._bare(project_id))
        self._write_guards(p)
        self.calls.append(("update_project", project_id, tuple(sorted(fields))))
        return self._refresh(p)

    def transfer_project(self, project_id, namespace):
        p = self.projects[project_id]
        if p.get("_no_transfer"):
            raise gm.ApiError(400, "transfer", "project has container images")
        p["namespace"] = {"full_path": namespace}
        p["path_with_namespace"] = f"{namespace}/{p['path']}"
        self.calls.append(("transfer", project_id, namespace))
        return self._refresh(p)

    def protected_branches(self, project_id):
        return sorted(self.projects[project_id]["_protected"])

    def unprotect_branch(self, project_id, branch):
        p = self.projects[project_id]
        p["_protected"].discard(branch)
        self._write_guards(p)
        self.calls.append(("unprotect", project_id, branch))

    def git_url(self, project):
        return str(self._bare(project["id"]))

    def git_config(self):
        return []

    def refs(self, pid):
        out = sh("git", "for-each-ref", "--format=%(refname) %(objectname)", "refs/heads", "refs/tags", cwd=self._bare(pid))
        return gm.parse_refs(out)


class MirrorTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        (self.root / "gitlab").mkdir()
        (self.root / "src").mkdir()
        self.gh, self.gl = FakeGitHub(), FakeGitLab(self.root / "gitlab")
        self.clock = 1_000_000
        self.next_repo_id = 100

    def tearDown(self):
        self.tmp.cleanup()

    # helpers -----------------------------------------------------------------
    def mirror(self, **kw):
        return gm.Mirror(self.gh, self.gl, self.root / "data", now=lambda: self.clock, **kw)

    def run_mirror(self, **kw):
        only = kw.pop("only", None)
        return self.mirror(**kw).run(only=only)

    def add_repo(self, name, topics, branch="main", commits=1):
        work = self.root / "src" / name
        work.mkdir()
        sh("git", "init", "--quiet", "-b", branch, cwd=work)
        for i in range(commits):
            (work / f"f{i}.txt").write_text(f"{name} {i}\n")
            sh("git", "add", "-A", cwd=work)
            sh("git", "commit", "--quiet", "-m", f"c{i}", cwd=work)
        self.next_repo_id += 1
        repo = {"id": self.next_repo_id, "name": name, "topics": list(topics), "description": f"{name} desc",
                "default_branch": branch if commits else None, "pushed_at": "t0", "clone_url": str(work),
                "owner": {"login": "Owner"}}
        self.gh.repos.append(repo)
        return repo, work

    def touch(self, repo):
        repo["pushed_at"] = f"t{self.clock}"
        self.clock += 60

    def src_refs(self, work):
        return gm.parse_refs(sh("git", "for-each-ref", "--format=%(refname) %(objectname)", "refs/heads", "refs/tags", cwd=work))

    def project(self, path):
        p = self.gl.get_project(path)
        self.assertIsNotNone(p, f"project {path} missing; have {[x['path_with_namespace'] for x in self.gl.projects.values()]}")
        return p

    def assert_mirrored(self, work, path):
        self.assertEqual(self.gl.refs(self.project(path)["id"]), self.src_refs(work))

    # tests -------------------------------------------------------------------
    def test_helpers(self):
        self.assertEqual(gm.topic_groups(["dev-cloudnet", "python", "dev-amun", "devx", "dev-"]), ["amun", "cloudnet"])
        self.assertEqual(gm.topic_groups(None), [])
        self.assertEqual(gm.project_path("cn-home"), "cn-home")
        self.assertEqual(gm.project_path("-weird name!"), "weird-name-")
        self.assertEqual(gm.project_path("thing.git"), "thing-git")
        refs = gm.parse_refs("abc refs/heads/main\ndef refs/tags/v1\nfff refs/tags/v1^{}\nrefs/heads/x 123\n\n")
        self.assertEqual(refs, {"refs/heads/main": "abc", "refs/tags/v1": "def", "refs/heads/x": "123"})
        self.assertEqual(gm.parse_time("2027-01-02 03:04:05 UTC"), 1798859045)
        self.assertEqual(gm.parse_time("2027-01-02"), 1798848000)
        self.assertIsNone(gm.parse_time("nonsense"))

    def test_initial_run_groups_by_topic_and_skips_untagged(self):
        _, a = self.add_repo("cn-home", ["dev-cloudnet"], commits=2)
        _, b = self.add_repo("amun-docker", ["dev-amun", "ansible"])
        self.add_repo("scratch", ["python"])
        stats = self.run_mirror(group_owners=["gonzalo"])
        self.assertEqual((stats["tracked"], stats["synced"], stats["created"], stats["failed"]), (2, 2, 2, 0))
        self.assert_mirrored(a, "cloudnet/cn-home")
        self.assert_mirrored(b, "amun/amun-docker")
        self.assertIsNone(self.gl.get_project("python/scratch"))
        p = self.project("cloudnet/cn-home")
        self.assertEqual(p["topics"], ["dev-cloudnet"])
        self.assertIn("Mirror of github.com/Owner/cn-home", p["description"])
        self.assertEqual(p["default_branch"], "main")
        self.assertEqual(len([c for c in self.gl.calls if c[0] == "add_owner"]), 2)

    def test_group_owner_is_added_once_the_user_exists(self):
        repo, _ = self.add_repo("cn-home", ["dev-cloudnet"])
        self.add_repo("amun-docker", ["dev-amun"])
        self.gl.users.clear()                       # the operator has not signed in yet
        m = self.mirror(group_owners=["gonzalo"])
        m.run()
        self.assertEqual([c for c in self.gl.calls if c[0] == "add_owner"], [])
        self.assertEqual(m.owners_missing, ["gonzalo"])   # reported once, not once per group
        self.gl.users.add("gonzalo")
        # No repository changed: the owner is still added, to every group.
        m = self.mirror(group_owners=["gonzalo"])
        stats = m.run()
        self.assertEqual(stats["synced"], 0)
        self.assertEqual(len([c for c in self.gl.calls if c[0] == "add_owner"]), 2)
        self.assertEqual(m.owners_missing, [])
        self.touch(repo)
        self.run_mirror(group_owners=["gonzalo"])   # recorded: not asked again
        self.assertEqual(len([c for c in self.gl.calls if c[0] == "add_owner"]), 2)

    def test_changed_group_owner_reaches_existing_groups(self):
        self.add_repo("cn-home", ["dev-cloudnet"])
        self.run_mirror(group_owners=["gonzalo"])
        self.gl.users.add("akadmin")
        self.run_mirror(group_owners=["akadmin"])   # the configured name was wrong and is corrected
        self.assertEqual([c[2] for c in self.gl.calls if c[0] == "add_owner"], ["gonzalo", "akadmin"])

    def test_second_run_without_changes_does_nothing(self):
        self.add_repo("cn-home", ["dev-cloudnet"])
        self.run_mirror()
        self.gl.calls.clear()
        stats = self.run_mirror()
        self.assertEqual((stats["unchanged"], stats["synced"]), (1, 0))
        self.assertEqual(self.gl.calls, [])

    def test_full_pass_resyncs_everything_once_a_day(self):
        self.add_repo("cn-home", ["dev-cloudnet"])
        self.run_mirror()
        self.clock += 90_000
        self.assertEqual(self.run_mirror()["synced"], 1)
        self.assertEqual(self.run_mirror()["synced"], 0)

    def test_new_commit_tag_force_push_and_deleted_branch_propagate(self):
        repo, work = self.add_repo("cn-home", ["dev-cloudnet"], commits=3)
        sh("git", "branch", "feature", cwd=work)
        sh("git", "tag", "-a", "v1", "-m", "v1", cwd=work)
        self.run_mirror()
        self.assert_mirrored(work, "cloudnet/cn-home")
        # rewrite history on main, move the tag, drop a branch, add another
        sh("git", "reset", "--quiet", "--hard", "HEAD~2", cwd=work)
        (work / "new.txt").write_text("rewritten\n")
        sh("git", "add", "-A", cwd=work)
        sh("git", "commit", "--quiet", "-m", "rewritten", cwd=work)
        sh("git", "tag", "-f", "-a", "v1", "-m", "moved", cwd=work)
        sh("git", "branch", "-D", "feature", cwd=work)
        sh("git", "branch", "other", cwd=work)
        self.touch(repo)
        stats = self.run_mirror()
        self.assertEqual((stats["synced"], stats["failed"]), (1, 0))
        self.assert_mirrored(work, "cloudnet/cn-home")
        self.assertNotIn("refs/heads/feature", self.gl.refs(self.project("cloudnet/cn-home")["id"]))

    def test_branch_that_exists_only_in_gitlab_is_removed(self):
        repo, work = self.add_repo("cn-home", ["dev-cloudnet"])
        self.run_mirror()
        pid = self.project("cloudnet/cn-home")["id"]
        sh("git", "update-ref", "refs/heads/local-only", self.gl.refs(pid)["refs/heads/main"], cwd=self.gl._bare(pid))
        self.touch(repo)
        self.run_mirror()
        self.assert_mirrored(work, "cloudnet/cn-home")

    def test_default_branch_rename_moves_default_and_drops_old_protected_branch(self):
        repo, work = self.add_repo("legacy", ["dev-core"], branch="master")
        self.run_mirror()
        p = self.project("core/legacy")
        self.assertEqual(p["default_branch"], "master")
        self.assertEqual(self.gl.protected_branches(p["id"]), ["master"])
        sh("git", "branch", "-m", "master", "main", cwd=work)
        repo["default_branch"] = "main"
        self.touch(repo)
        stats = self.run_mirror()
        self.assertEqual(stats["failed"], 0)
        p = self.project("core/legacy")
        self.assertEqual(p["default_branch"], "main")
        self.assertEqual(self.gl.refs(p["id"]).keys(), {"refs/heads/main"})
        self.assertIn(("unprotect", p["id"], "master"), self.gl.calls)

    def test_rename_on_github_renames_the_same_project(self):
        repo, work = self.add_repo("old-name", ["dev-cloudnet"])
        self.run_mirror()
        pid = self.project("cloudnet/old-name")["id"]
        repo["name"] = "new-name"
        stats = self.run_mirror()
        self.assertEqual((stats["renamed"], stats["created"]), (1, 0))
        self.assertEqual(self.project("cloudnet/new-name")["id"], pid)
        self.assertIsNone(self.gl.get_project("cloudnet/old-name"))

    def test_topic_change_transfers_the_project(self):
        repo, work = self.add_repo("kora", ["dev-cloudnet"])
        self.run_mirror()
        pid = self.project("cloudnet/kora")["id"]
        repo["topics"] = ["dev-core"]
        stats = self.run_mirror()
        self.assertEqual((stats["transferred"], stats["created"]), (1, 0))
        self.assertEqual(self.project("core/kora")["id"], pid)
        self.assert_mirrored(work, "core/kora")

    def test_failed_transfer_keeps_mirroring_in_place(self):
        repo, work = self.add_repo("kora", ["dev-cloudnet"])
        self.run_mirror()
        pid = self.project("cloudnet/kora")["id"]
        self.gl.projects[pid]["_no_transfer"] = True
        repo["topics"] = ["dev-core"]
        (work / "more.txt").write_text("x\n")
        sh("git", "add", "-A", cwd=work)
        sh("git", "commit", "--quiet", "-m", "more", cwd=work)
        self.touch(repo)
        stats = self.run_mirror()
        self.assertEqual((stats["failed"], stats["transferred"]), (0, 0))
        self.assert_mirrored(work, "cloudnet/kora")

    def test_gitlab_primary_topic_stops_the_mirror_for_that_project(self):
        repo, work = self.add_repo("flipped", ["dev-cloudnet"])
        self.run_mirror()
        p = self.project("cloudnet/flipped")
        before = self.gl.refs(p["id"])
        self.gl.projects[p["id"]]["topics"] = ["dev-cloudnet", gm.PRIMARY_TOPIC]
        (work / "upstream.txt").write_text("x\n")
        sh("git", "add", "-A", cwd=work)
        sh("git", "commit", "--quiet", "-m", "upstream", cwd=work)
        self.touch(repo)
        stats = self.run_mirror()
        self.assertEqual((stats["skipped_primary"], stats["synced"], stats["failed"]), (1, 0, 0))
        self.assertEqual(self.gl.refs(p["id"]), before)
        self.assertIn(gm.PRIMARY_TOPIC, self.project("cloudnet/flipped")["topics"])
        self.assertEqual(self.run_mirror()["skipped_primary"], 1)  # still counted when unchanged

    def test_repo_that_loses_its_topic_is_counted_and_left_alone(self):
        repo, work = self.add_repo("retired", ["dev-cloudnet"])
        self.run_mirror()
        repo["topics"] = []
        stats = self.run_mirror()
        self.assertEqual((stats["orphaned"], stats["tracked"]), (1, 0))
        self.assert_mirrored(work, "cloudnet/retired")
        repo["topics"] = ["dev-cloudnet"]
        self.assertEqual(self.run_mirror()["orphaned"], 0)

    def test_empty_repository_gets_a_project_and_no_push(self):
        self.add_repo("empty", ["dev-cloudnet"], commits=0)
        stats = self.run_mirror()
        self.assertEqual((stats["failed"], stats["created"]), (0, 1))
        self.assertEqual(self.gl.refs(self.project("cloudnet/empty")["id"]), {})

    def test_one_broken_repository_does_not_stop_the_others_and_is_retried(self):
        bad, _ = self.add_repo("broken", ["dev-cloudnet"])
        _, good = self.add_repo("fine", ["dev-cloudnet"])
        real = bad["clone_url"]
        bad["clone_url"] = str(self.root / "does-not-exist")
        stats = self.run_mirror()
        self.assertEqual((stats["failed"], stats["synced"]), (1, 1))
        self.assert_mirrored(good, "cloudnet/fine")
        self.assertEqual(self.gl.refs(self.project("cloudnet/broken")["id"]), {})  # project exists, nothing pushed
        bad["clone_url"] = real
        # pushed_at is unchanged, but the recorded error forces a retry; and a
        # full pass that had a failure is repeated until one comes out clean.
        stats = self.run_mirror()
        self.assertEqual((stats["failed"], stats["synced"]), (0, 2))
        self.assertEqual(self.gl.refs(self.project("cloudnet/broken")["id"]).keys(), {"refs/heads/main"})
        self.assertEqual(self.run_mirror()["synced"], 0)

    def test_reserved_group_path_falls_back_to_the_full_topic(self):
        self.gl.reserved.add("api")
        _, work = self.add_repo("svc", ["dev-api"])
        stats = self.run_mirror()
        self.assertEqual(stats["failed"], 0)
        self.assert_mirrored(work, "dev-api/svc")
        self.assertEqual(self.run_mirror()["failed"], 0)  # the fallback path is remembered

    def test_repo_with_two_dev_topics_goes_to_the_first_group(self):
        _, work = self.add_repo("both", ["dev-core", "dev-amun"])
        stats = self.run_mirror()
        self.assertEqual(stats["multi_topic"], 1)
        self.assert_mirrored(work, "amun/both")

    def test_lfs_repositories_are_counted(self):
        repo, work = self.add_repo("big", ["dev-cloudnet"])
        (work / ".gitattributes").write_text("*.bin filter=lfs diff=lfs merge=lfs -text\n")
        sh("git", "add", "-A", cwd=work)
        sh("git", "commit", "--quiet", "-m", "lfs", cwd=work)
        self.assertEqual(self.run_mirror()["lfs"], 1)

    def test_dry_run_changes_nothing(self):
        self.add_repo("cn-home", ["dev-cloudnet"])
        stats = self.run_mirror(dry_run=True)
        self.assertEqual(self.gl.calls, [])
        self.assertEqual(self.gl.projects, {})
        self.assertFalse((self.root / "data" / "state.json").exists())
        self.assertEqual(stats["synced"], 0)

    def test_only_limits_the_run_and_does_not_mark_others_orphaned(self):
        _, a = self.add_repo("one", ["dev-cloudnet"])
        self.add_repo("two", ["dev-cloudnet"])
        stats = self.run_mirror(only={"one"})
        self.assertEqual((stats["tracked"], stats["orphaned"]), (1, 0))
        self.assert_mirrored(a, "cloudnet/one")
        self.assertIsNone(self.gl.get_project("cloudnet/two"))

    def test_github_client_with_and_without_a_token(self):
        calls = []

        def fake_http(method, url, headers, data=None, timeout=60):
            calls.append((url, dict(headers)))
            page = int(url.rsplit("page=", 1)[1])
            data = [{"id": 1, "name": "a", "owner": {"login": "Owner"}},
                    {"id": 2, "name": "b", "owner": {"login": "someone-else"}}] if page == 1 else []
            return 200, data, {"x-ratelimit-remaining": "57"}

        real, gm.http = gm.http, fake_http
        try:
            anon = gm.GitHub("Owner", "")
            self.assertEqual([r["name"] for r in anon.list_repos()], ["a"])
            self.assertIn("/users/Owner/repos?type=owner", calls[0][0])
            self.assertNotIn("Authorization", calls[0][1])
            self.assertEqual(anon.git_config(), [])
            self.assertEqual(anon.rate_remaining, "57")
            calls.clear()
            auth = gm.GitHub("Owner", "tok")
            auth.list_repos()
            self.assertIn("/user/repos?affiliation=owner", calls[0][0])
            self.assertEqual(calls[0][1]["Authorization"], "Bearer tok")
            self.assertEqual(auth.git_config()[0][0], "http.https://github.com/.extraheader")
        finally:
            gm.http = real

    def test_metrics_file(self):
        self.add_repo("cn-home", ["dev-cloudnet"])
        stats = self.run_mirror()
        out = self.root / "textfile"
        out.mkdir()
        gm.write_metrics(out, 0, stats, started=1, gh=self.gh, gitlab_expiry=1798848000, last_success=123)
        text = (out / "github_mirror.prom").read_text()
        self.assertIn('github_mirror_repos{state="synced"} 1', text)
        self.assertIn("github_mirror_last_run_status 0", text)
        self.assertIn("github_mirror_last_success_timestamp_seconds 123", text)
        self.assertIn('github_mirror_token_expiry_timestamp_seconds{token="gitlab"} 1798848000', text)
        self.assertNotIn('token="github"', text)
        self.assertFalse((out / ".github_mirror.prom.tmp").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
