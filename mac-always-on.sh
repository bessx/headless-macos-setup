#!/bin/bash
# Download and run from GitHub on the target Mac or in its SSH session:
# curl -fsSL https://raw.githubusercontent.com/bessx/headless-macos-setup/main/mac-always-on.sh | /bin/bash

# Shared power policy for desktop Macs. Run locally on the target Mac.
# Run this file on the target Mac:
# Interactive: /bin/bash mac-always-on.sh
# Read only:   /bin/bash mac-always-on.sh --check
# Apply now:   sudo /bin/bash mac-always-on.sh --apply
# Exit status: 0 = managed settings match, 1 = drift or unverified setting,
# 2 = could not run the check. Optional settings absent on this Mac are skipped.

export LC_ALL=C

case "${1:---interactive}" in
    --interactive) mode=interactive ;;
    --check) mode=check ;;
    --apply) mode=apply ;;
    *) printf 'Usage: %s [--interactive|--check|--apply]\n' "$0" >&2; exit 2 ;;
esac
if [ "$#" -gt 1 ]; then
    printf 'Usage: %s [--interactive|--check|--apply]\n' "$0" >&2
    exit 2
fi

die() { printf 'ERROR: %s\n' "$*" >&2; exit 2; }

[ "$(/usr/bin/uname -s)" = Darwin ] || die 'Run this on a desktop Mac.'
if [ "$mode" = apply ] && [ "$EUID" -ne 0 ]; then
    die 'Apply mode requires sudo.'
fi

pmset=/usr/bin/pmset
refresh() {
    live=$("$pmset" -g) || die 'Could not read live power settings.'
    profiles=$("$pmset" -g custom) || die 'Could not read power profiles.'
    ac=$(printf '%s\n' "$profiles" | /usr/bin/awk '
        /^[[:space:]]*AC Power:[[:space:]]*$/ { inside=1; next }
        /^[[:space:]]*[^[:space:]].*:[[:space:]]*$/ { inside=0 }
        inside { print }
    ')
    [ -n "$ac" ] || die 'No AC Power profile found.'
}

# Match complete keys, including multiword keys, and ignore assertion annotations.
value_of() {
    printf '%s\n' "$2" | /usr/bin/awk -v key="$1" '
        {
            sub(/^[[:space:]]+/, "")
            if (substr($0, 1, length(key)) == key) {
                rest = substr($0, length(key) + 1)
                if (rest ~ /^[[:space:]]+[0-9]+([[:space:]]|$)/) {
                    sub(/^[[:space:]]+/, "", rest)
                    split(rest, fields, /[[:space:]]+/)
                    print fields[1]
                    exit
                }
            }
        }
    '
}

refresh
model=$(/usr/sbin/sysctl -n hw.model) || die 'Could not read Mac model.'
if [[ "$model" == MacBook* ]] ||
   printf '%s\n' "$profiles" | /usr/bin/awk '
       /^[[:space:]]*Battery Power:/ { found=1 }
       END { exit !found }
   '; then
    die 'This profile is for desktop Macs. Battery Power profile detected.'
fi
printf '%s (%s) | %s | AC profile + system-wide sleep\n' "$(/bin/hostname)" "$model" "$mode"

# Order matters for the desired power recovery policy: disable startup on
# every AC connection first, then enable startup after power failure.
policy='system|SleepDisabled|disablesleep|1|required|Block system sleep across power sources.
ac|sleep|sleep|0|required|Disable automatic system sleep after inactivity.
ac|standby|standby|0|optional|Disable the deeper standby state after sleep.
ac|powernap|powernap|0|optional|Disable periodic background work while asleep.
ac|displaysleep|displaysleep|10|required|Turn off the display after 10 idle minutes.
ac|disksleep|disksleep|0|optional|Disable the disk spin-down timer.
ac|autorestartatconnect|autorestartatconnect|0|optional|Avoid starting just because AC is connected.
ac|autorestart|autorestart|1|required|Start again after a power failure.
ac|womp|womp|1|optional|Allow network wake on supported hardware.
ac|ttyskeepawake|ttyskeepawake|1|optional|Prevent idle sleep during active terminal sessions.
ac|tcpkeepalive|tcpkeepalive|1|optional|Allow TCP keepalives during sleep.
ac|powermode|powermode|2|optional|Use High Power Mode on supported Macs.'

current_value() {
    if [ "$1" = system ]; then
        value_of "$2" "$live"
    else
        value_of "$2" "$ac"
    fi
}

report_policy() {
    drift=0
    while IFS='|' read -r scope key arg want support description; do
        current=$(current_value "$scope" "$key")
        if [ "$current" = "$want" ]; then
            printf 'OK      %-25s %-20s %s\n' "$key" "$want" "$description"
        elif [ -z "$current" ] && [ "$support" = optional ]; then
            printf 'SKIP    %-25s %-20s %s\n' "$key" 'Not reported' "$description"
        else
            printf '%-7s %-25s %-20s %s\n' "$1" "$key" "${current:-not reported} -> $want" "$description"
            drift=1
        fi
    done <<< "$policy"
}

printf '\nRecommended settings\n'
report_policy CHANGE

printf '\nOther sleep settings reported by macOS\n'
while IFS='|' read -r key description; do
    current=$(value_of "$key" "$live")
    [ -n "$current" ] || continue
    printf 'INFO    %-25s %-20s %s\n' "$key" "$current" "$description"
done <<'SLEEP_INFO'
Sleep On Power Button|Preference for a brief power-button press to request sleep.
SleepServices|Background maintenance services associated with sleep.
networkoversleep|Affects how shared network services appear during sleep.
SLEEP_INFO

button=$(value_of 'Sleep On Power Button' "$live")
if [ "$button" = 1 ]; then
    printf 'REVIEW  Confirm brief power-button behavior in person.\n'
fi

printf '\nSleep/wake counters since boot and scheduled power events\n'
"$pmset" -g stats || printf 'Sleep/wake counters unavailable.\n' >&2
if schedule=$("$pmset" -g sched); then
    printf '%s\n' "$schedule"
    if printf '%s\n' "$schedule" | /usr/bin/awk '
        tolower($0) ~ /(^|[[:space:]])(sleep|shutdown)([[:space:]]|$)/ { found=1 }
        END { exit !found }
    '; then
        printf 'REVIEW: A scheduled sleep or shutdown may interrupt availability.\n'
    fi
else
    printf 'Power schedule unavailable.\n' >&2
fi

if [ "$drift" -eq 0 ]; then
    printf '\nNo managed settings need changing.\n'
    exit 0
fi
if [ "$mode" = check ]; then
    exit 1
fi

run_as_root=()
if [ "$mode" = interactive ]; then
    printf '\nApply the recommended changes? [y/N] '
    IFS= read -r answer </dev/tty || die 'No terminal available for the approval prompt.'
    case "$answer" in
        [yY]|[yY][eE][sS]) ;;
        *) printf 'No changes applied.\n'; exit 0 ;;
    esac
    if [ "$EUID" -ne 0 ]; then
        /usr/bin/sudo -v </dev/tty || die 'Could not obtain administrator privileges.'
        run_as_root=(/usr/bin/sudo -n)
    fi
fi

while IFS='|' read -r scope key arg want support description; do
    current=$(current_value "$scope" "$key")
    [ "$current" = "$want" ] && continue
    [ -z "$current" ] && [ "$support" = optional ] && continue
    flag=-c
    [ "$scope" = system ] && flag=-a
    printf 'Setting %s to %s\n' "$key" "$want"
    if ! "${run_as_root[@]}" "$pmset" "$flag" "$arg" "$want" </dev/null; then
        printf 'WARNING: pmset rejected %s. See verification below.\n' "$arg" >&2
    fi
    refresh
done <<< "$policy"

printf '\nVerified settings\n'
report_policy CHECK
exit "$drift"
