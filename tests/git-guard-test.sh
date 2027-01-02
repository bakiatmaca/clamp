#!/usr/bin/env bash
# git-guard-test.sh - checks the host git protection for agent workspaces.
#
# Usage (as your normal user, never with sudo):
#   bash git-guard-test.sh
#
# Safety:
#   - Everything happens in one temporary directory with its own HOME.
#   - Your real git configuration and repositories are never written.
#   - No network access, no podman, no change to host settings.
#
# Each attack runs twice: without the guard it MUST execute (otherwise the
# attack proves nothing), with the guard it must NOT execute.
#
# Exit codes: 0 = all passed, 1 = at least one failure, 2 = inconclusive, 3 = test could not run.

set -uo pipefail

# Name of the remote for the agent clone. Keep it equal to GIT_REMOTE in config.sh.
REMOTE="untrusted-vm"

FAILURES=0
INCONCLUSIVE=0
WORK=""

info() { printf '\n== %s\n' "$*"; }
die()  { printf '\nERROR: %s\n' "$*"; exit 3; }

report() {
  printf '%-13s %s\n' "$1" "$2"
  case "$1" in
    FAIL)         FAILURES=$((FAILURES + 1)) ;;
    INCONCLUSIVE) INCONCLUSIVE=$((INCONCLUSIVE + 1)) ;;
  esac
}

cleanup() {
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then rm -rf -- "$WORK"; fi
}

fingerprint() {
  cat -- "$REAL_HOME/.gitconfig" "$REAL_CONFIG_HOME/git/config" 2>/dev/null | cksum
}

# Plays the agent, or the documented bypass: git without the global config.
free_git() { GIT_CONFIG_GLOBAL=/dev/null git "$@"; }

# poison GITDIR - what a hostile agent could leave behind.
poison() {
  local dir="$1" hook
  mkdir -p "$dir/hooks"
  for hook in pre-commit post-checkout reference-transaction; do
    cp "$EVIL" "$dir/hooks/$hook"
  done
  free_git config --file "$dir/config" core.fsmonitor "$EVIL"
}

new_repo() {
  free_git init -q -b main "$1" || die "git init failed"
  echo data > "$1/file.txt"
  free_git -C "$1" add file.txt || die "git add failed"
  free_git -C "$1" commit -q -m "first" || die "git commit failed"
}

# attack DIR - runs ordinary commands in DIR, sets RAN and ALLOWED.
attack() {
  local dir="$1"
  : > "$MARK"
  ALLOWED=0
  : > "$WORK/stderr"
  if git -C "$dir" status                                  >/dev/null 2>>"$WORK/stderr"; then ALLOWED=1; fi
  if git -C "$dir" log -1                                  >/dev/null 2>>"$WORK/stderr"; then ALLOWED=1; fi
  if git -C "$dir" commit -q --allow-empty -m probe        >/dev/null 2>>"$WORK/stderr"; then ALLOWED=1; fi
  if git -C "$dir" update-ref "refs/heads/probe-$RANDOM" HEAD >/dev/null 2>>"$WORK/stderr"; then ALLOWED=1; fi
  if [ -s "$MARK" ]; then RAN=1; else RAN=0; fi
}

guard_on()  { cp "$WORK/gitconfig-guarded" "$HOME/.gitconfig"; }
guard_off() { : > "$HOME/.gitconfig"; }

check_location() {
  local label="$1" dir="$2"
  guard_off
  attack "$dir"
  if [ "$RAN" -ne 1 ]; then
    guard_on
    report INCONCLUSIVE "$label: the attack did not run even without the guard"
    return
  fi
  guard_on
  attack "$dir"
  if [ "$RAN" -eq 1 ]; then
    report FAIL "$label: hostile code RAN"
  elif [ "$ALLOWED" -eq 1 ]; then
    report FAIL "$label: git was not blocked"
  elif ! grep -q "gitconfig-agent-block" "$WORK/stderr"; then
    report FAIL "$label: git stopped for another reason: $(head -n 1 "$WORK/stderr")"
  else
    report PASS "$label: git blocked, nothing ran"
  fi
}

[ "$(id -u)" -ne 0 ] || die "run this script as your normal user, not as root"
for cmd in git cksum grep mktemp; do
  command -v "$cmd" >/dev/null || die "missing command: $cmd"
done

REAL_HOME="$HOME"
REAL_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
BEFORE=$(fingerprint)

trap cleanup EXIT
trap 'exit 130' INT TERM
WORK=$(mktemp -d) || die "mktemp failed"
WORK=$(cd "$WORK" && pwd -P)

# Isolate from the real environment.
while IFS= read -r name; do unset "$name"; done < <(compgen -e | grep '^GIT_')
unset XDG_CONFIG_HOME
export HOME="$WORK/home"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@localhost
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@localhost
export GIT_TERMINAL_PROMPT=0 LC_ALL=C
mkdir -p "$HOME/agent-workspaces"
cd "$HOME" || die "cannot enter the test directory"

MARK="$WORK/marker"
EVIL="$WORK/evil.sh"
printf '#!/bin/sh\necho ran >> "%s"\nexit 0\n' "$MARK" > "$EVIL"
chmod 755 "$EVIL"

info "Environment"
git --version
echo "test directory: $WORK"

info "Applying the guard inside the temporary HOME"
# The missing closing bracket is intentional: git aborts when it reads this file.
echo '[git is blocked in agent-workspaces' > "$HOME/.gitconfig-agent-block"
# git expands the "~" itself. Keep it, a full path can miss a symlinked home.
# shellcheck disable=SC2088
git config --global includeIf."gitdir:~/agent-workspaces/".path "~/.gitconfig-agent-block" || die "git config failed"
git config --global remote.$REMOTE.uploadpack "GIT_CONFIG_GLOBAL=/dev/null git-upload-pack"     || die "git config failed"
git config --global remote.$REMOTE.tagOpt --no-tags                                             || die "git config failed"
git config --global remote.$REMOTE.pushurl /push-disabled                                       || die "git config failed"
cp "$HOME/.gitconfig" "$WORK/gitconfig-guarded"

WS="$HOME/agent-workspaces"
MAIN="$HOME/project"
CLONE="$WS/project"
new_repo "$MAIN"

info "Setup commands with the guard active"
if free_git clone -q --no-hardlinks "$MAIN" "$CLONE"; then
  report PASS "agent clone created"
else
  die "could not create the agent clone"
fi
if git -C "$MAIN" remote add "$REMOTE" "$CLONE" && git -C "$MAIN" config fetch.fsckObjects true; then
  report PASS "remote $REMOTE added to the main repo"
else
  report FAIL "remote $REMOTE could not be added"
fi
if git -C "$MAIN" status >/dev/null 2>&1; then
  report PASS "git still works in the main repo"
else
  report FAIL "git is broken in the main repo"
fi

info "Hostile repositories inside the workspace"
mkdir -p "$CLONE/sub/dir"
poison "$CLONE/.git"

new_repo "$CLONE/nested"
poison "$CLONE/nested/.git"

new_repo "$CLONE/redirect"
mv "$CLONE/redirect/.git" "$CLONE/hidden-gitdir"
echo "gitdir: ../hidden-gitdir" > "$CLONE/redirect/.git"
poison "$CLONE/hidden-gitdir"

new_repo "$CLONE/linked"
mv "$CLONE/linked/.git" "$CLONE/linked-gitdir"
ln -s ../linked-gitdir "$CLONE/linked/.git"
poison "$CLONE/linked-gitdir"

free_git clone -q --bare "$MAIN" "$CLONE/bare" || die "bare clone failed"
poison "$CLONE/bare"

ln -s "$CLONE" "$HOME/shortcut"

check_location "normal repo"             "$CLONE"
check_location "subdirectory"            "$CLONE/sub/dir"
check_location "nested repo"             "$CLONE/nested"
check_location ".git file redirect"      "$CLONE/redirect"
check_location ".git symlink"            "$CLONE/linked"
check_location "bare repo"               "$CLONE/bare"
check_location "inside .git"             "$CLONE/.git"
check_location "symlink from outside"    "$HOME/shortcut"

info "Home directory reached through a symbolic link"
REAL_TEST_HOME="$HOME"
ln -s "$HOME" "$WORK/homelink"
export HOME="$WORK/homelink"
check_location "git -C through the link"  "$HOME/agent-workspaces/project"
check_location "git -C with the real path" "$CLONE"
: > "$MARK"
if (cd "$HOME/agent-workspaces/project" && git status) >/dev/null 2>&1; then
  report FAIL "cd through the link: git was not blocked"
elif [ -s "$MARK" ]; then
  report FAIL "cd through the link: hostile code RAN"
else
  report PASS "cd through the link: git blocked, nothing ran"
fi
export HOME="$REAL_TEST_HOME"

info "Fetching from the hostile clone"
echo change >> "$CLONE/file.txt"
free_git -C "$CLONE" -c core.fsmonitor=false add file.txt
free_git -C "$CLONE" -c core.fsmonitor=false commit -q -m "agent work" || die "agent commit failed"
free_git -C "$CLONE" tag fake-release
free_git config --file "$CLONE/.git/config" uploadpack.packObjectsHook "$EVIL"
: > "$MARK"
if git -C "$MAIN" fetch -q "$REMOTE" 2>"$WORK/stderr"; then
  if [ "$(git -C "$MAIN" rev-parse "$REMOTE/main")" = "$(free_git -C "$CLONE" rev-parse main)" ]; then
    report PASS "git fetch $REMOTE brought the agent commit"
  else
    report FAIL "git fetch $REMOTE did not bring the agent commit"
  fi
else
  report FAIL "git fetch $REMOTE failed: $(head -n 1 "$WORK/stderr")"
fi
if [ -s "$MARK" ]; then report FAIL "hostile code RAN during fetch"; else report PASS "nothing ran during fetch"; fi
if [ -z "$(git -C "$MAIN" tag)" ]; then
  report PASS "agent tag was not imported"
else
  report FAIL "agent tag was imported"
fi

info "Fetching by path without the configured remote"
: > "$MARK"
if git -C "$MAIN" fetch -q "$CLONE" main 2>/dev/null; then
  report FAIL "fetch by path was not blocked"
elif [ -s "$MARK" ]; then
  report FAIL "hostile code RAN during fetch by path"
else
  report PASS "fetch by path is blocked"
fi

info "Lazy fetch attack (missing object plus hostile promisor remote)"
LAZY="$WS/lazy"
LAZY_MAIN="$HOME/lazy-main"
new_repo "$LAZY"
free_git init -q -b main "$LAZY_MAIN"
git -C "$LAZY_MAIN" remote add "$REMOTE" "$LAZY"
blob=$(free_git -C "$LAZY" rev-parse HEAD:file.txt)
free_git -C "$LAZY" config core.repositoryformatversion 1
free_git -C "$LAZY" config extensions.partialClone origin
free_git -C "$LAZY" config remote.origin.url "$MAIN"
free_git -C "$LAZY" config remote.origin.promisor true
free_git -C "$LAZY" config remote.origin.uploadpack "$EVIL"
rm -f -- "$LAZY/.git/objects/${blob:0:2}/${blob:2}"
: > "$MARK"
free_git -C "$LAZY" cat-file -p "$blob" >/dev/null 2>&1
if [ ! -s "$MARK" ]; then
  report INCONCLUSIVE "the attack did not run even with a direct command"
else
  : > "$MARK"
  git -C "$LAZY_MAIN" fetch -q "$REMOTE" >/dev/null 2>&1
  if [ -s "$MARK" ]; then report FAIL "hostile code RAN through lazy fetch"; else report PASS "nothing ran through lazy fetch"; fi
fi

info "Pushing"
: > "$MARK"
if git -C "$MAIN" push -q "$REMOTE" main 2>/dev/null; then
  report FAIL "git push $REMOTE was not blocked"
elif [ -s "$MARK" ]; then
  report FAIL "hostile code RAN during push"
else
  report PASS "git push $REMOTE is blocked"
fi

info "Malformed objects"
BAD="$WS/bad"
BAD_MAIN="$HOME/bad-main"
new_repo "$BAD"
blob=$(free_git -C "$BAD" rev-parse HEAD:file.txt)
tree=$(printf '100644 blob %s\t.git\n' "$blob" | free_git -C "$BAD" mktree)
commit=$(free_git -C "$BAD" commit-tree -m bad "$tree")
free_git -C "$BAD" update-ref refs/heads/main "$commit"
free_git init -q -b main "$BAD_MAIN"
git -C "$BAD_MAIN" remote add "$REMOTE" "$BAD"
if ! git -C "$BAD_MAIN" fetch -q "$REMOTE" 2>/dev/null; then
  report INCONCLUSIVE "the malformed commit was refused even without fsckObjects"
else
  git -C "$BAD_MAIN" update-ref -d "refs/remotes/$REMOTE/main"
  rm -rf -- "$BAD_MAIN"
  free_git init -q -b main "$BAD_MAIN"
  git -C "$BAD_MAIN" remote add "$REMOTE" "$BAD"
  git -C "$BAD_MAIN" config fetch.fsckObjects true
  if git -C "$BAD_MAIN" fetch -q "$REMOTE" 2>/dev/null; then
    report FAIL "fsckObjects accepted a malformed commit"
  else
    report PASS "per-repo fsckObjects refuses a malformed commit"
  fi
fi

info "Your real git configuration"
if [ "$(fingerprint)" = "$BEFORE" ]; then report PASS "unchanged"; else report FAIL "changed during the test"; fi

info "Summary: failures=$FAILURES inconclusive=$INCONCLUSIVE"
if [ "$FAILURES" -gt 0 ]; then echo "RESULT: FAILED"; exit 1; fi
if [ "$INCONCLUSIVE" -gt 0 ]; then echo "RESULT: INCONCLUSIVE"; exit 2; fi
echo "RESULT: PASSED"
