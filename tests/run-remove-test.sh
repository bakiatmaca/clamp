#!/usr/bin/env bash
# run-remove-test.sh - checks the confirmation of "remove" in the generated run file.
#
# Usage (as your normal user, never with sudo, from the kit directory):
#   bash tests/run-remove-test.sh
#
# Needs the images from build.sh, podman, krun, git and script (util-linux-script).
#
# Safety:
#   - Uses a copy of the kit and a temporary project named clamptest-<random>,
#     with its own free SSH port and subnet.
#   - Creates only that project's containers and networks, and its agent clone
#     in the workspaces directory, because the git guard covers only that path.
#   - The cleanup removes only those objects, by exact name and project label.
#   - Other projects are checked to be unchanged at the end.
#
# Exit codes: 0 = all passed, 1 = at least one failure, 2 = inconclusive, 3 = test could not run.

set -uo pipefail

FAILURES=0
INCONCLUSIVE=0
WORK=""
PROJ=""
NAME_PREFIX=""
CLONE=""
CLONE_CREATED=0

info() { printf '\n== %s\n' "$*"; }
die()  { printf '\nERROR: %s\n' "$*"; exit 3; }

report() {
  printf '%-13s %s\n' "$1" "$2"
  case "$1" in
    FAIL)         FAILURES=$((FAILURES + 1)) ;;
    INCONCLUSIVE) INCONCLUSIVE=$((INCONCLUSIVE + 1)) ;;
  esac
}

# belongs KIND NAME - true when the object exists and carries the test project label.
belongs() {
  local kind="$1" name="$2" format
  podman "$kind" exists "$name" 2>/dev/null || return 1
  if [ "$kind" = network ]; then format='{{index .Labels "clamp.project"}}'
  else format='{{index .Config.Labels "clamp.project"}}'; fi
  [ "$(podman "$kind" inspect --format "$format" "$name" 2>/dev/null)" = "$PROJ" ]
}

# Called through trap.
# shellcheck disable=SC2329
cleanup() {
  local status=$? name
  trap - EXIT
  trap '' INT TERM
  if [ -n "$PROJ" ]; then
    info "Cleanup (only $PROJ objects)"
    for name in "$NAME_PREFIX-$PROJ-vm" "$NAME_PREFIX-$PROJ-proxy"; do
      if belongs container "$name"; then podman rm -f -t 0 "$name" >/dev/null; fi
    done
    for name in "$NAME_PREFIX-$PROJ-internal" "$NAME_PREFIX-$PROJ-egress"; do
      if belongs network "$name"; then podman network rm "$name" >/dev/null; fi
    done
  fi
  if [ "$CLONE_CREATED" -eq 1 ] && [ -d "$CLONE" ]; then rm -rf -- "$CLONE"; fi
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then rm -rf -- "$WORK"; fi
  echo "Test objects removed."
  exit "$status"
}

# left - number of test project objects that still exist (0 to 4).
left() {
  local count=0 name
  for name in "$NAME_PREFIX-$PROJ-vm" "$NAME_PREFIX-$PROJ-proxy"; do
    if belongs container "$name"; then count=$((count + 1)); fi
  done
  for name in "$NAME_PREFIX-$PROJ-internal" "$NAME_PREFIX-$PROJ-egress"; do
    if belongs network "$name"; then count=$((count + 1)); fi
  done
  echo "$count"
}

# others - containers and networks that do not belong to the test project.
others() {
  podman ps -a --format '{{.ID}} {{.Names}} {{.State}}' | grep -v " $NAME_PREFIX-$PROJ-" | sort
  podman network ls --format '{{.ID}} {{.Name}}' | grep -v " $NAME_PREFIX-$PROJ-" | sort
}

# on_tty INPUT ARGS... - runs the run file on a terminal and types INPUT.
# Sets OUT and RC.
on_tty() {
  local input="$1"; shift
  OUT=$(printf '%b' "$input" | timeout 120 script -qec "bash $RUN_FILE $*" /dev/null 2>&1)
  RC=$?
}

# no_tty ARGS... - runs the run file without a terminal. Sets OUT and RC.
no_tty() {
  OUT=$(timeout 120 bash "$RUN_FILE" "$@" < /dev/null 2>&1)
  RC=$?
}

# expect LABEL RC WANT_RC LEFT WANT_LEFT [TEXT] - one result line.
expect() {
  local label="$1" rc="$2" want_rc="$3" count="$4" want_left="$5" text="${6:-}"
  if [ "$rc" -ne "$want_rc" ]; then
    report FAIL "$label: exit code $rc, expected $want_rc"
  elif [ "$count" -ne "$want_left" ]; then
    report FAIL "$label: $count of 4 objects left, expected $want_left"
  elif [ -n "$text" ] && ! grep -qF -- "$text" <<< "$OUT"; then
    report FAIL "$label: output does not contain '$text'"
  else
    report PASS "$label"
  fi
}

start_project() {
  if ! timeout 300 bash "$RUN_FILE" start > "$WORK/start.log" 2>&1; then
    tail -n 20 "$WORK/start.log"
    die "the test project did not start, see the lines above"
  fi
  [ "$(left)" -eq 4 ] || die "the test project started, but not all 4 objects exist"
}

[ "$(id -u)" -ne 0 ] || die "run this script as your normal user, not as root"
for cmd in podman krun git script timeout ss mktemp shuf od; do
  command -v "$cmd" >/dev/null || die "missing command: $cmd"
done

KIT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
[ -f "$KIT/build.sh" ] && [ -f "$KIT/config.sh" ] || die "run this script from the kit, tests/ must stay next to build.sh"

# Values from the real settings, read in a subshell.
# config.sh reads SELF_DIR.
# shellcheck source=/dev/null disable=SC2034
read -r WORKSPACES_DIR GIT_REMOTE VM_IMAGE PROXY_IMAGE NAME_PREFIX < <(SELF_DIR="$KIT"; source "$KIT/config.sh"; echo "$WORKSPACES_DIR $GIT_REMOTE $VM_IMAGE $PROXY_IMAGE $NAME_PREFIX")
podman image exists "$VM_IMAGE"    || die "image $VM_IMAGE is missing, run build.sh first"
podman image exists "$PROXY_IMAGE" || die "image $PROXY_IMAGE is missing, run build.sh first"
[ -d "$WORKSPACES_DIR" ] || die "$WORKSPACES_DIR does not exist, follow PART 1 of the next-steps file first"

trap cleanup EXIT
trap 'exit 130' INT TERM

PROJ="clamptest-$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')"
WORK=$(mktemp -d) || die "mktemp failed"
WORK=$(cd "$WORK" && pwd -P)
CLONE="$WORKSPACES_DIR/$PROJ"
[ ! -e "$CLONE" ] || die "$CLONE already exists"

info "Setup of project $PROJ"
BEFORE=$(others)

# A free port and subnet. The ranges avoid the ones krun-nettest.sh uses.
USED_SUBNETS=$(podman network ls --format '{{.Name}}' | while read -r net; do
  podman network inspect --format '{{range .Subnets}}{{.Subnet}} {{end}}' "$net"
done)
SSH_PORT=""
for port in $(shuf -i 2300-2399); do
  if [ -z "$(ss -Hltn "sport = :$port")" ]; then SSH_PORT="$port"; break; fi
done
SUBNET_PREFIX=""
for third in $(shuf -i 200-229); do
  if ! grep -q "10\.89\.$third\." <<< "$USED_SUBNETS"; then SUBNET_PREFIX="10.89.$third"; break; fi
done
[ -n "$SSH_PORT" ] && [ -n "$SUBNET_PREFIX" ] || die "no free port or subnet found"
echo "project $PROJ, port $SSH_PORT, subnet $SUBNET_PREFIX.0/24"

mkdir -p "$WORK/kit" || die "mkdir failed"
cp -r "$KIT/build.sh" "$KIT/config.sh" "$KIT/lib" "$KIT/projects" "$KIT/image-vm" "$KIT/image-proxy" "$WORK/kit/" \
  || die "copying the kit failed"
cat > "$WORK/kit/projects/$PROJ.sh" << EOF
# shellcheck shell=bash disable=SC2034
MAIN_REPO="$WORK/main"
SSH_PORT=$SSH_PORT
SUBNET_PREFIX="$SUBNET_PREFIX"
EXTRA_DOMAINS=()
EOF

# The main repo and the clone, set up like PART 1, without the global git config.
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@localhost
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@localhost
free_git() { GIT_CONFIG_GLOBAL=/dev/null git "$@"; }
free_git init -q -b main "$WORK/main" || die "git init failed"
echo data > "$WORK/main/file.txt"
free_git -C "$WORK/main" add file.txt || die "git add failed"
free_git -C "$WORK/main" commit -q -m first || die "git commit failed"
CLONE_CREATED=1
free_git clone -q --no-hardlinks "$WORK/main" "$CLONE" || die "git clone failed"
free_git -C "$WORK/main" config remote."$GIT_REMOTE".url "$CLONE" || die "git config failed"
free_git -C "$WORK/main" config remote."$GIT_REMOTE".fetch "+refs/heads/*:refs/remotes/$GIT_REMOTE/*" || die "git config failed"
free_git -C "$WORK/main" config fetch.fsckObjects true || die "git config failed"

if ! bash "$WORK/kit/build.sh" --generate-only "$PROJ" > "$WORK/build.log" 2>&1; then
  tail -n 20 "$WORK/build.log"
  die "build.sh --generate-only failed, see the lines above"
fi
RUN_FILE="$WORK/kit/generated/$PROJ/run-$PROJ.sh"
[ -f "$RUN_FILE" ] || die "the run file was not written"

info "Starting the test project"
start_project

info "remove must not delete anything without a clear yes"
no_tty remove
expect "no terminal, no --yes: refused" "$RC" 1 "$(left)" 4 "needs a terminal"
no_tty remove --force
expect "unknown option: refused" "$RC" 1 "$(left)" 4 "usage:"
on_tty 'n\n' remove
expect "terminal, answer n: nothing removed" "$RC" 1 "$(left)" 4 "Nothing removed."
on_tty '\n' remove
expect "terminal, empty answer: nothing removed" "$RC" 1 "$(left)" 4 "Nothing removed."
on_tty 'yes\n' remove
expect "terminal, answer yes (only y counts): nothing removed" "$RC" 1 "$(left)" 4 "Nothing removed."
on_tty '' remove
expect "terminal, end of input: nothing removed" "$RC" 1 "$(left)" 4 "Nothing removed."

info "remove deletes after y or with --yes"
on_tty 'y\n' remove
expect "terminal, answer y: all removed" "$RC" 0 "$(left)" 0 "[y/N]"
start_project
no_tty remove --yes
expect "no terminal, --yes: all removed" "$RC" 0 "$(left)" 0
on_tty '' remove
if grep -qF "[y/N]" <<< "$OUT"; then
  report FAIL "nothing to remove: asked anyway"
else
  expect "nothing to remove: no question" "$RC" 0 "$(left)" 0 "Nothing to remove"
fi

info "Other projects"
if [ "$(others)" = "$BEFORE" ]; then
  report PASS "containers and networks of other projects unchanged"
else
  report FAIL "containers or networks of other projects changed"
fi

info "Summary: failures=$FAILURES inconclusive=$INCONCLUSIVE"
if [ "$FAILURES" -gt 0 ]; then echo "RESULT: FAILED"; exit 1; fi
if [ "$INCONCLUSIVE" -gt 0 ]; then echo "RESULT: INCONCLUSIVE"; exit 2; fi
echo "RESULT: PASSED"
exit 0
