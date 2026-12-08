# AGENTS.md

Guidelines for AI coding agents working in `server-health-check`.

## Project Overview

`server-health-check` is a single-file Bash monitoring script (`server-health-check.sh`) for Ubuntu, Debian, and Proxmox hosts. It runs as `root` (typically from `cron` or a `systemd` timer), inspects host health, prints each check result to stdout, and sends one consolidated report to Telegram via the Bot API.

## Repository Layout

- `server-health-check.sh` — Main executable Bash script (installed to `/usr/local/sbin/server-health-check.sh` with mode `0755`).
- `.env.example` — Template for required Telegram credentials (`TELEGRAM_BOT_TOKEN`, `TELEGRAM_CHAT_ID`).
- `.gitignore` — Excludes local `.env` secret files.
- `README.md` — End-user setup, scheduling (`cron` and `systemd`), update instructions, and the default threshold reference table.
- `LICENSE` — MIT License.

## Architecture & Script Conventions

When modifying `server-health-check.sh`, preserve these design invariants:

1. **Error handling (`set -uo pipefail`, no `-e`)**:
   - Do **not** enable `set -e` / `errexit`. Individual probes (`smartctl`, `mdadm`, `zpool`, external IP `curl`, etc.) can legitimately return non-zero on partial failures or unsupported hardware and must not abort the entire report.
   - Guard optional commands with `|| true` or explicit exit-status checks, and keep variables initialized so `set -u` (`nounset`) never triggers unexpectedly.
2. **Cron-safe `PATH`**:
   - Keep the explicit `export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"` near the top of the script so `cron` finds `/usr/sbin` binaries (`smartctl`, `mdadm`, `zpool`, `ip`).
3. **Severity escalation & `Why:` summary**:
   - Route check outcomes through `ok_icon` (`✅`), `warn_icon` (`⚠️`), and `crit_icon` (`🔴`), which wrap `add_result`.
   - `overall_status` only escalates (`OK` -> `WARN` -> `CRITICAL`). Every `WARN` and `CRITICAL` entry is automatically added to `ISSUES=()` and surfaced in the `Why:` block at the top of the Telegram message.
   - Informational or skipped-feature lines (e.g., `ℹ️ No active md arrays — skipped`, `ℹ️ zpool not installed — skipped`) should append directly to `RPT` rather than calling `add_result`, unless missing tooling is an actual health warning (such as `smartctl` missing, or `mdadm` missing while `md` arrays are active).
4. **Hardware & storage edge cases**:
   - Exclude virtual block devices (`/dev/zd*` ZFS zvols) and zero-size devices (`SIZE == 0`, e.g., empty card readers) from SMART enumeration.
   - Do not rely solely on `smartctl -H` (`PASSED`); preserve predictive failure checks for ATA attributes `5` (reallocated), `197` (pending), `198` (offline uncorrectable), NVMe media errors / critical warning flags, and failed SMART self-tests.
5. **Telegram delivery safety**:
   - Send plain text using `curl --form-string` (do not switch to Markdown/HTML `parse_mode` unless all dynamic device, OS, and error strings are strictly escaped).
   - Keep the 4,000-character truncation guard so payloads never exceed Telegram's 4,096-character limit.
   - Exit non-zero (`exit 1`) if Telegram delivery fails after the rate-limit retry so `cron` / `systemd` logs capture delivery failures.
6. **Line endings**:
   - Always save `server-health-check.sh` (and `.env.example`) with **LF (`\n`)** line endings, even when editing from Windows. CRLF (`\r\n`) breaks `#!/usr/bin/env bash` on Linux hosts.

## Configuration & Secrets

- Required environment variables: `TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID` (enforced via `${VAR:?...}` parameter expansion).
- **Never** hardcode tokens, chat IDs, hostnames, or private IP addresses in `server-health-check.sh`, `README.md`, or commit history.
- Keep `.env` listed in `.gitignore`; document any new environment variables in both `.env.example` and `README.md`.

## Documentation Sync

Whenever you add a check, change warning/critical behavior, or modify threshold constants (`TEMP_WARN_C`, `TEMP_CRIT_C`, `DISK_WARN_PCT`, `DISK_CRIT_PCT`, `MEM_WARN_PCT`, `MEM_CRIT_PCT`, `LOAD_WARN_RATIO`, or swap percentages):

- Update the **Checks** list and **Default thresholds** table in `README.md` to match.
- Update the `apt install` package list in both `README.md` and the header comment of `server-health-check.sh` if system dependencies change.

## Validation & Testing

Before finishing changes to `server-health-check.sh`:

1. **Syntax check**:
   ```bash
   bash -n server-health-check.sh
   ```
2. **Static analysis** (when `shellcheck` is available):
   ```bash
   shellcheck server-health-check.sh
   ```
3. **Line-ending check** (especially after editing on Windows):
   Verify `server-health-check.sh` contains no `\r` (CR) characters.
4. **Live smoke test** (on a target Linux host as `root`):
   ```bash
   set -a; . /opt/server-health-check/.env; set +a
   /usr/local/sbin/server-health-check.sh
   ```
