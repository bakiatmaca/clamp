# Clamp: Hardened Sandbox Kit for AI Agents

Clamp gives each project's AI coding agent its own microVM on a Fedora workstation. The agent works freely inside. Its only network exit is an allowlist proxy, and its commits reach your repository only after you review and merge them.

The kit is a small set of Bash scripts and container files built on rootless Podman, krun and Squid, currently set up for Claude Code.

**Installation: [INSTALL.md](INSTALL.md)**

## Why

A coding agent runs commands, installs packages and edits files with your user's access. One malicious dependency or poisoned document is enough to turn that against your SSH keys, your other projects and your local network. Approving every command by hand does not scale.

Clamp puts the limit in the environment instead of the prompt.

## Approach

Clamp balances security with daily use. It covers the obvious, likely risks with a few strong layers and keeps a familiar workflow: connect over SSH, let the agent work, then fetch, review and merge. It does not claim to stop every attack. What remains is listed under [Known limits](#known-limits).

## Features

**Isolation**

- **One microVM per project:** the agent runs on a separate kernel, away from your host and your other projects.
- **No host credentials inside:** your home directory, SSH keys and git credentials are never mounted.
- **Agent user without sudo:** maintenance uses a second, password-protected account.

**Network**

- **No direct route out:** the VM cannot reach the internet, your LAN or services on your host.
- **Allowlist proxy per project:** only the hosts you list are reachable, which narrows the paths for leaking code or tokens. TLS is not intercepted.
- **SSH on localhost only:** key login, with port forwarding off by default.
- **Optional outer bridge, off by default:** lets the VM reach one port, normally SSH, on a machine you manage, for example a test VM. You create the key and the SSH settings yourself. While it is on, that machine is part of your isolation, see [Known limits](#known-limits).

**Code**

- **Separate clone:** the agent never touches your main repository.
- **Host git guard:** hooks or git settings planted in the agent's clone could run code on your host, so git is blocked there. Without the guard, the VM does not start.

**Operation**

- **Managed Claude Code settings:** Claude's shell commands run in its own sandbox and cannot read the login token file. This is an extra layer, not the main boundary.
- **No silent git changes:** the scripts check your git configuration but never edit it. They print the commands and you run them. On the host they create only their own files, images, containers and networks, and set the SELinux label of the directories they mount.
- **Tests included:** two scripts verify the network isolation and the git guard on your own machine.

## Architecture

```text
+------------------------------- HOST --------------------------------+
|                                                                     |
|  main repo  <--- git fetch, review ---  ~/agent-workspaces/app1     |
|  (trusted)                              (agent clone, git blocked)  |
|      |                                         |                    |
|      | git push, by you                        | mounted as         |
|      v                                         v /workspace         |
|  your remote        +--- proxy ----+    +--- microVM ----+          |
|                     | Squid        |    | dev:     agent |          |
|  Internet <---------| allowlist    |<---| optsdev: sudo  |          |
|                     +--------------+    +----------------+          |
|                      egress network      internal network           |
|                                          (no route out)             |
|                                                                     |
|  you ---- SSH, 127.0.0.1 only ----------------> microVM             |
+---------------------------------------------------------------------+
```

Every project has its own VM, proxy, networks, SSH port and allowlist. The two container images are shared.

## Known limits

- **Allowed hosts remain an exit.** Data can leak through any host on the allowlist, and host name filtering does not fully prevent domain fronting.
- **The agent can read its whole clone,** including secrets in the git history.
- **Review is up to you.** Code you merge and run on the host has left the sandbox.
- **A VM escape is unlikely, not impossible.** It would give an attacker your user's rights.
- **The agent can alter its own Claude Code installation,** because it updates itself. A compromised agent could then read the login token. The VM and the proxy still apply.
- **Stopping the VM is abrupt.** krun does not forward the stop signal ([crun #2158](https://github.com/containers/crun/issues/2158)), so finish running work first.
- **The outer bridge is an exit you own.** While it is on, the agent can use the target machine to reach anything that machine reaches: the Internet, your host and your LAN, for example with SSH tunnels. Clamp refuses loopback, link-local and the host's own addresses as target, but cannot check the machine itself. Use a dedicated, disposable machine with SSH forwarding off and no stored credentials. Do not share one target between projects: it would connect their VMs.
- **Builds are not reproducible.** Each one downloads the current Fedora packages and runs the official Claude Code installer, trusted over HTTPS without a separate signature check.

## Requirements

Fedora 45 with SELinux enforcing, KVM, Podman and `crun-krun`. Tested with Podman 6.2.1, crun 1.32, libkrun 1.19.8 and git 2.98.0. Other distributions are untested.

## Review it yourself

Do not take this README's word for it. The kit is small enough to read, and you can have your own AI agent scan it before you run anything:

> Review this repository without executing anything in it. List every command that changes the host, every network connection and every place where a secret is handled. Report any behavior that README.md or INSTALL.md does not mention, and any weakness in the isolation.

Give that agent read-only access. An AI review can miss real problems and report false ones, so treat it as a second opinion, not as proof.

## Disclaimer

Clamp is provided "as is", without warranty of any kind. It has had no independent security audit. It reduces risk but does not guarantee security. You are responsible for reviewing it, for your data and backups, and for following the terms of the services you use with it. The authors are not liable for any damage or loss resulting from its use.

Clamp is an independent project, not affiliated with or endorsed by Anthropic, Red Hat, the Fedora Project or any other party named here. Trademarks belong to their respective owners.

## License

[MIT](LICENSE)
