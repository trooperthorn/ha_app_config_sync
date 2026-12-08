# ha_app_config_sync

Home Assistant app: two-way git sync of `/config` with a Forgejo repository,
running on the host. Rationale for every behaviour is in `docs/decisions.md`
(append-only, read it before assuming something is arbitrary) and
`docs/security.md`. User-facing changes go in `config_sync/CHANGELOG.md`
under a version heading. `config_sync/config.yaml` `version` and the s6 run
script's `APP_VERSION` must always match (`.release.json` lists both; the
Validate workflow enforces it). Bump both on every release-worthy change.

## Shape

- `config_sync/rootfs/usr/local/bin/config_sync.sh` is the engine: pure
  bash, everything from the environment, `once` or `loop`. The s6 run
  script only reads options and execs it. The smoke test runs the same
  binary with a local bare repository as the remote.
- Git directory in `/data/repo.git`, work tree `/homeassistant`
  (the `homeassistant_config` map with an explicit `path`). Excludes go
  to `info/exclude`, never into the configuration directory.
- Conflicts: `git merge -X theirs|ours` by `conflict_winner`; tree-level
  conflicts abort and report.

## Status as of 2026-12-07 (latest release v2026.10.10.1)

Three releases followed the first: 2026.09.22.2, 2026.09.29.1 and
2026.10.10.1, each driven by a finding on the live install and listed
below. Which release the live install runs today is not recorded here.

On 2026-09-22 the app was installed on the owner's Home Assistant OS
instance the same day it was built and ran from 16:30 UTC: first import
pushed 190 files, subsequent cycles committed and pushed host changes,
and the AppArmor profile and both maps worked on a live Supervisor (the
2026.09.22.1 note that they were unverified is superseded; `apparmor.txt`
and the maps have not changed since). The interval on the live install
was 60 minutes at that point. Both Windows tasks of the previous
workstation pipeline (`ha-config-deploy`, `ha-config-capture`) are
disabled.

The pull direction (repository edit written into `/config`) is proven by
the smoke test only. The owner does not edit in Forgejo: dashboards are
edited in Home Assistant through the `ha_int_dashboard_editor`
integration, which writes the YAML dashboard files on the host, and this
app commits those writes. That round-trip was seen working live on
2026-09-22 (cards moved between `dashboards/overview.yaml` and a shared
`!include` fragment, pushed in the next cycle).

Findings from the live install, each recorded in `docs/decisions.md` or
`docs/operations.md`:

- The first live cycle ran before the deploy key was in Forgejo. The
  first-run check treated the auth failure as "branch does not exist";
  fixed in 2026.09.22.2, with smoke scenarios 9 and 10.
- The deploy key belongs under the repository's Settings > Deploy keys
  (write access ticked), not the user's SSH keys page, which would grant
  the key every repository the user owns.
- The Supervisor does not notice a new release until it re-reads the app
  repository; `ha store reload` (or "Check for updates") makes the update
  appear immediately.
- The Advanced SSH & Web Terminal add-on cannot see the Supervisor's app
  data directory, so `/data/repo.git` and `status.json` are not
  inspectable over SSH; Forgejo's commit view is the way to see what was
  pushed.
- After a move to new hardware, `/data/repo.git` came back as a directory
  git did not recognise and every cycle failed; 2026.09.29.1 moves such a
  directory aside and rebuilds it (smoke scenario 11).
- On 2026-10-11 (UTC), excluding paths the repository already tracked let
  a refused merge's reset delete 120 tracked crash-dump files from
  `/config` (they were recovered from history); 2026.10.10.1 keeps
  tracked excluded paths on the host (smoke scenario 12).

Release automation: the `RELEASE_AUTOMATION_CLIENT_ID` variable and the
`RELEASE_AUTOMATION_PRIVATE_KEY` secret are both set on this repository
(since 2026-09-22 and 2026-09-23 UTC). Every Prepare release run so far
has succeeded but stopped at its decision step, because each release up
to 2026.10.10.1 had its version bumped by hand in its own pull request.
The token, branch and bump pull request steps have therefore not run
yet, so that path is configured but unproven until the first change
under `config_sync/` merges without a bump.

Open item, as of 2026-09-22 and not rechecked since: the Forgejo mirror
list in `~/workspace/forgejo-mirror` did not include this repository.

## House rules

No em dashes, no attribution footers, no model names in committed files.
Complete sentences; say why. Label unverified things as unverified.
