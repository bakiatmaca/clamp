# Clamp: Hardened Sandbox Kit for AI Agents

Runs Claude Code in a separate krun microVM for each project. The only way out of a VM is a Squid proxy with an allowlist for that project. The kit version is in `VERSION`.

## Requirements

- Fedora 45, SELinux `Enforcing`, `/dev/kvm`
- Packages: `podman`, `crun-krun`, `git`, `openssh-clients`, `openssl`
- An SSH key pair. The kit uses only the public key.
- A normal user. Never run the scripts with `sudo`.

## First installation

Run the commands from the kit directory.

1. Check the settings in `config.sh`, especially the `SSH_PUBLIC_KEY` path.
2. Check the `MAIN_REPO` path in `projects/app1.sh`. The repository needs at least one commit.
3. Create the password hash for `optsdev`:

   ```bash
   mkdir -p secrets && chmod 700 secrets
   (umask 077 && openssl passwd -6 > secrets/optsdev.hash)
   ```

4. Build:

   ```bash
   bash build.sh
   ```

5. Open the `next-steps-<project>.txt` file named at the end of the output and follow `PART 1`. The scripts never change your git settings, you run those commands yourself.

Daily use (commit, fetch, merge, safe stop) is described in `PART 2` of the same file.

## Adding a project

1. Copy `projects/app1.sh` to `projects/<project>.sh`. The file name is the project name.
2. Change `MAIN_REPO`, `SSH_PORT` and `SUBNET_PREFIX`. The port and the subnet must be unique per project.
3. The images are shared, so no build is needed:

   ```bash
   bash build.sh --generate-only <project>
   ```

4. Follow `PART 1` in the `next-steps` file of the new project.

## After changing settings

| Changed | What to do |
|---|---|
| A value marked `build` in `config.sh`, or `image-*/` | `bash build.sh <project>`, then `PART 2` step E for every project |
| A value marked `run`, or a project file | `bash build.sh --generate-only <project>`, then `PART 2` step E |
| `GIT_REMOTE` | `bash build.sh --generate-only <project>` for every project, then `PART 1` |

Step E deletes the Claude login and everything changed inside the VM, but not the project files. Before moving the kit directory, run `remove` for every project, because the proxy is bound to the old path.

## Tests

| Script | What it checks | When to run it |
|---|---|---|
| `tests/git-guard-test.sh` | Host git guard | After a git update |
| `tests/krun-nettest.sh` | krun network isolation, proxy, SSH | After a crun, libkrun or Podman update |

Both use temporary objects and remove them at the end. If you change `GIT_REMOTE`, also change `REMOTE` in `git-guard-test.sh`.

## Security notes

- `secrets/`, `generated/` and `*.log` are not committed. Check with `git status` before the first commit.
- The VM image contains a password hash, so do not share it.
- Do not use git or an IDE on the host below `~/agent-workspaces`.
