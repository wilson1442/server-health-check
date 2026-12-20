# Server Health Check

A lightweight Bash script for Ubuntu and Proxmox hosts. It checks the server's
health and sends one summary report via **Telegram**, **Discord**, **Webhook**,
or **Email (SMTP)**.

## Checks

- CPU load and memory use
- Disk space on every mounted filesystem, including network mounts. Memory-backed
  filesystems, read-only images, and Docker container layers are left out. ZFS
  datasets are listed only when they are filling up, because the pool check
  covers their space
- SMART health and temperature for physical disks, including SAS drives (virtual
  ZFS volumes and zero-size devices such as empty card readers are skipped). On a
  virtual machine or container, a disk with no SMART data is noted without a
  warning, because the host checks the real drive
- Physical drives behind a MegaRAID or Dell PERC hardware RAID controller, listed
  as `RAID drive 0`, `RAID drive 1`, and so on. The state of the array itself,
  such as degraded or rebuilding, is not checked. Use the controller's own tool
  for that (`storcli` or `perccli`)
- Drive failure warning signs the overall SMART result can miss: reallocated,
  pending and offline-uncorrectable sectors (ATA attributes 5, 197 and 198), a
  failed most-recent self-test, and NVMe media errors or critical warnings
- Linux software RAID (`mdadm`), only when md arrays exist
- ZFS pool health, capacity, scans/resilvers, and data errors
- Default route, local addresses, DNS, and external IP
- Swap use and last boot time

Each result is marked OK, warning, or critical. The final status reflects the
most severe result in the report. Warning and critical reports list the reasons
at the top so the problem is immediately visible.

## Quick Install (Interactive)

Clone the repository as `root` (or run the installer with `sudo`) and launch
`install.sh`:

```bash
git clone https://github.com/wilson1442/server-health-check.git /opt/server-health-check
cd /opt/server-health-check
chmod +x install.sh
sudo ./install.sh
```

The interactive installer explains each step before it asks. Nothing is changed
until you answer `Y` to the first question:

1. **Installing the script** (`Install the health check? (Y/N)`) — lists the
   missing `apt` packages, what each is for, and any others `apt` will add with
   them. `Y` installs them and copies `server-health-check.sh` to
   `/usr/local/sbin/server-health-check.sh`. `N` exits without changes.
2. **Scheduling** (`Schedule it with systemd? (Y/N)`) —
   creates and enables a `systemd` service + timer with your chosen schedule on
   `Y`, or prints ready-to-paste `cron` setup commands on `N`.
3. **Notification location** (`Telegram` / `Discord` / `Webhook` / `Email`) —
   copies `.env.example` to `.env` (`chmod 600`) and populates the credentials
   for your selected channel.

It finishes by listing where the script, settings, and schedule are. Set
`NO_COLOR=1` to turn off bold headings.

## Manual Install

These commands require root access.

```bash
apt update
apt install -y curl iproute2 procps util-linux smartmontools mdadm cron

git clone https://github.com/wilson1442/server-health-check.git /opt/server-health-check
cd /opt/server-health-check
install -m 0755 server-health-check.sh /usr/local/sbin/server-health-check.sh
cp .env.example .env
chmod 600 .env
nano .env
```

`smartmontools` is optional, but without it the drive checks are skipped and a
warning is reported. `mdadm` is only needed on servers with md RAID arrays; it
is reported missing only when arrays are present. ZFS pools are checked when
the `zpool` command (provided by `zfsutils-linux`) is available; otherwise that
section is skipped without changing the overall status.

## Configure Notifications (`.env`)

Set `NOTIFY_CHANNEL` in `.env` to `telegram`, `discord`, `webhook`, or `email`
(comma-separated combinations such as `telegram,discord` are also supported).
Keep `.env` readable by `root` only (`chmod 600 .env`); `.env` is listed in
`.gitignore` and must never be committed.

### Telegram (`NOTIFY_CHANNEL=telegram`)

1. Message [@BotFather](https://t.me/BotFather), run `/newbot`, and save
   `TELEGRAM_BOT_TOKEN`.
2. Add the bot to the destination chat and send a message there.
3. Open `https://api.telegram.org/bot<YOUR_TOKEN>/getUpdates` to find the
   destination's `chat.id` (`TELEGRAM_CHAT_ID`; group and channel IDs are
   usually negative, such as `-1001234567890`).

### Discord (`NOTIFY_CHANNEL=discord`)

1. In Discord, open **Channel Settings → Integrations → Webhooks → New Webhook**.
2. Copy the webhook URL into `DISCORD_WEBHOOK_URL`.

### Generic Webhook (`NOTIFY_CHANNEL=webhook`)

1. Set `WEBHOOK_URL` to your HTTP(S) endpoint. The script sends a JSON `POST`
   with `{"host", "status", "severity", "text"}` (compatible with Slack/Mattermost
   incoming webhooks as well as custom automation endpoints).
2. Optionally set `WEBHOOK_AUTH_HEADER` (for example `Bearer your-secret-token`)
   to send an `Authorization` header.

### Email via SMTP (`NOTIFY_CHANNEL=email`)

Uses `curl`'s built-in SMTP client (no local MTA required):

- `EMAIL_SMTP_URL` — e.g. `smtps://smtp.gmail.com:465` or `smtp://smtp.example.com:587`
- `EMAIL_USER` / `EMAIL_PASSWORD` — SMTP username and password / app password
  (leave blank for unauthenticated LAN relays)
- `EMAIL_FROM` — sender email address
- `EMAIL_TO` — recipient email address (comma-separated for multiple recipients)

## Test it

```bash
set -a; . /opt/server-health-check/.env; set +a
/usr/local/sbin/server-health-check.sh
```

| Exit status | Meaning |
|---|---|
| 0 | The report was sent and everything is OK |
| 1 | The report was sent and has warnings or critical results |
| 2 | It could not run, or a report could not be sent |

Commands that could hang, such as reading a dead network mount or a failing
drive, have time limits. The report says when one was cut short.

## Schedule it Manually

### Cron

Open root's crontab:

```bash
crontab -e
```

Add this line to run the check every four hours. It loads the credentials
from `.env`, so secrets never appear in the crontab:

```cron
0 */4 * * * set -a; . /opt/server-health-check/.env; set +a; /usr/local/sbin/server-health-check.sh >> /var/log/health-check.log 2>&1
```

### systemd timer

`systemd` can read the same `.env` file directly:

`/etc/systemd/system/server-health-check.service`:

```ini
[Unit]
Description=Server health check report
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
EnvironmentFile=/opt/server-health-check/.env
ExecStart=/usr/local/sbin/server-health-check.sh
SuccessExitStatus=1
```

`SuccessExitStatus=1` stops systemd from marking a run as failed when the report
was sent but has warnings in it.

`/etc/systemd/system/server-health-check.timer` (every 3 days at 08:00):

```ini
[Unit]
Description=Run server health check every 3 days

[Timer]
OnCalendar=*-*-01/3 08:00:00
Persistent=true
RandomizedDelaySec=5min

[Install]
WantedBy=timers.target
```

```bash
systemctl daemon-reload
systemctl enable --now server-health-check.timer
```

## Update

Pull the latest version from the cloned repository, then reinstall the script:

```bash
cd /opt/server-health-check
git pull --ff-only origin main
install -m 0755 server-health-check.sh /usr/local/sbin/server-health-check.sh
```

## Default thresholds

| Check | Warning | Critical |
|---|---:|---:|
| Disk temperature | 55°C | 70°C |
| Reallocated sectors (ATA 5) | Above 0 | — |
| Pending / uncorrectable sectors (ATA 197/198) | — | Above 0 |
| Last SMART self-test | — | Failed |
| NVMe media errors / critical warning | — | Above 0 / any flag |
| Filesystem usage | 80% | 95% |
| ZFS pool usage | 80% | 95% |
| Memory usage | 80% | 90% |
| Load per CPU core | Above 4.0 | — |
| Swap usage | 30% | 80% |

Edit the threshold variables near the top of `server-health-check.sh` to change
these values.

## License

[MIT](LICENSE)
