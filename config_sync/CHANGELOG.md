# Changelog

## 2026.12.20.2

The secret scan never looked at a file of 64 KiB or more, and now and
then skipped one between about 32 KiB and 64 KiB, so a credential-looking
file of that size was committed and pushed. The scan piped `git show`
into `grep -q` with `pipefail` set. `grep -q` leaves at its first match;
if git is still writing, which it always is for a file that does not fit
the kernel's 64 KiB pipe buffer, git dies of SIGPIPE and the failed
pipeline was read as "nothing found". The check that a file is text failed
the same way first, so the position of the credential in the file made no
difference. Measured on 2026.10.10.1 and 2026.12.20.1, which have the same
scan: 90 runs out of 90 pushed every credential-looking test file of
64 KiB or more, 2 out of 90 pushed a 60 KiB one, and none pushed a
one-line file.

Now `git grep` reads the staged file itself, with no pipe, so size no
longer matters, and a file the scan cannot read is left out of the commit
instead of being treated as clean. Three smaller things change with it:

- Binary files are scanned at every size. The old scan meant to skip
  them, but the image's grep is BusyBox, which accepts `-I` and ignores
  it, so small binary files were scanned and large ones were skipped only
  by the fault above. Scanning them is now deliberate, because a skipped
  kind of file is a way past the scan. A binary file that happens to hold
  a matching line is left out and named until it is added to `exclude`.
- A credential-looking file whose name starts with a colon was named in
  the log as left out and then committed anyway. It is left out now.
- After the update, expect a warning each cycle for any large file that
  holds a credential-looking line and changes on the host. Its new content
  stays out of the commits until the file is excluded or the value moves
  to `secrets.yaml`.

The scan only looks at files that a commit adds or changes, so it does not
find a large file that an earlier version already pushed. Search a clone
of the repository for one, and rotate any credential that turns up; the
command is in `docs/operations.md` under "Checking the repository for
credentials pushed before 2026.12.20.2". Smoke test scenario 5 now covers
large files, binary files and the colon name, and fails on 2026.12.20.1.

## 2026.12.20.1

The public half of the generated deploy key was logged once, on the start
that generated it. On a live install whose cycles failed with
`Permission denied (publickey)`, that line had left the host journal and
`/data/ssh` was not readable from a terminal app, so nothing could say
which key to register in the repository's deploy keys.

Now every start logs the generated key's public half ("Deploy public key")
and its fingerprint ("SSH key fingerprint"), and the fingerprint of the
host key pinned on an earlier start ("Pinned SSH host key"). Restart the
app to see them. With `ssh_key_file` set, only the fingerprint of that key
is logged, and a passphrase-protected key gets one debug line instead.
Private key material is never logged. The lines appear once per start, not
once per cycle. Smoke test scenario 13 covers it.

## 2026.10.10.1

Excluding a path the repository already tracked could delete it from the
host. On a live install, `ha_soc/crash-*/` and `ha_soc/heartbeat.json` were
added to `exclude` while tracked, and a workstation commit untracked them.
The next merge was refused (the heartbeat had changed on the host and the
repository deleted it), and the failure path's `git reset --merge` applied
the new sparse checkout and removed the tracked crash dumps from disk.

Now every cycle marks tracked files that match `exclude` skip-worktree
before anything else runs, takes the repository's deletion of such a file
as a local untrack before merging (so the merge cannot unlink it), aborts
only a merge that actually started, and sets
`sparse.expectFilesOutsideOfPatterns` so git keeps those marks. Excluded
paths the repository still has keep their repository copy, as before.
Smoke test scenario 12 replays the live sequence and fails on 2026.09.29.1.

## 2026.09.29.1

After a host migration `/data/repo.git` came back as a directory git did
not recognise, and every cycle failed with "first run: could not read
origin/main: fatal: not a git repository". The engine only created the
git directory when the path was missing, so it never recovered. Now a git
directory that is not a repository is moved aside to
`repo.git.invalid-<UTC time>` (kept, not deleted) and rebuilt; the
first-run path then adopts the remote's history and commits the host's
files on top. Smoke test scenario 11 covers it.

## 2026.09.22.2

First live run showed the first-run check treating an authentication
failure as "remote branch does not exist" and making a root commit
anyway. Now a fetch failure other than a missing branch stops the cycle
with the error (nothing is committed until the remote is readable), and
a merge between two histories with no common commit proceeds under the
conflict policy instead of failing. Smoke test covers both.

## 2026.09.22.1

First release. Two-way git synchronization of the configuration directory
with a remote repository, running on the Home Assistant host: host changes
are committed and pushed every interval, remote changes are merged into the
configuration directory, conflicts resolve to the configured side, excluded
paths never cross in either direction, a heuristic secret scan keeps
credential-looking files out of commits, SSH deploy key generated on first
start, host key pinned on first use, optional homeassistant.reload_all
after a pull.
