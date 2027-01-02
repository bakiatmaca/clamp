# shellcheck shell=bash
# Read-only check of the host git setup. Never runs git inside the agent clone.
# Needs WORKSPACES_DIR, MAIN_REPO, CLONE_DIR and GIT_REMOTE.
# Sets PATH_OK, GUARD_OK, MAIN_OK, CLONE_OK, REMOTE_OK and the list GIT_PROBLEMS.
# build.sh reads the *_OK flags, so shellcheck sees them as unused here.
# shellcheck disable=SC2034
check_git_setup() {
  local block="$HOME/.gitconfig-agent-block" first="" key value include="" below="${WORKSPACES_DIR#"$HOME"}" real
  PATH_OK=1; GUARD_OK=1; MAIN_OK=1; CLONE_OK=1; REMOTE_OK=1
  GIT_PROBLEMS=()

  # git does not match the guard for every way of opening a repo when a directory below
  # the home is a symbolic link. A symbolic link in the home path itself is fine.
  real=$(realpath -m -- "$WORKSPACES_DIR")
  if [ "$real" != "$(realpath -m -- "$HOME")$below" ]; then
    PATH_OK=0; GIT_PROBLEMS+=("path: $WORKSPACES_DIR must be a real directory without symbolic links below your home")
  fi

  # Accept only patterns that also work when the home path contains a symbolic link.
  for key in "gitdir:$real/" "gitdir:~$below/"; do
    value=$(git -C / config --global --type=path --get "includeIf.$key.path" 2>/dev/null || true)
    if [ -n "$value" ]; then include="$value"; fi
  done
  if [ "$include" != "$block" ]; then
    GUARD_OK=0; GIT_PROBLEMS+=("git guard: includeIf for $WORKSPACES_DIR/ is missing in the global git config")
  fi
  if [ -r "$block" ]; then IFS= read -r first < "$block" || true; fi
  if [ "$first" != "[git is blocked in agent-workspaces" ]; then
    GUARD_OK=0; GIT_PROBLEMS+=("git guard: $block is missing or has different content")
  fi
  while IFS='|' read -r key value; do
    if [ "$(git -C / config --global --get "$key" 2>/dev/null || true)" != "$value" ]; then
      GUARD_OK=0; GIT_PROBLEMS+=("git guard: global setting $key is missing or different")
    fi
  done << SETTINGS
remote.$GIT_REMOTE.uploadpack|GIT_CONFIG_GLOBAL=/dev/null git-upload-pack
remote.$GIT_REMOTE.tagOpt|--no-tags
remote.$GIT_REMOTE.pushurl|/push-disabled
SETTINGS

  if [ -L "$CLONE_DIR" ]; then
    CLONE_OK=0; GIT_PROBLEMS+=("agent clone: $CLONE_DIR must not be a symbolic link")
  elif [ ! -d "$CLONE_DIR/.git" ]; then
    CLONE_OK=0; GIT_PROBLEMS+=("agent clone: $CLONE_DIR does not exist or is not a git clone")
  fi

  if ! git -C "$MAIN_REPO" rev-parse -q --verify HEAD >/dev/null 2>&1; then
    MAIN_OK=0; REMOTE_OK=0
    GIT_PROBLEMS+=("main repo: $MAIN_REPO is not a git repository with at least one commit")
    return 0
  fi
  if [ "$(git -C "$MAIN_REPO" config --local --get "remote.$GIT_REMOTE.url" || true)" != "$CLONE_DIR" ]; then
    REMOTE_OK=0; GIT_PROBLEMS+=("main repo: remote \"$GIT_REMOTE\" does not point to $CLONE_DIR")
  fi
  if [ "$(git -C "$MAIN_REPO" config --local --type=bool --get fetch.fsckObjects || true)" != true ]; then
    REMOTE_OK=0; GIT_PROBLEMS+=("main repo: fetch.fsckObjects is not enabled")
  fi
  return 0
}
