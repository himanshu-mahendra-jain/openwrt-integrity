# OpenWrt Integrity

Scripts that record a known-good baseline of OpenWrt routers and later check the routers against it.

The baseline script records system information, critical file hashes, installed packages, UID 0 accounts, SSH authorized keys, overlay changes, cron configuration, and file permissions and owners. The verifier compares each router's current state with that baseline and reports the differences.

Several routers are supported. Each one logs in with its own SSH key, a running `ssh-agent`, or a password.

## Requirements

* Linux system with Bash
* OpenSSH client
* Root SSH access to the OpenWrt routers
* OpenWrt using the `apk` package manager
* A known-good router state for baseline generation

## Configuration

Copy `routers.conf.example` to `routers.conf` and list your routers there. Git ignores `routers.conf`, so your list is never committed. Both scripts read it, and both take their remote commands from `routers-common.sh`. Each entry in the `ROUTERS` array gives one router's address and how to log in to it: `key <private key>`, `agent [public key]`, or `password`. The entries below are examples, and `routers.conf.example` shows every form:

```bash
ROUTERS=(
    "root@192.168.1.1 key $HOME/.ssh/openwrt"
    "root@192.168.1.2 agent $HOME/.ssh/openwrt-office.pub"
    "root@192.168.1.3 password"
)
```

Each router's baseline directory is named after its address (e.g. `root@192.168.1.1`), so you can add, remove, or reorder routers, or change how one logs in, without regenerating the baseline. Write key paths with `$HOME`, because `~` is not expanded inside the quotes.

Keys are loaded into an `ssh-agent` started for the run, so you enter each passphrase once even when several routers share a key. A router is offered only its own key: the scripts pass `-o IdentitiesOnly=yes` and stop if `~/.ssh/config` sets another `IdentityFile` for that router. Agent routers use the agent already running in your session (`SSH_AUTH_SOCK`), for example one with a hardware or password-manager key: any key in it, or only the one matching the public key given. A password is asked for once per router. Each router gets one master SSH connection that all its commands reuse; the script closes it, and stops its agent, when it exits. A connection times out if the router stops responding. Host aliases and ports from `~/.ssh/config` apply, but the scripts never forward your agent, an X11 display or a port to a router, even if that file turns forwarding on.

The first time you contact a router, ssh shows its host key fingerprint and asks whether to trust it. Compare the fingerprint with the router's own before you answer yes. Password routers need someone at the terminal, and so does a router whose host key has not been accepted. For cron and other unattended runs, use keys without a passphrase or an agent the job can reach, and connect to each router once from a terminal first.

## Generate a Baseline

```bash
./routers-generate-baseline.sh                      # default: ./known-good/
./routers-generate-baseline.sh ./known-good-office  # custom directory
./routers-generate-baseline.sh --force              # replace existing baseline
```

Generate a baseline only while the routers are in a known-good state. After an intended change, such as an upgrade or a configuration edit, regenerate it so the change is not reported as a modification. An existing baseline is never overwritten without `--force`, which keeps the old one as `known-good.bak-<timestamp>`. The new baseline is built in a temporary directory, so a failed run leaves the existing one untouched. Each router gets its own directory:

```text
known-good/
├── root@192.168.1.1/
│   ├── authorized_keys
│   ├── crontabs.txt
│   ├── files.sha256
│   ├── overlay.sha256
│   ├── packages.txt
│   ├── permissions.txt
│   ├── system.txt
│   └── uid0.txt
└── root@192.168.1.2/
    └── ...
```

## What It Checks

| Check | Source |
|---|---|
| System information | `/etc/openwrt_release`, `uname -a` |
| Critical file hashes (SHA-256) | Every file under `/etc`, except `/etc/urandom.seed` and `/etc/luci-uploads/` |
| Installed packages | `apk list --installed` (sorted) |
| UID 0 accounts | `/etc/passwd` |
| SSH authorized keys | `/root/.ssh/authorized_keys`, `/etc/dropbear/authorized_keys` |
| Overlay changes | Every file under `/overlay/upper` (files changed since flashing on squashfs installs), with the same exclusions plus `/root/.ash_history` |
| Cron persistence | `/etc/crontabs/` |
| File permissions and owners | Mode, owner, and group of every file under `/etc` and `/overlay/upper`, with the same exclusions |

The verifier reports a changed OpenWrt release or running kernel, missing files, added or removed packages, unexpected UID 0 accounts (normally only `root`), and changed keys, cron jobs, permissions, or owners. The baseline stores public SSH keys only, never the private key the scripts log in with.

All of `/etc` is listed again on every run, so added, removed, and modified files are all detected. Symlinks, such as the `/etc/rc.d` start scripts, are recorded by their target. A file or directory with a newline in its name fails its check and blocks baseline generation, because the checks list one path per line.

Baseline generation stops if no file hashes, packages, UID 0 accounts, or permissions can be collected from a router, or if any file cannot be read. Router addresses that would share a baseline directory name are rejected.

## Verify Router Integrity

```bash
./routers-integrity-checker.sh                      # default: ./known-good/
./routers-integrity-checker.sh ./known-good-office  # custom directory
```

For each router, the verifier checks SSH connectivity first and then every row of the table above, in that order. Each check counts as one `PASS` or `FAIL`; cron is labelled as a persistence check. A failed SSH connection counts as one `ERROR`, shows ssh's message, and skips the router's remaining checks. A check whose remote command does not run is also an `ERROR`. If the data for one check cannot be fully collected, for example because a file cannot be read, that check fails and the others still run.

## Verification Result

Each check reports `PASS`, `FAIL`, `WARN`, or `ERROR`. Example summary:

```text
========================================
 Overall Result
========================================

PASS: 27
FAIL: 0
WARN: 0
ERROR: 0

RESULT: ALL CHECKS PASSED
```

Exit codes, for automation or monitoring:

```text
0  All checks passed
1  Baseline incomplete or warnings
2  Modification detected
3  Check incomplete: a connection, remote command or comparison failed
```

A `WARN` means a baseline file is missing, as it is for a check added after the baseline was generated; regenerate the baseline to clear it. Exit code `1` is also returned if the baseline directory, or a router's directory inside it, does not exist. An `ERROR` says nothing about the router's state, so it has its own result, `CHECK INCOMPLETE`, and its own exit code. If the connection to a router is lost partway, its remaining checks are skipped and reported as one `ERROR`. When results mix, `2` outranks `3`, and `3` outranks `1`.

## Security Model

The scripts work from a known-good baseline: you generate it while the routers are trusted, and every later check compares the routers with it. A difference means a router's state has changed.

A check that passes means the checked data matches the baseline. It does not prove the router is clean, because a baseline generated after a compromise records the compromised state as good. Generate baselines only from routers you trust.

Protect the baseline itself: anyone who can edit it can hide changes. Keep a copy offline or on read-only storage, away from the routers.

A router cannot alter the report with terminal escape sequences: in text that comes from a router, the scripts print every byte other than printable ASCII as `?`. A file name with other characters therefore shows `?` in their place.

## Public Repository

The scripts contain no secrets, so they can be published safely. Never commit `~/.ssh/openwrt` or other private keys.

A generated baseline can reveal details of your setup (configuration, packages, public keys, cron jobs, system information, file hashes), so generate it locally and keep it out of public repositories. The included `.gitignore` excludes it, its backups, and your `routers.conf`. It covers only directories whose names start with `known-good`, so give a custom baseline inside the checkout such a name, or keep it outside the checkout:

```gitignore
known-good*/
routers.conf
```

## Limitations

The checks do not cover the whole file system or anything that happens at run time. They may miss:

* Modified executables on installs without an overlay (e.g. ext4 images)
* Kernel-level or memory-only compromise
* Running malicious processes or network-level compromise
* Persistence outside the checked locations
* Firmware modification

Treat this as a lightweight change detector. It does not replace an intrusion detection system.

## Tests

`tests/baseline-and-integrity-checker-tests.sh` runs both scripts against a stand-in router, so it needs no router and no SSH access. With `TEST_BUSYBOX` set to a busybox binary, the remote commands run with busybox's shell and tools, as they do on a router. The GitHub workflow runs the tests both ways, and lints the scripts with shellcheck, on every pull request.

## License

This project is independent of the OpenWrt project. Refer to the upstream OpenWrt project for its licensing terms.

This project is licensed under the [MIT License](LICENSE).
