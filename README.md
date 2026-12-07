# Server Health Check

A lightweight Bash script for Ubuntu and Proxmox hosts. It checks the server's
health and sends one summary to Telegram.

## Checks

- CPU load and memory use
- Mounted filesystem usage
- SMART health and temperature for physical disks (virtual ZFS volumes and
  zero-size devices such as empty card readers are skipped)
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

## Install

These commands require root access.

```bash
apt update
apt install -y curl iproute2 procps util-linux smartmontools mdadm cron

git clone https://github.com/wilson1442/server-health-check.git /opt/server-health-check
cd /opt/server-health-check
install -m 0755 server-health-check.sh /usr/local/sbin/server-health-check.sh
```

`smartmontools` is optional, but without it the drive checks are skipped and a
warning is reported. `mdadm` is only needed on servers with md RAID arrays; it
is reported missing only when arrays are present. ZFS pools are checked when
the `zpool` command (provided by `zfsutils-linux`) is available; otherwise that
section is skipped without changing the overall status.

## Configure Telegram

1. Message [@BotFather](https://t.me/BotFather), run `/newbot`, and save the bot
   token.
2. Add the bot to the destination chat and send a message there.
3. Open the URL below with your token and find the destination's `chat.id`:

```text
https://api.telegram.org/bot<YOUR_TOKEN>/getUpdates
```

Group and channel IDs are usually negative, such as `-1001234567890`.

4. Create `.env` from the example and fill in both values. Keep it readable by
   root only. `.env` is listed in `.gitignore`; never commit it.

```bash
cd /opt/server-health-check
cp .env.example .env
chmod 600 .env
nano .env
```

## Test it

```bash
set -a; . /opt/server-health-check/.env; set +a
/usr/local/sbin/server-health-check.sh
```

The command exits with a non-zero status if Telegram delivery fails.

## Schedule it

Open root's crontab:

```bash
crontab -e
```

Add this line to run the check every four hours. It loads the credentials
from `.env`, so the token never appears in the crontab:

```cron
0 */4 * * * set -a; . /opt/server-health-check/.env; set +a; /usr/local/sbin/server-health-check.sh >> /var/log/health-check.log 2>&1
```

### Alternative: systemd timer

systemd can read the same `.env` file directly:

`/etc/systemd/system/server-health-check.service`:

```ini
[Unit]
Description=Server health check report to Telegram
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
EnvironmentFile=/opt/server-health-check/.env
ExecStart=/usr/local/sbin/server-health-check.sh
```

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
