# cn-gitlab — GitLab configuration, loaded by the container through
#   GITLAB_OMNIBUS_CONFIG=from_file('/omnibus/gitlab.rb')
# Tracked in git and free of secrets: everything host- or secret-specific
# comes from the container environment (docker-compose.yml <- .env). Apply a
# change with
#   docker exec cn-gitlab-gitlab-1 gitlab-ctl reconfigure
# and treat any deprecation warning it prints as a failure: several of these
# settings were renamed in 19.2 (nginx[...] -> gitlab_rails['nginx'][...],
# registry_nginx[...] -> registry['nginx'][...], pages_nginx[...] ->
# gitlab_pages['nginx'][...]). Key names verified against the 19.6.2
# gitlab.rb.template.
env = ->(key, default = nil) { v = ENV[key].to_s.strip; v.empty? ? default : v }

gitlab_host   = env.call('GITLAB_HOST', 'gitlab.lab.gn.al')
registry_host = env.call('REGISTRY_HOST', 'registry.lab.gn.al')
pages_host    = env.call('PAGES_HOST', 'pages.lab.gn.al')
vps_tailnet   = env.call('INFRA_VPS_TAILNET_IP', '100.64.0.1')

# ── One canonical origin ─────────────────────────────────────────────────────
# Baked into clone URLs, OIDC callbacks, registry tokens, runner config and
# Pages. Changing it later is a migration, not a setting.
external_url "https://#{gitlab_host}"
gitlab_rails['time_zone'] = env.call('TIMEZONE', 'UTC')
gitlab_rails['usage_ping_enabled'] = false
# Only read when the database is first seeded. Break-glass account: root.
gitlab_rails['initial_root_password'] = env.call('GITLAB_ROOT_PASSWORD') if env.call('GITLAB_ROOT_PASSWORD')

# ── TLS ends at the two Traefiks; nginx serves plain HTTP on :80 ────────────
# Because external_url is https, the bundled nginx tells Rails every request
# was https (X-Forwarded-Proto/Ssl), including plain-HTTP requests from the
# project bridge (mirror job, health check).
gitlab_rails['nginx']['listen_port'] = 80
gitlab_rails['nginx']['listen_https'] = false
letsencrypt['enable'] = false
# Real client addresses. Only the two proxies and the VPS are trusted to set
# X-Forwarded-For: 172.30.10.1 is the bridge gateway (cn-vulcan's traefik-lan
# arriving through the loopback publish), 172.30.10.10 is ts-gitlab
# (tailnet-proxy), and the VPS is the hop before it.
gitlab_rails['nginx']['real_ip_trusted_addresses'] = ['172.30.10.1', '172.30.10.10', vps_tailnet]
gitlab_rails['nginx']['real_ip_header'] = 'X-Forwarded-For'
gitlab_rails['nginx']['real_ip_recursive'] = 'on'

# ── Git over SSH: ssh://git@<gitlab_host>:2222 on LAN and tailnet ────────────
# sshd listens on 22 in the container; 2222 is what clients dial (traefik-lan
# on vulcan, traefik-lab on the VPS). This only changes the URLs GitLab shows.
gitlab_rails['gitlab_shell_ssh_port'] = 2222

# ── Container registry ──────────────────────────────────────────────────────
registry_external_url "https://#{registry_host}"
gitlab_rails['registry_enabled'] = true
registry['nginx']['listen_port'] = 80
registry['nginx']['listen_https'] = false
# Behind a TLS-terminating proxy the registry otherwise answers uploads with
# absolute http:// Location URLs and `docker push` fails.
registry['env'] = { 'REGISTRY_HTTP_RELATIVEURLS' => 'true' }

# ── Pages, single-domain mode: https://<pages_host>/<namespace>/<project> ───
# No wildcard: step-ca issues over HTTP-01 (no wildcards) and the Let's Encrypt
# wildcard on the VPS covers one label. Set together with access control in
# the FIRST reconfigure: changing the Pages URL afterwards means deleting the
# gitlab_pages section from gitlab-secrets.json so the OAuth app is recreated.
pages_external_url "https://#{pages_host}"
gitlab_pages['enable'] = true
gitlab_pages['namespace_in_path'] = true
gitlab_pages['access_control'] = true
gitlab_pages['nginx']['listen_port'] = 80
gitlab_pages['nginx']['listen_https'] = false
# The Pages daemon talks to the GitLab API inside the container instead of
# going out through traefik-lan. If Pages cannot authenticate, remove this
# line: it then uses external_url, which needs the step-ca root (already in
# trusted-certs) and the UFW rule for the Docker bridges.
gitlab_pages['internal_gitlab_server'] = 'http://localhost'

# ── Sign-in: Authentik (native OIDC), local root as break-glass ─────────────
# Authentik decides who may sign in (the application is bound to the groups
# `development` and `infra-admins`). Mapping IdP groups to GitLab admin is a
# paid feature, so the operator's account is promoted once (README).
if env.call('OIDC_CLIENT_ID')
  gitlab_rails['omniauth_enabled'] = true
  gitlab_rails['omniauth_allow_single_sign_on'] = ['openid_connect']
  gitlab_rails['omniauth_block_auto_created_users'] = false
  gitlab_rails['omniauth_auto_link_user'] = ['openid_connect']
  gitlab_rails['omniauth_providers'] = [
    {
      name: 'openid_connect',
      label: 'Authentik',
      args: {
        name: 'openid_connect',
        scope: %w[openid profile email],
        response_type: 'code',
        issuer: env.call('OIDC_ISSUER', 'https://auth.lab.gn.al/application/o/gitlab/'),
        discovery: true,
        client_auth_method: 'basic',
        pkce: true,
        client_options: {
          identifier: env.call('OIDC_CLIENT_ID'),
          secret: env.call('OIDC_CLIENT_SECRET'),
          redirect_uri: "https://#{gitlab_host}/users/auth/openid_connect/callback"
        }
      }
    }
  ]
end

# ── Mail ────────────────────────────────────────────────────────────────────
if env.call('SMTP_HOST')
  gitlab_rails['smtp_enable'] = true
  gitlab_rails['smtp_address'] = env.call('SMTP_HOST')
  gitlab_rails['smtp_port'] = env.call('SMTP_PORT', '587').to_i
  gitlab_rails['smtp_user_name'] = env.call('SMTP_USERNAME')
  gitlab_rails['smtp_password'] = env.call('SMTP_PASSWORD')
  gitlab_rails['smtp_authentication'] = 'login'
  gitlab_rails['smtp_enable_starttls_auto'] = true
  gitlab_rails['gitlab_email_from'] = env.call('SMTP_FROM') if env.call('SMTP_FROM')
end

# ── Backups: nightly by scripts/backup.sh, one week kept locally ────────────
gitlab_rails['backup_keep_time'] = 604_800

# ── Monitoring ──────────────────────────────────────────────────────────────
# The bundled Prometheus stays as the local collector (its exporters are on
# localhost already); the VPS Prometheus federates a short allowlist from it
# through tailnet-proxy. The runner is added as a scrape target here.
prometheus['listen_address'] = '0.0.0.0:9090'
prometheus['scrape_configs'] = [
  { 'job_name' => 'gitlab-runner', 'static_configs' => [{ 'targets' => ['172.30.10.30:9252'] }] }
]
alertmanager['enable'] = false
# Health endpoints (/-/health, /-/readiness, /-/metrics) from inside the
# container and from the project bridge. Requests arriving through a proxy
# carry the real client address and are refused.
gitlab_rails['monitoring_whitelist'] = ['127.0.0.0/8', '::1/128', '172.30.10.0/24']

# ── Not used here ───────────────────────────────────────────────────────────
gitlab_kas['enable'] = false
gitlab_rails['gitlab_kas_enabled'] = false

# ── Sizing: one operator, and CI shares the four cores ──────────────────────
puma['worker_processes'] = 2
sidekiq['concurrency'] = 10
