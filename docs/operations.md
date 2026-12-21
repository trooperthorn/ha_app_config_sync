# Operations

## First start

1. Set `remote_url` and start the app. With an empty `remote_url` it stays
   up doing nothing and says so in the log.
2. Read the log: the generated public key (add it to the repository's
   deploy keys with write access) and the pinned host key fingerprint
   (verify it against the server). From 2026.12.20.1 both are logged
   again at every start, together with the key's fingerprint, so a
   restart shows them after the first log has gone. Earlier versions
   logged each only once, when the key was generated and when the host
   key was pinned.
3. Restart the app. The first cycle imports and pushes.

## Registering the deploy key

The key goes under the repository's own Settings > Deploy keys, with
"Enable write access" ticked. Forgejo also has a user-level SSH keys page
under the avatar menu; a key placed there authenticates as that user with
access to every repository they can reach, which is more than this app
needs.

## Getting a new release onto the host

The Supervisor re-reads app repositories on its own schedule, so a fresh
release is not offered right away. On the host, `ha store reload` (or
"Check for updates" in the App store) makes it appear; then update as
usual. The app restarts on update and runs a cycle immediately.

## Forcing a cycle

Restart the app. The s6 run script logs "exited with code 256" for the
stop; that is the restart, not a failure.

## Reading the state

`/data/status.json` in the app's data directory (visible through a
terminal app that maps app data, or the Supervisor's file tooling; the
Advanced SSH & Web Terminal add-on does not see app data directories):

```json
{"state": "ok", "time": "...", "head": "abc1234", "remote": "...", "branch": "main",
 "last_error": "", "pulled_files_last_cycle": 0, "pushed_commits_last_cycle": 1,
 "app_version": "2026.09.22.1"}
```

`state` is `running`, `ok`, or `error`; `last_error` carries git's own
message. `log_level: debug` lists every file a merge wrote.

## Checking the repository for credentials pushed before 2026.12.20.2

Up to 2026.12.20.1 the secret scan skipped every file of 64 KiB or more
and, now and then, a smaller one (decisions.md, 2026-12-20), and it only
ever looks at files a commit adds or changes. A credential-looking file
that an earlier version pushed is therefore still in the repository and
will not be reported. In
a clone of the configuration repository, from Git Bash or WSL (PowerShell
does not pass the double quotes through), list the files the scan would
withhold today:

```bash
git grep -a -i -l -E -e '(-----BEGIN [A-Z ]*PRIVATE KEY-----)|(^[[:space:]]*"?(password|passwd|api_key|apikey|api_token|access_token|refresh_token|client_secret|secret|token|private_key)"?[[:space:]]*[:=][[:space:]]*"?[^"[:space:]!{$][^"[:space:]]{11,})'
```

The pattern is the engine's `SECRET_PATTERN` as of 2026.12.20.2. No output
means the current tree is clean; it says nothing about earlier commits.
For each file listed, decide whether the value is a real credential. If it
is, rotate it at its source, because removing the file leaves the value
in the repository's history, then add the path to `exclude` and stop
tracking it as described in the next section.

## A path was tracked and is now excluded

Adding a pattern to `exclude` stops new changes to that path from being
committed, but the path stays tracked and a merge can still write it. To
stop tracking it, commit its removal from the repository side:

```bash
git rm --cached path/to/file
git commit -m "stop tracking path/to/file"
git push
```

The next cycle merges that removal; because the path is excluded, the
engine's `git add -A` will not re-add the host's copy, and the host's copy
stays on disk.

## Merge could not be completed

The log and `status.json` name the paths. Resolve in the repository
(rename, delete, or pick one version), push, and the next cycle merges
cleanly. The host's own commits keep pushing meanwhile.

## Re-pinning the host key

Delete `/data/ssh/known_hosts` and restart. The new fingerprint is logged,
as a warning on the start that pins it and as "Pinned SSH host key" on
every start after that.

## Rotating the deploy key

Delete `/data/ssh/id_ed25519` and `id_ed25519.pub`, restart, add the new
public key in Forgejo, remove the old one. The start that generates the
key says so; that start and every later one log the public key and its
fingerprint, so the log shows which key is in use at any time.

## Moving to a different remote or branch

Change the option and restart. The git directory keeps its history; the
next cycle fetches the new branch and merges as usual (first-run rules
apply if the local branch has no commits yet).

## Rebuilding the git directory

Stop the app, delete `/data/repo.git`, start. The next cycle adopts the
remote history and commits the host's current state on top of it (see
"first run" in DOCS.md). Nothing on the host is touched by this.

## AppArmor denials

Settings > System > Logs > Host, filter for `DENIED` and `config_sync`. A
denial names the path and the operation; add it to `apparmor.txt` and
release.

## Release process

Merge to `main`. The Release workflow validates the version lockstep
(`config.yaml` and the run script's `APP_VERSION`, both listed in
`.release.json`), tags, and publishes a GitHub Release. The Prepare release
workflow then opens a CalVer bump PR when `main` carries unpublished
changes under `config_sync/`. Supervisor builds the image from the tagged
tree when the repository is added; there is no registry image.
