# AGENTS.md

Guidelines for AI coding agents working in `server-health-check`.

## Project Overview

`server-health-check` is a lightweight Bash monitoring tool (`server-health-check.sh`) with an interactive installer (`install.sh`) for Ubuntu, Debian, and Proxmox hosts. It runs as `root` (via `systemd` timer or `cron`), inspects host health, prints each check result to stdout, and delivers a consolidated report via **Telegram**, **Discord**, **Webhook**, or **Email (SMTP)**.

## Repository Layout

- `server-health-check.sh` — Main executable health-check script (installed to `/usr/local/sbin/server-health-check.sh` with mode `0755`).
- `install.sh` — Interactive root installer that installs missing `apt` prerequisites, copies `server-health-check.sh`, configures a `systemd` timer (or prints `cron` setup commands), and populates `.env` (`0600`) from `.env.example` for the selected notification channel.
- `.env.example` — Template for `NOTIFY_CHANNEL` and credentials across all notification targets (`TELEGRAM_*`, `DISCORD_*`, `WEBHOOK_*`, `EMAIL_*`).
- `.gitignore` — Excludes local `.env` secret files.
- `README.md` — Interactive and manual setup, notification channel docs, scheduling (`cron` and `systemd`), update instructions, and the default threshold reference table.
- `LICENSE` — MIT License.

## Architecture & Script Conventions

When modifying `server-health-check.sh` or `install.sh`, preserve these design invariants:

1. **Error handling (`set -uo pipefail`, no `-e`)**:
   - Do **not** enable `set -e` / `errexit`. Individual hardware/network probes (`smartctl`, `mdadm`, `zpool`, external IP `curl`, etc.) can return non-zero on partial failures or unsupported hardware and must not abort the entire report.
   - Guard optional commands with `|| true` or explicit exit-status checks, and keep variables initialized so `set -u` (`nounset`) never triggers unexpectedly.
2. **Cron-safe `PATH`**:
   - Keep `export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"` near the top of both scripts so `cron` and non-login shells find `/usr/sbin` binaries (`smartctl`, `mdadm`, `zpool`, `ip`).
3. **Severity escalation & `Why:` summary**:
   - Route check outcomes through `ok_icon` (`✅`), `warn_icon` (`⚠️`), and `crit_icon` (`🔴`), which wrap `add_result`.
   - `overall_status` only escalates (`OK` -> `WARN` -> `CRITICAL`). Every `WARN` and `CRITICAL` entry is appended to `ISSUES=()` and surfaced in the `Why:` block at the top of the report.
   - Informational or skipped-feature lines (e.g., `ℹ️ No active md arrays — skipped`, `ℹ️ zpool not installed — skipped`) append directly to `RPT` rather than calling `add_result`, unless missing tooling is an actual health warning (`smartctl` missing, or `mdadm` missing while `md` arrays are active).
   - Lines that are worth printing but are not a problem use `info_icon` (`ℹ️`), which does not change the status.
   - Exit status: `0` = report sent and OK, `1` = report sent with warnings or critical results, `2` = could not run or could not send. The systemd unit sets `SuccessExitStatus=1`.
   - Wrap calls that could hang (`df`, `lsblk`, `smartctl`, `mdadm`, `zpool`) in `limit <seconds>`.
4. **Hardware & storage edge cases**:
   - On virtual machines and containers (`IS_VIRTUAL`), a disk with no SMART data is an `info_icon` line, not a warning.
   - Take a SMART failure only from the drive's own verdict (`test result: FAILED` or a `SMART Health Status:` other than `OK`). Never match a bare "failed": `smartctl` also prints it when it cannot read a drive, which is a warning.
   - When `smartctl` reports a "DELL or MegaRaid controller", find the drives with `smartctl --scan` and check each with `-d megaraid,N`.
   - Read the ATA temperature from the raw value (column 10) of attribute 194, then 190. Do not take the last number on the line.
   - Exclude virtual block devices (`/dev/zd*` ZFS zvols) and zero-size devices (`SIZE == 0`, e.g., empty card readers) from SMART enumeration.
   - Do not rely solely on `smartctl -H` (`PASSED`); preserve predictive failure checks for ATA attributes `5` (reallocated), `197` (pending), `198` (offline uncorrectable), NVMe media errors / critical warning flags, and failed SMART self-tests.
5. **Notification delivery & dependencies**:
   - Keep notification delivery self-contained using `curl` and standard core tools (`sed`, `awk`) without requiring `jq`, `python3`, or a local MTA.
   - Validate `NOTIFY_CHANNEL` and channel-specific environment variables up front before running system checks (while preserving fallback to `telegram` when `NOTIFY_CHANNEL` is unset and `TELEGRAM_BOT_TOKEN` is present).
   - Respect payload limits and protocol rules: Telegram 4,000-char cap (`--form-string`), Discord 1,900-char `content` + 4,000-char embed `description`, proper JSON escaping via `json_escape`, RFC 5322 CRLF line endings for `curl` SMTP uploads, single 15s retry on rate-limit/transient failures, and non-zero exit (`exit 1`) on delivery failure.
6. **Installer & `.env` compatibility**:
   - `install.sh` must carry all keys from `.env.example` into `.env` with `chmod 600` permissions, writing values in a format compatible with **both** Bash (`set -a; . .env; set +a`) and `systemd` (`EnvironmentFile=`).
   - Explain each step in plain words before its prompt (the `explain_*` functions), and change nothing before the first `Y`. When adding to `REQUIRED_PKGS`, add its purpose to `package_purpose`.
   - Keep the interactive prompt flow in `install.sh`:
     1. Confirm script installation (`Y` installs missing `apt` packages + script; `N` exits `0` gracefully).
     2. Confirm `systemd` scheduling (`Y` configures service + timer; `N` prints `cron` setup commands).
     3. Select notification channel (`Telegram`, `Discord`, `Webhook`, or `Email`) and prompt for its secrets.
7. **Line endings**:
   - Always save `*.sh` and `.env.example` with **LF (`\n`)** line endings, even when editing from Windows. CRLF (`\r\n`) breaks `#!/usr/bin/env bash` on Linux hosts.

## Configuration & Secrets

- **Never** hardcode tokens, webhook URLs, SMTP passwords, chat IDs, hostnames, or private IP addresses in tracked files or commit history.
- Keep `.env` listed in `.gitignore`. Any new secret or config variable must be added to `.env.example`, handled in `install.sh` if user-facing, and documented in `README.md`.

## Documentation Sync

Whenever you add a check, change warning/critical behavior, add a notification option, or modify threshold constants (`TEMP_WARN_C`, `TEMP_CRIT_C`, `DISK_WARN_PCT`, `DISK_CRIT_PCT`, `MEM_WARN_PCT`, `MEM_CRIT_PCT`, `LOAD_WARN_RATIO`, or swap percentages):

- Update `README.md` (**Checks**, **Configure Notifications**, and **Default thresholds** table).
- Update `REQUIRED_PKGS` in `install.sh`, the `apt install` command in `README.md`, and the header comment of `server-health-check.sh` if system dependencies change.

## Validation & Testing

Before finishing changes to shell scripts:

1. **Syntax check**:
   ```bash
   bash -n server-health-check.sh install.sh
   ```
2. **Static analysis** (when `shellcheck` is available):
   ```bash
   shellcheck server-health-check.sh install.sh
   ```
3. **Line-ending check** (especially after editing on Windows):
   Verify `server-health-check.sh`, `install.sh`, and `.env.example` contain no `\r` (CR) bytes.
4. **Live smoke test** (on a target Linux host as `root`):
   ```bash
   set -a; . /opt/server-health-check/.env; set +a
   /usr/local/sbin/server-health-check.sh
   ```
