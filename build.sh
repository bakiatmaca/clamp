#!/usr/bin/env bash
# build.sh - builds the VM and proxy images and writes the run file of one project.
#
# Usage (as your normal user, never with sudo):
#   bash build.sh [PROJECT]                   build both images, write the run file
#   bash build.sh --generate-only [PROJECT]   write only the run file, build nothing
#
# All values come from config.sh and projects/PROJECT.sh. Nothing is asked.
# On the host this writes only into generated/ and the rootless image store.
# Git settings are only read. Containers and networks are not touched.
set -euo pipefail

SELF_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
LABEL_IMAGE='{{index .Labels "clamp.image"}}'
WORK=""

info() { printf '\n== %s\n' "$*"; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
cleanup() { if [ -n "$WORK" ]; then rm -rf -- "$WORK"; fi; }
trap cleanup EXIT

# show PATH - PATH as "~/..." when it is below the home directory, so printed commands stay short.
show() {
  local home
  for home in "$HOME" "$(realpath -m -- "$HOME")"; do
    case "$1" in "$home"/*) printf '~/%s' "${1#"$home"/}"; return ;; esac
  done
  printf '%s' "$1"
}

PROBLEMS=()
problem() { PROBLEMS+=("$*"); }
# need REGEX VALUE NAME
need() { [[ "$2" =~ $1 ]] || problem "$3 has an invalid value: '$2'"; }
port_in_use() { [ -n "$(ss -Hltn "sport = :$1")" ]; }

GENERATE_ONLY=0
if [ "${1:-}" = "--generate-only" ]; then GENERATE_ONLY=1; shift; fi
[ "$#" -le 1 ] || die "usage: bash build.sh [--generate-only] [PROJECT]"
[ "$(id -u)" -ne 0 ] || die "run this as your normal user, not as root"
for cmd in podman krun git ss ssh-keygen sha256sum stat; do
  command -v "$cmd" >/dev/null || die "missing command: $cmd"
done

# ----------------------------- load and validate settings -----------------------------
source "$SELF_DIR/config.sh"
PROJECT="${1:-$DEFAULT_PROJECT}"
[[ "$PROJECT" =~ ^[a-z0-9][a-z0-9_-]{0,39}$ ]] || die "invalid project name: '$PROJECT'"
[ -f "$SELF_DIR/projects/$PROJECT.sh" ] || die "missing file: projects/$PROJECT.sh"
source "$SELF_DIR/projects/$PROJECT.sh"
source "$SELF_DIR/lib/git-check.sh"

info "Checking settings for project $PROJECT"
CLONE_DIR="$WORKSPACES_DIR/$PROJECT"
SAFE_PATH='^/[A-Za-z0-9._/-]+$'
USER_NAME='^[a-z][a-z0-9_-]{0,30}$'
HOST_NAME='^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$'
for name in WORKSPACES_DIR MAIN_REPO VM_WORKDIR SELF_DIR HOME; do
  need "$SAFE_PATH" "${!name}" "$name"
  case "${!name}/" in */../*|*/./*|*//*) problem "$name must be a clean absolute path without a trailing slash: '${!name}'" ;; esac
done
case "$WORKSPACES_DIR/" in "$HOME"/?*) ;; *) problem "WORKSPACES_DIR must be a directory below your home" ;; esac
case "$MAIN_REPO/" in "$WORKSPACES_DIR"/*) problem "MAIN_REPO must not be inside WORKSPACES_DIR" ;; esac
case "$WORKSPACES_DIR/" in "$MAIN_REPO"/*) problem "WORKSPACES_DIR must not be inside MAIN_REPO" ;; esac
case "$SELF_DIR/" in "$WORKSPACES_DIR"/*) problem "these scripts must not be inside WORKSPACES_DIR" ;; esac
case "$VM_WORKDIR/" in
  /bin/*|/boot/*|/dev/*|/etc/*|/home/*|/lib/*|/lib64/*|/proc/*|/root/*|/run/*|/sbin/*|/sys/*|/tmp/*|/usr/*|/var/*)
    problem "VM_WORKDIR must not be a system directory: '$VM_WORKDIR'" ;;
esac
need '^[A-Za-z0-9][A-Za-z0-9./_-]*(:[A-Za-z0-9._-]+)?$' "$BASE_IMAGE" BASE_IMAGE
need '^localhost/[a-z0-9][a-z0-9._-]*:[a-z0-9._-]+$' "$VM_IMAGE" VM_IMAGE
need '^localhost/[a-z0-9][a-z0-9._-]*:[a-z0-9._-]+$' "$PROXY_IMAGE" PROXY_IMAGE
need '^[a-z0-9][a-z0-9-]{0,19}$' "$NAME_PREFIX" NAME_PREFIX
need "$USER_NAME" "$DEV_USER" DEV_USER
need "$USER_NAME" "$OPS_USER" OPS_USER
need '^[1-9][0-9]{3,4}$' "$DEV_UID" DEV_UID
need '^[1-9][0-9]{3,4}$' "$OPS_UID" OPS_UID
[ "$DEV_USER" != "$OPS_USER" ] || problem "DEV_USER and OPS_USER must differ"
[ "$DEV_UID" != "$OPS_UID" ]   || problem "DEV_UID and OPS_UID must differ"
[ "$VM_IMAGE" != "$PROXY_IMAGE" ] || problem "VM_IMAGE and PROXY_IMAGE must differ"
need '^(stable|latest)$' "$CLAUDE_CHANNEL" CLAUDE_CHANNEL
need '^[0-9]+\.[0-9]+\.[0-9]+$' "$CLAUDE_MIN_VERSION" CLAUDE_MIN_VERSION
need '^[1-9][0-9]{2,6}$' "$VM_RAM_MIB" VM_RAM_MIB
need '^[1-9][0-9]?$' "$VM_CPUS" VM_CPUS
need '^(yes|no)$' "$ALLOW_PORT_FORWARDING" ALLOW_PORT_FORWARDING
need '^[a-z][a-z0-9-]{0,30}$' "$GIT_REMOTE" GIT_REMOTE
case "$GIT_REMOTE" in origin|upstream) problem "GIT_REMOTE must not be '$GIT_REMOTE', the guard would disable pushing to it" ;; esac
need '^(10\.[0-9]{1,3}|172\.(1[6-9]|2[0-9]|3[01])|192\.168)\.[0-9]{1,3}$' "$SUBNET_PREFIX" SUBNET_PREFIX
for octet in ${SUBNET_PREFIX//./ }; do
  if [[ "$octet" =~ ^[0-9]+$ ]] && [ "$octet" -gt 255 ]; then problem "SUBNET_PREFIX has an octet above 255"; fi
done
for port in "$SSH_PORT" ${FORWARD_PORTS[@]+"${FORWARD_PORTS[@]}"}; do
  if ! [[ "$port" =~ ^[1-9][0-9]{3,4}$ ]] || [ "$port" -gt 65535 ] || [ "$port" -lt 1024 ]; then
    problem "port must be between 1024 and 65535: '$port'"
  fi
done
for package in ${EXTRA_PACKAGES[@]+"${EXTRA_PACKAGES[@]}"}; do need '^[A-Za-z0-9][A-Za-z0-9._+-]*$' "$package" EXTRA_PACKAGES; done
for domain in "${BASE_DOMAINS[@]}" ${EXTRA_DOMAINS[@]+"${EXTRA_DOMAINS[@]}"}; do
  need "$HOST_NAME" "$domain" "allowlist entry"
  if [[ "$domain" =~ ^[0-9.]+$ ]]; then problem "allowlist entries must be host names, not IP addresses: '$domain'"; fi
done

# Two projects must not share a port or a subnet.
for file in "$SELF_DIR"/projects/*.sh; do
  other=$(basename "$file" .sh)
  if [ "$other" = "$PROJECT" ]; then continue; fi
  values=$(SSH_PORT="" SUBNET_PREFIX=""; source "$file"; echo "$SSH_PORT $SUBNET_PREFIX")
  if [ "${values% *}" = "$SSH_PORT" ];      then problem "SSH_PORT $SSH_PORT is also used by project $other"; fi
  if [ "${values#* }" = "$SUBNET_PREFIX" ]; then problem "SUBNET_PREFIX $SUBNET_PREFIX is also used by project $other"; fi
done

# Never replace an image that this kit did not create.
for image in "$VM_IMAGE" "$PROXY_IMAGE"; do
  if podman image exists "$image" && [ -z "$(podman image inspect --format "$LABEL_IMAGE" "$image")" ]; then
    problem "image $image exists but was not created by these scripts, change the name in config.sh"
  fi
done

VM_NAME="$NAME_PREFIX-$PROJECT-vm"
PROXY_NAME="$NAME_PREFIX-$PROJECT-proxy"
if ! { podman container exists "$VM_NAME" &&
       [ "$(podman container inspect --format '{{.State.Running}}' "$VM_NAME")" = true ]; }; then
  if [[ "$SSH_PORT" =~ ^[0-9]+$ ]] && port_in_use "$SSH_PORT"; then problem "port $SSH_PORT is already in use on the host"; fi
fi

if [ "$GENERATE_ONLY" -eq 0 ]; then
  if [ ! -f "$SSH_PUBLIC_KEY" ]; then
    problem "SSH public key not found: $SSH_PUBLIC_KEY (set SSH_PUBLIC_KEY in config.sh)"
  elif grep -q 'PRIVATE KEY' "$SSH_PUBLIC_KEY" || ! ssh-keygen -lf "$SSH_PUBLIC_KEY" >/dev/null 2>&1; then
    problem "not a valid SSH public key: $SSH_PUBLIC_KEY"
  fi
  if [ ! -f "$OPS_HASH_FILE" ]; then
    problem "password hash for $OPS_USER not found. Create it with:
      mkdir -p $(show "$(dirname "$OPS_HASH_FILE")") && chmod 700 $(show "$(dirname "$OPS_HASH_FILE")")
      (umask 077 && openssl passwd -6 > $(show "$OPS_HASH_FILE"))"
  else
    if [ "$(stat -c %a "$OPS_HASH_FILE")" != 600 ]; then problem "run: chmod 600 $OPS_HASH_FILE"; fi
    if ! [[ "$(cat "$OPS_HASH_FILE")" =~ ^\$(6|y)\$[A-Za-z0-9./\$=]{40,}$ ]]; then
      problem "$OPS_HASH_FILE must contain one password hash and nothing else"
    fi
  fi
else
  podman image exists "$VM_IMAGE"    || problem "image $VM_IMAGE is missing, run build.sh without --generate-only"
  podman image exists "$PROXY_IMAGE" || problem "image $PROXY_IMAGE is missing, run build.sh without --generate-only"
fi

if [ "${#PROBLEMS[@]}" -gt 0 ]; then
  echo "Nothing was changed. Fix these first:"
  for entry in "${PROBLEMS[@]}"; do echo "  - $entry"; done
  exit 1
fi
echo "ok"

OUT_REL="generated/$PROJECT"                       # relative to the kit directory
RUN_REL="$OUT_REL/run-$PROJECT.sh"
STEPS_REL="$OUT_REL/next-steps-$PROJECT.txt"
OUT_DIR="$SELF_DIR/$OUT_REL"
RUN_FILE="$SELF_DIR/$RUN_REL"
STEPS_FILE="$SELF_DIR/$STEPS_REL"
PROXY_CONF_DIR="$OUT_DIR/proxy"
WORK=$(mktemp -d)
chmod 700 "$WORK"

# ----------------------------- build -----------------------------
if [ "$GENERATE_ONLY" -eq 0 ]; then
  # A failed build must not leave a usable old run file behind.
  rm -f -- "$RUN_FILE"

  info "Building the proxy image"
  podman build --layers=false --build-arg "BASE_IMAGE=$BASE_IMAGE" -t "$PROXY_IMAGE" "$SELF_DIR/image-proxy" \
    || die "proxy image build failed, no run file was written"

  info "Building the VM image"
  mkdir "$WORK/vm"
  cp "$SELF_DIR"/image-vm/{Containerfile,entrypoint.sh,sshd.conf} "$WORK/vm/"
  cp "$SSH_PUBLIC_KEY" "$WORK/vm/authorized_keys"
  chmod 644 "$WORK"/vm/*
  podman build --layers=false --secret "id=ops_hash,src=$OPS_HASH_FILE" \
    --build-arg "BASE_IMAGE=$BASE_IMAGE" \
    --build-arg "EXTRA_PACKAGES=${EXTRA_PACKAGES[*]-}" \
    --build-arg "DEV_USER=$DEV_USER" --build-arg "DEV_UID=$DEV_UID" \
    --build-arg "OPS_USER=$OPS_USER" --build-arg "OPS_UID=$OPS_UID" \
    --build-arg "CLAUDE_CHANNEL=$CLAUDE_CHANNEL" --build-arg "CLAUDE_MIN_VERSION=$CLAUDE_MIN_VERSION" \
    -t "$VM_IMAGE" "$WORK/vm" \
    || die "VM image build failed, no run file was written"
fi

# ----------------------------- run file -----------------------------
info "Writing the run file"
join() { local IFS=,; echo "${*:--}"; }
SANDBOX_DOMAINS=$(join ${EXTRA_DOMAINS[@]+"${EXTRA_DOMAINS[@]}"})
FORWARD_LIST="-"
if [ "$ALLOW_PORT_FORWARDING" = yes ]; then FORWARD_LIST=$(join ${FORWARD_PORTS[@]+"${FORWARD_PORTS[@]}"}); fi
VM_HOSTNAME="${PROJECT//_/-}"
VM_HOSTNAME="${VM_HOSTNAME%-}"
PROXY_IP="$SUBNET_PREFIX.2"
PROXY_URL="http://$PROXY_IP:3128"
NET_INTERNAL="$NAME_PREFIX-$PROJECT-internal"
NET_EGRESS="$NAME_PREFIX-$PROJECT-egress"

mkdir -p "$PROXY_CONF_DIR"
chmod 755 "$PROXY_CONF_DIR"
printf '%s\n' "${BASE_DOMAINS[@]}" ${EXTRA_DOMAINS[@]+"${EXTRA_DOMAINS[@]}"} | sort -u > "$WORK/allowed-domains.txt"
install -m 644 "$WORK/allowed-domains.txt" "$PROXY_CONF_DIR/allowed-domains.txt"

# emit_path NAME - writes a path variable, relative to $HOME when possible.
emit_path() {
  case "${!1}" in
    "$HOME"/*) printf '%s="$HOME/%s"\n' "$1" "${!1#"$HOME"/}" ;;
    *)         printf '%s=%q\n' "$1" "${!1}" ;;
  esac
}
{
  for name in WORKSPACES_DIR MAIN_REPO CLONE_DIR; do emit_path "$name"; done
  for name in PROJECT GIT_REMOTE VM_IMAGE PROXY_IMAGE \
              VM_NAME PROXY_NAME VM_HOSTNAME NET_INTERNAL NET_EGRESS SUBNET_PREFIX PROXY_IP PROXY_URL \
              SSH_PORT VM_RAM_MIB VM_CPUS VM_WORKDIR DEV_USER DEV_UID OPS_USER \
              CLAUDE_CHANNEL CLAUDE_MIN_VERSION SANDBOX_DOMAINS FORWARD_LIST; do
    printf '%s=%q\n' "$name" "${!name}"
  done
} > "$WORK/values"
# Identifies the settings the containers depend on. Host git settings are not among them.
CONFIG_ID=$(grep -vE '^(GIT_REMOTE|MAIN_REPO)=' "$WORK/values" | cat - "$WORK/allowed-domains.txt" | sha256sum | cut -c 1-16)
{
  echo '#!/usr/bin/env bash'
  echo "# Generated by build.sh for project $PROJECT. Do not edit, change config.sh or projects/$PROJECT.sh."
  echo "# Usage, from the kit directory: bash $RUN_REL [start|stop|remove|status]"
  echo 'set -euo pipefail'
  echo
  echo '# The kit is found through the location of this file, two levels up.'
  echo 'KIT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)'
  echo "PROXY_CONF_DIR=\"\$KIT_DIR/$OUT_REL/proxy\""
  echo "STEPS_FILE=\"\$KIT_DIR/$STEPS_REL\""
  cat "$WORK/values"
  echo "CONFIG_ID=$CONFIG_ID"
  echo
  cat "$SELF_DIR/lib/git-check.sh"
  echo
  cat "$SELF_DIR/lib/run-body.sh"
} > "$WORK/run.sh"
bash -n "$WORK/run.sh" || die "the generated run file is not valid"
install -m 600 "$WORK/run.sh" "$RUN_FILE"
echo "$(show "$RUN_FILE")"

# ----------------------------- next steps -----------------------------
check_git_setup
VM_EXISTS=0
if podman container exists "$VM_NAME"; then VM_EXISTS=1; fi

# The branch shown in the daily steps is the one the main repo is on right now.
BRANCH=$(git -C "$MAIN_REPO" symbolic-ref --short -q HEAD 2>/dev/null || true)
[[ "$BRANCH" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ ]] || BRANCH="main"

KIT_SHOWN=$(show "$SELF_DIR")
MAIN_SHOWN=$(show "$MAIN_REPO")
CLONE_SHOWN=$(show "$CLONE_DIR")
WORKSPACES_SHOWN=$(show "$WORKSPACES_DIR")

STEPS=0
step() { STEPS=$((STEPS + 1)); printf '\n%s) %s\n' "$STEPS" "$1"; }

# Prints only what is still missing. Commands assume the kit directory.
write_setup() {
  local entry
  if [ "${#GIT_PROBLEMS[@]}" -gt 0 ]; then
    echo
    echo "The run file refuses to start until these are fixed:"
    for entry in "${GIT_PROBLEMS[@]}"; do echo "  - $entry"; done
  fi
  if [ "$PATH_OK" -eq 0 ]; then
    step "Workspace path: $WORKSPACES_SHOWN"
    cat << TXT
   It contains a symbolic link below your home, so the git guard cannot cover it.
   Use a real directory there, or change WORKSPACES_DIR in config.sh, then run:

bash build.sh --generate-only $PROJECT
TXT
  fi
  if [ "$GUARD_OK" -eq 0 ]; then
    step "Git guard, once for all projects. This changes your global git config."
    cat << TXT
   The missing closing bracket is intentional: git aborts when it reads that file.
   Keep the "~/" form in the includeIf line, a full path can miss a symlinked home.

[ ! -f ~/.gitconfig ] || cp -p ~/.gitconfig ~/.gitconfig.backup-$(date +%Y%m%d-%H%M%S)
mkdir -p $WORKSPACES_SHOWN
echo '[git is blocked in agent-workspaces' > ~/.gitconfig-agent-block
git config --global includeIf."gitdir:$WORKSPACES_SHOWN/".path "~/.gitconfig-agent-block"
git config --global remote.$GIT_REMOTE.uploadpack "GIT_CONFIG_GLOBAL=/dev/null git-upload-pack"
git config --global remote.$GIT_REMOTE.tagOpt --no-tags
git config --global remote.$GIT_REMOTE.pushurl /push-disabled
TXT
  fi
  if [ "$MAIN_OK" -eq 0 ]; then
    step "Main repository: $MAIN_SHOWN"
    cat << TXT
   Create it with at least one commit, or correct MAIN_REPO in projects/$PROJECT.sh, then run:

bash build.sh --generate-only $PROJECT
TXT
  fi
  if [ "$CLONE_OK" -eq 0 ]; then
    step "Agent clone, once for this project."
    cat << TXT

GIT_CONFIG_GLOBAL=/dev/null git clone --no-hardlinks $MAIN_SHOWN $CLONE_SHOWN
TXT
  fi
  if [ "$REMOTE_OK" -eq 0 ]; then
    step "Connect the main repository to the clone, once for this project."
    cat << TXT

git -C $MAIN_SHOWN config remote.$GIT_REMOTE.url $CLONE_SHOWN
git -C $MAIN_SHOWN config remote.$GIT_REMOTE.fetch '+refs/heads/*:refs/remotes/$GIT_REMOTE/*'
git -C $MAIN_SHOWN config fetch.fsckObjects true
TXT
  fi
  if [ "$VM_EXISTS" -eq 0 ]; then
    step "Create and start the proxy and the VM."
    cat << TXT

bash $RUN_REL
TXT
    step "Connect and log in to Claude inside the VM."
    cat << TXT

ssh -p $SSH_PORT $DEV_USER@127.0.0.1
cd $VM_WORKDIR && claude
TXT
  fi
}

write_daily() {
  cat << TXT

A) Start and connect.

cd $KIT_SHOWN
bash $RUN_REL
ssh -p $SSH_PORT $DEV_USER@127.0.0.1
cd $VM_WORKDIR && claude

B) In the VM: commit the work. Only commits can be fetched.

cd $VM_WORKDIR
git status
git add -A
git commit -m "describe the change"

C) On the host, in the main repo: fetch, review, merge, publish.
   Branch "$BRANCH" was the current branch of the main repo when this file was written.
   Change it below if you use another one.
   Do not run the agent's code on the host. Look closely at build files, hooks,
   package.json, Makefile, .github/, .vscode/, .envrc, .claude/ and .mcp.json.

cd $MAIN_SHOWN
git fetch $GIT_REMOTE
git diff $BRANCH...$GIT_REMOTE/$BRANCH

   Stop here and read the diff. Continue only if you accept every change:

git merge $GIT_REMOTE/$BRANCH
git push origin $BRANCH        # only if this repo has a remote named origin

D) Stop safely. The VM gets no shutdown signal, so running work is cut off.
   First exit Claude, commit (step B) and close every SSH session.
   A warning about SIGTERM and SIGKILL is expected.

cd $KIT_SHOWN
bash $RUN_REL stop

E) After a new image or changed settings: recreate the containers of every project.
   An existing VM keeps its old image until then. Do step D first.
   This deletes the Claude login and everything changed inside the VM, not the project files.
   The last command removes the old SSH host key, a new one is created.

cd $KIT_SHOWN
bash $RUN_REL remove
bash $RUN_REL
ssh-keygen -R '[127.0.0.1]:$SSH_PORT'
TXT
}

write_setup > "$WORK/setup"
{
  echo "Next steps for project $PROJECT"
  echo "Written by build.sh. Refresh it with: bash build.sh --generate-only $PROJECT"
  echo
  echo "Run the commands from the kit directory unless a step changes it:"
  echo
  echo "cd $KIT_SHOWN"
  echo
  if [ "$STEPS" -gt 0 ]; then
    echo "=== PART 1: SETUP ($STEPS steps left) ==="
    cat "$WORK/setup"
  else
    echo "=== PART 1: SETUP (complete) ==="
  fi
  echo
  echo "=== PART 2: DAILY USE ==="
  write_daily
} > "$STEPS_FILE"

info "Done"
cat "$STEPS_FILE"

# Keep this summary last, everything above scrolls away.
LINE="======================================================================"
echo
echo "$LINE"
if [ "$STEPS" -gt 0 ]; then
  echo "  SETUP NOT FINISHED: $STEPS steps left for project $PROJECT"
  echo "  Read this file again and follow PART 1:"
else
  echo "  READY: project $PROJECT is set up. Start it with:"
  echo "    bash $RUN_REL"
  if [ "$GENERATE_ONLY" -eq 0 ]; then
    echo "  An existing VM still uses the old image, see PART 2, step E."
  fi
  echo "  Daily use is described in:"
fi
echo "    $(show "$STEPS_FILE")"
echo "$LINE"
