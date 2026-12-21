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

## 2026-12-20: the secret scan reads the staged file with `git grep`, not through a pipe

Found by ShellCheck 0.12.0 (SC2337), not on the live install: the scan
tested each staged file with `git show ":path" | grep -Iq .` and then
`git show ":path" | grep -Eiq PATTERN`, in a script that sets `pipefail`.
`grep -q` exits at its first match. When the file does not fit the
kernel's 64 KiB pipe buffer, git is still writing at that moment and dies
of SIGPIPE, the pipeline's status is 141, and the `if` took that for "not
text" or "no match". Either way the file was committed and pushed.

From 64 KiB up this was not a race. The measurements were made on
2026.10.10.1 and 2026.12.20.1, which have the same scan, in images with
BusyBox grep 1.37.0 and git 2.54.1. Through the engine, each of 90 first
runs pushed credential-looking files of 64 KiB, 1 MiB and 4 MiB with the
credential on the first line, and each of 60 pushed one of 200 KiB with
it on the last line; a one-line file was withheld 90 times out of 90. So
no text file of 64 KiB or more was ever scanned, wherever the credential
sat.

Below 64 KiB it is a race, and a rarer one. In 1000 attempts per size,
the text test failed 0 times up to 24 KiB, 3 times at 32 KiB, 7 at 48 KiB,
27 at 60 KiB and 20 at 63 KiB, and 2 of the 90 engine runs pushed a 60 KiB
credential-looking file. The likely cause, not confirmed, is that git
writes a blob in several pieces and can still be writing when grep leaves.
A withheld file is staged and scanned again on every cycle, so a file in
that range that was withheld would be committed sooner or later.

Whether the live repository holds a file the scan missed has not been
checked; operations.md has the command.

The same measurement showed that the binary skip never worked as written.
BusyBox grep accepts `-I` and ignores it, so small binary files were
scanned as text and large ones were skipped only by the same SIGPIPE.

The scan now runs `git grep --cached -a -q -i -E` on each added or
modified path. It reads the blob from the index in one process, so there
is no writer whose death can change the verdict. Status 1 is the only
clean result; status 0 withholds the file as before, and any other status
withholds it with a "could not be scanned" warning, because an unreadable
file being treated as clean is the failure this entry is about. The
pattern is unchanged. On 26 sample lines run through both matchers in the
image, BusyBox grep and git grep matched the same 15.

Binary files are scanned too (`-a`), by the owner's decision on
2026-12-20. The first version of this change skipped them with `-I`,
which is what the old code meant to do. That left two ways past the scan:
a text file with a NUL byte in its first 8000 bytes, which git calls
binary, and a `.gitattributes` file marking a text file `binary` or
`-diff` (seen in the image: the marked file was pushed). A scan that
skips a kind of file is a way out for a credential, and the cost of not
skipping is small: a binary file that happens to hold a matching line is
withheld and named every cycle until it is excluded, and the scan of a
64 MiB binary file took under one second in the image (0.89 s for random
bytes, 0.82 s for the same with no newline, 0.27 s for zeros). With `-a`
the marked file is withheld, and a private key block is found after a NUL
byte on the same line.

Alternatives considered. ShellCheck's own suggestion, `grep -q PATTERN
<(git show ...)`, fixes the status but keeps BusyBox grep, which scans
binary files only because it ignores a flag and treats its own failure
(status 2) the same as "no match". Dropping `pipefail` for the function
would hide the next real failure of git.

Known limits of the new form:

- A matching line is only found in an encoding where the pattern's
  characters are single bytes. The same credential line written as UTF-16
  is not matched (checked by hand). That was true of the old scan too.
- The "could not be scanned" branch was checked by hand with a
  deliberately broken pattern (git grep status 128, both files withheld,
  nothing pushed). The smoke test has no way to make git grep fail.

The withhold step itself had a second hole: `git reset -q -- "path"`
parsed a name starting with a colon as pathspec magic, failed, and the
error was discarded, so the file was logged as left out and then
committed. The pathspec is now `:(literal)`, as elsewhere in the engine.
The `2>/dev/null || true` after it is unchanged because no other way to
make that reset fail is known.

`untrack_excluded_deleted_by_remote` has the same shape,
`git ls-files ... | grep -q .`, and ShellCheck 0.12.0 still reports it. It
is unchanged: the pathspec is one literal path, so git writes at most one
line, in one write smaller than the pipe buffer, and has nothing left to
write when grep exits. 6000 runs in the image (a 10 byte path and a 406
byte path, 3000 each) never returned non-zero. The ShellCheck on GitHub's
runner does not report SC2337 yet; when it does, that line will fail the
lint job and should become a test on captured output.

Smoke test scenario 5 now adds two large credential-looking files (first
line, last line), a large clean file, two binary files with a
credential-looking line and one without, and a credential-looking file
whose name starts with a colon. It failed five
runs out of five on each of 2026.10.10.1 and 2026.12.20.1, and passes
now. Shipped as 2026.12.20.2.
