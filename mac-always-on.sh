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
profile_settings() {
    printf '%s\n' "$profiles" | /usr/bin/awk -v heading="$1 Power:" '
        {
            line=$0
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
            if (line ~ /:$/) inside=(line == heading)
            else if (inside) print $0
        }
    '
}

refresh() {
    live=$("$pmset" -g) || die 'Could not read live power settings.'
    profiles=$("$pmset" -g custom) || die 'Could not read power profiles.'
    ac=$(profile_settings AC)
    ups=$(profile_settings UPS)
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
printf '%s (%s) | %s | system-wide sleep + detected power profiles\n' "$(/bin/hostname)" "$model" "$mode"

# Order matters for the desired power recovery policy: disable startup on
# every AC connection first, then enable startup after power failure.
policy='system|SleepDisabled|disablesleep|1|required|Block system sleep across power sources.
profile|sleep|sleep|0|required|Disable automatic system sleep after inactivity.
profile|standby|standby|0|optional|Disable the deeper standby state after sleep.
profile|displaysleep|displaysleep|10|required|Turn off the display after 10 idle minutes.
profile|disksleep|disksleep|0|optional|Disable the disk spin-down timer.
profile|autorestartatconnect|autorestartatconnect|0|optional|Avoid starting just because AC is connected.
profile|autorestart|autorestart|1|required|Start again after a power failure.
profile|womp|womp|1|optional|Allow network wake on supported hardware.
profile|ttyskeepawake|ttyskeepawake|1|optional|Prevent idle sleep during active terminal sessions.
profile|tcpkeepalive|tcpkeepalive|1|optional|Allow TCP keepalives during sleep.
profile|powermode|powermode|2|optional|Use High Power Mode on supported Macs.'

select_profile() {
    case "$1" in
        System) scope=system; settings=$live; flag=-a ;;
        AC) scope=profile; settings=$ac; flag=-c ;;
        UPS) scope=profile; settings=$ups; flag=-u ;;
    esac
}

optional_on_profile() {
    [ "$2" = optional ] || [ "$1" = UPS ]
}

report_policy() {
    drift=0
    for profile in "${target_profiles[@]}"; do
        select_profile "$profile"
        printf '\n%s\n' "$profile"
        if [ "$profile" = UPS ] && [ -z "$settings" ]; then
            printf 'CHECK   UPS profile disappeared. Reconnect the UPS and rerun.\n'
            drift=1
            continue
        fi
        while IFS='|' read -r row_scope key arg want support description; do
            [ "$row_scope" = "$scope" ] || continue
            current=$(value_of "$key" "$settings")
            if [ "$current" = "$want" ]; then
                printf 'OK      %-25s %-20s %s\n' "$key" "$want" "$description"
            elif [ -z "$current" ] && optional_on_profile "$profile" "$support"; then
                printf 'SKIP    %-25s %-20s %s\n' "$key" 'Not reported' "$description"
            else
                printf '%-7s %-25s %-20s %s\n' "$1" "$key" "${current:-not reported} -> $want" "$description"
                drift=1
            fi
        done <<< "$policy"
    done
}

available_profiles=(AC)
if [ -n "$ups" ]; then
    available_profiles+=(UPS)
fi
printf '\nAvailable power profiles'
printf '  %s' "${available_profiles[@]}"
printf '\n'
if [ -z "$ups" ]; then
    printf 'No separate UPS profile reported.\n'
fi

target_profiles=(System "${available_profiles[@]}")
if [ "$mode" = interactive ]; then
    printf '\n1) System-wide sleep block and all available profiles\n'
    for index in "${!available_profiles[@]}"; do
        printf '%s) %s profile only\n' "$((index + 2))" "${available_profiles[$index]}"
    done
    printf 'q) Quit\n'
    while true; do
        printf 'Choose scope [1]: '
        IFS= read -r choice </dev/tty || die 'No terminal available for the scope prompt.'
        case "${choice:-1}" in
            1) break ;;
            2) target_profiles=(AC); break ;;
            3)
                if [ -n "$ups" ]; then
                    target_profiles=(UPS)
                    break
                fi
                printf 'The UPS profile is unavailable.\n'
                ;;
            [qQ]) printf 'No changes applied.\n'; exit 0 ;;
            *) printf 'Choose a displayed option.\n' ;;
        esac
    done
fi

printf '\nRecommended settings\n'
report_policy CHANGE

printf '\nOther sleep settings reported by macOS\n'
while IFS='|' read -r key description; do
    current=$(value_of "$key" "$live")
    [ -n "$current" ] || continue
    printf 'INFO    %-25s %-20s %s\n' "$key" "$current" "$description"
done <<'SLEEP_INFO'
Sleep On Power Button|Preference for a brief power-button press to request sleep.
powernap|Allows periodic background work during sleep when enabled.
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

for profile in "${target_profiles[@]}"; do
    while IFS='|' read -r row_scope key arg want support description; do
        select_profile "$profile"
        [ "$row_scope" = "$scope" ] || continue
        if [ "$profile" = UPS ] && [ -z "$settings" ]; then
            die 'The UPS profile disappeared during apply. Reconnect the UPS and rerun.'
        fi
        current=$(value_of "$key" "$settings")
        [ "$current" = "$want" ] && continue
        if [ -z "$current" ] && optional_on_profile "$profile" "$support"; then
            continue
        fi
        printf 'Setting %s to %s (%s)\n' "$key" "$want" "$profile"
        if ! "${run_as_root[@]}" "$pmset" "$flag" "$arg" "$want" </dev/null; then
            printf 'WARNING: pmset rejected %s for %s. See verification below.\n' "$arg" "$profile" >&2
        fi
        refresh
    done <<< "$policy"
done

printf '\nVerified settings\n'
report_policy CHECK
exit "$drift"
