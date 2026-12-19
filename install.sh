#!/usr/bin/env bash
###############################################################################
# install.sh
# Interactive installer for server-health-check.sh:
#   1. Prompts to install prerequisites and /usr/local/sbin/server-health-check.sh
#   2. Prompts to schedule via systemd timer (or displays cron setup commands)
#   3. Prompts for notification channel (Telegram / Discord / Webhook / Email)
#      and populates .env (mode 0600) from .env.example
###############################################################################

set -uo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_SCRIPT="${REPO_DIR}/server-health-check.sh"
INSTALL_BIN="/usr/local/sbin/server-health-check.sh"
ENV_EXAMPLE="${REPO_DIR}/.env.example"
ENV_FILE="${REPO_DIR}/.env"
SYSTEMD_SERVICE="/etc/systemd/system/server-health-check.service"
SYSTEMD_TIMER="/etc/systemd/system/server-health-check.timer"

REQUIRED_PKGS=(
    curl
    iproute2
    procps
    util-linux
    smartmontools
    mdadm
    cron
)

# --- Prompt Helpers ----------------------------------------------------------
ask_yes_no() {
    local prompt="$1"
    local reply
    while true; do
        read -r -p "${prompt} " reply || { printf '\nAborted.\n' >&2; exit 1; }
        case "${reply,,}" in
            y|yes) return 0 ;;
            n|no)  return 1 ;;
            *)     printf 'Please answer Y or N.\n' ;;
        esac
    done
}

prompt_required() {
    local prompt="$1"
    local val=""
    while [[ -z "$val" ]]; do
        read -r -p "${prompt}: " val || { printf '\nAborted.\n' >&2; exit 1; }
        if [[ -z "$val" ]]; then
            printf 'This value is required.\n' >&2
        fi
    done
    printf '%s' "$val"
}

prompt_optional() {
    local prompt="$1"
    local val=""
    read -r -p "${prompt}: " val || { printf '\nAborted.\n' >&2; exit 1; }
    printf '%s' "$val"
}

prompt_secret() {
    local prompt="$1"
    local required="${2:-1}"
    local val=""
    while true; do
        read -r -s -p "${prompt}: " val || { printf '\nAborted.\n' >&2; exit 1; }
        printf '\n' >&2
        if [[ "$required" == "1" && -z "$val" ]]; then
            printf 'This value is required.\n' >&2
        else
            break
        fi
    done
    printf '%s' "$val"
}

# --- .env Helpers ------------------------------------------------------------
format_env_value() {
    local val="$1"
    local escaped
    if [[ -z "$val" ]]; then
        printf ''
    elif [[ "$val" =~ ^[A-Za-z0-9_./:@%+=-]+$ ]]; then
        printf '%s' "$val"
    elif [[ "$val" != *"'"* && "$val" != *"\\"* ]]; then
        printf "'%s'" "$val"
    else
        escaped=$(printf '%s' "$val" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\$/\\$/g' -e 's/`/\\`/g')
        printf '"%s"' "$escaped"
    fi
}

prepare_env_file() {
    if [[ ! -f "$ENV_EXAMPLE" ]]; then
        printf 'Error: Missing %s.\n' "$ENV_EXAMPLE" >&2
        exit 1
    fi

    umask 077
    if [[ ! -f "$ENV_FILE" ]]; then
        cp "$ENV_EXAMPLE" "$ENV_FILE"
        chmod 600 "$ENV_FILE"
        printf 'Created %s from .env.example (permissions 0600).\n' "$ENV_FILE"
    else
        chmod 600 "$ENV_FILE"
        # Carry over any new keys added to .env.example without overwriting existing values
        while IFS= read -r line; do
            if [[ "$line" =~ ^([A-Z0-9_]+)= ]]; then
                local key="${BASH_REMATCH[1]}"
                if ! grep -q "^${key}=" "$ENV_FILE"; then
                    printf '%s\n' "$line" >> "$ENV_FILE"
                fi
            fi
        done < "$ENV_EXAMPLE"
        printf 'Using existing %s (permissions 0600).\n' "$ENV_FILE"
    fi
}

set_env_var() {
    local key="$1"
    local raw_val="$2"
    local formatted tmp_file

    formatted="$(format_env_value "$raw_val")"
    tmp_file="$(mktemp "${ENV_FILE}.tmp.XXXXXX")"
    chmod 600 "$tmp_file"

    TARGET_KEY="$key" TARGET_LINE="${key}=${formatted}" awk '
        BEGIN {
            k = ENVIRON["TARGET_KEY"]
            line = ENVIRON["TARGET_LINE"]
            updated = 0
        }
        index($0, k "=") == 1 {
            if (!updated) {
                print line
                updated = 1
            }
            next
        }
        { print }
        END {
            if (!updated) {
                print line
            }
        }
    ' "$ENV_FILE" > "$tmp_file"

    mv "$tmp_file" "$ENV_FILE"
    chmod 600 "$ENV_FILE"
}

# --- Package & Script Installation -------------------------------------------
install_packages_and_script() {
    if (( EUID != 0 )); then
        printf 'Error: Root privileges are required to install packages and files.\n' >&2
        printf 'Please re-run with sudo: sudo %s\n' "$0" >&2
        exit 1
    fi

    if [[ ! -f "$SRC_SCRIPT" ]]; then
        printf 'Error: Cannot find %s.\n' "$SRC_SCRIPT" >&2
        exit 1
    fi

    if command -v apt-get &>/dev/null; then
        local -a missing_pkgs=()
        local pkg
        for pkg in "${REQUIRED_PKGS[@]}"; do
            if ! dpkg -s "$pkg" &>/dev/null; then
                missing_pkgs+=("$pkg")
            fi
        done

        if (( ${#missing_pkgs[@]} > 0 )); then
            printf 'Installing missing prerequisite packages: %s\n' "${missing_pkgs[*]}"
            if ! apt-get update || ! DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing_pkgs[@]}"; then
                printf 'Error: Failed to install prerequisite apt packages.\n' >&2
                exit 1
            fi
        else
            printf 'All prerequisite apt packages are already installed.\n'
        fi
    else
        printf 'Warning: apt-get not found; skipping automatic package check.\n' >&2
    fi

    if ! install -m 0755 "$SRC_SCRIPT" "$INSTALL_BIN"; then
        printf 'Error: Failed to install %s.\n' "$INSTALL_BIN" >&2
        exit 1
    fi

    printf 'Installed %s -> %s\n\n' "$SRC_SCRIPT" "$INSTALL_BIN"
}

# --- Scheduling Helpers ------------------------------------------------------
select_systemd_schedule() {
    local choice custom_cal
    printf '\nSelect a systemd timer schedule:\n'
    printf '  1) Every 4 hours\n'
    printf '  2) Daily at 08:00\n'
    printf '  3) Every 3 days at 08:00\n'
    printf '  4) Custom systemd OnCalendar expression\n'

    while true; do
        read -r -p 'Schedule choice [1-4] (default: 1): ' choice || { printf '\nAborted.\n' >&2; exit 1; }
        choice="${choice:-1}"
        case "$choice" in
            1)
                ON_CALENDAR="*-*-* 00/4:00:00"
                TIMER_DESC="Run server health check every 4 hours"
                return 0
                ;;
            2)
                ON_CALENDAR="*-*-* 08:00:00"
                TIMER_DESC="Run server health check daily at 08:00"
                return 0
                ;;
            3)
                ON_CALENDAR="*-*-01/3 08:00:00"
                TIMER_DESC="Run server health check every 3 days"
                return 0
                ;;
            4)
                custom_cal="$(prompt_required 'Enter systemd OnCalendar expression (e.g. *-*-* 06:00:00)')"
                if command -v systemd-analyze &>/dev/null; then
                    if ! systemd-analyze calendar "$custom_cal" &>/dev/null; then
                        printf 'Invalid OnCalendar expression "%s". Please try again.\n' "$custom_cal" >&2
                        continue
                    fi
                fi
                ON_CALENDAR="$custom_cal"
                TIMER_DESC="Run server health check (${custom_cal})"
                return 0
                ;;
            *)
                printf 'Please choose 1, 2, 3, or 4.\n'
                ;;
        esac
    done
}

install_systemd_units() {
    if ! command -v systemctl &>/dev/null; then
        printf 'Error: systemctl is not available on this host.\n' >&2
        exit 1
    fi

    cat > "$SYSTEMD_SERVICE" <<EOF
[Unit]
Description=Server health check report
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
EnvironmentFile=${ENV_FILE}
ExecStart=${INSTALL_BIN}
# 1 means the report was sent and has warnings in it, which is not a failed run.
SuccessExitStatus=1
EOF

    cat > "$SYSTEMD_TIMER" <<EOF
[Unit]
Description=${TIMER_DESC}

[Timer]
OnCalendar=${ON_CALENDAR}
Persistent=true
RandomizedDelaySec=5min

[Install]
WantedBy=timers.target
EOF

    chmod 0644 "$SYSTEMD_SERVICE" "$SYSTEMD_TIMER"

    if ! systemctl daemon-reload || ! systemctl enable --now server-health-check.timer; then
        printf 'Error: Failed to enable server-health-check.timer.\n' >&2
        exit 1
    fi

    printf '\nEnabled and started systemd timer (%s):\n' "$ON_CALENDAR"
    printf '  Service: %s\n' "$SYSTEMD_SERVICE"
    printf '  Timer:   %s\n' "$SYSTEMD_TIMER"
}

print_cron_instructions() {
    printf '\nTo schedule with cron instead, open root'\''s crontab:\n'
    printf '  crontab -e\n\n'
    printf 'Add the following line (runs every 4 hours):\n'
    printf '  0 */4 * * * set -a; . %s; set +a; %s >> /var/log/health-check.log 2>&1\n\n' "$ENV_FILE" "$INSTALL_BIN"
}

# --- Notification Configuration ----------------------------------------------
configure_notifications() {
    local choice channel
    printf 'Select notification location:\n'
    printf '  1) Telegram\n'
    printf '  2) Discord\n'
    printf '  3) Webhook\n'
    printf '  4) Email\n'

    while true; do
        read -r -p 'Choice [1-4 or Telegram/Discord/Webhook/Email]: ' choice || { printf '\nAborted.\n' >&2; exit 1; }
        case "${choice,,}" in
            1|telegram) channel="telegram"; break ;;
            2|discord)  channel="discord";  break ;;
            3|webhook)  channel="webhook";  break ;;
            4|email)    channel="email";    break ;;
            *)          printf 'Please enter 1-4 or Telegram, Discord, Webhook, or Email.\n' ;;
        esac
    done

    printf '\n'
    prepare_env_file
    set_env_var "NOTIFY_CHANNEL" "$channel"

    case "$channel" in
        telegram)
            local bot_token chat_id
            bot_token="$(prompt_secret 'Enter TELEGRAM_BOT_TOKEN' 1)"
            chat_id="$(prompt_required 'Enter TELEGRAM_CHAT_ID (e.g. -1001234567890)')"
            set_env_var "TELEGRAM_BOT_TOKEN" "$bot_token"
            set_env_var "TELEGRAM_CHAT_ID" "$chat_id"
            ;;
        discord)
            local discord_url
            discord_url="$(prompt_required 'Enter DISCORD_WEBHOOK_URL')"
            set_env_var "DISCORD_WEBHOOK_URL" "$discord_url"
            ;;
        webhook)
            local webhook_url webhook_auth
            webhook_url="$(prompt_required 'Enter WEBHOOK_URL')"
            webhook_auth="$(prompt_optional 'Enter optional WEBHOOK_AUTH_HEADER (e.g. Bearer <token>, press Enter to skip)')"
            set_env_var "WEBHOOK_URL" "$webhook_url"
            set_env_var "WEBHOOK_AUTH_HEADER" "$webhook_auth"
            ;;
        email)
            local smtp_url email_user email_pass email_from email_to
            smtp_url="$(prompt_required 'Enter EMAIL_SMTP_URL (e.g. smtps://smtp.gmail.com:465 or smtp://smtp.example.com:587)')"
            email_from="$(prompt_required 'Enter EMAIL_FROM (sender address)')"
            email_to="$(prompt_required 'Enter EMAIL_TO (recipient address, comma-separated allowed)')"
            email_user="$(prompt_optional 'Enter EMAIL_USER (SMTP username, press Enter if unauthenticated)')"
            email_pass=""
            if [[ -n "$email_user" ]]; then
                email_pass="$(prompt_secret 'Enter EMAIL_PASSWORD (SMTP password / app password)' 1)"
            fi
            set_env_var "EMAIL_SMTP_URL" "$smtp_url"
            set_env_var "EMAIL_USER" "$email_user"
            set_env_var "EMAIL_PASSWORD" "$email_pass"
            set_env_var "EMAIL_FROM" "$email_from"
            set_env_var "EMAIL_TO" "$email_to"
            ;;
    esac

    printf '\nSaved %s configuration to %s.\n' "$channel" "$ENV_FILE"
}

# --- Main Flow ---------------------------------------------------------------
if ! ask_yes_no "Would you like to install the script? (Y/N)"; then
    printf 'Installation cancelled.\n'
    exit 0
fi

install_packages_and_script

USE_SYSTEMD=0
ON_CALENDAR=""
TIMER_DESC=""

if ask_yes_no "Would you like to schedule this with systemd? (Y/N)"; then
    USE_SYSTEMD=1
    select_systemd_schedule
    printf '\n'
else
    print_cron_instructions
fi

configure_notifications

if (( USE_SYSTEMD == 1 )); then
    install_systemd_units
fi

printf '\nSetup complete! Run a manual test anytime with:\n'
printf '  set -a; . %s; set +a; %s\n' "$ENV_FILE" "$INSTALL_BIN"
exit 0
