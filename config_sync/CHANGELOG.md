# Changelog

## 2026.12.20.2

The secret scan did not scan any text file larger than about 64 KB. Such a
file was committed and pushed whatever it contained, in every version from
2026.09.22.1. The scan piped the file into `grep -q`, which stops at its
first match; for a large file that ended the pipe early, and the script
took the broken pipe for "no match". Smaller files were scanned correctly.

Now the size of a file does not matter. The fix does not look back: a
large file with a credential that an earlier version pushed is still in
the repository and its history, and is only examined again when it
changes on the host. After updating, check the repository as described
under "Files the secret scan missed" in `docs/operations.md`, and treat
any credential found there as exposed to everyone who can read the
repository. Smoke test scenario 5 now includes large files and fails on
2026.10.10.1.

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
