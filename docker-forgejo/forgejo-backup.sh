#!/usr/bin/env bash
#
# Nightly backup of Forgejo on dkr03, and a weekly proof that it restores.
#
# Why: Forgejo keeps every repository that has no other remote. Its data is a
# LUKS volume on dkr03 (ADR-0009). Proxmox Backup takes the VM disk, but only
# as ciphertext that opens with Tang or the passphrase, and nobody has ever
# restored it. This is the backup you can actually read and put back.
#
#   forgejo-backup.sh                 dump, check the archive, keep the newest N
#   forgejo-backup.sh --restore-test  put the newest dump into a throwaway
#                                     Forgejo and check that it really works
#
# The dump is `forgejo dump` streamed out of the running container to
# $FORGEJO_BACKUP_DIR, which lives on the same encrypted volume: the plaintext
# never touches an unencrypted disk. It holds app.ini with the server's secret
# keys -- treat a dump like the secrets it contains.
#
# `forgejo dump` leaves out the SSH host keys (/data/ssh). Without them a
# restored server answers with new keys and every client that pinned the old
# ones (ArgoCD known_hosts, Jenkins) refuses to fetch. They are appended to the
# same archive under ssh/, so the off-site copy carries them too.
#
# The off-site copy is pulled by debian01 (forgejo-backup-serve.sh here,
# ../debian01/forgejo-offsite.sh there), encrypted with age on arrival.
#
# Metrics go to node-exporter's textfile collector; the alerts are in
# docker-monitoring/prometheus/rules/backup.rules.yml.
#
# Exit codes: 0 ok, 1 dump or check failed, 5 config error.

set -uo pipefail

DEST="${FORGEJO_BACKUP_DIR:-/srv/forgejo/backups}"
KEEP="${FORGEJO_BACKUP_KEEP:-7}"
SERVICE="${FORGEJO_SERVICE:-forgejo_forgejo}"
TEXTFILE_DIR="${TEXTFILE_DIR:-/var/lib/node_exporter/textfile}"
WORK="${FORGEJO_RESTORE_DIR:-/srv/forgejo/restore-test}"
DOCKER=(docker --context default)
# The test uses the image the service runs, so a dump is proven against the
# version that would have to read it.
NAME_RE='^forgejo-[0-9]{8}-[0-9]{4}\.tar\.gz$'

log() { printf '%s forgejo-backup: %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }

# metric FILE NAME VALUE [HELP] - write one gauge atomically. A failed run does
# not call it, so the old timestamp stays and the staleness alert fires.
metric() {
    local file="$TEXTFILE_DIR/$1"; shift
    [[ -d "$TEXTFILE_DIR" ]] || return 0
    {
        while [[ $# -ge 3 ]]; do
            printf '# HELP %s %s\n# TYPE %s gauge\n%s %s\n' "$1" "$3" "$1" "$1" "$2"
            shift 3
        done
    } > "$file.tmp" && mv "$file.tmp" "$file"
}

container() {
    # Tests point it at a plain container; on dkr03 it is the Swarm task.
    if [[ -n "${FORGEJO_CONTAINER:-}" ]]; then echo "$FORGEJO_CONTAINER"; return; fi
    "${DOCKER[@]}" ps -q --filter "label=com.docker.swarm.service.name=$SERVICE" | head -n1
}

newest() {
    local f
    for f in $(ls -1 "$DEST" 2>/dev/null | sort -r); do
        [[ "$f" =~ $NAME_RE ]] && { echo "$DEST/$f"; return 0; }
    done
    return 1
}

do_backup() {
    [[ -d "$DEST" && -w "$DEST" ]] || { log "$DEST is not a writable directory"; exit 5; }
    # The volume must be the LUKS one, or the plaintext lands on the root disk.
    if [[ -z "${FORGEJO_BACKUP_SKIP_MOUNT_CHECK:-}" ]]; then
        mountpoint -q /srv/forgejo || { log "/srv/forgejo is not mounted (LUKS volume locked?)"; exit 5; }
    fi
    local c; c=$(container)
    [[ -n "$c" ]] || { log "no running container for $SERVICE"; exit 1; }

    local name out tmp raw keys
    name="forgejo-$(date -u +%Y%m%d-%H%M).tar.gz"
    out="$DEST/$name"; tmp="$out.partial"
    raw="$DEST/.$name.tar.partial"; keys="$DEST/.$name.ssh.partial"
    # Nothing of this is for other users until the final chmod below.
    umask 077
    # Logs, the search index and repo archives are rebuilt by Forgejo itself.
    # The SQL dump (forgejo-db.sql) is the consistent copy of the database; the
    # raw gitea.db next to it is taken while the server writes and is not used
    # on restore.
    # Plain tar first: the host keys are appended to it, then it is compressed.
    if ! "${DOCKER[@]}" exec -u git "$c" forgejo dump --file - --type tar --quiet \
            --skip-log --skip-index --skip-repo-archives > "$raw"; then
        log "forgejo dump failed"; rm -f "$raw"; exit 1
    fi
    # The host keys are root's 0600 files inside the container.
    if ! "${DOCKER[@]}" exec -u 0 "$c" sh -c 'cd /data && tar -cf - ssh/ssh_host_*_key ssh/ssh_host_*_key.pub' > "$keys" \
            || ! tar -Af "$raw" "$keys"; then
        log "cannot add the ssh host keys"; rm -f "$raw" "$keys"; exit 1
    fi
    rm -f "$keys"
    if ! gzip -c "$raw" > "$tmp"; then
        log "compress failed"; rm -f "$raw" "$tmp"; exit 1
    fi
    rm -f "$raw"
    # A cut stream is still a file. Read it through and require the parts a
    # restore cannot do without.
    local listing
    if ! listing=$(tar -tzf "$tmp" 2>/dev/null); then
        log "$name: archive is unreadable, discarded"; rm -f "$tmp"; exit 1
    fi
    # Directory entries come without a trailing slash, so look for the files.
    local part
    for part in '^forgejo-db\.sql$' '^app\.ini$' '^repos/[^/]+/[^/]+\.git/HEAD$' \
                '^ssh/ssh_host_ed25519_key$' '^ssh/ssh_host_ed25519_key\.pub$'; do
        grep -qE -- "$part" <<<"$listing" || { log "$name: nothing matches $part in the dump, discarded"; rm -f "$tmp"; exit 1; }
    done
    # Readable by the off-site account only (forgejo-backup-serve.sh), never world.
    chmod 640 "$tmp"
    if [[ -n "${FORGEJO_BACKUP_GROUP:-}" ]]; then chgrp "$FORGEJO_BACKUP_GROUP" "$tmp"; fi
    mv "$tmp" "$out"
    local size repos
    size=$(stat -c %s "$out")
    repos=$(grep -oE '^repos/[^/]+/[^/]+\.git/HEAD$' <<<"$listing" | wc -l)
    log "$name: $size bytes, $repos repositories"

    # Keep the newest $KEEP. Names are our own fixed format, so ls is safe here.
    # shellcheck disable=SC2010
    ls -1 "$DEST" | grep -E "$NAME_RE" | sort -r | tail -n +"$((KEEP + 1))" | while read -r f; do
        rm -f -- "$DEST/$f"; log "pruned $f"
    done

    metric forgejo_backup.prom \
        forgejo_backup_last_success_timestamp_seconds "$(date +%s)" "Time of the last forgejo dump that passed the archive check." \
        forgejo_backup_size_bytes "$size" "Size of that dump." \
        forgejo_backup_repositories "$repos" "Repositories in that dump."
}

do_restore_test() {
    local dump; dump=$(newest) || { log "no dump in $DEST"; exit 1; }
    local c
    c=$(container)
    [[ -n "$c" ]] || { log "no running container for $SERVICE"; exit 1; }
    # Globals, not locals: the EXIT trap runs after this function has returned.
    image=$("${DOCKER[@]}" inspect -f '{{.Config.Image}}' "$c")
    local uid gid
    uid=$("${DOCKER[@]}" exec "$c" id -u git); gid=$("${DOCKER[@]}" exec "$c" id -g git)

    name="forgejo-restore-test"
    local started
    started=$(date +%s)
    rm -rf "$WORK"; mkdir -p "$WORK/unpack" "$WORK/data/gitea" "$WORK/data/git"
    chmod 700 "$WORK"
    # The server writes root-owned files (ssh host keys); remove them from
    # inside a container so cleanup also works where this does not run as root.
    cleanup() {
        "${DOCKER[@]}" rm -f "$name" >/dev/null 2>&1
        rm -rf "$WORK" 2>/dev/null || "${DOCKER[@]}" run --rm --network none -u 0 --entrypoint rm \
            -v "$(dirname "$WORK"):/w" "$image" -rf "/w/$(basename "$WORK")"
    }
    trap cleanup EXIT

    tar -xzf "$dump" -C "$WORK/unpack" || { log "unpack failed: $dump"; exit 1; }
    # The layout the image expects: /data/gitea (APP_DATA_PATH), conf inside it,
    # repositories under /data/git.
    (cd "$WORK/unpack/data" && cp -a . "$WORK/data/gitea/")
    rm -f "$WORK"/data/gitea/gitea.db "$WORK"/data/gitea/gitea.db-*
    mkdir -p "$WORK/data/gitea/conf"
    cp "$WORK/unpack/app.ini" "$WORK/data/gitea/conf/app.ini"
    mv "$WORK/unpack/repos" "$WORK/data/git/repositories"
    # Not in the dump; the image creates it as root and then cannot read it.
    # SSH keys of users live in the database and are written back by
    # `forgejo admin regenerate keys` on a real restore.
    install -d -m 700 "$WORK/data/git/.ssh"
    install -m 600 /dev/null "$WORK/data/git/.ssh/authorized_keys"
    # Host keys: without them the copy would make new ones and the check below
    # would prove nothing.
    [[ -f "$WORK/unpack/ssh/ssh_host_ed25519_key" ]] || { log "no ssh host keys in $(basename "$dump")"; exit 1; }
    mkdir -p "$WORK/data/ssh"
    cp -a "$WORK/unpack/ssh/." "$WORK/data/ssh/"
    chown -R "$uid:$gid" "$WORK/data"

    # No ports, no network: the copy must not answer webhooks, mirror, or be
    # mistaken for the real server.
    "${DOCKER[@]}" run -d --name "$name" --network none \
        -e USER_UID="$uid" -e USER_GID="$gid" -v "$WORK/data:/data" \
        --entrypoint sh "$image" -c 'sleep infinity' >/dev/null || { log "cannot start $image"; exit 1; }
    # sshd runs as root and wants its host keys root's and private.
    "${DOCKER[@]}" exec -u 0 "$name" sh -c 'chown -R 0:0 /data/ssh && chmod 700 /data/ssh && chmod 600 /data/ssh/*_key && chmod 644 /data/ssh/*.pub' \
        || { log "cannot fix ssh host key ownership"; exit 1; }
    "${DOCKER[@]}" exec -i -u git "$name" sqlite3 /data/gitea/gitea.db < "$WORK/unpack/forgejo-db.sql" \
        || { log "SQL import failed"; exit 1; }
    local check
    check=$("${DOCKER[@]}" exec -u git "$name" sqlite3 /data/gitea/gitea.db 'PRAGMA integrity_check;')
    [[ "$check" == ok ]] || { log "integrity_check: $check"; exit 1; }

    # Start the real server process in the copy.
    "${DOCKER[@]}" rm -f "$name" >/dev/null
    "${DOCKER[@]}" run -d --name "$name" --network none \
        -e USER_UID="$uid" -e USER_GID="$gid" -v "$WORK/data:/data" "$image" >/dev/null \
        || { log "cannot start the restored server"; exit 1; }
    local ok=""
    for _ in $(seq 1 60); do
        if "${DOCKER[@]}" exec "$name" curl -fsS http://127.0.0.1:3000/api/healthz >/dev/null 2>&1; then ok=1; break; fi
        sleep 2
    done
    [[ -n "$ok" ]] || { log "restored server never became healthy"; "${DOCKER[@]}" logs --tail 30 "$name" >&2; exit 1; }
    # The copy must answer ssh with the production host keys, not new ones.
    local served prod
    prod=$("${DOCKER[@]}" exec "$c" sh -c 'for f in /data/ssh/ssh_host_*_key.pub; do ssh-keygen -lf "$f"; done' | awk '{print $2}' | sort)
    for _ in $(seq 1 15); do
        served=$("${DOCKER[@]}" exec "$name" sh -c 'ssh-keyscan -T 3 -p 22 127.0.0.1 2>/dev/null | ssh-keygen -lf -' | awk '{print $2}' | sort)
        [[ -n "$served" ]] && break
        sleep 2
    done
    if [[ -z "$prod" || "$served" != "$prod" ]]; then
        log "restored ssh host keys differ from production:"; diff <(echo "$prod") <(echo "$served") >&2; exit 1
    fi
    # Hooks hold absolute paths of the old install; regenerate as on a real restore.
    "${DOCKER[@]}" exec -u git "$name" forgejo admin regenerate hooks >/dev/null 2>&1 \
        || { log "regenerate hooks failed"; exit 1; }

    # Every repository the database knows must be on disk and pass fsck.
    local in_db on_disk bad
    in_db=$("${DOCKER[@]}" exec -u git "$name" sqlite3 /data/gitea/gitea.db \
        "SELECT lower(u.lower_name)||'/'||lower(r.lower_name) FROM repository r JOIN \"user\" u ON u.id=r.owner_id ORDER BY 1;")
    on_disk=$(cd "$WORK/data/git/repositories" && ls -d */*.git 2>/dev/null | sed 's/\.git$//' | tr 'A-Z' 'a-z' | sort)
    if [[ "$in_db" != "$on_disk" ]]; then
        log "database and disk disagree on repositories:"; diff <(echo "$in_db") <(echo "$on_disk") >&2; exit 1
    fi
    bad=0
    local r n=0
    for r in $on_disk; do
        n=$((n + 1))
        "${DOCKER[@]}" exec -u git "$name" git -C "/data/git/repositories/$r.git" fsck --no-progress --no-dangling >/dev/null 2>&1 \
            || { log "fsck failed: $r"; bad=1; }
    done
    [[ $bad -eq 0 ]] || exit 1

    local took=$(( $(date +%s) - started ))
    log "restore test ok: $(basename "$dump"), $n repositories, ssh host keys match, ${took}s"
    metric forgejo_backup_restore_test.prom \
        forgejo_backup_restore_test_last_success_timestamp_seconds "$(date +%s)" "Time the newest dump was last restored and checked." \
        forgejo_backup_restore_test_repositories "$n" "Repositories that passed fsck in that restore." \
        forgejo_backup_restore_test_duration_seconds "$took" "How long the test restore took."
}

case "${1:-}" in
    "") do_backup ;;
    --restore-test) do_restore_test ;;
    *) log "usage: $0 [--restore-test]"; exit 5 ;;
esac
