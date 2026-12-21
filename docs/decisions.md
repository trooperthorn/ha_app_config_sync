# Decisions

Append-only. Each entry says what was decided, why, and what it cost.

## 2026-09-22: sync runs on the Home Assistant host, not on a workstation

The previous arrangement was two Windows scheduled tasks in
`trooperthorn/ha-config-deploy`: one captured `/config` over SSH into the
repository hourly, the other polled the repository every ten minutes and
pushed its copy of the dashboards and packages back over SSH whenever the
branch moved. Every capture commit moved the branch, so every hour the
deploy task rewrote the dashboards from the repository copy, reverting any
edit made on the host, while the capture task's exclude list made sure
those same paths were never captured. The pipeline depended on a
workstation being on, a stored password, an inbound SSH add-on, and two
scripts agreeing about which paths belonged to whom.

Here one process on the host owns both directions with one merge. No
inbound access to the host is needed, and the host being the work tree
means there is no second copy to disagree with.

## 2026-09-22: git directory outside the configuration directory

`git --git-dir=/data/repo.git --work-tree=/homeassistant`. A `.git` inside
`/config` would be included in every Home Assistant backup (the object
store can be hundreds of megabytes), would be visible to every app that
maps the configuration directory, and would make `/config` look like a
checkout to any tool that walks up looking for one. The exclude list lives
in the git directory's `info/exclude` for the same reason: nothing of the
sync's own appears in the configuration.

Cost: `/data/repo.git` is excluded from backups (`backup_exclude`) and is
rebuilt from the remote on a fresh install.

## 2026-09-22: on first run against a non-empty remote, the host wins

The remote's history is adopted (`update-ref` to the remote branch, index
reset to it, work tree untouched) and the host's current files become the
next commit. This never overwrites a file on the host during the import.
Paths present in the repository but absent on the host are removed in
that commit; they remain in history. The alternative, checking the remote
out over the host, is exactly the overwrite this app exists to stop.

## 2026-09-22: conflicts resolve by option, tree conflicts abort

`git merge -X theirs` (repository wins) or `-X ours` (host wins) resolves
same-line conflicts without leaving conflict markers in a file Home
Assistant is about to parse. Non-overlapping changes merge cleanly either
way. A tree-level conflict (file versus directory, both sides changed a
binary) cannot be resolved by a rule that keeps both YAML files valid, so
the merge is aborted, reported in the log and `status.json`, and retried
next cycle; the host's own commits still push in that cycle.

The default is `remote`: the repository is where deliberate edits are
made, and a registry file Home Assistant rewrote a moment ago will be
rewritten again by Home Assistant if the merge takes the remote's version.

## 2026-09-22: excluded paths are excluded in both directions

gitignore patterns in `info/exclude` keep a path out of `git add -A`.
That alone is one-way: git writes every tracked path on merge whatever
the ignore rules say, and the first version of the smoke test proved it
(a `secrets.yaml` added on the repository side replaced the host's). The
fix is a non-cone sparse checkout built from the same patterns
(`/*` followed by each exclude negated) in `info/sparse-checkout`. Paths
matching an exclude are marked skip-worktree: a merge neither writes nor
deletes them, and `git add -A` does not stage them, so the host's copy of
an excluded path is untouched in both directions. The smoke test asserts
both halves. The operations document says what to do when a path was
tracked before it was excluded, because the sparse rules only take effect
on paths a later merge touches.

## 2026-09-22: secret scan withholds, never deletes

A heuristic scan of staged text files (private key blocks, credential-named
keys with a literal value of at least twelve characters that is not a
`!secret` reference or a template) resets the file out of the index and
names it in the log. The file stays on the host untouched and stays out
of every commit until it is excluded or fixed. Deleting or rewriting a
file in `/config` on a heuristic would be worse than the leak it guards
against.

## 2026-09-22: SSH deploy key generated in the container, host key pinned on first use

Generating the ed25519 key inside `/data` means the private key never
travels: the operator copies the public key into Forgejo's deploy keys.
The host key is fetched with `ssh-keyscan` once, written to
`/data/ssh/known_hosts`, and every later connection is strict. The
fingerprint is logged as a warning so it is seen. An operator who wants no
trust-on-first-use places a `known_hosts` file in the app's config
directory and names it. Both files can be supplied instead of generated.

## 2026-09-22: `homeassistant_api` for one call, no `hassio_api`

`reload_after_pull: reload_all` posts to
`http://supervisor/core/api/services/homeassistant/reload_all` with the
Supervisor token the app already receives. That is the only use of the
token. The Supervisor API itself is not requested: restarting Core after a
pull is a decision the operator should make, not something a merge should
trigger.

## 2026-09-22: engine and s6 wrapper are separate programs

The s6 run script reads the options with bashio and execs the engine with
everything in the environment. The engine is what the smoke test runs, with
a local bare repository as the remote, so CI exercises the same code path
as production without a Supervisor.

## 2026-09-22: AppArmor profile enumerated, enforced, unverified

The profile follows the shape the HA SOC Terminal profile settled on after
three live failures (boot chain with `r` and `ix`, directory listings
everywhere, no capabilities). Writes are limited to `/homeassistant`,
`/data`, `/tmp` and s6's runtime directories. It has not been loaded on a
live Supervisor yet; the CI smoke test cannot attach a profile.

## 2026-09-22: first-run fetch failures stop the cycle; unrelated histories merge

The first live cycle ran before the deploy key existed in Forgejo. The
first-run check only distinguished "fetch succeeded" from "fetch failed"
and read the failure as an empty remote, so it made a root commit. With an
empty remote that was harmless. With a remote that had history it would
have produced two root commits and a merge that fails every cycle. Now
only git's "couldn't find remote ref" takes the first-commit path; any
other fetch failure ends the cycle with the error and nothing is
committed until the remote is readable. As a second line of defence a
merge between histories with no common commit proceeds with
`--allow-unrelated-histories` under the conflict policy and logs a
warning. Both are in the smoke test (scenarios 9 and 10). Shipped as
2026.09.22.2.

## 2026-09-22: the AppArmor profile and the maps are verified live

The 2026.09.22.1 profile loaded and ran on a live Supervisor without a
single denial through key generation, host-key pinning, a 190-file
import, fetch, merge and push. The "unverified" markers in earlier
entries are superseded by this one; the profile is unchanged.

## 2026-09-29: an invalid git directory is moved aside and rebuilt

After the owner moved Home Assistant to new hardware, `/data/repo.git`
existed but git did not recognise it as a repository, and every cycle
failed with "first run: could not read origin/main: fatal: not a git
repository". Why the directory came back that way is unverified (the
app data was restored as part of the migration). `ensure_repository`
created the git directory only when the path was missing, so the app
could not recover without a reinstall, which would also have discarded
the deploy key. Now a directory at that path that `git rev-parse` rejects
is renamed to `repo.git.invalid-<UTC time>` and a fresh git directory is
created. It is renamed rather than deleted so its contents stay available
for inspection. The existing first-run logic then adopts the remote's
history and commits the host's files on top, which is the same host-wins
import as a first install. Smoke test scenario 11. Shipped as 2026.09.29.1.

## 2026-10-10: tracked paths that are later excluded stay on the host

The sparse checkout built from `exclude` protects a path only once git has
marked it skip-worktree, and git marks it only when it rewrites the index
from the work tree. A path the repository already tracked and the owner
then excluded had no mark. On the live install on 2026-10-11 (UTC) the
owner excluded `ha_soc/crash-*/`, `ha_soc/heartbeat.json` and
`ha_soc/last_stop.json`, all tracked, and a workstation commit untracked
them. The next merge was refused because the repository deleted
`heartbeat.json` while the host had changed it. The failure handler ran
`git merge --abort || git reset --merge`; with no merge in progress the
reset ran, applied the new rules, and deleted the 120 crash-dump files
from `/config`. They were recovered from the repository's history.

Three changes, all in `config_sync.sh`:

- `protect_tracked_excluded` marks every tracked file that matches exclude
  skip-worktree at the start of each cycle, so no later command writes or
  removes it and `git add -A` no longer stages it. This covers both a path
  the owner excludes after the host committed it and a path the repository
  adds that the host also has.
- Skip-worktree does not stop a merge from applying a deletion: git
  unlinks the file anyway. `untrack_excluded_deleted_by_remote` therefore
  takes such deletions first, as a local `git rm --cached --sparse` commit,
  so both sides agree the path is gone and the merge leaves the file alone.
  Excluded paths the repository still has are not untracked, so the
  repository's copy stays (scenario 4).
- The merge failure path aborts only when `MERGE_HEAD` exists. A refused
  merge changes nothing, so there is nothing to reset.

`sparse.expectFilesOutsideOfPatterns` is set because git 2.37 and later
clear skip-worktree on files that exist on disk, which would undo the
first change. An alternative considered and rejected: untracking every
tracked excluded path on the host. It cannot tell a host-committed path
from the repository's own copy of an excluded path, and would delete the
latter from the repository (it also fails, since `git rm` refuses paths
outside the sparse checkout without `--sparse`). Smoke test scenario 12
replays the live sequence; it fails on 2026.09.29.1 and passes now.
Shipped as 2026.10.10.1.

## 2026-12-03: no capability added for the Supervisor 2026.12 reduced default set

Supervisor 2026.12 removes `NET_RAW`, `MKNOD`, `AUDIT_WRITE` and `SETFCAP`
from the default capability set of app containers on new installations,
and on all installations no later than 2027.05 (developer blog, "Apps will
lose four default Linux capabilities", 2026-11-06). An app that needs one
has to list it in `privileged`.

`config.yaml` is unchanged and requests none of them. The AppArmor profile
grants no capability at all and only TCP, UDP and unix sockets, and the
image is git and the OpenSSH client with no `sshd`, PAM, `setcap` or
`mknod`, so none of the four is reachable today. The multicast plugin
deprecation (developer blog, "The multicast plugin is being deprecated",
2026-11-17) does not apply: the app does no discovery. Evidence and the
device test are in security.md under "Supervisor 2026.12 reduced default
capabilities". The device test has not been run.

## 2026-12-20: the SSH key and the pinned host key are logged at every start

Until 2026.10.10.1 the public half of the generated deploy key was logged
once, on the start that generated it, and the pinned host key's
fingerprint once, on the cycle that pinned it. On the live install on
2026-12-20 every hourly cycle failed with `Permission denied (publickey)`.
The answer to "which key does the repository have to accept" was not
obtainable: the generation line had left the host journal, which kept
about 21 hours, and the Advanced SSH & Web Terminal app cannot read
`/data/ssh/id_ed25519.pub`. Why the server refused the key is not
established here; only that the key could not be read.

`setup_ssh` now logs, once per start:

- for the generated key, the public key ("Deploy public key") and its
  fingerprint at info level;
- for an operator key (`ssh_key_file`), the fingerprint only, because the
  operator already holds the public half and the log should not grow by a
  key nobody needs from it;
- the fingerprint of the host key in `/data/ssh/known_hosts` when it was
  pinned on an earlier start. The start that pins it keeps its warning.

The public half is derived from the private key in use with
`ssh-keygen -y`, not read from `id_ed25519.pub`, so the line is what `ssh`
will offer even when the `.pub` file is missing or stale, and one code
path serves both kinds of key. `-P ""` keeps a passphrase-protected key
from waiting for input; such a key cannot work under `BatchMode=yes`
anyway, and it gets one debug line instead of a fingerprint. Nothing from
a private key file is printed. A public key and a fingerprint are not
secrets, and the app log is readable only by Home Assistant
administrators.

Once per start, not once per cycle: in loop mode `setup_ssh` runs every
interval, and repeating three lines every ten minutes would bury the
cycle messages. A flag set after the first successful announcement keeps
it to one. An alternative not taken: writing the public key into the
app's config directory, which a terminal app can read. The log needs no
second app and is where DOCS.md already sends the operator. Smoke test
scenario 13 covers the generated key across two starts, loop mode, an
operator key, and a passphrase-protected key, with no SSH server (the
lines are logged before the first connection).

## 2026-12-20: the secret scan reads the staged file without a pipeline

From 2026.09.22.1 to 2026.10.10.1 the secret scan tested each staged file
with `git show ":path" | grep -Iq .` and then
`git show ":path" | grep -Eiq "$SECRET_PATTERN"`, in a script that sets
`pipefail`. `grep -q` exits at its first match. For a file larger than the
kernel's pipe buffer (about 64 KB) git is still writing at that moment and
dies of SIGPIPE, the pipeline's status is git's, and the `if` read that as
"no match". The first test matches on the first line of any text file, so
it failed for every large text file and the credential pattern was never
tried: no text file over roughly 64 KB was scanned, wherever the
credential sat in it. Smaller files were scanned correctly, which is why
smoke test scenario 5, with its one-line file, passed.

Measured with the 2026.10.10.1 image, ten runs per case, a credential-named
key on the first line: a 32 KB file was withheld in 10 of 10 runs, and a
128 KB file and a 4 MB file were pushed in 10 of 10 runs each. With the
credential on the last line the result was the same. With the fix, none
of the 60 runs pushed the file. ShellCheck reports
this as SC2337 from a release newer than the one on the CI runner, which
is how it was noticed.

Both tests now read a process substitution (`grep ... < <(git show ...)`),
so the status is grep's alone and git ending early changes nothing. The
two-step shape (text file first, then the pattern) is kept. An alternative
considered: `git grep --cached`, which needs no second process; rejected
for now because it would also change which paths are searched under the
sparse checkout, and that is a larger change than the defect needs.

The second `... | grep -q .` in `untrack_excluded_deleted_by_remote` is
left as it is. Its input is at most one path, which git writes in a single
call before grep can exit, so the race cannot occur there. ShellCheck
stable still reports SC2337 on that line.

The fix does not look back. A large file that was pushed before stays in
the repository and its history, and is only examined again when the host
changes it. operations.md has the check for what earlier versions may
have pushed. Smoke test scenario 5 now includes three files of about
380 KB (credential first, credential last, no credential); it fails on
2026.10.10.1.
