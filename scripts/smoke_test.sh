#!/usr/bin/env bash
# Behavioural smoke test for the built image: runs the sync engine against
# a local bare repository standing in for Forgejo and proves the documented
# behaviour, in this order:
#
#   1. first run: the host's files are committed and pushed;
#   2. a change made in the repository is written to the host;
#   3. a change made on the host is pushed to the repository;
#   4. an excluded path never crosses in either direction;
#   5. a secret-looking file is left out of the commit, whatever its size,
#      binary files included;
#   6. a same-line conflict resolves to conflict_winner;
#   7. the repository's rename of a file removes the old name on the host;
#   8. no .git directory appears in the configuration directory;
#   9. a first run adopts a remote that already has history;
#  10. two unrelated histories merge under the conflict policy;
#  11. a git directory that is not a repository is moved aside and rebuilt;
#  12. a tracked path that is then excluded stays on the host, also when
#      the repository deletes it while the host is changing it;
#  13. the ssh key's public half and fingerprint, and the pinned host key's
#      fingerprint, are logged at every start and only once per start.
#
#   scripts/smoke_test.sh <image-tag>
set -euo pipefail

IMAGE="${1:?image tag}"
WORK="$(mktemp -d)"
HOST="${WORK}/homeassistant"
DATA="${WORK}/data"
ADDON_CONFIG="${WORK}/addon_config"
REMOTE="${WORK}/remote.git"
CLONE="${WORK}/clone"
mkdir -p "${HOST}" "${DATA}" "${ADDON_CONFIG}"

cleanup() { [ "${KEEP:-0}" = 1 ] || rm -rf "${WORK}"; }
trap cleanup EXIT
fail() { echo "::error::$1"; exit 1; }
ok() { echo "  ok: $1"; }

git init -q --bare -b main "${REMOTE}"
git clone -q "${REMOTE}" "${CLONE}" 2>/dev/null
git -C "${CLONE}" config user.name tester
git -C "${CLONE}" config user.email tester@example.invalid

# The engine, once, with the same environment the s6 run script sets. It
# runs as the calling user so the files it writes into the bind mounts stay
# editable by this script; on a Supervisor it runs as root, like /config.
sync() {
    docker run --rm --user "$(id -u):$(id -g)" \
        -v "${HOST}:/homeassistant" -v "${DATA}:/data" -v "${ADDON_CONFIG}:/addon_config" -v "${REMOTE}:/remote.git" \
        -e SYNC_REMOTE_URL=/remote.git -e SYNC_BRANCH=main -e SYNC_CONFLICT_WINNER="${1:-remote}" \
        -e SYNC_SECRET_SCAN=true -e SYNC_LOG_LEVEL=debug -e SYNC_EXCLUDE_FILE=/data/exclude \
        --entrypoint /usr/local/bin/config_sync.sh "${IMAGE}" once
}

cat > "${DATA}/exclude" <<'XEOF'
secrets.yaml
*.db
.storage/core.restore_state
XEOF

echo "== 1. first run commits and pushes the host"
printf 'homeassistant:\n  name: Smoke\n' > "${HOST}/configuration.yaml"
mkdir -p "${HOST}/dashboards" "${HOST}/.storage"
printf 'title: Overview\nviews: []\n' > "${HOST}/dashboards/overview.yaml"
printf 'db_password: "hunter2hunter2hunter2"\n' > "${HOST}/secrets.yaml"
printf 'binary' > "${HOST}/home-assistant_v2.db"
sync
git -C "${CLONE}" pull -q origin main
[ -f "${CLONE}/configuration.yaml" ] || fail "configuration.yaml was not pushed"
[ -f "${CLONE}/dashboards/overview.yaml" ] || fail "dashboards/overview.yaml was not pushed"
[ ! -e "${CLONE}/secrets.yaml" ] || fail "secrets.yaml crossed to the repository"
[ ! -e "${CLONE}/home-assistant_v2.db" ] || fail "the database crossed to the repository"
ok "host committed, excludes held"

echo "== 2. repository change lands on the host"
printf 'title: Overview\nviews:\n  - title: Home\n' > "${CLONE}/dashboards/overview.yaml"
git -C "${CLONE}" add -A && git -C "${CLONE}" commit -q -m "edit in forgejo" && git -C "${CLONE}" push -q origin main
sync
grep -q 'title: Home' "${HOST}/dashboards/overview.yaml" || fail "repository edit did not reach the host"
grep -q '"state": *"ok"' "${DATA}/status.json" || fail "status.json is not ok: $(cat "${DATA}/status.json")"
ok "pull works"

echo "== 3. host change lands in the repository"
printf '{"version": 1, "data": {"items": []}}\n' > "${HOST}/.storage/lovelace.lovelace"
sync
git -C "${CLONE}" pull -q origin main
[ -f "${CLONE}/.storage/lovelace.lovelace" ] || fail "host storage change was not pushed"
ok "push works"

echo "== 4. an excluded path in the repository is not written to the host"
printf 'secret in repo' > "${CLONE}/secrets.yaml"
git -C "${CLONE}" add -A && git -C "${CLONE}" commit -q -m "add excluded file" && git -C "${CLONE}" push -q origin main
sync
grep -q 'db_password' "${HOST}/secrets.yaml" || fail "an excluded path was overwritten by a pull"
# And the host's copy still does not get pushed over the repository's.
sync
git -C "${CLONE}" pull -q origin main
grep -q 'secret in repo' "${CLONE}/secrets.yaml" || fail "the host's excluded copy was pushed"
ok "excluded path held in both directions"

echo "== 5. secret-looking file stays out of the commit"
printf 'api_token: "abcdefghijklmnopqrstuvwxyz0123"\n' > "${HOST}/looks_secret.yaml"
printf 'password: !secret db_password\n' > "${HOST}/fine.yaml"
sync 2>&1 | tee "${WORK}/step5.log" | sed 's/^/    /'
git -C "${CLONE}" pull -q origin main
[ ! -e "${CLONE}/looks_secret.yaml" ] || fail "a credential-looking file was pushed"
[ -f "${CLONE}/fine.yaml" ] || fail "a !secret reference was wrongly withheld"
grep -q "looks_secret.yaml" "${WORK}/step5.log" || fail "the secret scan did not name the file"
rm -f "${HOST}/looks_secret.yaml"
# Size must not matter. Up to 2026.12.20.1 the scan piped `git show` into
# `grep -q` under pipefail: grep left at its first match, git died of
# SIGPIPE if it was still writing (always, for a file that did not fit the
# 64 KiB pipe buffer), and the failed pipeline was read as "nothing found".
# The credential is first in one file and last in the other because the
# text-file test failed the same way.
filler() { head -c "$1" /dev/zero | tr '\0' 'x' | fold -w 79; echo; }
{ printf 'api_token: "abcdefghijklmnopqrstuvwxyz0123"\n'; filler 4194304; } > "${HOST}/large_secret_first.yaml"
{ filler 204800; printf 'api_token: "abcdefghijklmnopqrstuvwxyz0123"\n'; } > "${HOST}/large_secret_last.yaml"
filler 4194304 > "${HOST}/large_fine.yaml"
# A name git would read as pathspec magic is still taken out of the commit.
printf 'api_token: "abcdefghijklmnopqrstuvwxyz0123"\n' > "${HOST}/:colon_secret.yaml"
# A binary file is scanned like any other, whatever its size, and one
# without a credential-looking line still crosses.
{ printf 'x\0y\napi_token: "abcdefghijklmnopqrstuvwxyz0123"\n'; } > "${HOST}/small.bin"
{ printf 'x\0y\napi_token: "abcdefghijklmnopqrstuvwxyz0123"\n'; filler 204800; } > "${HOST}/large.bin"
{ printf 'x\0y\n'; filler 204800; } > "${HOST}/fine.bin"
sync 2>&1 | tee "${WORK}/step5b.log" | sed 's/^/    /'
git -C "${CLONE}" pull -q origin main
[ ! -e "${CLONE}/large_secret_first.yaml" ] || fail "a large file with a credential on its first line was pushed"
[ ! -e "${CLONE}/large_secret_last.yaml" ] || fail "a large file with a credential on its last line was pushed"
[ -f "${CLONE}/large_fine.yaml" ] || fail "a large file without a credential was withheld"
[ ! -e "${CLONE}/:colon_secret.yaml" ] || fail "a credential-looking file whose name starts with a colon was pushed"
[ ! -e "${CLONE}/small.bin" ] || fail "a small binary file with a credential-looking line was pushed"
[ ! -e "${CLONE}/large.bin" ] || fail "a large binary file with a credential-looking line was pushed"
[ -f "${CLONE}/fine.bin" ] || fail "a binary file without a credential-looking line was withheld"
grep -q "secret_scan left 5 file(s) uncommitted" "${WORK}/step5b.log" || fail "the secret scan did not withhold exactly the five credential-looking files"
rm -f "${HOST}/large_secret_first.yaml" "${HOST}/large_secret_last.yaml" "${HOST}/:colon_secret.yaml" "${HOST}/small.bin" "${HOST}/large.bin"
ok "secret scan"

echo "== 6. same-line conflict resolves to conflict_winner"
sync >/dev/null
git -C "${CLONE}" pull -q origin main
printf 'homeassistant:\n  name: FromRepo\n' > "${CLONE}/configuration.yaml"
git -C "${CLONE}" add -A && git -C "${CLONE}" commit -q -m "repo side" && git -C "${CLONE}" push -q origin main
printf 'homeassistant:\n  name: FromHost\n' > "${HOST}/configuration.yaml"
sync remote
grep -q 'name: FromRepo' "${HOST}/configuration.yaml" || fail "remote did not win the conflict: $(cat "${HOST}/configuration.yaml")"
git -C "${CLONE}" pull -q origin main
grep -q 'name: FromRepo' "${CLONE}/configuration.yaml" || fail "merge result was not pushed"
# And the other way.
printf 'homeassistant:\n  name: RepoAgain\n' > "${CLONE}/configuration.yaml"
git -C "${CLONE}" add -A && git -C "${CLONE}" commit -q -m "repo side 2" && git -C "${CLONE}" push -q origin main
printf 'homeassistant:\n  name: HostAgain\n' > "${HOST}/configuration.yaml"
sync host
grep -q 'name: HostAgain' "${HOST}/configuration.yaml" || fail "host did not win the conflict: $(cat "${HOST}/configuration.yaml")"
git -C "${CLONE}" pull -q origin main
grep -q 'name: HostAgain' "${CLONE}/configuration.yaml" || fail "host-wins merge result was not pushed"
ok "conflict policy"

echo "== 7. a rename in the repository removes the old name on the host"
git -C "${CLONE}" mv dashboards/overview.yaml dashboards/main.yaml
git -C "${CLONE}" commit -q -m "rename" && git -C "${CLONE}" push -q origin main
sync
[ -f "${HOST}/dashboards/main.yaml" ] || fail "renamed file missing on the host"
[ ! -e "${HOST}/dashboards/overview.yaml" ] || fail "old name still present on the host"
ok "rename"

echo "== 8. no .git in the configuration directory"
[ ! -e "${HOST}/.git" ] || fail ".git appeared in the configuration directory"
[ -d "${DATA}/repo.git" ] || fail "the git directory is not under /data"
ok "git directory placement"

echo "== 9. first run against a remote that already has history"
HOST2="${WORK}/host2"; DATA2="${WORK}/data2"; REMOTE2="${WORK}/remote2.git"; CLONE2="${WORK}/clone2"
mkdir -p "${HOST2}" "${DATA2}"
cp "${DATA}/exclude" "${DATA2}/exclude"
git init -q --bare -b main "${REMOTE2}"
git clone -q "${REMOTE2}" "${CLONE2}" 2>/dev/null
git -C "${CLONE2}" config user.name tester; git -C "${CLONE2}" config user.email tester@example.invalid
printf '# created in forgejo
' > "${CLONE2}/README.md"
git -C "${CLONE2}" add -A && git -C "${CLONE2}" commit -q -m "initial" && git -C "${CLONE2}" push -q origin main
printf 'homeassistant:
  name: Second
' > "${HOST2}/configuration.yaml"
docker run --rm --user "$(id -u):$(id -g)"     -v "${HOST2}:/homeassistant" -v "${DATA2}:/data" -v "${ADDON_CONFIG}:/addon_config" -v "${REMOTE2}:/remote.git"     -e SYNC_REMOTE_URL=/remote.git -e SYNC_BRANCH=main -e SYNC_LOG_LEVEL=debug -e SYNC_EXCLUDE_FILE=/data/exclude     --entrypoint /usr/local/bin/config_sync.sh "${IMAGE}" once 2>&1 | tee "${WORK}/step9.log" | sed 's/^/    /'
grep -q "adopting the history" "${WORK}/step9.log" || fail "existing remote history was not adopted"
git -C "${CLONE2}" pull -q origin main
grep -q 'name: Second' "${HOST2}/configuration.yaml" || fail "the host file was overwritten by the import"
[ -f "${CLONE2}/configuration.yaml" ] || fail "host file was not pushed on top of the remote history"
[ ! -e "${CLONE2}/README.md" ] || fail "a remote-only path survived the host's import commit"
[ "$(git -C "${CLONE2}" rev-list --count main)" -ge 2 ] || fail "remote history was replaced instead of extended"
ok "existing remote history adopted, host wins"

echo "== 10. two unrelated histories merge under the conflict policy"
# A root commit made locally before the remote was readable, then the
# remote turns out to have its own root commit.
HOST3="${WORK}/host3"; DATA3="${WORK}/data3"; REMOTE3="${WORK}/remote3.git"; CLONE3="${WORK}/clone3"; EMPTY3="${WORK}/empty3.git"
mkdir -p "${HOST3}" "${DATA3}"; cp "${DATA}/exclude" "${DATA3}/exclude"
git init -q --bare -b main "${EMPTY3}"
printf 'homeassistant:
  name: Third
' > "${HOST3}/configuration.yaml"
docker run --rm --user "$(id -u):$(id -g)"     -v "${HOST3}:/homeassistant" -v "${DATA3}:/data" -v "${ADDON_CONFIG}:/addon_config" -v "${EMPTY3}:/remote.git"     -e SYNC_REMOTE_URL=/remote.git -e SYNC_BRANCH=main -e SYNC_EXCLUDE_FILE=/data/exclude     --entrypoint /usr/local/bin/config_sync.sh "${IMAGE}" once >/dev/null
git init -q --bare -b main "${REMOTE3}"
git clone -q "${REMOTE3}" "${CLONE3}" 2>/dev/null
git -C "${CLONE3}" config user.name tester; git -C "${CLONE3}" config user.email tester@example.invalid
printf 'homeassistant:
  name: RepoRoot
' > "${CLONE3}/configuration.yaml"
printf 'x
' > "${CLONE3}/extra.yaml"
git -C "${CLONE3}" add -A && git -C "${CLONE3}" commit -q -m "other root" && git -C "${CLONE3}" push -q origin main
docker run --rm --user "$(id -u):$(id -g)"     -v "${HOST3}:/homeassistant" -v "${DATA3}:/data" -v "${ADDON_CONFIG}:/addon_config" -v "${REMOTE3}:/remote.git"     -e SYNC_REMOTE_URL=/remote.git -e SYNC_BRANCH=main -e SYNC_CONFLICT_WINNER=host -e SYNC_EXCLUDE_FILE=/data/exclude     --entrypoint /usr/local/bin/config_sync.sh "${IMAGE}" once 2>&1 | tee "${WORK}/step10.log" | sed 's/^/    /'
grep -q "shares no history" "${WORK}/step10.log" || fail "unrelated histories were not detected"
grep -q 'name: Third' "${HOST3}/configuration.yaml" || fail "host did not win the unrelated-history conflict"
[ -f "${HOST3}/extra.yaml" ] || fail "remote-only file from the unrelated history was not written"
git -C "${CLONE3}" pull -q origin main
grep -q 'name: Third' "${CLONE3}/configuration.yaml" || fail "unrelated-history merge was not pushed"
ok "unrelated histories"

echo "== 11. a git directory that is not a repository is moved aside and rebuilt"
# After a host migration /data/repo.git came back as a directory git did
# not recognise, and every cycle failed with "not a git repository".
HOST4="${WORK}/host4"; DATA4="${WORK}/data4"; REMOTE4="${WORK}/remote4.git"; CLONE4="${WORK}/clone4"
mkdir -p "${HOST4}" "${DATA4}/repo.git"; cp "${DATA}/exclude" "${DATA4}/exclude"
printf 'leftover\n' > "${DATA4}/repo.git/stray"
git init -q --bare -b main "${REMOTE4}"
git clone -q "${REMOTE4}" "${CLONE4}" 2>/dev/null
git -C "${CLONE4}" config user.name tester; git -C "${CLONE4}" config user.email tester@example.invalid
printf 'homeassistant:\n  name: Before\n' > "${CLONE4}/configuration.yaml"
git -C "${CLONE4}" add -A && git -C "${CLONE4}" commit -q -m "pushed before the migration" && git -C "${CLONE4}" push -q origin main
printf 'homeassistant:\n  name: Migrated\n' > "${HOST4}/configuration.yaml"
docker run --rm --user "$(id -u):$(id -g)" \
    -v "${HOST4}:/homeassistant" -v "${DATA4}:/data" -v "${ADDON_CONFIG}:/addon_config" -v "${REMOTE4}:/remote.git" \
    -e SYNC_REMOTE_URL=/remote.git -e SYNC_BRANCH=main -e SYNC_LOG_LEVEL=debug -e SYNC_EXCLUDE_FILE=/data/exclude \
    --entrypoint /usr/local/bin/config_sync.sh "${IMAGE}" once 2>&1 | tee "${WORK}/step11.log" | sed 's/^/    /'
grep -q "is not a git repository; moving it" "${WORK}/step11.log" || fail "the invalid git directory was not detected"
compgen -G "${DATA4}/repo.git.invalid-*/stray" >/dev/null || fail "the invalid git directory was not kept aside"
git --git-dir="${DATA4}/repo.git" rev-parse --git-dir >/dev/null 2>&1 || fail "the git directory was not rebuilt"
grep -q "adopting the history" "${WORK}/step11.log" || fail "the rebuilt repository did not adopt the remote history"
git -C "${CLONE4}" pull -q origin main
grep -q 'name: Migrated' "${CLONE4}/configuration.yaml" || fail "the host's files were not pushed after the rebuild"
[ "$(git -C "${CLONE4}" rev-list --count main)" -ge 2 ] || fail "remote history was replaced instead of extended"
ok "invalid git directory rebuilt, remote history kept, host pushed"

echo "== 12. a tracked path that is then excluded stays on the host"
# Live on 2026-10-11: ha_soc/ crash dumps and heartbeat.json were tracked,
# then added to exclude, and a workstation commit untracked them. The next
# cycle's merge was refused (heartbeat.json changed on the host and the
# repository deleted it), and the failure path's `reset --merge` applied the
# new sparse checkout and deleted the tracked crash dumps from the host.
HOST5="${WORK}/host5"; DATA5="${WORK}/data5"; REMOTE5="${WORK}/remote5.git"; CLONE5="${WORK}/clone5"
mkdir -p "${HOST5}/ha_soc/crash-1" "${DATA5}"; cp "${DATA}/exclude" "${DATA5}/exclude"
git init -q --bare -b main "${REMOTE5}"
printf 'homeassistant:\n  name: Five\n' > "${HOST5}/configuration.yaml"
printf 'journal\n' > "${HOST5}/ha_soc/crash-1/core.txt"
printf '{"ts": 1}\n' > "${HOST5}/ha_soc/heartbeat.json"
printf '{"reason": "clean"}\n' > "${HOST5}/ha_soc/last_stop.json"
sync5() {
    docker run --rm --user "$(id -u):$(id -g)" \
        -v "${HOST5}:/homeassistant" -v "${DATA5}:/data" -v "${ADDON_CONFIG}:/addon_config" -v "${REMOTE5}:/remote.git" \
        -e SYNC_REMOTE_URL=/remote.git -e SYNC_BRANCH=main -e SYNC_LOG_LEVEL=debug -e SYNC_EXCLUDE_FILE=/data/exclude \
        --entrypoint /usr/local/bin/config_sync.sh "${IMAGE}" once 2>&1 | tee -a "${WORK}/step12.log" | sed 's/^/    /'
}
sync5
git clone -q "${REMOTE5}" "${CLONE5}" 2>/dev/null
git -C "${CLONE5}" config user.name tester; git -C "${CLONE5}" config user.email tester@example.invalid
[ -f "${CLONE5}/ha_soc/crash-1/core.txt" ] || fail "setup: the crash dump was not pushed"
# The owner adds the paths to exclude. Before the host's next cycle a
# workstation untracks two of them, and the host keeps writing the heartbeat.
printf '%s\n' 'ha_soc/crash-*/' 'ha_soc/heartbeat.json' 'ha_soc/last_stop.json' >> "${DATA5}/exclude"
git -C "${CLONE5}" rm -r -q --cached ha_soc/crash-1 ha_soc/heartbeat.json
git -C "${CLONE5}" commit -q -m "untrack crash dumps"
git -C "${CLONE5}" push -q origin main
printf '{"ts": 2}\n' > "${HOST5}/ha_soc/heartbeat.json"
sync5
! grep -q "could not be completed automatically" "${WORK}/step12.log" || fail "the merge was refused"
[ -f "${HOST5}/ha_soc/crash-1/core.txt" ] || fail "a newly excluded crash dump was deleted from the host"
[ -f "${HOST5}/ha_soc/heartbeat.json" ] || fail "the newly excluded heartbeat was deleted from the host"
[ -f "${HOST5}/ha_soc/last_stop.json" ] || fail "a newly excluded file the repository still tracks was deleted"
grep -q "Protected 3 tracked file(s)" "${WORK}/step12.log" || fail "the tracked excluded paths were not protected"
git -C "${CLONE5}" pull -q origin main
# The workstation's untrack reached the repository; the path only the host
# excluded keeps its repository copy, as for any excluded path (scenario 4).
[ "$(git -C "${CLONE5}" ls-files ha_soc)" = "ha_soc/last_stop.json" ] || fail "unexpected tracked ha_soc paths: $(git -C "${CLONE5}" ls-files ha_soc | tr '\n' ' ')"
# Later host writes to excluded paths are not committed, and a failed
# merge would no longer take files with it.
printf '{"ts": 3}\n' > "${HOST5}/ha_soc/heartbeat.json"
printf '{"reason": "crash"}\n' > "${HOST5}/ha_soc/last_stop.json"
before="$(git -C "${CLONE5}" rev-parse HEAD)"
sync5
git -C "${CLONE5}" pull -q origin main
[ "$(git -C "${CLONE5}" rev-parse HEAD)" = "${before}" ] || fail "a write to an excluded path made a commit"
grep -q 'clean' "${CLONE5}/ha_soc/last_stop.json" || fail "the host's excluded copy was pushed over the repository's"
[ -f "${HOST5}/ha_soc/crash-1/core.txt" ] || fail "the crash dump did not survive a later cycle"
ok "tracked paths that are then excluded stay on the host"

echo "== 13. the ssh key and the pinned host key are logged at every start"
# Live on 2026-12-20: the generated deploy key had never been registered,
# the one log line that printed it had left the host journal, and /data was
# not readable, so nothing could say which key to register. No ssh server is
# needed here: the key is logged before the first connection, and every
# cycle is expected to fail at that connection (nothing listens on port 1).
HOST6="${WORK}/host6"; DATA6="${WORK}/data6"; ADDON6="${WORK}/addon6"
mkdir -p "${HOST6}" "${DATA6}" "${ADDON6}"; : > "${DATA6}/exclude"
# ssh-keygen and ssh refuse to run as a uid that has no passwd entry.
printf 'root:x:0:0:root:/root:/bin/sh\nsmoke:x:%s:%s:smoke:/data:/bin/sh\n' "$(id -u)" "$(id -g)" > "${WORK}/passwd"
ssh6() {
    local key_file="$1"; shift
    # --init: as PID 1 the engine would ignore the signal `timeout` sends.
    docker run --rm --init --user "$(id -u):$(id -g)" \
        -v "${HOST6}:/homeassistant" -v "${DATA6}:/data" -v "${ADDON6}:/addon_config" -v "${WORK}/passwd:/etc/passwd:ro" \
        -e SYNC_REMOTE_URL=ssh://git@127.0.0.1:1/org/repo.git -e SYNC_BRANCH=main -e SYNC_SSH_KEY_FILE="${key_file}" \
        -e SYNC_INTERVAL_MINUTES=0 -e SYNC_LOG_LEVEL=debug -e SYNC_EXCLUDE_FILE=/data/exclude \
        --entrypoint "$1" "${IMAGE}" "${@:2}" 2>&1 || true
}
ssh6 "" /usr/local/bin/config_sync.sh once > "${WORK}/step13a.log"
sed 's/^/    /' "${WORK}/step13a.log"
grep -q "Generated a deploy key" "${WORK}/step13a.log" || fail "the first start did not generate a deploy key"
[ -s "${DATA6}/ssh/id_ed25519.pub" ] || fail "the generated public key file is missing"
PUB6="$(cat "${DATA6}/ssh/id_ed25519.pub")"
FP6="$(ssh-keygen -lf "${DATA6}/ssh/id_ed25519.pub" | cut -d' ' -f2)"
grep -qF "${PUB6}" "${WORK}/step13a.log" || fail "the first start did not log the generated public key"
# Stand in for a host key pinned on first use, and lose the .pub file: the
# public half must come from the private key that ssh will offer.
printf '[127.0.0.1]:1 %s\n' "$(cut -d' ' -f1,2 "${DATA6}/ssh/id_ed25519.pub")" > "${DATA6}/ssh/known_hosts"
rm -f "${DATA6}/ssh/id_ed25519.pub"
ssh6 "" /usr/local/bin/config_sync.sh once > "${WORK}/step13b.log"
sed 's/^/    /' "${WORK}/step13b.log"
! grep -q "Generated a deploy key" "${WORK}/step13b.log" || fail "the second start generated a new key"
grep -qF "${PUB6}" "${WORK}/step13b.log" || fail "a later start did not log the public key"
grep -qF "SSH key fingerprint: 256 ${FP6} " "${WORK}/step13b.log" || fail "a later start did not log the key fingerprint"
grep -qF "Pinned SSH host key: 256 ${FP6} " "${WORK}/step13b.log" || fail "a later start did not log the pinned host key fingerprint"
# Loop mode with no pause between cycles: several cycles, one announcement.
ssh6 "" timeout 3 /usr/local/bin/config_sync.sh loop > "${WORK}/step13c.log"
[ "$(grep -c "Cycle finished with an error" "${WORK}/step13c.log")" -ge 2 ] || fail "setup: loop mode did not run at least two cycles"
[ "$(grep -c "SSH key fingerprint: " "${WORK}/step13c.log")" -eq 1 ] || fail "loop mode logged the key fingerprint more or less than once per start"
[ "$(grep -c "Pinned SSH host key: " "${WORK}/step13c.log")" -eq 1 ] || fail "loop mode logged the host key fingerprint more or less than once per start"
# An operator key: fingerprint only, nothing from the private key file.
ssh-keygen -q -t ed25519 -N "" -C operator -f "${ADDON6}/operator_ed25519"
OPFP6="$(ssh-keygen -lf "${ADDON6}/operator_ed25519.pub" | cut -d' ' -f2)"
rm -f "${ADDON6}/operator_ed25519.pub"
ssh6 operator_ed25519 /usr/local/bin/config_sync.sh once > "${WORK}/step13d.log"
sed 's/^/    /' "${WORK}/step13d.log"
grep -qF "SSH key fingerprint: 256 ${OPFP6} " "${WORK}/step13d.log" || fail "the operator key's fingerprint was not logged"
! grep -q "Deploy public key" "${WORK}/step13d.log" || fail "the operator key's public half was logged as a generated deploy key"
! grep -qF -e "PRIVATE KEY" -e "$(sed -n 2p "${ADDON6}/operator_ed25519")" "${WORK}/step13d.log" || fail "private key material reached the log"
# A passphrase-protected operator key: one debug line, no prompt, no fingerprint.
ssh-keygen -q -t ed25519 -N "smoke-test-passphrase" -C locked -f "${ADDON6}/locked_ed25519"
ssh6 locked_ed25519 /usr/local/bin/config_sync.sh once > "${WORK}/step13e.log"
sed 's/^/    /' "${WORK}/step13e.log"
grep -q "could not derive the public key" "${WORK}/step13e.log" || fail "a protected key did not produce the debug line"
! grep -q "SSH key fingerprint: " "${WORK}/step13e.log" || fail "a fingerprint was logged for a key that could not be read"
ok "ssh key and pinned host key logged at every start, once per start"

echo "== all smoke checks passed"
