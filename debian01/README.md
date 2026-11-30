# debian01

OpenMediaVault 7 on 192.168.88.152: the home NAS with a single-disk ZFS pool
(`big_pool`, 3.6 TB in a USB enclosure) and Home Assistant Supervised with
Zigbee2MQTT, Matter and Mosquitto alongside it.

Two problems were solved here on 2026-09-11.

## The pool stopped needing a reboot

After a power cut the enclosure comes back, but `zfs-import-cache.service` has
already run at boot and failed — it is a one-shot, and nothing retries it. The
pool then stays missing until someone reboots the host, which is why a reboot
looked like the cure. It was not: the import simply ran again.

The fix is an import triggered by the disk appearing rather than by boot:

- `/etc/systemd/system/zfs-import-big_pool.service` — imports by `/dev/disk/by-id`
  (device names change between reconnections; by-id does not), clears a
  suspended pool, mounts datasets.
- `/etc/udev/rules.d/99-zfs-import-big_pool.rules` — starts that unit when a
  partition labelled `big_pool` appears. Keyed on the **ZFS label**, not the
  enclosure's serial, so replacing the case or the cable changes nothing.

Power-cycling the enclosure now imports the pool on its own.

## Monitoring, outbound only

This host is behind NAT on a home network; the Prometheus that watches
everything else is in another datacentre and cannot reach it. Opening a port
would mean exposing a home NAS to the internet — a worse trade than losing
resolution. So the host reports on itself, over connections it opens:

- a heartbeat to an **Uptime Kuma push monitor** while healthy. Kuma alerts when
  the pings stop, which covers what a self-check can never report: the host
  being down, the network gone, or this script broken.
- a message to **ntfy** when something is wrong, carrying the detail.

Both matter. A checker that only sends alerts is silent when all is well and
silent when it is dead, and those two silences look identical.

### What it checks

- `big_pool` imported, ONLINE, error counters, capacity. The pool is a **single
  disk with no redundancy**: ZFS detects corruption it cannot repair, and says
  so only when asked.
- S.M.A.R.T. health of both disks.
- Root filesystem usage.
- Home Assistant answering on 8123, and the container count — this host is the
  home's automation hub, and containers stopping is as much an outage as the
  NAS disappearing.
- The state of the weekly borg backup, read from `/var/log/omv-backup.log`.

### Backups are reported, not alerted on

The borg section publishes four metrics and deliberately adds nothing to the
problem list that drives Kuma and ntfy:

| metric | meaning |
|---|---|
| `borg_metrics_up` | the log was readable and parsed |
| `borg_backup_last_result` | 1 if the most recent *finished* run succeeded |
| `borg_backup_last_success_timestamp_seconds` | end of the last successful run |
| `borg_backup_last_run_timestamp_seconds` | start of the most recent run |

A stale backup stays stale for days, and this script runs every five minutes —
putting it in the problem list would mean an ntfy message every five minutes
for a week. Prometheus decides when that becomes an alert, and Alertmanager
groups and rate-limits it. See `docker-monitoring/prometheus/rules/debian01.rules.yml`,
group `debian01_backups`.

Two details the parser has to get right, both learned from the real log:

- **Match `ERROR:` and nothing looser.** Every run, successful ones included,
  logs `Save of MBR failed!` — `omv-backup` cannot derive the root device from
  LVM. A `/failed/` match would mark every backup as a failure.
- **Compare the position of the last success against the last failure**, rather
  than reading only the newest run. A run takes about six minutes and the timer
  fires every five, so a backup in progress would otherwise look like a failure
  until it finished.

Why this exists: on 2026-09-11 the last successful backup turned out to be
2026-08-09. The 09-06 run had failed — it was writing into the mountpoint
directory on the root filesystem, because the ZFS pool had not been imported —
and cron's report went to root's mail, which nobody reads. A month with no
backups, and nothing anywhere said so.

### Installation

```bash
sudo install -m 755 host-health.sh /usr/local/bin/host-health.sh
sudo install -m 644 host-health.service host-health.timer /etc/systemd/system/

sudo tee /etc/default/host-health > /dev/null <<'CONF'
KUMA_PUSH_URL=https://uptime-kuma.srvx.cc/api/push/XXXXXXXX
NTFY_URL=https://ntfy.srvx.cc/<topic>
NTFY_TOKEN=<token>
CONF
sudo chmod 600 /etc/default/host-health

sudo systemctl daemon-reload
sudo systemctl enable --now host-health.timer
sudo systemctl start host-health.service    # run once immediately
journalctl -u host-health -n 20 --no-pager
```

The Kuma push URL comes from a **Push**-type monitor created in Uptime Kuma;
set its heartbeat interval to 10 minutes so a single missed run does not alert.
The credentials file is 600 because it holds the ntfy token.

### If node_exporter is installed later

The script also writes its metrics to
`/var/lib/node_exporter/textfile/host_health.prom`, so the same checks become
scrapeable the moment `prometheus-node-exporter` is installed with
`--collector.textfile.directory`. Nothing needs to change in the script.

## Prometheus agent

The host pushes its metrics rather than being scraped — see `agent.yml` for why.
Three things cost time when setting this up, all of them ownership and none of
them obvious from the error at first glance:

**The agent runs as 65534 (nobody).** Both the WAL volume and the password file
must be readable by that uid, and neither is by default:

```bash
docker run --rm -v prom-agent_agent-data:/data alpine chown -R 65534:65534 /data
docker run --rm -v "$PWD":/w alpine sh -c 'chown 65534 /w/rw_password && chmod 400 /w/rw_password'
```

Without the first, the container dies with `lock DB directory: permission
denied`. Without the second, it starts, scrapes happily, and fails every send
with `unable to read basic auth password` — a failure that looks like an auth
problem and is not.

**Port 9099, not the conventional 9091.** Something already listens on 9091 on
this host, on all interfaces. The agent's listener is loopback-only and exists
only so the process has somewhere to report its own state.

**The password file must have no trailing newline.** `printf`, not `echo`.

### Checking it works

```bash
docker logs prom-agent | tail                      # "Done replaying WAL" and no send errors
curl -s localhost:9099/api/v1/targets | head -c 300  # the local scrape target
```

From the Prometheus side, `count({host="debian01"})` should return a couple of
thousand series, and `Debian01MetricsMissing` should be gone.

## Burgas news feed mirror

`burgas-feed.sh` + `.service` + `.timer` copy the Burgas municipality news RSS
(`https://www.burgas.bg/bg/rss/news`) into the bg-coast-news bucket as
`feeds/burgas.xml`, every 15 minutes. The site sits behind Cloudflare, which
answers the Kubernetes cluster with 403; this host's home connection gets
through, so it fetches and n8n reads the copy.

The copy is replaced only by a feed that passed validation: HTTP 200, XML,
`<rss>` root with a `<channel>` and at least one `<item>`. A Cloudflare
challenge page, an empty feed, a 403 or a cut connection keep the last good
copy, log the reason to the journal and fail the unit (exit 2 fetch, 3 invalid
feed, 4 upload, 5 config). A stale feed is harmless for n8n; a broken one is not.

**Full text.** The feed's `<description>` is only a ~400-character teaser, so
before upload the script fetches each article page once — same curl, same
agent, same home IP as the feed; no reader services, proxies or headless
browsers — takes the text of `<div id="content">` (without the date/author
block and share buttons) and puts it into `<description>` as plain text, up to
3500 characters. n8n's `Extract Article Text` already falls back to that field
when it cannot read the page itself, so nothing changes on the n8n side.

- The text is cached per guid in `/var/lib/burgas-feed` (`StateDirectory=`), so
  an article costs one GET for its whole life in the feed; files untouched for
  30 days are pruned.
- At most 20 pages per run, 1–2 s apart. In steady state that is one or two
  GETs per run — only new articles are fetched.
- A page that fails, or yields no more text than the teaser, leaves the teaser.
  A 403/429 also stops page fetches until the next run. A failing page goes to
  the back of the queue and is given up after 3 tries.
- If the rewrite itself fails, the plain feed is uploaded. `ENRICH=0` turns the
  step off.

The S3 key can only PutObject (no HEAD/GET/list). It reaches the script
through systemd `LoadCredential=`, never through the environment or argv, and
the unit runs as a `DynamicUser`.

```bash
sudo install -m 755 burgas-feed.sh /usr/local/bin/burgas-feed.sh
sudo install -m 644 burgas-feed.service burgas-feed.timer /etc/systemd/system/

sudo install -d -m 700 -o root -g root /etc/burgas-feed
sudo install -m 600 -o root -g root /dev/null /etc/burgas-feed/credentials
sudo -e /etc/burgas-feed/credentials             # two lines, see below

/usr/local/bin/burgas-feed.sh --dry-run          # fetch + validate + full text, no upload
sudo systemctl daemon-reload
sudo systemctl enable --now burgas-feed.timer
sudo systemctl start burgas-feed.service         # run once immediately
journalctl -u burgas-feed -n 20 --no-pager
```

The credentials file holds two lines:

```
AWS_ACCESS_KEY_ID=bgcn-feed-writer
AWS_SECRET_ACCESS_KEY=<secret>
```

Type the secret in the editor (`sudo -e`), not in a `tee`/heredoc in an
interactive shell — that lands in `~/.bash_history`. Or stream a prepared file
from a laptop into the already-created 600 file (the secret never touches
debian01's `/tmp` or any shell history):
`ssh debian01 'sudo tee /etc/burgas-feed/credentials > /dev/null' < credentials`.

After a successful run the unit writes
`burgas_feed_last_success_timestamp_seconds` to
`/var/lib/node_exporter/textfile/burgas_feed.prom` (skipped while that
directory does not exist); `FeedMirrorStale` alerts on its age, not on single
failed runs.

Tests (no root, no bucket): `bash debian01/burgas-feed.test.sh`, plus the real
feed with `LIVE=1`.

## Varna news feed mirror

`varna-feed.service` + `.timer` run the same `burgas-feed.sh` for
`https://varna.bg/bg/rss` into `feeds/varna.xml`, every 15 minutes. Settings
are in the unit's `Environment=`:

- `FEED_NAME=varna`: log prefix, metric `varna_feed_last_success_timestamp_seconds`,
  textfile `varna_feed.prom`.
- `EXTRACTOR=varna`: page layout for the full text; `ARTICLE_PREFIX=http://live.varna.bg/`.
- `USER_AGENT=rss-reader/1.0`.
- A 200 HTML answer containing `ANTIBOT_MARKER` is treated like a 403: the feed
  keeps its last good copy (exit 3), an article keeps its teaser and is not cached.

Same credentials file as Burgas. Install:

```bash
sudo install -m 755 burgas-feed.sh /usr/local/bin/burgas-feed.sh
sudo install -m 644 varna-feed.service varna-feed.timer /etc/systemd/system/
sudo env FEED_NAME=varna FEED_URL=https://varna.bg/bg/rss ARTICLE_PREFIX=http://live.varna.bg/ \
     EXTRACTOR=varna USER_AGENT=rss-reader/1.0 /usr/local/bin/burgas-feed.sh --dry-run
sudo systemctl daemon-reload
sudo systemctl enable --now varna-feed.timer
journalctl -u varna-feed -n 20 --no-pager
```

Alert: `FeedMirrorStale` (`docker-monitoring/prometheus/rules/feeds.rules.yml`),
last success of any feed older than an hour.

## PostgreSQL dumps off-site

`pg-offsite.sh` + `pg-offsite.{service,timer}`: once a day this host pulls the
PostgreSQL dumps that dkr01 writes to nas01 and keeps them for 30 days in
`/big_pool/pg-offsite`, encrypted with age. Why, and how the three backup
layers fit together: `docker-postgres-backup/README.md`.

- **Pull, read-only.** The ssh key here is forced into `pg-backup-serve.sh` on
  dkr01, which can only list, read and hash dumps. dkr01 has no key to this
  host, so a compromised dkr01 cannot touch these copies.
- **No plaintext at rest.** Each dump goes through `age` to the public
  recipient as it streams in; the private key is not on this host. The stream
  is hashed on the way and compared with dkr01's sha256 — a mismatch is
  discarded, not kept.
- **Metric:** `pg_backup_offsite_newest_dump_timestamp_seconds{database}` — when
  the newest copy held here was taken on dkr01. It goes stale both when the
  pull stops and when dkr01 stops dumping.

### Install

As root (`age` from Debian 12's archive):

    apt install age
    useradd --system --no-create-home --shell /usr/sbin/nologin pgoffsite
    zfs create -o compression=off big_pool/pg-offsite   # dumps are already compressed
    chown pgoffsite:pgoffsite /big_pool/pg-offsite; chmod 700 /big_pool/pg-offsite

    install -d -m 700 /etc/pg-offsite
    ssh-keygen -t ed25519 -N '' -C pg-offsite@debian01 -f /etc/pg-offsite/ssh_key
    cat /etc/pg-offsite/ssh_key.pub          # -> authorized_keys on dkr01
    # pin dkr01's host key, after checking its fingerprint out of band:
    ssh-keyscan -t ed25519 10.164.1.105 > /etc/pg-offsite/known_hosts
    ssh-keygen -lf /etc/pg-offsite/known_hosts
    chmod 600 /etc/pg-offsite/*

    install -m 755 pg-offsite.sh /usr/local/bin/
    install -m 644 pg-offsite.service pg-offsite.timer /etc/systemd/system/
    systemctl daemon-reload
    systemctl start pg-offsite.service && journalctl -u pg-offsite -n 30   # first pull: ~2.3 GB
    systemctl enable --now pg-offsite.timer

## Forgejo dumps off-site

`forgejo-offsite.sh` + `forgejo-offsite.{service,timer}`: once a day this host
pulls the Forgejo dumps that dkr03 keeps on its encrypted volume and holds them
for 30 days in `/big_pool/forgejo-offsite`, encrypted with age. The same design
as the PostgreSQL copy above (pull, read-only forced command, age on arrival,
sha256 compared); the backup layers: `docker-forgejo/README.md`.

- **Metric:** `forgejo_backup_offsite_newest_dump_timestamp_seconds` — when the
  newest copy held here was taken on dkr03.

### Install

As root (`age` is already installed for pg-offsite):

    useradd --system --no-create-home --shell /usr/sbin/nologin forgejooffsite
    zfs create -o compression=off big_pool/forgejo-offsite   # dumps are gzip already
    chown forgejooffsite:forgejooffsite /big_pool/forgejo-offsite; chmod 700 /big_pool/forgejo-offsite

    install -d -m 700 /etc/forgejo-offsite
    ssh-keygen -t ed25519 -N '' -C forgejo-offsite@debian01 -f /etc/forgejo-offsite/ssh_key
    cat /etc/forgejo-offsite/ssh_key.pub     # -> authorized_keys of forgejooffsite on dkr03
    ssh-keyscan -t ed25519 10.164.1.107 > /etc/forgejo-offsite/known_hosts
    ssh-keygen -lf /etc/forgejo-offsite/known_hosts   # compare with dkr03's own fingerprint
    chmod 600 /etc/forgejo-offsite/*

    install -m 755 forgejo-offsite.sh /usr/local/bin/
    install -m 644 forgejo-offsite.service forgejo-offsite.timer /etc/systemd/system/
    systemctl daemon-reload
    systemctl start forgejo-offsite.service && journalctl -u forgejo-offsite -n 30
    systemctl enable --now forgejo-offsite.timer

Test without root: `docker-postgres-backup/pg-backup.test.sh` covers this script
with a stand-in for ssh.
