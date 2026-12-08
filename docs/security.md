# Security

## Trust boundaries

| Boundary | What crosses it | Control |
| --- | --- | --- |
| App to remote repository | git objects over SSH or HTTPS | Deploy key scoped to one repository; host key pinned; token never on disk (askpass from environment); private CA supplied by the operator, not disabled verification |
| Remote repository to `/config` | Files written by merge | Exclude list; same-line conflicts by explicit policy; tree conflicts abort; nothing executed from the repository |
| `/config` to remote repository | Files committed | Exclude list (credentials, auth stores, config entries, keys); heuristic secret scan withholds credential-looking files |
| App to Home Assistant Core | One service call, `homeassistant.reload_all`, only when `reload_after_pull` is set and a pull changed files | Supervisor token, no `hassio_api` |
| Operator files | SSH key, known_hosts, CA certificate | Read from the app's own config directory; copied to mode 0600 in `/data` |

## What the repository can do to the host

Anything a file in `/config` can do. A malicious commit to the repository
becomes a malicious `configuration.yaml`, automation, or shell_command
within one interval. The deploy key is write-scoped to the repository, so
protecting the repository (who can push, branch protection on the synced
branch) is the control. This app does not sign or verify commits; that is
a documented gap.

## What the host can leak to the repository

Anything under `/config` not on the exclude list. The defaults cover the
paths known to hold credentials on a Home Assistant OS install as of
2026-09 (see `config.yaml`); a new integration that stores a token in an
unlisted `.storage/` file will be committed unless the secret scan catches
it. Review the first import in Forgejo before sharing the repository, and
keep the repository private.

## Container

Runs as root inside the container (the base image's s6 requires it, and
`/config` is root-owned on the host). No `full_access`, no `privileged`,
no `host_network`, no ports, no ingress, no `docker_api`, no `hassio_api`.
`map` is the configuration directory read-write and the app's own config
directory. Custom AppArmor profile: no capabilities, TCP and UDP only,
writes limited to the work tree, `/data`, `/tmp`, and s6's runtime
directories. Every BusyBox network applet other than what git and ssh need
is removed from the PATH and CI asserts they stay absent.

## Security rating

The documented rating table in the developer documentation (apps,
presentation, Security) starts every app at 5 and adds 1 for a custom
AppArmor profile, applied after installation. It lists no adjustment for
`homeassistant_api`, `map`, or any other option this app sets, so the
table gives an expected rating of 6. An earlier version of this section
subtracted 1 for `homeassistant_api`; the table has no such row, so that
adjustment is dropped here rather than carried forward without a source.

What the live installation has verified is the profile itself: it loaded
and ran without a denial on a live Supervisor (see the 2026-09-22 entry
"the AppArmor profile and the maps are verified live" in
`docs/decisions.md`). The rating the Supervisor displays for the
installed app was not recorded, so the number above is still unverified.

## Supervisor 2026.12 reduced default capabilities

Supervisor 2026.12 stops granting `NET_RAW`, `MKNOD`, `AUDIT_WRITE` and
`SETFCAP` to app containers on new installations unless the app lists them
in `privileged`, and applies that to all installations no later than
2027.05 (developer blog, "Apps will lose four default Linux capabilities",
2026-11-06). This app requests none of them and `config.yaml` is
unchanged: the audit of 2026-12-03 found nothing that needs one. The
rating above does not change; `AUDIT_WRITE`, `MKNOD` and `SETFCAP` do not
affect it, and `NET_RAW` was never requested.

The AppArmor profile is the main evidence: it has no `capability` rule at
all, and its only sockets are `inet` and `inet6` TCP and UDP plus `unix`
(`apparmor.txt` lines 31 to 35). All four capabilities are already
blocked, so dropping them from the bounding set changes nothing.

| Capability | Result | Evidence |
| --- | --- | --- |
| `NET_RAW` | Not needed | No raw or packet socket in the profile. git reaches the remote over TCP (`ssh` via `GIT_SSH_COMMAND`, `config_sync.sh` line 147, or HTTPS); `ssh-keyscan` is TCP too. |
| `MKNOD` | Not needed | No `mknod` in the Dockerfile or scripts; no `devices` in `config.yaml`. |
| `AUDIT_WRITE` | Not needed | `openssh-client` only; no `sshd`, PAM, `su` or `login`. |
| `SETFCAP` | Not needed | No `setcap` and no `libcap-utils`; the Dockerfile adds `bash`, `ca-certificates`, `git`, `jq` and `openssh-client` (lines 15 to 20). |

The multicast plugin deprecation (developer blog, "The multicast plugin is
being deprecated", 2026-11-17) does not apply. The app is on the internal
network but discovers and announces nothing; its only outbound connection
is git to the configured remote, and `.local` names are resolved by the
DNS plugin, which the post says is unaffected.

Not verified: the built image was not inspected for file capabilities
(`getcap` is not in the image), though no package installed is expected to
carry one. The device test settles it. It has not been run.

Device test, from the 2026-11-06 post (Supervisor 2026.09.3 or newer, `ha`
CLI 5.1.0 or newer):

1. Turn on both flags, then confirm them with `ha supervisor info`:

   ```shell
   ha supervisor options \
     --feature-flag app_drop_net_raw=true \
     --feature-flag app_reduced_capabilities=true
   ```

2. Restart the app, so its container is recreated.
3. In the container, run `grep CapBnd /proc/1/status`. Bits 13
   (`NET_RAW`), 27 (`MKNOD`), 29 (`AUDIT_WRITE`) and 31 (`SETFCAP`) must be
   clear. The app requests nothing in `privileged`, so the value should be
   the post's `00000000000405fb`.
4. Let one sync cycle run (push and fetch) and watch the app log for
   `Operation not permitted`.
5. To go back, set both flags to `false` and restart the app.

## Out of scope

Vulnerabilities in git, OpenSSH, or the Alpine base image (tracked by the
weekly image scan and Dependabot's base image bumps). Forgejo's own access
control.
