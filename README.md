# cn-gitlab

GitLab CE on `vulcan.lan`: web, git over SSH, container registry, Pages, CI runners, and a mirror of every GitHub repository of `GonzaloAlvarez` that carries a `dev-*` topic. GitHub is primary for now; the layout lets each project later become GitLab-primary without changing its path.

| What | Where |
|---|---|
| Web | `https://gitlab.lab.gn.al` (canonical, LAN and tailnet). `gitlab.vulcan.lan` redirects to it. |
| Git over SSH | `ssh://git@gitlab.lab.gn.al:2222/<group>/<project>.git` (LAN and tailnet) |
| Registry | `registry.lab.gn.al/<group>/<project>` |
| Pages | `https://pages.lab.gn.al/<project>-<id>` (GitLab's "unique domain" default), or `/<group>/<project>` when that project setting is off |
| Sign-in | Authentik (groups `development`, `infra-admins`); local `root` is break-glass |

The host edge (Traefik with step-ca, firewall, disks, Cockpit, host monitoring) is [cn-vulcan](../cn-vulcan/). Deploy that first.

## Health checks

```sh
docker compose -p cn-gitlab ps                          # gitlab healthy; helpers Up
docker exec cn-gitlab-gitlab-1 curl -fsS http://127.0.0.1/-/readiness   # every check "ok"
docker exec cn-gitlab-gitlab-1 gitlab-ctl status        # every service "run:"
curl -sI https://gitlab.lab.gn.al/users/sign_in | head -1               # 200
curl -s -o /dev/null -w '%{http_code}\n' https://registry.lab.gn.al/v2/ # 401 (registry answers, auth required)
ssh -p 2222 git@gitlab.lab.gn.al                        # "Welcome to GitLab, @<you>!"
docker logs --tail 5 cn-gitlab-github-mirror-1          # "done: tracked=…, unchanged=…"
cat textfile/*.prom | grep -v '^#'                      # mirror, backup and update metrics
docker exec cn-gitlab-gitlab-runner-1 gitlab-runner verify   # both runners "is valid"
```

From the VPS: `docker exec cloudnet-consul-1 consul catalog services | grep gitlab` lists `gitlab`, `gitlab-registry`, `gitlab-pages`.

## How it is put together

| Container | Network | Role |
|---|---|---|
| `gitlab` | bridge `172.30.10.20`; publishes `127.0.0.1:18080` (HTTP) and `:12222` (SSH) | Omnibus GitLab. Its nginx serves all three names on port 80 and routes by Host. |
| `ts-gitlab` + `tailnet-proxy`, `consul-register`, `promtail`, `node-exporter`, watchdog | the sidecar's netns, tailnet node `gitlab` (`tag:svc`) | Tailnet side: `:8080` HTTP, `:2222` SSH, `:9090/federate`, `:9100` textfile metrics |
| `ci-docker` | bridge `172.30.10.31` | The CI Docker daemon; store on `/srv/ci/docker` |
| `gitlab-runner` | bridge `172.30.10.30` | Two runners, both using `ci-docker` |
| `github-mirror` | bridge | The mirror loop |
| `backup` | bridge | Weekly offsite archive (offen) |

**GitLab is not in the Tailscale namespace, on purpose.** Everything in a sidecar's namespace is recreated when the sidecar is (image update, restart, watchdog, reconciler). For GitLab that is minutes of downtime and a kill in the middle of a migration, so only a small Traefik lives there and forwards over the bridge.

**GitLab's healthcheck is deliberately slow to fail** (30 minutes of grace, then 4 hours of failures). The amun-docker reconciler recreates any container that is `unhealthy` five minutes after it started; GitLab's own boot, upgrades and restores take longer than that. Do not shorten it. Real outages are alerted by the probes instead.

Request paths:

- LAN: client → `traefik-lan` on vulcan (step-ca) → `127.0.0.1:18080` → GitLab nginx
- Tailnet: client → `traefik-lab` on the VPS (Let's Encrypt) → `gitlab.ts.gn.al:8080` → GitLab nginx
- SSH: `:2222` on vulcan (LAN) or on the VPS (tailnet) → GitLab's sshd

State lives in `./data` on the NVMe home volume: `data/config` (`/etc/gitlab`), `data/data` (`/var/opt/gitlab`: database, repositories, registry, backups), `data/logs`, `data/mirror` (bare caches + `state.json`).

## First install

Prerequisites: [cn-vulcan](../cn-vulcan/) is up (disks, Docker on the SSD, firewall, traefik-lan) and the three names resolve to `10.0.0.231` on the LAN.

1. **Authentik.** On neptune: `cd ~/cn-authentik && git pull && ./setup-gitlab-oidc.sh` (or from the Mac on the LAN: `./setup-gitlab-oidc.sh --auth-url https://auth.neptune.lan --token <bootstrap token>`). It prints the client id and secret.
2. **Secrets.** On the Mac, fill a copy of `.env.example` (root password, OIDC pair, SMTP, backup credentials; leave `GITLAB_AUTHKEY` and `GITHUB_MIRROR_TOKEN` empty if you do not have them yet) and store it:
   ```sh
   kauket add vulcan.cn_gitlab_env ./gitlab.env --dest /home/gonzalo/cn-gitlab/.env --mode 0600
   ```
3. **GitLab on the LAN.** On vulcan:
   ```sh
   git clone https://github.com/GonzaloAlvarez/cn-gitlab ~/cn-gitlab && cd ~/cn-gitlab
   kauket get vulcan.cn_gitlab_env && ./setup.sh
   ```
   The first boot takes 5 to 10 minutes. Then sign in as `root` once to confirm the break-glass password.
4. **Retained keys.** Right after the first boot, store `gitlab-secrets.json` and the SSH host keys in Kauket (see [Retained keys](#retained-keys)).
5. **Tokens, runners, mirror bot.** On the Mac: `./scripts/bootstrap.sh`, then the two commands it prints (`kauket add …`, and on vulcan `kauket get … && ./setup.sh`). This starts the CI daemon and the runners.
6. **Tailnet.** Mint a `tag:svc` preauth key on the VPS (command in `.env.example`), add it as `GITLAB_AUTHKEY`, refresh `.env`, `./setup.sh`. The VPS side (TCP entrypoint 2222, ACL rule) is in `cn-root-docker`.
7. **Mirror.** Without a GitHub token the mirror syncs public repositories only (anonymous API). For the private ones, create the token described in `.env.example`, add it as `GITHUB_MIRROR_TOKEN` and refresh `.env`. Pilot with two repositories before letting the loop run:
   ```sh
   docker compose -p cn-gitlab run --rm github-mirror python3 /app/github_mirror.py --dry-run
   docker compose -p cn-gitlab run --rm github-mirror python3 /app/github_mirror.py --only thoth,gear
   docker compose -p cn-gitlab up -d github-mirror
   ```
8. **Your account.** Sign in through Authentik once. GitLab creates the account with your **Authentik** username (the operator's is `akadmin`, not the host account `gonzalo`). That name must be in `MIRROR_GROUP_OWNERS`: the mirror groups are private, and within one mirror run (10 minutes) the listed accounts become their Owner; until then the account sees no projects at all. Then `./scripts/make-admin.sh akadmin`.
9. **Boot units and cron.** `amun docker`, then `~/dev/amun-docker/verify --host vulcan.lan` from the Mac.
10. **Backup proof.** `sudo ./scripts/backup.sh`, `docker exec cn-gitlab-backup-1 /usr/bin/backup`, check the object in S3 (`gitlab/`) and the file on the NAS (`/gitlab/`), then `sudo ./scripts/restore-test.sh`.

Refreshing `.env` in Kauket changes the environment of the containers that read it; `./setup.sh` recreates them. For `gitlab` that means a restart of a few minutes, so batch `.env` changes.

## Deploy a change

```sh
cd ~/cn-gitlab && git pull && ./setup.sh
```

`setup.sh` recreates the helpers whose config file changed and runs `gitlab-ctl reconfigure` when `omnibus/gitlab.rb` changed. To recreate a single helper by hand: `docker compose -p cn-gitlab up -d --force-recreate --no-deps <service>`. Never `--force-recreate` the whole project, and do not use `systemctl restart docker-compose@cn-gitlab` for routine changes: both stop GitLab.

`omnibus/gitlab.rb` is tracked and holds no secrets; it reads the container environment. After a reconfigure, treat any deprecation warning as a bug to fix: several setting names changed in 19.2.

## CI

Both runners run jobs in the dedicated CI Docker daemon, never on the host's Docker.

| Runner | Picks up | Docker socket |
|---|---|---|
| `vulcan-default` | jobs without tags | no |
| `vulcan-docker-build` | jobs tagged `docker-build` | yes, the CI daemon's |

Projects can also have a runner of their own on another host, for what Linux containers cannot build; see [A runner on a Mac](#a-runner-on-a-mac). Those are not instance runners and never pick up other projects' jobs.

```yaml
build-image:
  tags: [docker-build]
  image: docker:29.10.1-cli
  script:
    - echo "$CI_REGISTRY_PASSWORD" | docker login -u "$CI_REGISTRY_USER" --password-stdin "$CI_REGISTRY"
    - docker build -t "$CI_REGISTRY_IMAGE:$CI_COMMIT_SHORT_SHA" .
    - docker push "$CI_REGISTRY_IMAGE:$CI_COMMIT_SHORT_SHA"

pages:
  script: [mkdir -p public, cp -r site/* public/]
  artifacts: { paths: [public] }
```

- The image cache is warm between jobs (`/srv/ci`). Every Sunday `scripts/ci-prune.sh` removes images, build cache and stopped containers that were **created** more than a week ago and are not in use (Docker's `until` filter is by creation time, not last use), so a week-old CI image is pulled again from the registry on the next job.
- Each job container gets the runner's `/cache` volume: one named volume per runner, project and concurrency slot, kept between jobs and **never pruned**. A build can point its tool caches (`CARGO_HOME`, `GRADLE_USER_HOME`, a target directory) straight at it, which is far faster than `cache:` (with no cache server configured, `cache:` zips the directories into that same volume on every job). Such a job must bound its own growth.
- Jobs resolve `gitlab`, `registry` and `pages.lab.gn.al` to vulcan's LAN address. Git and artifact transfers trust step-ca automatically. Other tools in a job script must be told: the root is mounted at `/etc/step-ca/root_ca.crt` (`curl --cacert`, or copy it into the image's trust store).
- The socket is a barrier against accidents, not a security boundary: a `docker-build` job can start any container on the CI daemon. It still cannot reach the host's own containers.
- `concurrent = 2` and the daemon is capped at 6 CPUs and 36 GB so GitLab keeps room. Change both in `runner/config.toml.tmpl` and `docker-compose.yml`.

## GitHub mirror

Every 10 minutes `github-mirror` lists the owner's repositories, keeps those with a topic matching `^dev-([a-z0-9][a-z0-9-]*)$` (thoth's rule), and syncs the ones whose `pushed_at` changed. Once a day it syncs all of them.

- **Layout:** topic `dev-cloudnet` → group `cloudnet/`, `dev-amun` → `amun/`, `dev-core` → `core/`. Projects are private. GitHub topics and description are copied. A repository with two `dev-*` topics goes to the alphabetically first group.
- **Contract while GitHub is primary:** the GitLab copy is overwritten. Force-pushes propagate; branches and tags that exist only in GitLab are deleted.
- **Stop mirroring one project** (it became GitLab-primary): add the topic `gitlab-primary` to the GitLab project. From then on the mirror no longer pushes to it or touches its topics and description (it still follows a GitHub rename or topic move of the same repository); add a push mirror to GitHub in the project's settings if you want the reverse direction.
- **New repository:** give it a `dev-*` topic on GitHub; it appears within one interval. **Renamed:** the project is renamed. **Topic changed:** the project is transferred to the other group (this fails once it holds container images; the mirror then keeps syncing it where it is and logs a warning).
- **Never deleted:** a repository that loses its topic or disappears from GitHub is only counted (`github_mirror_repos{state="orphaned"}`).
- LFS objects are not mirrored; repositories using LFS are counted (`state="lfs"`).
- `github_mirror_github_authenticated` is 0 while the mirror runs without a GitHub token (public repositories only).

```sh
docker logs --tail 50 cn-gitlab-github-mirror-1
docker compose -p cn-gitlab run --rm github-mirror python3 /app/github_mirror.py --only <repo>   # one repository, now
python3 mirror/test_github_mirror.py                                                              # the test suite
```

Both tokens expire: the mirror-bot token after 364 days (`scripts/bootstrap.sh --rotate` on the Mac), the GitHub token when you set it to. `github_mirror_token_expiry_timestamp_seconds` feeds the alert.

## GitLab-native projects

A project that lives only here (never on GitHub) and is built by this instance's CI goes in a group the mirror does **not** manage. The mirror only ever touches the groups named after a GitHub `dev-*` topic (`cloudnet/`, `amun/`, `core/`) and never lists other groups, so anything outside them is invisible to it. `apps/` is the first such group (`apps/moboutline`, the Outline Android app).

```sh
scripts/project-bootstrap.sh apps/moboutline                          # on the operator Mac; idempotent
scripts/project-bootstrap.sh apps/moboutline --variables ci-vars.env   # also set CI/CD variables
scripts/project-bootstrap.sh apps/moboutline --variables ci-vars.env --environment android-release --unmasked ANDROID_KEY_ALIAS
scripts/project-bootstrap.sh apps/moboutline --runner klaus-ios --runner-tags macos-ios   # a runner of the project's own
```

It mints a short-lived admin token inside GitLab (the `bootstrap.sh` pattern: generated on the Mac, installed through one rails-runner call, revoked on exit, never printed; two days is the backstop expiry, because a one-day token minted in the evening is already expired by GitLab's date arithmetic) and then: creates the private group with `akadmin` as Owner; creates the private project with the topic `gitlab-primary` (a guard: should a same-named GitHub repository ever get a matching `dev-<group>` topic, the mirror adopts but never overwrites it), Auto DevOps off and a 45-minute job timeout; protects the tag pattern `v*`; registers the operator's SSH public key on `akadmin` when it is missing; and with `--variables` stores each `KEY=VALUE` line as a **protected and masked** CI/CD variable. It refuses the mirror's groups.

- **Clone and push:** `ssh://git@gitlab.lab.gn.al:2222/<group>/<project>.git`. The Mac's `~/.ssh/config` has no GitLab entry, so set the key per repository: `git config core.sshCommand "ssh -i ~/.ssh/gonzalo_main_private_key.pem -o IdentitiesOnly=yes"`.
- **Protected variables** (a signing key, for example) reach only pipelines on protected refs: the default branch, and tags matching `v*`. CI variables and secure files are encrypted with `gitlab-secrets.json` and are in the nightly backup; registry images, job artifacts and packages are not (CI rebuilds them).
- **Scope a secret to the one job that needs it.** A protected variable without an environment scope is handed to every job on a protected ref, on every runner that can take the job, including a shell runner on somebody's laptop. `--environment NAME` scopes the variables of that run (and removes an unscoped copy of the same key); the job then declares `environment: { name: NAME, action: prepare }`, which records no deployment. `apps/moboutline` keeps its Android signing key this way and makes every other job fail if the key shows up (`ci/no-release-key.sh`). `--unmasked KEY` is for values that are not secrets: GitLab prints `[MASKED]` wherever a masked value occurs in a log, file names included.
- **A project's own registry image works as a job `image:`.** The runner pulls a private image from `registry.lab.gn.al/<group>/<project>/…` with the job's credentials, no extra login. `apps/moboutline` builds its toolchain image in a `docker-build` job (only when the tag is missing from the registry) and runs every other job in it; its tool caches sit on the runner's `/cache` volume rather than in `cache:`.
- **Publishing from a job:** the job token (`JOB-TOKEN` header) can upload to the project's generic package registry and create a Release. From inside a job, `$CI_API_V4_URL` is the LAN name, whose certificate needs `--cacert /etc/step-ca/root_ca.crt` (the runners mount it).
- **These repositories exist only on vulcan.** The nightly `gitlab-backup` (S3 + NAS) is their only other copy.

### A runner on a Mac

Xcode and the iOS Simulator do not run in a container, so a project that needs them gets a runner on one of the operator's Macs: `runner-mac/` (pinned `gitlab-runner` binary in `~/.local/bin`, shell executor, one job at a time, builds under `~/ci`, a LaunchAgent in the login session). The first is `klaus-ios` on klaus for `apps/moboutline`.

```sh
# operator Mac: create the runner; its token lands in ./runner-<name>.env (0600, git-ignored, never printed)
scripts/project-bootstrap.sh apps/moboutline --runner klaus-ios --runner-tags macos-ios
# put the token in the Kauket store that serves that Mac, then delete the file. klaus is the admin of its own
# store, so there the file is copied over and added on klaus itself:
kauket add klaus.gitlab_runner_env <file> --dest /Users/gonzalo/.gitlab-runner/runner.env --mode 0600
# on that Mac, as the user logged in at its screen:
kauket get klaus.gitlab_runner_env && ~/dev/cloudnet/cn-gitlab/runner-mac/setup.sh
```

- **What it may run.** The runner is created for one project, locked to it, takes only jobs that carry its tag, and only on protected refs. A shell executor runs a job's script as the logged-in user, straight on that Mac: do not widen any of the three.
- **It is allowed to be away.** A laptop sleeps and travels. Jobs for it should be `allow_failure: true` with `needs: []`, so a pipeline never waits for it to publish and ends "passed with warnings" when the Mac does not answer (GitLab drops a pending job that no online runner can take after about an hour). It is deliberately not covered by the `GitLabRunnerOffline` alert.
- **It needs the login session.** The agent is limited to the Aqua session (keychain, Simulator). After a reboot the runner is offline until the user logs in at the screen.
- **Trust.** No `tls-ca-file`: a laptop sees the canonical name over the tailnet (Let's Encrypt) or on the LAN (step-ca), and the step-ca root is trusted through the System keychain.
- **Check:** `~/.local/bin/gitlab-runner verify --config ~/.gitlab-runner/config.toml`; log in `~/Library/Logs/gitlab-runner.log`. `--rotate-runner` on the bootstrap replaces the token; `runner-mac/setup.sh --remove` uninstalls.

## Backups and restore

| What | When | Where |
|---|---|---|
| `gitlab-backup create` (database, repositories, uploads, LFS, Pages) | nightly 02:00, `scripts/backup.sh` | `data/data/backups/`, one week kept |
| `gitlab-ctl backup-etc` (`gitlab-secrets.json`, SSH host keys) | same run | `data/config/config_backup/`, one week kept |
| Both directories | Sunday 04:00, offen | S3 `cloudnet-lab-storage/gitlab/` and NAS WebDAV `/gitlab/`, 56 days |

Not backed up: registry image blobs, CI artifacts and packages (rebuilt by CI), the mirror's caches (rebuilt from GitHub), and the CI daemon's store.

**Restore** needs the exact GitLab version that made the backup, the application archive, and `gitlab-secrets.json`:

```sh
# on a fresh ./data with the same image tag, after the first boot finished:
docker cp <stamp>_gitlab_backup.tar cn-gitlab-gitlab-1:/var/opt/gitlab/backups/
docker exec cn-gitlab-gitlab-1 chown git:git /var/opt/gitlab/backups/<stamp>_gitlab_backup.tar
docker cp gitlab-secrets.json cn-gitlab-gitlab-1:/etc/gitlab/gitlab-secrets.json     # from the config archive or Kauket
docker exec cn-gitlab-gitlab-1 gitlab-ctl reconfigure
docker exec cn-gitlab-gitlab-1 gitlab-ctl stop puma && docker exec cn-gitlab-gitlab-1 gitlab-ctl stop sidekiq
docker exec -it cn-gitlab-gitlab-1 gitlab-backup restore BACKUP=<stamp>
docker exec cn-gitlab-gitlab-1 gitlab-ctl reconfigure && docker exec cn-gitlab-gitlab-1 gitlab-ctl restart
docker exec cn-gitlab-gitlab-1 gitlab-rake gitlab:doctor:secrets
```

`sudo ./scripts/restore-test.sh` runs exactly this against a throwaway container and compares it with the live instance. Run it after the first backup and after every minor upgrade. There is no volume snapshot (VG `main` is full), so the backup is the only rollback.

## Retained keys

Losing these breaks existing state. They are restored from Kauket on a rebuild and never regenerated.

| Material | Why |
|---|---|
| `data/config/gitlab-secrets.json` | Encrypts CI variables, runner and access tokens, 2FA secrets; signs OIDC and registry tokens |
| `data/config/ssh_host_*` | The host keys every git client pinned for `gitlab.lab.gn.al:2222` |
| `GITLAB_ROOT_PASSWORD` (in `.env`) | Break-glass sign-in |

They are readable only by root on vulcan, and only the Mac writes to Kauket. From the Mac:

```sh
( umask 077; ssh gonzalo@vulcan.lan 'cd ~/cn-gitlab/data/config && sudo tar -cz gitlab-secrets.json $(sudo ls | grep "^ssh_host_")' > gitlab-retained.tgz )
kauket add vulcan.cn_gitlab_retained_tgz ./gitlab-retained.tgz --dest /home/gonzalo/cn-gitlab/gitlab-retained.tgz --mode 0600   # add --force to replace
rm gitlab-retained.tgz
```

Repeat after a minor or major upgrade: new keys can be added to the secrets file. On a rebuild, `kauket get vulcan.cn_gitlab_retained_tgz` puts the archive in `~/cn-gitlab/`; unpack it into `data/config/` (as root) after the first boot of the new instance and before restoring a backup.

## Upgrading

GitLab migrates its schema on boot, runs background migrations afterwards and has required upgrade stops, so it is pinned and Watchtower never touches it (nor the runner and the CI daemon). `scripts/update-check.sh` compares the pin with Docker Hub every morning and feeds the `GitLabPatchAvailable` alert.

1. Read the release notes; for anything but a patch, check the path at <https://gitlab-com.gitlab.io/support/toolbox/upgrade-path/>.
2. Change the `gitlab/gitlab-ce` tag in `docker-compose.yml`, commit, push.
3. On vulcan: `cd ~/cn-gitlab && git pull && ./scripts/upgrade.sh` (add `--yes` for a minor or major, one run per required stop). It refuses while background migrations are pending, takes a backup, recreates only `gitlab` and waits for it.
4. Set `gitlab/gitlab-runner` to the same minor and `docker compose -p cn-gitlab up -d --no-deps gitlab-runner`. Mac runners: set `VERSION` and `SHA256` in `runner-mac/setup.sh` (the checksum is in `release.sha256` next to the binaries) and re-run it on each Mac. Bump `docker:<version>-dind` together with the `docker:<version>-cli` image in `runner/config.toml.tmpl` when you want a newer engine for CI.
5. After a minor or major: refresh the retained keys in Kauket and run the restore drill.

Unpin conditions: none for `gitlab`, `gitlab-runner` and `ci-docker` (explicit tags by design); `traefik:v3.6.9` moves with the fleet; `offen/docker-volume-backup:v2.43.4` moves with the other stacks.

## Monitoring

- **VPS plane** (`grafana.lab.gn.al`): federation from GitLab's bundled Prometheus (`gitlab.ts.gn.al:9090/federate`), the textfile metrics (`gitlab.ts.gn.al:9100`), the tailnet probe, logs in VPS Loki (`{stack="cn-gitlab"}`). Alert group `cn-gitlab`: GitLabDown, RunnerOffline, MirrorStale, MirrorFailures, MirrorOwnerMissing, BackupStale, GitLabPatchAvailable, MirrorTokenExpiring.
- **Dashboard**: "GitLab (cn-gitlab)" on `grafana.lab.gn.al` (`/d/gitlab`): health, traffic, Puma and Sidekiq, memory and CPU per component, PostgreSQL and Redis, CI runners, the GitHub mirror, backups and updates, certificates, logs. It is generated: edit `grafana/build-dashboards.py`, run it (it writes into `../cn-root-docker/tailnet/grafana/provisioning/dashboards/gitlab.json`), commit both repos, `git pull` on the VPS; Grafana rescans the directory every 30 s. A panel that needs a GitLab metric the VPS does not have yet also needs that metric in the `gitlab` job's `match[]` in `cn-root-docker/tailnet/prometheus/prometheus.yml`, followed by a recreate of the VPS `prometheus`.
- **LAN plane** (`grafana.kaiser.lan`): host metrics and SMART (cn-vulcan, dashboard "vulcan.lan overview"), LAN probes of the three names with their step-ca certificates.
- During an upgrade the probes fail for a few minutes and the LAN probe alert can fire; that is expected.
- `./scripts/ci-selftest.sh` is the end-to-end check for CI: it runs a plain job, a job with a service container, an image build/push/pull against the registry and a Pages deployment in a throwaway project, then deletes it. Run it after upgrades of GitLab, the runner or the CI daemon. The project holds a registry image, which GitLab requires to be removed before the project can go; the script does that and warns if the deletion did not go through. `./scripts/ci-selftest.sh --sweep` removes self-test projects left by `--keep` or an interrupted run.

## Troubleshooting

- **502 on the names.** GitLab is still starting or restarting: `docker exec cn-gitlab-gitlab-1 gitlab-ctl status`, `docker logs --tail 30 cn-gitlab-gitlab-1`. Component logs are files: `docker exec cn-gitlab-gitlab-1 gitlab-ctl tail <service>`.
- **Sign-in with Authentik fails.** `data/logs/gitlab-rails/auth_json.log`. Usual causes: the issuer is unreachable from the container (`docker exec cn-gitlab-gitlab-1 curl -sI https://auth.lab.gn.al/application/o/gitlab/.well-known/openid-configuration` must be 200 with no certificate error; the step-ca root comes from `certs/root_ca.crt`), or the redirect URI in Authentik is not exactly `https://gitlab.lab.gn.al/users/auth/openid_connect/callback`.
- **`docker push` fails after the first layer.** The registry answered with an `http://` upload URL: `REGISTRY_HTTP_RELATIVEURLS` did not apply (reconfigure), or a proxy cut a long upload (the Traefik `readTimeout` on vulcan, in `tailnet-proxy` and on the VPS).
- **A pipeline fails at once with no jobs.** A configuration error: Build → Pipeline editor shows it, or `GET /projects/:id/ci/lint`. A job named like a CI keyword (`image`, `services`, `variables`, …) is the classic one.
- **GitLab restart-loops on first boot with `Errno::EROFS … trusted-certs`.** A read-only mount inside `/etc/gitlab/trusted-certs`: reconfigure chmods every file there. The step-ca root is mounted read-write for that reason.
- **A job cannot clone or pull.** From a job: `getent hosts gitlab.lab.gn.al` must print `10.0.0.231`. If it prints the VPS address, the CI daemon lost its `--dns` flags or `extra_hosts`. A certificate error means the script uses a tool that does not know the step-ca root.
- **`ci-docker` does not start.** `/srv/ci` is not mounted (`findmnt /srv/ci`). That is the gate working: fix the mount, do not create the directory.
- **Tailnet side down, LAN fine.** `docker compose -p cn-gitlab ps ts-gitlab tailnet-proxy`; recreate the sidecar (not restart) and let the watchdog bring the helpers back. GitLab itself is unaffected.
- **Signed in, but no projects.** The account is not a member of the (private) mirror groups. `docker logs cn-gitlab-github-mirror-1 | grep -i owner` shows whether the name in `MIRROR_GROUP_OWNERS` exists in GitLab; the username is on your GitLab profile page, and `./scripts/make-admin.sh` without an argument lists the accounts. Correct the value in `vulcan.cn_gitlab_env`, `kauket get vulcan.cn_gitlab_env`, `./setup.sh`: the next run adds the account to every group.
- **Mirror reports failures.** `docker logs cn-gitlab-github-mirror-1 | grep FAILED`. A repository's error is kept in `data/mirror/state.json` and retried every run. `HTTP 401` means an expired token.
- **GitLab was killed during a migration** (power loss): start it again and let it finish; if it does not come back, restore the last backup with the same version.
