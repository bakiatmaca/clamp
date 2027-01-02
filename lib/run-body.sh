# shellcheck shell=bash
info() { printf '\n== %s\n' "$*"; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

port_in_use() { [ -n "$(ss -Hltn "sport = :$1")" ]; }

# owned KIND NAME - true when the object exists and belongs to this project.
# Aborts when an unrelated object uses the same name.
owned() {
  local kind="$1" name="$2" format owner
  podman "$kind" exists "$name" || return 1
  if [ "$kind" = network ]; then format='{{index .Labels "clamp.project"}}'
  else format='{{index .Config.Labels "clamp.project"}}'; fi
  owner=$(podman "$kind" inspect --format "$format" "$name")
  [ "$owner" = "$PROJECT" ] || die "$kind $name exists but does not belong to project $PROJECT, nothing changed"
}

running() { [ "$(podman container inspect --format '{{.State.Running}}' "$1")" = true ]; }

# Warns when an existing container was created from older settings or an older image.
warn_if_outdated() {
  local name="$1" image="$2"
  if [ "$(podman container inspect --format '{{index .Config.Labels "clamp.config"}}' "$name")" != "$CONFIG_ID" ] ||
     [ "$(podman container inspect --format '{{.Image}}' "$name")" != "$(podman image inspect --format '{{.ID}}' "$image")" ]; then
    echo "WARNING: $name uses older settings or an older image."
    echo "         To apply the new ones: bash $0 remove && bash $0 start"
    echo "         This deletes the Claude login and everything changed inside the VM, not the project files."
  fi
}

# True when the outer bridge container was created from the current settings and proxy image.
# It holds no state, so an outdated one is simply recreated.
outer_bridge_current() {
  [ "$(podman container inspect --format '{{index .Config.Labels "clamp.outer-bridge"}}' "$OUTER_BRIDGE_NAME")" = "$OUTER_BRIDGE_ID" ] &&
  [ "$(podman container inspect --format '{{.Image}}' "$OUTER_BRIDGE_NAME")" = "$(podman image inspect --format '{{.ID}}' "$PROXY_IMAGE")" ]
}

# A wrong setting could point the bridge at the host itself. This sees only the host's own
# addresses at this moment; build.sh already refuses loopback and link-local targets.
outer_bridge_targets_host() {
  local addresses
  # Read first: with pipefail, an early exit of grep -q could hide a match.
  addresses=$(ip -4 -o addr show | awk '{ sub(/\/.*/, "", $4); print $4 }')
  grep -qxF -- "$OUTER_BRIDGE_TARGET_IP" <<< "$addresses"
}

start_outer_bridge() {
  if [ "$OUTER_BRIDGE_ENABLED" != yes ]; then
    # Turning the setting off must really close the connection.
    if owned container "$OUTER_BRIDGE_NAME"; then
      info "Outer bridge"
      podman rm -f -t 5 "$OUTER_BRIDGE_NAME"
      echo "The outer bridge is off in the settings, its container was removed."
    fi
    return 0
  fi
  info "Outer bridge"
  if outer_bridge_targets_host; then
    if owned container "$OUTER_BRIDGE_NAME"; then podman rm -f -t 5 "$OUTER_BRIDGE_NAME"; fi
    die "OUTER_BRIDGE_TARGET_IP $OUTER_BRIDGE_TARGET_IP is an address of this host, the VM was not started"
  fi
  if owned container "$OUTER_BRIDGE_NAME" && ! outer_bridge_current; then
    echo "The outer bridge uses older settings or an older image, recreating it."
    podman rm -f -t 5 "$OUTER_BRIDGE_NAME"
  fi
  if owned container "$OUTER_BRIDGE_NAME"; then
    podman start "$OUTER_BRIDGE_NAME"
  else
    # nobody needs no file, and a port of 1024 or higher needs no capability.
    # bind= keeps socat off the egress network.
    podman run --detach --name "$OUTER_BRIDGE_NAME" \
      --label "clamp.project=$PROJECT" --label "clamp.outer-bridge=$OUTER_BRIDGE_ID" \
      --label "clamp.outer-bridge-target=$OUTER_BRIDGE_TARGET_IP:$OUTER_BRIDGE_TARGET_PORT" \
      --network "$NET_INTERNAL:ip=$OUTER_BRIDGE_IP" --network "$NET_EGRESS" \
      --user 65534:65534 --cap-drop all --security-opt no-new-privileges --read-only \
      --http-proxy=false --entrypoint socat \
      "$PROXY_IMAGE" \
      "TCP4-LISTEN:$OUTER_BRIDGE_LISTEN_PORT,bind=$OUTER_BRIDGE_IP,fork,reuseaddr" \
      "TCP4:$OUTER_BRIDGE_TARGET_IP:$OUTER_BRIDGE_TARGET_PORT"
  fi
  # socat exits at once when it cannot listen. Clamp never connects through the bridge itself.
  sleep 1
  running "$OUTER_BRIDGE_NAME" || die "the outer bridge does not run, see: podman logs $OUTER_BRIDGE_NAME"
  echo "WARNING: the outer bridge is ON. The VM can reach $OUTER_BRIDGE_TARGET_IP:$OUTER_BRIDGE_TARGET_PORT"
  echo "         through $OUTER_BRIDGE_IP:$OUTER_BRIDGE_LISTEN_PORT. Isolation now depends on that machine."
}

ssh_answers() {
  # $1 is expanded by the inner bash, not here.
  # shellcheck disable=SC2016
  timeout 5 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1"; IFS= read -r line <&3; [[ "$line" == SSH-* ]]' _ "$SSH_PORT" 2>/dev/null
}

start() {
  local problem ready net

  # Never start without the git guard and the separate clone.
  check_git_setup
  if [ "${#GIT_PROBLEMS[@]}" -gt 0 ]; then
    echo "The VM was not started. Missing steps:"
    for problem in "${GIT_PROBLEMS[@]}"; do echo "  - $problem"; done
    die "follow PART 1 in $STEPS_FILE (refresh it with: bash $KIT_DIR/build.sh --generate-only $PROJECT)"
  fi
  podman image exists "$VM_IMAGE"    || die "image $VM_IMAGE is missing, run build.sh"
  podman image exists "$PROXY_IMAGE" || die "image $PROXY_IMAGE is missing, run build.sh"
  if ! { owned container "$VM_NAME" && running "$VM_NAME"; } && port_in_use "$SSH_PORT"; then
    die "port $SSH_PORT is already in use"
  fi

  info "Networks"
  if ! owned network "$NET_INTERNAL"; then
    podman network create --internal --disable-dns --subnet "$SUBNET_PREFIX.0/24" \
      --label "clamp.project=$PROJECT" "$NET_INTERNAL"
  fi
  if ! owned network "$NET_EGRESS"; then
    podman network create --label "clamp.project=$PROJECT" "$NET_EGRESS"
  fi
  # The isolation depends on this flag, so check it on every start.
  net=$(podman network inspect --format '{{.Internal}} {{.DNSEnabled}}' "$NET_INTERNAL")
  [ "$net" = "true false" ] || die "$NET_INTERNAL is not an internal network without DNS ($net)"

  info "Proxy"
  if owned container "$PROXY_NAME"; then
    warn_if_outdated "$PROXY_NAME" "$PROXY_IMAGE"
    podman start "$PROXY_NAME"
  else
    podman run --detach --name "$PROXY_NAME" \
      --label "clamp.project=$PROJECT" --label "clamp.config=$CONFIG_ID" \
      --network "$NET_INTERNAL:ip=$PROXY_IP" --network "$NET_EGRESS" \
      --cap-drop all --security-opt no-new-privileges --http-proxy=false \
      -v "$PROXY_CONF_DIR:/etc/squid/agent:ro,Z" \
      "$PROXY_IMAGE"
  fi
  ready=0
  for _ in $(seq 1 30); do
    if podman exec "$PROXY_NAME" bash -c 'exec 3<>/dev/tcp/127.0.0.1/3128' 2>/dev/null; then ready=1; break; fi
    sleep 1
  done
  [ "$ready" -eq 1 ] || die "the proxy does not answer, see: podman logs $PROXY_NAME"

  # Before the VM, so the fixed bridge address is taken before the VM gets a dynamic one.
  start_outer_bridge

  info "microVM"
  if owned container "$VM_NAME"; then
    warn_if_outdated "$VM_NAME" "$VM_IMAGE"
    podman start "$VM_NAME"
  else
    podman run --detach --name "$VM_NAME" --hostname "$VM_HOSTNAME" \
      --label "clamp.project=$PROJECT" --label "clamp.config=$CONFIG_ID" \
      --runtime=krun \
      --annotation "krun.cpus=$VM_CPUS" --annotation "krun.ram_mib=$VM_RAM_MIB" \
      --userns="keep-id:uid=$DEV_UID,gid=$DEV_UID" --user 0:0 \
      --network "$NET_INTERNAL" --http-proxy=false \
      -p "127.0.0.1:$SSH_PORT:22" \
      -v "$CLONE_DIR:$VM_WORKDIR:z" \
      "$VM_IMAGE" "$PROXY_URL" "$CLAUDE_CHANNEL" "$CLAUDE_MIN_VERSION" "$SANDBOX_DOMAINS" "$FORWARD_LIST"
  fi
  ready=0
  for _ in $(seq 1 30); do
    if ssh_answers; then ready=1; break; fi
    sleep 1
  done
  [ "$ready" -eq 1 ] || die "SSH does not answer, see: podman logs $VM_NAME"

  info "Ready"
  echo "SSH host key: $(podman logs "$VM_NAME" 2>&1 | tr -d '\r' | sed -n 's/^HOSTKEY //p' | tail -n 1)"
  echo "Compare it with the fingerprint SSH shows on the first connection."
  echo
  echo "Work:         ssh -p $SSH_PORT $DEV_USER@127.0.0.1      then: cd $VM_WORKDIR && claude"
  echo "Maintenance:  ssh -p $SSH_PORT $OPS_USER@127.0.0.1"
  echo "If SSH reports a changed host key after 'remove': ssh-keygen -R '[127.0.0.1]:$SSH_PORT'"
  if [ "$FORWARD_LIST" != - ]; then
    echo "Port forwarding is ENABLED for: $FORWARD_LIST"
  fi
  if [ "$OUTER_BRIDGE_ENABLED" = yes ]; then
    echo "Outer bridge is ON: $OUTER_BRIDGE_IP:$OUTER_BRIDGE_LISTEN_PORT -> $OUTER_BRIDGE_TARGET_IP:$OUTER_BRIDGE_TARGET_PORT"
  fi
}

# Port forwarding example. Works only with ALLOW_PORT_FORWARDING="yes" and a listed port.
# The page runs in your host browser, which is NOT limited by the proxy. Close it after use.
#   ssh -N -L 127.0.0.1:3000:localhost:3000 -p <SSH_PORT> <DEV_USER>@127.0.0.1

stop() {
  local name
  for name in "$VM_NAME" "$OUTER_BRIDGE_NAME" "$PROXY_NAME"; do
    if owned container "$name"; then podman stop -t 5 "$name"; fi
  done
}

# Deletes only this project's containers and networks. Never touches images or project files.
# Asks first, because the Claude login and all changes inside the VM are lost.
# Without a terminal there is no one to ask, so scripts must pass --yes.
remove() {
  local yes="$1" name answer found=()
  for name in "$VM_NAME" "$OUTER_BRIDGE_NAME" "$PROXY_NAME"; do
    if owned container "$name"; then found+=("container $name"); fi
  done
  for name in "$NET_INTERNAL" "$NET_EGRESS"; do
    if owned network "$name"; then found+=("network $name"); fi
  done
  if [ "${#found[@]}" -eq 0 ]; then
    echo "Nothing to remove for project $PROJECT."
    return 0
  fi
  if [ "$yes" != --yes ]; then
    [ -t 0 ] || die "remove needs a terminal to ask, or --yes. Nothing removed."
    printf '  %s\n' "${found[@]}"
    printf 'Remove these objects of project %s? This deletes the Claude login and everything changed inside the VM, not the project files. [y/N] ' "$PROJECT"
    answer=""
    IFS= read -r answer || true
    case "$answer" in
      y|Y) ;;
      *) echo "Nothing removed."; exit 1 ;;
    esac
  fi
  for name in "$VM_NAME" "$OUTER_BRIDGE_NAME" "$PROXY_NAME"; do
    if owned container "$name"; then podman rm -f -t 5 "$name"; fi
  done
  for name in "$NET_INTERNAL" "$NET_EGRESS"; do
    if owned network "$name"; then podman network rm "$name"; fi
  done
}

status() {
  local state
  podman ps -a --filter "label=clamp.project=$PROJECT" --format '{{.Names}}  {{.Status}}  {{.Ports}}'
  if owned container "$OUTER_BRIDGE_NAME"; then
    state=stopped
    if running "$OUTER_BRIDGE_NAME"; then state=running; fi
    # The target shown is the one the container was created with, not the current setting.
    echo "Outer bridge: $state -> $(podman container inspect --format '{{index .Config.Labels "clamp.outer-bridge-target"}}' "$OUTER_BRIDGE_NAME")"
  fi
}

[ "$(id -u)" -ne 0 ] || die "run this as your normal user, not as root"
[ -f "$KIT_DIR/build.sh" ] && [ -f "$PROXY_CONF_DIR/allowed-domains.txt" ] \
  || die "this file must stay in generated/$PROJECT/ of the kit, create it with: bash build.sh --generate-only $PROJECT"
case "$KIT_DIR" in *:*) die "the kit path must not contain a colon: $KIT_DIR" ;; esac
for cmd in podman krun git ss timeout; do command -v "$cmd" >/dev/null || die "missing command: $cmd"; done
if [ "$OUTER_BRIDGE_ENABLED" = yes ]; then command -v ip >/dev/null || die "missing command: ip (package iproute)"; fi

USAGE="usage: bash $0 [start|stop|remove [--yes]|status]"
case "${1:-start}" in
  start)  start ;;
  stop)   stop ;;
  remove) [ "$#" -le 1 ] || { [ "$#" -eq 2 ] && [ "$2" = --yes ]; } || die "$USAGE"; remove "${2:-}" ;;
  status) status ;;
  *)      die "$USAGE" ;;
esac
