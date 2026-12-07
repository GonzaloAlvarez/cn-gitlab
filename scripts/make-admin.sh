#!/usr/bin/env bash
# cn-gitlab/scripts/make-admin.sh [username] — promote a GitLab account to
# administrator; without an argument, list the accounts. Run on vulcan.
#
# Mapping Authentik groups to GitLab admin is a paid GitLab feature, so the
# operator's account is promoted once, after its first OIDC sign-in created it.
# The GitLab username is the AUTHENTIK username (the operator's is akadmin),
# not the host account:
#   ./scripts/make-admin.sh            # which accounts exist
#   ./scripts/make-admin.sh akadmin
# `root` (password in Kauket, vulcan.cn_gitlab_env) stays the break-glass admin.
set -euo pipefail
user="${1:-}"
[[ -z "$user" || "$user" =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "usage: $0 [gitlab-username]" >&2; exit 2; }
docker exec -i cn-gitlab-gitlab-1 gitlab-rails runner - <<RUBY
list = -> {
  User.where(user_type: :human).order(:id).each do |u|
    how = u.identities.map(&:provider).join(',')
    puts "  #{u.username.ljust(16)} #{u.admin ? 'admin' : 'user '}  #{how.empty? ? 'local' : how}  last sign-in: #{u.current_sign_in_at&.utc&.strftime('%F %H:%M UTC') || 'never'}"
  end
}
name = '${user}'
if name.empty?
  puts "GitLab accounts:"
  list.call
  exit
end
u = User.find_by_username(name)
unless u
  warn "no GitLab user '#{name}'. Accounts that exist (sign in once through Authentik to create yours):"
  list.call
  exit 1
end
u.update!(admin: true)
puts "#{u.username} (#{u.email}) is now an administrator"
RUBY
