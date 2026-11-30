#!/usr/bin/env bash
#
# SSH forced command on dkr03 for the off-site copy of Forgejo dumps (debian01
# pulls). The same protocol as docker-postgres-backup/pg-backup-serve.sh.
#
# debian01 logs in as a dedicated user whose authorized_keys line is
#   command="/usr/local/bin/forgejo-backup-serve.sh",restrict ssh-ed25519 AAAA... forgejo-offsite@debian01
# so whatever the client asks for, this script runs instead, and it answers to
# exactly three requests:
#
#   list         one line per dump: "<name> <bytes>"
#   get NAME     the dump's bytes on stdout
#   sum NAME     its sha256
#
# NAME must look like a forgejo-backup.sh file name (forgejo-YYYYMMDD-HHMM.tar.gz), which
# rules out paths, "..", globbing and options. Read only: nothing here can
# delete or change a dump, so a stolen debian01 key reads backups and nothing
# else -- and the pull direction means dkr03 holds no key to debian01 at all.

set -uo pipefail

SRC="${FORGEJO_BACKUP_DIR:-/srv/forgejo/backups}"
NAME_RE='^forgejo-[0-9]{8}-[0-9]{4}\.tar\.gz$'

deny() { printf 'forgejo-backup-serve: %s\n' "$*" >&2; exit 1; }

read -r verb arg extra <<<"${SSH_ORIGINAL_COMMAND:-}"
[[ -z "${extra:-}" ]] || deny "too many arguments"

case "$verb" in
    list)
        [[ -z "${arg:-}" ]] || deny "list takes no argument"
        cd "$SRC" || deny "no $SRC"
        for f in *.tar.gz; do
            [[ -f "$f" && "$f" =~ $NAME_RE ]] && printf '%s %s\n' "$f" "$(stat -c %s "$f")"
        done
        ;;
    get|sum)
        [[ "${arg:-}" =~ $NAME_RE ]] || deny "bad name"
        [[ -f "$SRC/$arg" ]] || deny "no such dump"
        if [[ "$verb" == get ]]; then exec cat -- "$SRC/$arg"; fi
        sha256sum -- "$SRC/$arg" | cut -d' ' -f1
        ;;
    *)
        deny "unknown request"
        ;;
esac
