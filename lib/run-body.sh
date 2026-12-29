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

ssh_answers() {
  timeout 5 bash -c 'exec 3<>"/dev/tcp/127.0.0.1/$1"; IFS= read -r line <&3; [[ "$line" == SSH-* ]]' _ "$SSH_PORT" 2>/dev/null
}

start() {
  local problem i ready net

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
  for i in $(seq 1 30); do
    if podman exec "$PROXY_NAME" bash -c 'exec 3<>/dev/tcp/127.0.0.1/3128' 2>/dev/null; then ready=1; break; fi
    sleep 1
  done
  [ "$ready" -eq 1 ] || die "the proxy does not answer, see: podman logs $PROXY_NAME"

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
  for i in $(seq 1 30); do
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
}

# Port forwarding example. Works only with ALLOW_PORT_FORWARDING="yes" and a listed port.
# The page runs in your host browser, which is NOT limited by the proxy. Close it after use.
#   ssh -N -L 127.0.0.1:3000:localhost:3000 -p <SSH_PORT> <DEV_USER>@127.0.0.1

stop() {
  local name
  for name in "$VM_NAME" "$PROXY_NAME"; do
    if owned container "$name"; then podman stop -t 5 "$name"; fi
  done
}

# Deletes only this project's containers and networks. Never touches images or project files.
remove() {
  local name
  for name in "$VM_NAME" "$PROXY_NAME"; do
    if owned container "$name"; then podman rm -f -t 5 "$name"; fi
  done
  for name in "$NET_INTERNAL" "$NET_EGRESS"; do
    if owned network "$name"; then podman network rm "$name"; fi
  done
}

status() {
  podman ps -a --filter "label=clamp.project=$PROJECT" --format '{{.Names}}  {{.Status}}  {{.Ports}}'
}

[ "$(id -u)" -ne 0 ] || die "run this as your normal user, not as root"
[ -f "$KIT_DIR/build.sh" ] && [ -f "$PROXY_CONF_DIR/allowed-domains.txt" ] \
  || die "this file must stay in generated/$PROJECT/ of the kit, create it with: bash build.sh --generate-only $PROJECT"
case "$KIT_DIR" in *:*) die "the kit path must not contain a colon: $KIT_DIR" ;; esac
for cmd in podman krun git ss timeout; do command -v "$cmd" >/dev/null || die "missing command: $cmd"; done

case "${1:-start}" in
  start)  start ;;
  stop)   stop ;;
  remove) remove ;;
  status) status ;;
  *)      die "usage: bash $0 [start|stop|remove|status]" ;;
esac
