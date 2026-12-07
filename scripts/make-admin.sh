#!/usr/bin/env bash
# cn-gitlab/scripts/make-admin.sh <username> — promote a GitLab account to
# administrator. Run on vulcan.
#
# Mapping Authentik groups to GitLab admin is a paid GitLab feature, so the
# operator's account is promoted once, after its first OIDC sign-in created it:
#   ./scripts/make-admin.sh gonzalo
# `root` (password in Kauket, vulcan.cn_gitlab_env) stays the break-glass admin.
set -euo pipefail
user="${1:-}"
[[ "$user" =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "usage: $0 <gitlab-username>" >&2; exit 2; }
docker exec -i cn-gitlab-gitlab-1 gitlab-rails runner - <<RUBY
u = User.find_by_username('${user}')
abort("no GitLab user '${user}' yet: sign in once through Authentik first") unless u
u.update!(admin: true)
puts "#{u.username} (#{u.email}) is now an administrator"
RUBY
