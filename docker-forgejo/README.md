# Forgejo

Private git on dkr03 (`docker-compose.yml`, `make deploy`). Data is the LUKS
volume `/srv/forgejo`, unlocked at boot by Clevis against Tang on debian01;
without it mounted the service does not start.

## Backups

| Layer | Where | When | Catches | Kept |
|---|---|---|---|---|
| `forgejo-backup.sh` — `forgejo dump` streamed out of the container, SSH host keys appended under `ssh/`, archive read through and checked for the database, `app.ini`, repositories and the host keys | dkr03, `/srv/forgejo/backups` (same encrypted volume) | daily 01:40 UTC | a deleted repository, a bad upgrade, yesterday's state | 7 |
| `forgejo-backup.sh --restore-test` — the newest dump goes into a throwaway Forgejo of the same image with no network; SQL import, `integrity_check`, server healthy, the copy's sshd serves the same host keys as production, every repository in the database present on disk and passing `git fsck` | dkr03 | Sundays 02:20 UTC | a dump that is a valid archive but does not come back | — |
| `debian01/forgejo-offsite.sh` — pull every dump to debian01, encrypted with age | debian01 (home), `/big_pool/forgejo-offsite` | daily 07:45 Sofia | losing dkr03, its disk, or the Hetzner site | 30 days |

Proxmox Backup also takes the dkr03 disk, but that is LUKS ciphertext: it needs
Tang or the passphrase, and has never been restored. Do not count on it.

What a dump leaves out on purpose: logs, the search index and repository
archives (Forgejo rebuilds them). `forgejo dump` itself also leaves out the SSH
host keys (`/data/ssh`); the script adds them, because clients pin them (ArgoCD
`known_hosts`, Jenkins) and a server with new keys is refused by all of them. It contains `app.ini` with the server's secret
keys, so a dump is as sensitive as those keys: local copies are 0640
`root:forgejooffsite` on the encrypted volume, off-site copies are age-encrypted.

Alerts: `docker-monitoring/prometheus/rules/backup.rules.yml`, group
`forgejo_backups` (stale dump, missing metric, fewer repositories than the day
before, restore test older than 8 days, off-site copy older than 30 h). Forgejo
itself is scraped as job `forgejo`; down raises `ServiceDown`.

## Restoring

Into the running dkr03, from the newest local dump (as root):

    docker service scale forgejo_forgejo=0
    mv /srv/forgejo/data /srv/forgejo/data.broken     # keep until the restore is checked
    W=$(mktemp -d /srv/forgejo/restore.XXXX); tar -xzf /srv/forgejo/backups/forgejo-YYYYMMDD-HHMM.tar.gz -C "$W"
    mkdir -p /srv/forgejo/data/gitea/conf /srv/forgejo/data/git
    cp -a "$W"/data/. /srv/forgejo/data/gitea/; rm -f /srv/forgejo/data/gitea/gitea.db*
    cp "$W"/app.ini /srv/forgejo/data/gitea/conf/app.ini
    mv "$W"/repos /srv/forgejo/data/git/repositories
    docker run --rm -i -u 1000:1000 -v /srv/forgejo/data:/data --entrypoint sqlite3 \
        codeberg.org/forgejo/forgejo:$FORGEJO_TAG /data/gitea/gitea.db < "$W"/forgejo-db.sql
    # not in the dump; if the image creates it, it is root's and Forgejo dies on start
    install -d -m 700 /srv/forgejo/data/git/.ssh; install -m 600 /dev/null /srv/forgejo/data/git/.ssh/authorized_keys
    chown -R 1000:1000 /srv/forgejo/data
    # host keys back before the first start, or the image makes new ones (root's, private)
    install -d -m 700 /srv/forgejo/data/ssh; cp -a "$W"/ssh/. /srv/forgejo/data/ssh/
    chown -R 0:0 /srv/forgejo/data/ssh; chmod 600 /srv/forgejo/data/ssh/*_key; rm -rf "$W"
    docker service scale forgejo_forgejo=1
    # must match the fingerprints pinned in ArgoCD known_hosts; if not, stop here
    ssh-keyscan -p 2222 127.0.0.1 2>/dev/null | ssh-keygen -lf -
    C=$(docker ps -q --filter label=com.docker.swarm.service.name=forgejo_forgejo)
    docker exec -u git "$C" forgejo admin regenerate hooks
    docker exec -u git "$C" forgejo admin regenerate keys

Dumps made before 02.12.2026 have no `ssh/`: restoring one gives new host keys,
and every client's `known_hosts` has to be updated by hand.

The raw `gitea.db` in the dump is copied while the server writes; the SQL dump
next to it is the consistent one, so the database is rebuilt from that.

From debian01, when dkr03 is gone: the copies are age-encrypted to the same
recipient as the SOPS files in argocd-apps and this repository; decrypt with
that private key, then restore as above on a new host:

    scp debian01:/big_pool/forgejo-offsite/forgejo-YYYYMMDD-HHMM.tar.gz.age .
    age -d -i .age/age.key forgejo-YYYYMMDD-HHMM.tar.gz.age > forgejo-YYYYMMDD-HHMM.tar.gz

## Install (dkr03)

As root. Check the clock zone first: the cron times assume UTC (`timedatectl`).

    install -m 755 forgejo-backup.sh forgejo-backup-serve.sh /usr/local/bin/
    install -m 644 forgejo-backup.cron /etc/cron.d/forgejo-backup

    # read-only account for the off-site pull
    useradd --system --create-home --shell /bin/bash forgejooffsite
    install -d -m 750 -o root -g forgejooffsite /srv/forgejo/backups
    install -d -m 700 -o forgejooffsite -g forgejooffsite ~forgejooffsite/.ssh
    # one line, the public key generated on debian01 (see debian01/README.md):
    echo 'command="/usr/local/bin/forgejo-backup-serve.sh",restrict ssh-ed25519 AAAA... forgejo-offsite@debian01' \
        > ~forgejooffsite/.ssh/authorized_keys
    chown forgejooffsite: ~forgejooffsite/.ssh/authorized_keys; chmod 600 ~forgejooffsite/.ssh/authorized_keys

    # first runs by hand, read the output
    FORGEJO_BACKUP_GROUP=forgejooffsite /usr/local/bin/forgejo-backup.sh
    /usr/local/bin/forgejo-backup.sh --restore-test
    cat /var/lib/node_exporter/textfile/forgejo_backup*.prom

`forgejooffsite` must be able to reach the dumps: `/srv/forgejo` needs `o+x`
(traverse only) or the group on the path.
