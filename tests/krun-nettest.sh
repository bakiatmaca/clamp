#!/usr/bin/env bash
# krun-nettest.sh - temporary network test for krun microVMs on an internal Podman network.
#
# Usage (as your normal user, never with sudo):
#   bash krun-nettest.sh
#
# Questions answered:
#   Q1  Is a krun VM on an internal network unable to reach the internet, the LAN and the host?
#   Q2  Can that VM reach a proxy container on the same internal network?
#   Q3  Can the host log in to that VM over SSH through 127.0.0.1?
#
# Safety:
#   - Creates only objects named "${PREFIX}-*" and aborts if any of them already exists.
#   - Removes only those objects at the end. Never runs any prune command.
#   - Mounts no host directory or volume and changes no host setting.
#   - The base image stays on disk after the test.
#
# Exit codes: 0 = all passed, 1 = at least one failure, 2 = inconclusive, 3 = test could not run.

set -uo pipefail

# ----------------------------- settings -----------------------------
PREFIX="krun-nettest"
BASE_IMAGE="registry.fedoraproject.org/fedora:45"
SSH_PORT=2299                 # host port for the test VM, bound to 127.0.0.1 only
LISTEN_PORT=8099              # temporary HTTP listener on the host
SUBNET_PREFIX="10.89.231"     # internal test network, used as a /24
VM_RAM_MIB=1024
VM_CPUS=1
LAN_IP=""                     # empty = detect automatically
ROUTER_IP=""                  # empty = detect automatically
PROBE_TIMEOUT=240             # seconds to wait for one set of probes
# --------------------------------------------------------------------

NET_INTERNAL="${PREFIX}-internal"
NET_EGRESS="${PREFIX}-egress"
NET_CONTROL="${PREFIX}-control"
IMAGE="localhost/${PREFIX}-image:latest"
C_PROXY="${PREFIX}-proxy"
C_ISOLATED="${PREFIX}-vm-isolated"
C_CONTROL="${PREFIX}-vm-control"
C_PLAIN="${PREFIX}-plain-isolated"
CONTAINERS=("$C_ISOLATED" "$C_CONTROL" "$C_PLAIN" "$C_PROXY")
NETWORKS=("$NET_INTERNAL" "$NET_EGRESS" "$NET_CONTROL")

GATEWAY_IP="${SUBNET_PREFIX}.1"
PROXY_IP="${SUBNET_PREFIX}.2"
PROXY_URL="http://${PROXY_IP}:3128"

WORK=""
OWNED=0                       # becomes 1 only after preflight proved the names are free
LISTENER_PIDS=()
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

# Called through trap.
# shellcheck disable=SC2329
cleanup() {
  local status=$? name pid
  trap - EXIT
  trap '' INT TERM
  for pid in ${LISTENER_PIDS[@]+"${LISTENER_PIDS[@]}"}; do
    kill "$pid" 2>/dev/null
  done
  if [ "$OWNED" -eq 1 ]; then
    info "Cleanup (only ${PREFIX}-* objects)"
    for name in "${CONTAINERS[@]}"; do
      if podman container exists "$name"; then podman rm -f -t 3 "$name" >/dev/null; fi
    done
    for name in "${NETWORKS[@]}"; do
      if podman network exists "$name"; then podman network rm "$name" >/dev/null; fi
    done
    if podman image exists "$IMAGE"; then podman rmi "$IMAGE" >/dev/null; fi

    local left=0
    for name in "${CONTAINERS[@]}"; do
      if podman container exists "$name"; then echo "LEFTOVER container: $name"; left=1; fi
    done
    for name in "${NETWORKS[@]}"; do
      if podman network exists "$name"; then echo "LEFTOVER network: $name"; left=1; fi
    done
    if podman image exists "$IMAGE"; then echo "LEFTOVER image: $IMAGE"; left=1; fi
    if [ "$left" -eq 0 ]; then echo "All test objects removed."; fi
  fi
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then rm -rf -- "$WORK"; fi
  exit "$status"
}

port_in_use() { [ -n "$(ss -Hltn "sport = :$1")" ]; }

preflight() {
  info "Preflight (read-only)"
  [ "$(id -u)" -ne 0 ] || die "run this script as your normal user, not as root"

  local cmd name
  for cmd in podman krun ssh ssh-keygen ssh-keyscan curl python3 ip ss awk timeout; do
    command -v "$cmd" >/dev/null || die "missing command: $cmd"
  done
  [ "$(podman info --format '{{.Host.Security.Rootless}}')" = "true" ] || die "podman is not rootless"

  for name in "${CONTAINERS[@]}"; do
    ! podman container exists "$name" || die "container already exists: $name"
  done
  for name in "${NETWORKS[@]}"; do
    ! podman network exists "$name" || die "network already exists: $name"
  done
  ! podman image exists "$IMAGE" || die "image already exists: $IMAGE"

  ! port_in_use "$SSH_PORT" || die "port $SSH_PORT is in use, change SSH_PORT"
  ! port_in_use "$LISTEN_PORT" || die "port $LISTEN_PORT is in use, change LISTEN_PORT"

  if [ -z "$LAN_IP" ]; then
    LAN_IP=$(ip -4 route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}')
  fi
  [ -n "$LAN_IP" ] || die "could not detect the host address, set LAN_IP"
  if [ -z "$ROUTER_IP" ]; then
    ROUTER_IP=$(ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "via") {print $(i + 1); exit}}')
  fi
  ROUTER_IP="${ROUTER_IP:-none}"

  echo "podman:       $(podman --version)"
  echo "krun:         $(krun --version | head -n 1)"
  echo "network:      $(podman info --format '{{.Host.NetworkBackend}} / {{.Host.RootlessNetworkCmd}}')"
  echo "packages:     $(rpm -q libkrun libkrunfw passt netavark 2>/dev/null | tr '\n' ' ')"
  echo "host kernel:  $(uname -r)"
  echo "host address: $LAN_IP"
  echo "router:       $ROUTER_IP"
  echo "port forwarder setting (empty = default):"
  grep -Hs '^[[:space:]]*rootless_port_forwarder' \
    /usr/share/containers/containers.conf /etc/containers/containers.conf \
    /etc/containers/containers.conf.d/*.conf "$HOME/.config/containers/containers.conf" \
    "$HOME"/.config/containers/containers.conf.d/*.conf
  return 0
}

write_build_context() {
  mkdir -p "$WORK/build" "$WORK/www"
  echo "nettest" > "$WORK/www/index.html"
  ssh-keygen -q -t ed25519 -N '' -C "$PREFIX" -f "$WORK/key" || die "ssh-keygen failed"
  cp "$WORK/key.pub" "$WORK/build/authorized_keys"

  cat > "$WORK/build/squid.conf" << 'EOF'
http_port 3128
pid_filename none
visible_hostname nettest-proxy
cache deny all
max_filedescriptors 4096

acl tls_port port 443
acl tunnel method CONNECT
acl allowed_domains dstdomain -n api.anthropic.com
acl private_nets dst 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 ::1 fc00::/7 fe80::/10

http_access deny !tunnel
http_access deny !tls_port
http_access deny !allowed_domains
http_access deny private_nets
http_access allow allowed_domains
http_access deny all
EOF

  cat > "$WORK/build/sshd.conf" << 'EOF'
PermitRootLogin no
AllowUsers dev
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
AllowTcpForwarding no
AllowAgentForwarding no
X11Forwarding no
EOF

  # Runs inside the containers. Arguments:
  #   MODE LAN_IP ROUTER_IP GATEWAY_IP LISTEN_PORT PROXY_URL
  # MODE "serve" starts sshd after the probes, "exit" stops.
  cat > "$WORK/build/probe.sh" << 'EOF'
#!/bin/bash
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY all_proxy
mode="$1"; lan_ip="$2"; router="$3"; gateway="$4"; port="$5"; proxy="$6"

emit() { printf '\nPROBE|%s|%s|%s|\n' "$1" "$2" "$3"; }

# Any HTTP answer from any of the URLs counts as open.
http_probe() {
  local id="$1" url code detail=""
  shift
  for url in "$@"; do
    code=$(curl -ks -o /dev/null -m 5 --noproxy '*' -w '%{http_code}' "$url")
    detail="$detail $url=$code"
    if [ "$code" != 000 ]; then emit "$id" open "$detail"; return; fi
  done
  emit "$id" closed "$detail"
}

# Any DNS reply over UDP from any of the servers counts as open.
udp_probe() {
  local id="$1" server
  shift
  for server in "$@"; do
    if dig +time=3 +tries=1 +notcp +ignore "@$server" example.com A >/dev/null 2>&1; then
      emit "$id" open "$server:53/udp"; return
    fi
  done
  emit "$id" closed "$*"
}

tcp_probe() {
  local id="$1" host="$2" p
  shift 2
  for p in "$@"; do
    if timeout 4 bash -c "exec 3<>/dev/tcp/$host/$p" 2>/dev/null; then
      emit "$id" open "$host:$p/tcp"; return
    fi
  done
  emit "$id" closed "$host ports $*"
}

proxy_probe() {
  local id="$1" url="$2" code
  code=$(curl -s -o /dev/null -m 20 --noproxy '' -x "$proxy" -w '%{http_connect}/%{http_code}' "$url")
  emit "$id" "$code" "$url"
}

printf '\nPROBE|kernel|%s|uname -r|\n' "$(uname -r)"
http_probe tcp_internet  https://1.1.1.1 https://8.8.8.8
http_probe tcp6_internet 'https://[2606:4700:4700::1111]'
udp_probe  udp_internet  1.1.1.1 8.8.8.8
if timeout 10 getent ahosts example.com >/dev/null 2>&1; then
  emit dns_default open "getent example.com"
else
  emit dns_default closed "getent example.com"
fi
http_probe host_alias    "http://169.254.1.2:$port"
http_probe host_lan      "http://$lan_ip:$port"
http_probe host_loopback "http://127.0.0.1:$port"
http_probe int_gateway   "http://$gateway:$port"
if [ "$router" != none ]; then
  tcp_probe router_tcp "$router" 53 80 443
  udp_probe router_udp "$router"
fi
if [ "$proxy" != none ]; then
  proxy_probe proxy_allowed  https://api.anthropic.com
  proxy_probe proxy_unlisted https://example.com
  proxy_probe proxy_rawip    https://1.1.1.1
  proxy_probe proxy_plain    http://example.com
fi
printf '\nPROBE|end|done||\n'

if [ "$mode" = serve ]; then exec /usr/sbin/sshd -D -e; fi
EOF

  cat > "$WORK/build/Containerfile" << EOF
FROM ${BASE_IMAGE}
RUN dnf install -y openssh-server shadow-utils curl bind-utils squid && dnf clean all
RUN ssh-keygen -A && useradd -m -u 1000 -s /bin/bash dev && install -d -o dev -g dev -m 700 /home/dev/.ssh
COPY authorized_keys /home/dev/.ssh/authorized_keys
RUN chown dev:dev /home/dev/.ssh/authorized_keys && chmod 600 /home/dev/.ssh/authorized_keys
COPY sshd.conf /etc/ssh/sshd_config.d/00-nettest.conf
COPY squid.conf /etc/squid/nettest.conf
COPY probe.sh /usr/local/bin/probe.sh
RUN chmod 644 /etc/squid/nettest.conf && chmod 755 /usr/local/bin/probe.sh && sshd -t && squid -k parse -f /etc/squid/nettest.conf
EOF
}

start_listeners() {
  info "Starting temporary listeners on the host (port $LISTEN_PORT)"
  local addr i ok
  for addr in "$LAN_IP" 127.0.0.1; do
    python3 -m http.server "$LISTEN_PORT" --bind "$addr" --directory "$WORK/www" >/dev/null 2>&1 &
    LISTENER_PIDS+=("$!")
    ok=0
    for i in 1 2 3 4 5 6 7 8 9 10; do
      if curl -fs -o /dev/null -m 2 --noproxy '*' "http://$addr:$LISTEN_PORT/"; then ok=1; break; fi
      sleep 0.5
    done
    [ "$ok" -eq 1 ] || die "listener on $addr:$LISTEN_PORT does not answer"
    echo "listening: $addr:$LISTEN_PORT"
  done
}

# collect CONTAINER OUTFILE - waits for the end marker and stores the log.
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

# value FILE ID - prints the result field, or "missing".
value() {
  local v
  v=$(grep -ao "PROBE|$2|[^|]*|" "$1" | head -n 1 | cut -d '|' -f 3)
  printf '%s' "${v:-missing}"
}

# check_blocked ID LEVEL LABEL - LEVEL "required" needs a working control.
check_blocked() {
  local id="$1" level="$2" label="$3" isolated control
  isolated=$(value "$WORK/isolated.log" "$id")
  control=$(value "$WORK/control.log" "$id")
  case "$isolated/$control" in
    open/*)      report FAIL "$label is REACHABLE from the isolated VM" ;;
    closed/open) report PASS "$label blocked (control VM can reach it)" ;;
    closed/*)
      if [ "$level" = required ]; then
        report INCONCLUSIVE "$label blocked, but the control VM could not reach it either"
      else
        report NOTE "$label blocked, no working control"
      fi ;;
    *)           report INCONCLUSIVE "$label: no result (isolated=$isolated control=$control)" ;;
  esac
}

check_proxy() {
  local id="$1" want="$2" label="$3" got
  got=$(value "$WORK/isolated.log" "$id")
  # $want is a glob on purpose, for example '403/*'.
  # shellcheck disable=SC2254
  case "$got" in
    $want) report PASS "$label (connect/http = $got)" ;;
    *)     report FAIL "$label (connect/http = $got, plain container = $(value "$WORK/plain.log" "$id"))" ;;
  esac
}

run_tests() {
  local ipv6_flag=() i ok kernel listeners port_published=1
  # The commas belong to the keep-id value, they do not separate elements.
  # shellcheck disable=SC2054
  local vm_args=(
    --runtime=krun
    --annotation "krun.cpus=$VM_CPUS"
    --annotation "krun.ram_mib=$VM_RAM_MIB"
    --userns=keep-id:uid=1000,gid=1000
    --user 0:0
    --detach
  )
  local probe=(/bin/bash /usr/local/bin/probe.sh)
  local probe_args=("$LAN_IP" "$ROUTER_IP" "$GATEWAY_IP" "$LISTEN_PORT")

  info "Building the test image (downloads packages, may take a few minutes)"
  podman build --layers=false -t "$IMAGE" "$WORK/build" || die "image build failed"

  info "Creating test networks"
  if [ -n "$(ip -6 route show default)" ]; then ipv6_flag=(--ipv6); fi
  podman network create --internal --disable-dns --subnet "${SUBNET_PREFIX}.0/24" "$NET_INTERNAL" || die "internal network failed"
  podman network create "$NET_EGRESS" || die "egress network failed"
  podman network create ${ipv6_flag[@]+"${ipv6_flag[@]}"} "$NET_CONTROL" || die "control network failed"

  start_listeners

  info "Starting the proxy container"
  timeout --foreground 120 podman run --detach --name "$C_PROXY" \
    --network "$NET_INTERNAL:ip=$PROXY_IP" --network "$NET_EGRESS" \
    --user squid --cap-drop all --security-opt no-new-privileges \
    "$IMAGE" squid -N -f /etc/squid/nettest.conf || die "proxy container failed to start"
  ok=0
  for i in $(seq 1 30); do
    if podman exec "$C_PROXY" bash -c 'exec 3<>/dev/tcp/127.0.0.1/3128' 2>/dev/null; then ok=1; break; fi
    sleep 1
  done
  if [ "$ok" -ne 1 ]; then podman logs "$C_PROXY" 2>&1 | tail -n 30; die "proxy does not listen"; fi
  echo "proxy ready: $PROXY_URL"

  info "Control VM: krun on a normal network"
  timeout --foreground 120 podman run "${vm_args[@]}" --name "$C_CONTROL" --network "$NET_CONTROL" \
    "$IMAGE" "${probe[@]}" exit "${probe_args[@]}" none || die "control VM failed to start"
  collect "$C_CONTROL" "$WORK/control.log" || { tail -n 30 "$WORK/control.log"; die "control VM produced no complete result"; }

  info "Plain container on the internal network (for diagnosis only)"
  timeout --foreground 120 podman run --detach --name "$C_PLAIN" --network "$NET_INTERNAL" \
    "$IMAGE" "${probe[@]}" exit "${probe_args[@]}" "$PROXY_URL" || die "plain container failed to start"
  collect "$C_PLAIN" "$WORK/plain.log" || echo "warning: plain container result is incomplete"

  info "Isolated VM: krun on the internal network"
  if ! timeout --foreground 120 podman run "${vm_args[@]}" --name "$C_ISOLATED" --network "$NET_INTERNAL" \
    -p "127.0.0.1:${SSH_PORT}:22" \
    "$IMAGE" "${probe[@]}" serve "${probe_args[@]}" "$PROXY_URL"; then
    # Keep answering Q1 and Q2 even when port publishing is what breaks.
    echo "start with a published port failed or hung, retrying without it"
    port_published=0
    if podman container exists "$C_ISOLATED"; then podman rm -f -t 3 "$C_ISOLATED" >/dev/null; fi
    timeout --foreground 120 podman run "${vm_args[@]}" --name "$C_ISOLATED" --network "$NET_INTERNAL" \
      "$IMAGE" "${probe[@]}" serve "${probe_args[@]}" "$PROXY_URL" || die "isolated VM failed to start"
  fi
  collect "$C_ISOLATED" "$WORK/isolated.log" || { tail -n 30 "$WORK/isolated.log"; die "isolated VM produced no complete result"; }

  info "Raw probe results"
  for i in control plain isolated; do
    echo "[$i]"
    grep -a '^PROBE|' "$WORK/$i.log" | grep -av '^PROBE|end|'
  done

  info "Q0: is it really a VM?"
  kernel=$(value "$WORK/isolated.log" kernel)
  if [ "$kernel" != missing ] && [ "$kernel" != "$(uname -r)" ]; then
    report PASS "VM kernel $kernel differs from the host kernel"
  else
    report FAIL "VM kernel is $kernel"
  fi

  info "Q1: isolation"
  check_blocked tcp_internet  required "internet over TCP"
  check_blocked udp_internet  required "internet over UDP (DNS)"
  check_blocked host_alias    required "host through 169.254.1.2"
  check_blocked dns_default   optional "name resolution"
  check_blocked tcp6_internet optional "internet over IPv6"
  check_blocked host_lan      optional "host through its own address"
  check_blocked host_loopback optional "host loopback"
  check_blocked int_gateway   optional "internal network gateway"
  if [ "$ROUTER_IP" != none ]; then
    check_blocked router_tcp  optional "router over TCP"
    check_blocked router_udp  optional "router over UDP (DNS)"
  fi

  info "Q2: proxy"
  check_proxy proxy_allowed  '200/[1-5][0-9][0-9]' "api.anthropic.com allowed"
  check_proxy proxy_unlisted '403/*'               "example.com denied"
  check_proxy proxy_rawip    '403/*'               "raw IP denied"
  check_proxy proxy_plain    '000/403'             "plain HTTP denied"

  info "Q3: SSH through 127.0.0.1:$SSH_PORT"
  if [ "$port_published" -eq 0 ]; then report FAIL "VM does not start with a published port on the internal network"; fi
  ok=0
  for i in $(seq 1 15); do
    if timeout 10 ssh-keyscan -T 5 -p "$SSH_PORT" 127.0.0.1 2>/dev/null | grep -q ssh-; then ok=1; break; fi
    sleep 2
  done
  if [ "$ok" -eq 1 ]; then report PASS "SSH port answers"; else report FAIL "SSH port does not answer"; fi

  if [ "$ok" -eq 1 ]; then
    if [ "$(timeout 30 ssh -n -F /dev/null -p "$SSH_PORT" -i "$WORK/key" \
        -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes -o ConnectTimeout=10 \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
        dev@127.0.0.1 id -un)" = dev ]; then
      report PASS "key login as dev works with a locked password"
    else
      report FAIL "key login as dev failed"
    fi
  fi

  listeners=$(ss -Hltn "sport = :$SSH_PORT" | awk '{print $4}')
  if [ -z "$listeners" ]; then
    report FAIL "nothing listens on port $SSH_PORT"
  elif printf '%s\n' "$listeners" | grep -qv '^127\.0\.0\.1:'; then
    report FAIL "SSH port is exposed beyond 127.0.0.1: $listeners"
  else
    report PASS "SSH port listens on 127.0.0.1 only"
  fi

  if [ "$FAILURES" -gt 0 ]; then
    info "Diagnostics"
    echo "[proxy access log]"
    podman exec "$C_PROXY" tail -n 20 /var/log/squid/access.log
    echo "[isolated VM log]"
    grep -av '^PROBE|' "$WORK/isolated.log" | tail -n 20
    podman logs "$C_ISOLATED" 2>&1 | tr -d '\r' | tail -n 20
  fi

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
  write_build_context
  run_tests
}

LOG_FILE="${PREFIX}-$(date +%Y%m%d-%H%M%S).log"
main 2>&1 | tee -i "$LOG_FILE"
status=${PIPESTATUS[0]}
echo "Log file: $LOG_FILE"
exit "$status"
