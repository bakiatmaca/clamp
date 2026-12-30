#!/bin/bash
# Runs as root when the VM starts. Writes the per-project settings, then starts sshd.
# Arguments: PROXY_URL CHANNEL MIN_VERSION SANDBOX_DOMAINS FORWARD_PORTS
# The last two are comma-separated lists, "-" means empty.
set -euo pipefail
export PATH=/usr/sbin:/usr/bin
umask 022

fail() { echo "clamp-entrypoint: $*" >&2; exit 1; }

[ "$#" -eq 5 ] || fail "expected 5 arguments, got $#"
proxy="$1"; channel="$2"; min_version="$3"; domains="$4"; ports="$5"
[[ "$proxy" =~ ^http://[0-9.]+:[0-9]+$ ]]               || fail "invalid proxy URL"
[[ "$channel" =~ ^(stable|latest)$ ]]                   || fail "invalid channel"
[[ "$min_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]        || fail "invalid minimum version"
[[ "$domains" =~ ^(-|[a-z0-9.-]+(,[a-z0-9.-]+)*)$ ]]    || fail "invalid domain list"
[[ "$ports" =~ ^(-|[0-9]+(,[0-9]+)*)$ ]]                || fail "invalid port list"

domain_json=""
if [ "$domains" != - ]; then domain_json="\"${domains//,/\", \"}\""; fi

# Claude Code policy. Lower-level settings cannot override it.
# Shell commands reach only the project's extra hosts, not the hosts Claude Code itself uses.
mkdir -p /etc/claude-code
cat > /etc/claude-code/managed-settings.json << JSON
{
  "allowManagedHooksOnly": true,
  "disableClaudeAiConnectors": true,
  "autoUpdatesChannel": "$channel",
  "minimumVersion": "$min_version",
  "requiredMinimumVersion": "$min_version",
  "env": {
    "HTTPS_PROXY": "$proxy",
    "HTTP_PROXY": "$proxy",
    "NO_PROXY": "localhost,127.0.0.1,::1"
  },
  "sandbox": {
    "enabled": true,
    "failIfUnavailable": true,
    "allowUnsandboxedCommands": false,
    "enableWeakerNestedSandbox": false,
    "network": {
      "allowManagedDomainsOnly": true,
      "allowedDomains": [$domain_json]
    },
    "credentials": {
      "preset": "standard",
      "files": [
        { "path": "~/.claude/.credentials.json", "mode": "deny" }
      ]
    }
  },
  "permissions": {
    "deny": ["Read(~/.claude/.credentials.json)"]
  }
}
JSON

cat > /etc/profile.d/clamp-proxy.sh << SHELL
export HTTPS_PROXY=$proxy HTTP_PROXY=$proxy NO_PROXY=localhost,127.0.0.1,::1
export https_proxy=$proxy http_proxy=$proxy no_proxy=localhost,127.0.0.1,::1
SHELL

# sudo drops the proxy variables, so dnf gets its own setting.
# The file may be missing in newer Fedora images.
mkdir -p /etc/dnf
touch /etc/dnf/dnf.conf
sed -i '/^proxy=/d' /etc/dnf/dnf.conf
grep -q '^\[main\]' /etc/dnf/dnf.conf || echo '[main]' >> /etc/dnf/dnf.conf
sed -i "/^\[main\]/a proxy=$proxy" /etc/dnf/dnf.conf

{
  if [ "$ports" = - ]; then
    echo "AllowTcpForwarding no"
  else
    echo "AllowTcpForwarding local"
    printf 'PermitOpen'
    for port in ${ports//,/ }; do printf ' localhost:%s 127.0.0.1:%s' "$port" "$port"; done
    echo
  fi
} > /etc/ssh/sshd_config.d/00-clamp-forwarding.conf

# Creates only missing keys, so every VM gets its own and keeps it across restarts.
ssh-keygen -A
sshd -t || fail "invalid sshd configuration"
echo "HOSTKEY $(ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub)"
exec /usr/sbin/sshd -D -e
