# config.sh - settings shared by all projects. Contains values only, no secrets.
# "build" = changing it needs a full "bash build.sh".
# "run"   = changing it needs "bash build.sh --generate-only", then recreating the containers.
# shellcheck shell=bash disable=SC2034

# Project used when build.sh gets no project name (a file in projects/).
DEFAULT_PROJECT="app1"

# --- names (build) ---
# One prefix for everything: images clamp-vm and clamp-proxy, containers and networks
# clamp-<project>-*. Before a change run "remove" for every project.
NAME_PREFIX="clamp"

# --- images (build) ---
BASE_IMAGE="registry.fedoraproject.org/fedora:45"
VM_IMAGE="localhost/$NAME_PREFIX-vm:latest"
PROXY_IMAGE="localhost/$NAME_PREFIX-proxy:latest"

# --- VM users (build) ---
DEV_USER="dev"                # runs Claude Code, no sudo, locked password
DEV_UID=1000
OPS_USER="optsdev"            # maintenance, sudo with password
OPS_UID=1001
OPS_HASH_FILE="$SELF_DIR/secrets/optsdev.hash"       # created by you, never shown
SSH_PUBLIC_KEY="$HOME/.ssh/id_ed25519.pub"           # public key only

# --- extra Fedora packages for every project (build), e.g. (nodejs gcc make) ---
EXTRA_PACKAGES=()

# --- Claude Code ---
CLAUDE_CHANNEL="stable"       # stable or latest (build: first install, run: updates)
CLAUDE_MIN_VERSION="2.1.341"  # (build and run)

# --- paths (run) ---
WORKSPACES_DIR="$HOME/agent-workspaces"      # the git guard must cover this directory
VM_WORKDIR="/workspace"

# --- git (host) ---
# Name of the remote that points from your main repo to the agent clone. The guard settings
# are global and use this name, so pick one that no other repository of yours uses.
# After a change run "bash build.sh --generate-only PROJECT" and follow the printed steps.
GIT_REMOTE="untrusted-vm"

# --- per-project defaults (run), a project file may override them ---
VM_RAM_MIB=8192
VM_CPUS=4

# SSH port forwarding, off by default. When "yes", only "ssh -L" to the listed
# ports on the VM's own localhost works. "ssh -R" always stays off.
ALLOW_PORT_FORWARDING="no"
FORWARD_PORTS=(3000 5173 8080)

# Hosts every project proxy allows. Exact names only, no wildcards.
BASE_DOMAINS=(
  api.anthropic.com
  claude.ai
  platform.claude.com
  downloads.claude.ai
  dl.fedoraproject.org
)
