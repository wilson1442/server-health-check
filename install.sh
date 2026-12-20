#!/usr/bin/env bash
###############################################################################
# install.sh
# Interactive installer for server-health-check.sh:
#   1. Prompts to install prerequisites and /usr/local/sbin/server-health-check.sh
#   2. Prompts to schedule via systemd timer (or displays cron setup commands)
#   3. Prompts for notification channel (Telegram / Discord / Webhook / Email)
#      and populates .env (mode 0600) from .env.example
#
# Each step says what it will do before it asks. Set NO_COLOR=1 to turn off color.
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

# --- Explanations ------------------------------------------------------------
BOLD="" RESET=""
if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" ]]; then
    BOLD=$'\033[1m' RESET=$'\033[0m'
fi

heading() { printf '\n%s%s%s\n\n' "$BOLD" "$1" "$RESET"; }

package_purpose() {
    case "$1" in
        curl)          printf 'sends the report' ;;
        iproute2)      printf 'reads network addresses and routes' ;;
        procps)        printf 'reads memory use and uptime' ;;
        util-linux)    printf 'lists the disks' ;;
        smartmontools) printf 'reads drive health and temperature' ;;
        mdadm)         printf 'reads Linux software RAID status' ;;
        cron)          printf 'runs it on a schedule, if you do not use systemd' ;;
    esac
}

# Fills MISSING_PKGS with the required packages that are not installed.
MISSING_PKGS=()
find_missing_packages() {
    local pkg
    MISSING_PKGS=()
    command -v apt-get &>/dev/null || return 0
    for pkg in "${REQUIRED_PKGS[@]}"; do
        # A removed package can leave its settings behind, which is not installed.
        [[ "$(dpkg-query -W -f='${db:Status-Status}' "$pkg" 2>/dev/null)" == "installed" ]] \
            || MISSING_PKGS+=("$pkg")
    done
}

# Lists the other packages apt would add along with the missing ones. This is a
# simulation and installs nothing. Fails if apt cannot work it out.
extra_packages() {
    local plan pkg
    plan="$(LC_ALL=C timeout 30 apt-get -s install "${MISSING_PKGS[@]}" 2>/dev/null)" || return 1
    while read -r pkg; do
        [[ " ${MISSING_PKGS[*]} " == *" ${pkg} "* ]] || printf '%s ' "$pkg"
    done < <(awk '$1 == "Inst" { print $2 }' <<< "$plan")
}

explain_setup() {
    heading "SERVER HEALTH CHECK SETUP"
    cat <<'EOF'
This sets up a script that checks CPU load, memory, disk space, drive health,
RAID, ZFS, and the network, then sends you a report. It only reads the server's
status. It does not repair or change anything it checks.

Setup has three steps:
  1. Install the script and the packages it needs
  2. Choose how often it runs
  3. Choose where the report is sent

Nothing is changed until you answer Y to step 1.
EOF
}

explain_install() {
    local pkg extras
    heading "STEP 1 OF 3: INSTALL"
    printf 'Answering Y will:\n\n'
    if ! command -v apt-get &>/dev/null; then
        printf '  - Skip packages, because this server does not use apt\n'
    elif (( ${#MISSING_PKGS[@]} == 0 )); then
        printf '  - Install no packages. Everything it needs is already here\n'
    else
        printf '  - Install these packages with apt:\n'
        for pkg in "${MISSING_PKGS[@]}"; do
            printf '      %-14s %s\n' "$pkg" "$(package_purpose "$pkg")"
        done
        if ! extras="$(extra_packages)"; then
            printf '    apt may add other packages that these depend on.\n'
        elif [[ -n "$extras" ]]; then
            printf '    apt will also add packages that go with them:\n'
            fold -s -w 68 <<< "${extras% }" | sed 's/^/      /'
        fi
        if [[ " ${MISSING_PKGS[*]} " == *" smartmontools "* || " ${MISSING_PKGS[*]} " == *" mdadm "* ]]; then
            printf '    smartmontools and mdadm also turn on their own background services,\n'
            printf '    which watch drives and RAID arrays.\n'
        fi
    fi
    if [[ -f "$INSTALL_BIN" ]]; then
        printf '  - Replace the installed script with this copy:\n      %s\n' "$INSTALL_BIN"
    else
        printf '  - Copy the script to:\n      %s\n' "$INSTALL_BIN"
    fi
    printf '\nAnswering N exits without changing anything.\n\n'
}

explain_schedule() {
    heading "STEP 2 OF 3: SCHEDULE"
    cat <<'EOF'
systemd is the service manager built into this server. It can run the check for
you on a schedule, so reports arrive without you logging in.

  Y  Choose how often it runs. This adds a service and a timer named
     server-health-check, which start once step 3 is finished.
  N  Add no schedule. You are shown a line you can add to cron yourself.
EOF
    if [[ -f "$SYSTEMD_TIMER" ]]; then
        printf '\nA timer already exists. Y replaces its schedule and N leaves it as it is.\n'
    fi
    printf '\n'
}

explain_notifications() {
    local current=""
    heading "STEP 3 OF 3: WHERE TO SEND THE REPORT"
    cat <<EOF
The report goes to the service you choose. It includes this server's name and
its IP addresses, so pick somewhere private. Your answers are saved in a file
that only root can read:
  ${ENV_FILE}
EOF
    [[ -f "$ENV_FILE" ]] && current="$(sed -n 's/^NOTIFY_CHANNEL=//p' "$ENV_FILE" | tail -n 1 | tr -d "\"'")"
    if [[ -n "$current" ]]; then
        printf '\nReports go to %s now. Your choice here replaces that.\n' "$current"
    fi
    printf '\n'
}

explain_done() {
    heading "SETUP COMPLETE"
    printf 'Script:    %s\n' "$INSTALL_BIN"
    printf 'Settings:  %s\n' "$ENV_FILE"
    if (( USE_SYSTEMD == 1 )); then
        printf 'Schedule:  %s\n' "$TIMER_DESC"
        printf '\nSee the next run:    systemctl list-timers server-health-check.timer\n'
        printf 'Stop the schedule:   systemctl disable --now server-health-check.timer\n'
    elif [[ -f "$SYSTEMD_TIMER" ]]; then
        printf 'Schedule:  existing systemd timer, not changed\n'
    else
        printf 'Schedule:  none, unless you add the cron line shown above\n'
    fi
    printf '\nSend a report now to test it:\n'
    printf '  set -a; . %s; set +a; %s\n' "$ENV_FILE" "$INSTALL_BIN"
}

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
check_can_install() {
    if (( EUID != 0 )); then
        printf 'Error: Root privileges are required to install packages and files.\n' >&2
        printf 'Please re-run with sudo: sudo %s\n' "$0" >&2
        exit 1
    fi

    if [[ ! -f "$SRC_SCRIPT" ]]; then
        printf 'Error: Cannot find %s.\n' "$SRC_SCRIPT" >&2
        exit 1
    fi
}

install_packages_and_script() {
    if command -v apt-get &>/dev/null; then
        if (( ${#MISSING_PKGS[@]} > 0 )); then
            printf '\nInstalling packages: %s\n' "${MISSING_PKGS[*]}"
            if ! apt-get update || ! DEBIAN_FRONTEND=noninteractive apt-get install -y "${MISSING_PKGS[@]}"; then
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

    printf 'Installed %s\n' "$INSTALL_BIN"
}

# --- Scheduling Helpers ------------------------------------------------------
select_systemd_schedule() {
    local choice custom_cal
    printf '\nHow often should it run?\n'
    printf '  1) Every 4 hours\n'
    printf '  2) Daily at 08:00\n'
    printf '  3) Every 3 days at 08:00\n'
    printf '  4) Custom, written as a systemd OnCalendar expression\n'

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
    printf 'Where should reports go?\n'
    printf '  1) Telegram  needs a bot token and a chat ID\n'
    printf '  2) Discord   needs a channel webhook URL\n'
    printf '  3) Webhook   needs the URL of a service that accepts JSON\n'
    printf '  4) Email     needs your mail provider'\''s SMTP address and login\n'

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
            printf '\nMessage @BotFather in Telegram and send /newbot to get a bot token. The\n'
            printf 'README explains how to find the chat ID. The token stays hidden as you type.\n\n'
            bot_token="$(prompt_secret 'Enter TELEGRAM_BOT_TOKEN' 1)"
            chat_id="$(prompt_required 'Enter TELEGRAM_CHAT_ID (e.g. -1001234567890)')"
            set_env_var "TELEGRAM_BOT_TOKEN" "$bot_token"
            set_env_var "TELEGRAM_CHAT_ID" "$chat_id"
            ;;
        discord)
            local discord_url
            printf '\nIn Discord, open Channel Settings > Integrations > Webhooks to create one.\n\n'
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
            printf '\nGmail and some other providers need an app password instead of your normal\n'
            printf 'one. The password stays hidden as you type.\n\n'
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
check_can_install
find_missing_packages
explain_setup
explain_install

if ! ask_yes_no "Install the health check? (Y/N)"; then
    printf 'Nothing was changed.\n'
    exit 0
fi

install_packages_and_script

USE_SYSTEMD=0
ON_CALENDAR=""
TIMER_DESC=""

explain_schedule
if ask_yes_no "Schedule it with systemd? (Y/N)"; then
    USE_SYSTEMD=1
    select_systemd_schedule
else
    print_cron_instructions
fi

explain_notifications
configure_notifications

if (( USE_SYSTEMD == 1 )); then
    install_systemd_units
fi

explain_done
exit 0
