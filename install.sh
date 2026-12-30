#!/usr/bin/env bash
# Checks dependencies and each station's config and cron file, creates folders,
# and prints the step that needs sudo. It changes nothing outside your home folder.
# Usage: ./install.sh [STATION...]   (default: every file in stations/)
set -euo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
ok=yes

need() {
    if command -v "$1" >/dev/null; then
        echo "  ok       $1"
    else
        echo "  MISSING  $1  ($2)"; ok=no
    fi
}

echo "Dependencies:"
need streamripper "sudo dnf install streamripper"
need python3      "sudo dnf install python3"
need flock        "util-linux"
need curl         "sudo dnf install curl"
need numfmt       "coreutils"
if python3 -I -c 'import mutagen' 2>/dev/null; then
    echo "  ok       python3-mutagen"
else
    echo "  MISSING  python3-mutagen  (sudo dnf install python3-mutagen)"; ok=no
fi
if python3 -I -c 'from zoneinfo import ZoneInfo; ZoneInfo("Europe/Moscow")' 2>/dev/null; then
    echo "  ok       tzdata"
else
    echo "  MISSING  tzdata"; ok=no
fi
if man 5 crontab 2>/dev/null | grep -q CRON_TZ; then
    echo "  ok       cron supports CRON_TZ"
else
    echo "  WARNING  can't confirm CRON_TZ support; slots may follow local time"
fi

mkdir -p "$HOME/.config/radio-recorder" "$HOME/.local/state/radio-recorder"
chmod 700 "$HOME/.config/radio-recorder"
chmod +x "$ROOT"/bin/* "$ROOT"/lib/*.py

stations=("$@")
if ((${#stations[@]} == 0)); then
    for f in "$ROOT"/stations/*.conf; do
        [[ -e "$f" && "$f" != *.local.conf ]] && stations+=("$(basename "$f" .conf)")
    done
fi
((${#stations[@]})) || { echo "No stations: add stations/NAME.conf (see stations/nashe.conf)."; exit 1; }

# A setting as the scripts see it after loading the station's config.
setting() {
    RADIO_STATION="$1" bash -c '. "$1/lib/common.sh"; load_config; echo "${!2}"' _ "$ROOT" "$2"
}

steps=()
for s in "${stations[@]}"; do
    echo
    echo "Station $s:"
    if out=$("$ROOT/bin/radio-status" --station "$s" 2>&1 >/dev/null); then
        echo "  ok       stations/$s.conf$([[ -f $ROOT/stations/$s.local.conf ]] && echo " + $s.local.conf") loads"
    else
        echo "  ERROR    $out"; ok=no; continue
    fi
    echo "  stream   $(setting "$s" STREAM_URL)"
    cron="$ROOT/cron/$s.cron"
    if [[ ! -f "$cron" ]]; then
        echo "  ERROR    no cron/$s.cron: copy cron/nashe.cron and change RADIO_STATION and CRON_TZ"; ok=no; continue
    fi
    grep -q "^RADIO_STATION=$s$" "$cron" || { echo "  ERROR    cron/$s.cron doesn't set RADIO_STATION=$s"; ok=no; }
    tz=$(setting "$s" NAMING_TZ)
    if grep -q "^CRON_TZ=$tz$" "$cron"; then
        echo "  ok       cron/$s.cron runs in $tz (NAMING_TZ)"
    else
        echo "  ERROR    cron/$s.cron's CRON_TZ isn't $tz, the station's NAMING_TZ"; ok=no
    fi
    if grep -q "^RADIO_BIN=$ROOT/bin$" "$cron"; then
        echo "  ok       cron/$s.cron points at $ROOT/bin"
    else
        echo "  ERROR    cron/$s.cron's RADIO_BIN= line doesn't point at $ROOT/bin"; ok=no
    fi
    steps+=("sudo install -m 644 -o root -g root $cron /etc/cron.d/radio-$s")
done

echo
[[ $ok == yes ]] || { echo "Fix the items above, then run this again."; exit 1; }
echo "All good. Install the cron file(s) (needs sudo); recording starts at the next slot:"
echo
for st in "${steps[@]}"; do echo "  $st"; done
echo
echo "Then check with: $ROOT/bin/radio-status --station NAME"
