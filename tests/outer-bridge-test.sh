#!/usr/bin/env bash
# outer-bridge-test.sh - temporary test of the outer bridge container (specs/outer-bridge).
#
# Usage (as your normal user, never with sudo, after build.sh built the proxy image):
#   bash tests/outer-bridge-test.sh [PROXY_IMAGE]
#
# Questions answered:
#   B1  Does the bridge run as nobody, without capabilities, with no-new-privileges,
#       a read-only root and SELinux separation? (AC-108)
#   B2  Does it join exactly the internal and the egress network and publish no port? (AC-109)
#   B3  Does a krun VM on the internal network reach the target through the bridge, and is the
#       bridge closed on the egress side? (AC-110)
#   B4  Does everything else stay blocked for that VM? (AC-111)
#
# The target is a temporary container on the egress network. It stands in for the user's machine.
# The bridge flags below must stay the same as in start_outer_bridge in lib/run-body.sh.
#
# Safety:
#   - Creates only objects named "${PREFIX}-*" and aborts if any of them already exists.
#   - Removes only those objects at the end. Never runs any prune command.
#   - Mounts no host directory or volume and changes no host setting. Builds no image.
#
# Exit codes: 0 = all passed, 1 = at least one failure, 2 = inconclusive, 3 = test could not run.

set -uo pipefail

# ----------------------------- settings -----------------------------
PREFIX="outer-bridge-test"
PROXY_IMAGE="${1:-localhost/clamp-proxy:latest}"
SUBNET_PREFIX="10.89.232"     # internal test network, used as a /24
LISTEN_PORT=2222              # bridge port on the internal network
TARGET_PORT=2022              # port the bridge forwards to
OTHER_PORT=2023               # second open port on the target, must stay unreachable
VM_RAM_MIB=1024
VM_CPUS=1
PROBE_TIMEOUT=240             # seconds to wait for the VM probes
# --------------------------------------------------------------------

NET_INTERNAL="${PREFIX}-internal"
NET_EGRESS="${PREFIX}-egress"
C_TARGET="${PREFIX}-target"
C_BRIDGE="${PREFIX}-bridge"
C_VM="${PREFIX}-vm"
C_EGRESS="${PREFIX}-egress-client"
CONTAINERS=("$C_VM" "$C_EGRESS" "$C_BRIDGE" "$C_TARGET")
NETWORKS=("$NET_INTERNAL" "$NET_EGRESS")
BRIDGE_IP="${SUBNET_PREFIX}.50"
BANNER="SSH-2.0-outer-bridge-test"

WORK=""
OWNED=0                       # becomes 1 only after preflight proved the names are free
FAILURES=0
INCONCLUSIVE=0

info() { printf '\n== %s\n' "$*"; }
die()  { printf '\nERROR: %s\n' "$*"; exit 3; }

report() {
  printf '%-13s %s\n' "$1" "$2"
  case "$1" in
    FAIL)         FAILURES=$((FAILURES + 1)) ;;
    INCONCLUSIVE) INCONCLUSIVE=$((INCONCLUSIVE + 1)) ;;
  esac
}

# check LABEL ACTUAL EXPECTED
check() {
  if [ "$2" = "$3" ]; then report PASS "$1 ($2)"; else report FAIL "$1 (got '$2', want '$3')"; fi
}

# Called through trap.
# shellcheck disable=SC2329
cleanup() {
  local status=$? name left=0
  trap - EXIT
  trap '' INT TERM
  if [ "$OWNED" -eq 1 ]; then
    info "Cleanup (only ${PREFIX}-* objects)"
    for name in "${CONTAINERS[@]}"; do
      if podman container exists "$name"; then podman rm -f -t 3 "$name" >/dev/null; fi
    done
    for name in "${NETWORKS[@]}"; do
      if podman network exists "$name"; then podman network rm "$name" >/dev/null; fi
    done
    for name in "${CONTAINERS[@]}"; do
      if podman container exists "$name"; then echo "LEFTOVER container: $name"; left=1; fi
    done
    for name in "${NETWORKS[@]}"; do
      if podman network exists "$name"; then echo "LEFTOVER network: $name"; left=1; fi
    done
    if [ "$left" -eq 0 ]; then echo "All test objects removed."; fi
  fi
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then rm -rf -- "$WORK"; fi
  exit "$status"
}

preflight() {
  info "Preflight (read-only)"
  [ "$(id -u)" -ne 0 ] || die "run this script as your normal user, not as root"
  local cmd name
  for cmd in podman krun timeout; do
    command -v "$cmd" >/dev/null || die "missing command: $cmd"
  done
  [ "$(podman info --format '{{.Host.Security.Rootless}}')" = "true" ] || die "podman is not rootless"
  podman image exists "$PROXY_IMAGE" || die "image $PROXY_IMAGE is missing, run build.sh"
  for name in "${CONTAINERS[@]}"; do
    ! podman container exists "$name" || die "container already exists: $name"
  done
  for name in "${NETWORKS[@]}"; do
    ! podman network exists "$name" || die "network already exists: $name"
  done
  podman run --rm --entrypoint socat "$PROXY_IMAGE" -V >/dev/null 2>&1 \
    || die "socat is missing in $PROXY_IMAGE, rebuild it with build.sh"
  echo "podman:       $(podman --version)"
  echo "krun:         $(krun --version | head -n 1)"
  echo "proxy image:  $PROXY_IMAGE"
}

# Probes run inside the containers. Arguments: BRIDGE_IP LISTEN_PORT TARGET_IP TARGET_PORT OTHER_PORT
write_probe() {
  cat > "$WORK/probe.sh" << 'EOF'
bridge="$1"; listen="$2"; target="$3"; tport="$4"; other="$5"
emit() { printf '\nPROBE|%s|%s|%s|\n' "$1" "$2" "$3"; }
# banner ID HOST PORT - prints the first line the server sends, "open" when it accepts but
# sends nothing (for example HTTPS), or "closed" when the connection fails.
banner() {
  local out line
  out=$(timeout 6 bash -c 'exec 3<>"/dev/tcp/$1/$2" || exit 1; printf "OPEN:"; IFS= read -r -t 4 l <&3; printf "%s" "$l"' _ "$2" "$3" 2>/dev/null)
  case "$out" in
    OPEN:*) line=$(printf '%s' "${out#OPEN:}" | tr -d '\r|'); emit "$1" "${line:-open}" "$2:$3" ;;
    *)      emit "$1" closed "$2:$3" ;;
  esac
}
banner through_bridge  "$bridge" "$listen"
banner bridge_other    "$bridge" "$tport"
banner target_direct   "$target" "$tport"
banner target_other    "$target" "$other"
banner internet        1.1.1.1 443
banner host_alias      169.254.1.2 22
printf '\nPROBE|end|done||\n'
EOF
}

# value FILE ID - prints the result field, or "missing".
value() {
  local v
  v=$(grep -ao "PROBE|$2|[^|]*|" "$1" | head -n 1 | cut -d '|' -f 3)
  printf '%s' "${v:-missing}"
}

collect() {
  local name="$1" out="$2" deadline=$((SECONDS + PROBE_TIMEOUT))
  while [ "$SECONDS" -lt "$deadline" ]; do
    podman logs "$name" 2>&1 | tr -d '\r' > "$out"
    if grep -aq 'PROBE|end|' "$out"; then return 0; fi
    if [ "$(podman inspect --format '{{.State.Status}}' "$name" 2>/dev/null)" = exited ]; then
      sleep 1
      podman logs "$name" 2>&1 | tr -d '\r' > "$out"
      grep -aq 'PROBE|end|' "$out"
      return
    fi
    sleep 2
  done
  return 1
}

run_tests() {
  local target_ip bridge_egress_ip i probe caps

  info "Creating test networks"
  podman network create --internal --disable-dns --subnet "${SUBNET_PREFIX}.0/24" "$NET_INTERNAL" >/dev/null \
    || die "internal network failed"
  podman network create "$NET_EGRESS" >/dev/null || die "egress network failed"

  info "Starting the target (stands in for the user's machine)"
  podman run --detach --name "$C_TARGET" --network "$NET_EGRESS" --entrypoint bash "$PROXY_IMAGE" -c \
    "socat TCP4-LISTEN:$TARGET_PORT,fork,reuseaddr SYSTEM:'echo $BANNER' &
     socat TCP4-LISTEN:$OTHER_PORT,fork,reuseaddr SYSTEM:'echo $BANNER-other' &
     wait" >/dev/null || die "target failed to start"
  target_ip=$(podman inspect --format "{{(index .NetworkSettings.Networks \"$NET_EGRESS\").IPAddress}}" "$C_TARGET")
  [ -n "$target_ip" ] || die "could not read the target address"
  echo "target:       $target_ip:$TARGET_PORT"

  info "Starting the bridge (same flags as lib/run-body.sh)"
  podman run --detach --name "$C_BRIDGE" \
    --network "$NET_INTERNAL:ip=$BRIDGE_IP" --network "$NET_EGRESS" \
    --user 65534:65534 --cap-drop all --security-opt no-new-privileges --read-only \
    --http-proxy=false --entrypoint socat \
    "$PROXY_IMAGE" \
    "TCP4-LISTEN:$LISTEN_PORT,bind=$BRIDGE_IP,fork,reuseaddr" \
    "TCP4:$target_ip:$TARGET_PORT" >/dev/null || die "bridge failed to start"
  sleep 1
  [ "$(podman inspect --format '{{.State.Running}}' "$C_BRIDGE")" = true ] \
    || { podman logs "$C_BRIDGE" 2>&1 | tail -n 20; die "bridge does not run"; }
  bridge_egress_ip=$(podman inspect --format "{{(index .NetworkSettings.Networks \"$NET_EGRESS\").IPAddress}}" "$C_BRIDGE")

  info "B1: hardening"
  check "user"                "$(podman inspect --format '{{.Config.User}}' "$C_BRIDGE")" "65534:65534"
  check "process uid"         "$(podman exec "$C_BRIDGE" awk '/^Uid:/ {print $2}' /proc/1/status)" "65534"
  check "effective caps"      "$(podman exec "$C_BRIDGE" awk '/^CapEff:/ {print $2}' /proc/1/status)" "0000000000000000"
  check "no_new_privs"        "$(podman exec "$C_BRIDGE" awk '/^NoNewPrivs:/ {print $2}' /proc/1/status)" "1"
  check "read-only root"      "$(podman inspect --format '{{.HostConfig.ReadonlyRootfs}}' "$C_BRIDGE")" "true"
  caps=$(podman inspect --format '{{.HostConfig.SecurityOpt}}' "$C_BRIDGE")
  case "$caps" in
    *label=disable*) report FAIL "SELinux separation is disabled ($caps)" ;;
    *) if [ -n "$(podman inspect --format '{{.ProcessLabel}}' "$C_BRIDGE")" ]; then
         report PASS "SELinux process label $(podman inspect --format '{{.ProcessLabel}}' "$C_BRIDGE")"
       else
         report INCONCLUSIVE "no SELinux process label, is SELinux enabled on this host?"
       fi ;;
  esac

  info "B2: networks and ports"
  check "networks" \
    "$(podman inspect --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$C_BRIDGE" | tr ' ' '\n' | sed '/^$/d' | sort | tr '\n' ' ')" \
    "$(printf '%s\n' "$NET_EGRESS" "$NET_INTERNAL" | sort | tr '\n' ' ')"
  check "internal address" \
    "$(podman inspect --format "{{(index .NetworkSettings.Networks \"$NET_INTERNAL\").IPAddress}}" "$C_BRIDGE")" "$BRIDGE_IP"
  check "published ports"     "$(podman port "$C_BRIDGE")" ""

  info "B3 and B4: probes from a krun VM on the internal network"
  write_probe
  probe=$(cat "$WORK/probe.sh")
  timeout --foreground 120 podman run --detach --name "$C_VM" --runtime=krun \
    --annotation "krun.cpus=$VM_CPUS" --annotation "krun.ram_mib=$VM_RAM_MIB" \
    --network "$NET_INTERNAL" --http-proxy=false --entrypoint bash \
    "$PROXY_IMAGE" -c "$probe" _ "$BRIDGE_IP" "$LISTEN_PORT" "$target_ip" "$TARGET_PORT" "$OTHER_PORT" >/dev/null \
    || die "VM failed to start"
  collect "$C_VM" "$WORK/vm.log" || { tail -n 30 "$WORK/vm.log"; die "VM produced no complete result"; }

  info "Control: probes from a container on the egress network"
  podman run --detach --name "$C_EGRESS" --network "$NET_EGRESS" --http-proxy=false --entrypoint bash \
    "$PROXY_IMAGE" -c "$probe" _ "$bridge_egress_ip" "$LISTEN_PORT" "$target_ip" "$TARGET_PORT" "$OTHER_PORT" >/dev/null \
    || die "egress client failed to start"
  collect "$C_EGRESS" "$WORK/egress.log" || { tail -n 30 "$WORK/egress.log"; die "egress client produced no complete result"; }

  info "Raw probe results"
  for i in vm egress; do
    echo "[$i]"
    grep -a '^PROBE|' "$WORK/$i.log" | grep -av '^PROBE|end|'
  done

  info "B3: through the bridge"
  check "VM reaches the target through $BRIDGE_IP:$LISTEN_PORT" "$(value "$WORK/vm.log" through_bridge)" "$BANNER"
  check "bridge closed on its egress address $bridge_egress_ip:$LISTEN_PORT" "$(value "$WORK/egress.log" through_bridge)" "closed"

  info "B4: everything else stays blocked for the VM"
  # blocked ID LABEL CONTROL - CONTROL is the egress result that proves the target exists.
  blocked() {
    local got control
    got=$(value "$WORK/vm.log" "$1")
    control=$(value "$WORK/egress.log" "$1")
    if [ "$got" != closed ]; then report FAIL "$2 is REACHABLE from the VM ($got)"
    elif [ "$3" = none ] || [ "$control" != closed ]; then report PASS "$2 blocked"
    else report INCONCLUSIVE "$2 blocked, but the egress control could not reach it either"
    fi
  }
  blocked bridge_other  "other port on the bridge"           none
  blocked target_direct "target without the bridge"          control
  blocked target_other  "other port on the target"           control
  blocked internet      "internet (1.1.1.1:443)"             control
  blocked host_alias    "host through 169.254.1.2:22"        control

  info "Summary: failures=$FAILURES inconclusive=$INCONCLUSIVE"
  if [ "$FAILURES" -gt 0 ]; then echo "RESULT: FAILED"; exit 1; fi
  if [ "$INCONCLUSIVE" -gt 0 ]; then echo "RESULT: INCONCLUSIVE"; exit 2; fi
  echo "RESULT: PASSED"
  exit 0
}

main() {
  trap cleanup EXIT
  trap 'exit 130' INT TERM
  preflight
  OWNED=1
  WORK=$(mktemp -d) || die "mktemp failed"
  run_tests
}

main
