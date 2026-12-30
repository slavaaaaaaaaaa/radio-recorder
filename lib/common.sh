# shellcheck shell=bash
# Shared helpers for the radio-* scripts. Source it; don't run it.

set -euo pipefail

RADIO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RADIO_LIB="$RADIO_ROOT/lib"
RADIO_SCRIPT="$(basename "$0")"
REC_RE='^[0-9]{4}(_[0-9]{2}){5}\.mp3$'   # names radio-record gives recordings
DRY_RUN="${DRY_RUN:-no}"
STATION_ARG=""

# ---------- config ----------
# The config files are shell code, so only source ones that nobody else can edit:
# owned by you, not world-writable, and group-writable only by your own group.
check_conf_file() {
    local f="$1" uid gid mode
    read -r uid gid mode < <(stat -L -c '%u %g %a' "$f")
    (( uid == $(id -u) )) || die "config: $f is not owned by $(id -un); refusing to load it"
    (( (8#$mode & 8#002) == 0 )) || die "config: $f is world-writable; refusing to load it (chmod o-w)"
    if (( (8#$mode & 8#020) != 0 && gid != $(id -g) )); then
        die "config: $f is writable by group $(stat -L -c %G "$f"); refusing to load it (chmod g-w)"
    fi
}

# Station files in stations/, without the .local.conf overrides.
station_files() {
    local f
    for f in "$RADIO_ROOT"/stations/*.conf; do
        [[ -e "$f" && "$f" != *.local.conf ]] && echo "$f"
    done
    return 0
}

# Pick the station: --station NAME, else $RADIO_STATION, else the only file in
# stations/. A value with a / in it is a path to a station file.
resolve_station() {
    local s="${STATION_ARG:-${RADIO_STATION:-}}" files
    if [[ -z "$s" ]]; then
        mapfile -t files < <(station_files)
        if (( ${#files[@]} == 1 )); then
            s="${files[0]}"
        else
            die "no station chosen: pass --station NAME or set RADIO_STATION (stations: $(
                for f in "${files[@]}"; do basename "$f" .conf; done | tr '\n' ' '))"
        fi
    fi
    if [[ "$s" == */* ]]; then STATION_CONF="$s"; else STATION_CONF="$RADIO_ROOT/stations/$s.conf"; fi
    [[ -f "$STATION_CONF" ]] || die "station config $STATION_CONF not found"
    STATION="$(basename "$STATION_CONF" .conf)"
    [[ "$STATION" =~ ^[A-Za-z0-9_-]+$ ]] || die "station file name must be letters, digits, - and _ (got '$STATION')"
}

# The system's time zone name, for when NAMING_TZ is left empty.
system_tz() {
    local z; z="$(readlink -f /etc/localtime 2>/dev/null || true)"
    if [[ "$z" == */zoneinfo/* ]]; then echo "${z#*/zoneinfo/}"; else echo UTC; fi
}

load_config() {
    resolve_station
    local local_conf="${STATION_CONF%.conf}.local.conf" f
    set -a
    # Defaults, then the station, then this machine's overrides for it.
    for f in "$RADIO_ROOT/recorder.conf" "$STATION_CONF" "$local_conf"; do
        [[ -f "$f" ]] || continue
        check_conf_file "$f"
        # shellcheck disable=SC1090
        . "$f"
    done
    # Settings whose default depends on another setting, filled in after all the
    # files are read so that overriding the one they depend on moves them too.
    STATION_NAME="${STATION_NAME:-$STATION}"
    NAMING_TZ="${NAMING_TZ:-$(system_tz)}"
    STATE_DIR="${STATE_DIR:-$HOME/.local/state/radio-recorder/$STATION}"
    TRACKS_LOG="${TRACKS_LOG:-$OUT_DIR/tracks.tsv}"
    HEALTHCHECK_URL_FILE="${HEALTHCHECK_URL_FILE:-$HOME/.config/radio-recorder/$STATION.ping}"
    if [[ -z "$TLS_CA_FILE" ]]; then
        for f in /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/certs/ca-certificates.crt; do
            if [[ -r "$f" ]]; then TLS_CA_FILE="$f"; break; fi
        done
    fi
    LOG_FILE="${LOG_FILE:-$STATE_DIR/recorder.log}"
    # Child scripts (radio-backfill runs radio-tag and radio-prune) use the same station.
    RADIO_STATION="$STATION_CONF"
    set +a
    DRY_RUN="${DRY_RUN:-no}"
    export DRY_RUN RADIO_ROOT
    # The recorder's sandbox can write to these folders. A symlink planted there would
    # make the scripts that run outside the sandbox write somewhere else.
    for f in "$LOG_FILE" "$LOG_FILE.1" "$TRACKS_LOG" "$STATE_DIR"/*; do
        if [[ -L "$f" ]]; then LOG_FILE=""; die "$f is a symlink; refusing to use it"; fi
    done
    # Made before checking the rest, so a config error can be logged too.
    mkdir -p "$STATE_DIR" "$(dirname "$LOG_FILE")" || die "can't create $STATE_DIR"

    local v u
    [[ -n "$STREAM_URL" ]] || die "config: STREAM_URL is not set (put it in $STATION_CONF)"
    for u in $STREAM_URL $FALLBACK_URLS; do
        [[ "$u" =~ ^https?://[^[:space:]]+$ ]] || die "config: '$u' is not an http(s) URL"
    done
    [[ -n "$OUT_DIR" ]] || die "config: OUT_DIR is not set (put it in $STATION_CONF)"
    for v in CHUNK_SECONDS STREAM_KBPS RETRY_DELAY_SECONDS RETENTION_MAX_GB \
             RETENTION_MAX_FILES MIN_FILE_PERCENT LOG_MAX_MB STATUS_STALE_HOURS \
             DISK_MIN_FREE_GB; do
        [[ "${!v}" =~ ^[0-9]+$ ]] || die "config: $v must be a whole number (got '${!v}')"
    done
    [[ "$TRACKS_OFFSET_SECONDS" =~ ^-?[0-9]+$ ]] || die "config: TRACKS_OFFSET_SECONDS must be a whole number"
    (( CHUNK_SECONDS >= 60 && 86400 % CHUNK_SECONDS == 0 )) || die "config: CHUNK_SECONDS must divide 86400"
    [[ "$PARTIAL_ACTION" =~ ^(delete|keep)$ ]] || die "config: PARTIAL_ACTION must be delete or keep"
    [[ "$LYRICS_MODE" =~ ^(lrc|embedded|none)$ ]] || die "config: LYRICS_MODE must be lrc, embedded or none"
    [[ "$TAG_LANG" =~ ^[a-z]{3}$ ]] || die "config: TAG_LANG must be a 3-letter ISO 639-2 code, like eng"
    # `date` silently falls back to UTC for an unknown zone while Python refuses it,
    # so check it here: both read the system tz database.
    [[ "$NAMING_TZ" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ && -f "/usr/share/zoneinfo/$NAMING_TZ" ]] ||
        die "config: NAMING_TZ '$NAMING_TZ' is not a known time zone"
    [[ -d "$OUT_DIR" ]] || die "config: OUT_DIR $OUT_DIR does not exist"
    [[ -r "$TLS_CA_FILE" ]] || die "config: TLS_CA_FILE '$TLS_CA_FILE' can't be read"
}

# Parse the options every script shares. Leftover arguments go into ARGS.
parse_common_args() {
    ARGS=()
    while (($#)); do
        case "$1" in
            -n|--dry-run) DRY_RUN=yes ;;
            -h|--help) usage; exit 0 ;;
            -s|--station) [[ $# -ge 2 ]] || die "--station needs a name"; STATION_ARG="$2"; shift ;;
            --station=*) STATION_ARG="${1#*=}" ;;
            *) ARGS+=("$1") ;;
        esac
        shift
    done
}

# Shown at the end of every usage text.
COMMON_USAGE="Common options:
  -s, --station NAME   station config stations/NAME.conf (or a path to one);
                       default \$RADIO_STATION, or the only file in stations/
  -n, --dry-run        show what would happen, change nothing
  -h, --help           this text"

# ---------- logging ----------
rotate_log() {
    [[ -f "$LOG_FILE" ]] || return 0
    local size; size=$(stat -c %s "$LOG_FILE")
    if (( size > LOG_MAX_MB * 1024 * 1024 )); then
        mv -f "$LOG_FILE" "$LOG_FILE.1"
    fi
}

log() {
    local line mark=""
    if [[ $DRY_RUN == yes ]]; then mark=" (dry-run)"; fi
    line="$(date '+%F %T') [$RADIO_SCRIPT${STATION:+ $STATION}]$mark $*"
    # A log file that can't be written (yet) must not hide the message itself.
    if [[ -n "${LOG_FILE:-}" ]]; then
        { rotate_log && echo "$line" >>"$LOG_FILE"; } 2>/dev/null || true
    fi
    if [[ -t 1 || $DRY_RUN == yes ]]; then echo "$line"; fi
    return 0
}

die() { log "ERROR: $*"; echo "$RADIO_SCRIPT: $*" >&2; exit 1; }

# ---------- locking ----------
# lock NAME [WAIT_SECONDS]: hold an exclusive lock until the script exits.
# Locks live in the station's STATE_DIR, so stations never block each other.
lock() {
    local name="$1" wait="${2:-0}"
    exec {LOCK_FD}>"$STATE_DIR/$name.lock"
    if ! flock -w "$wait" "$LOCK_FD"; then
        log "another $name job is still running; exiting"
        exit 0
    fi
}

# True if radio-record is running right now for this station.
recording_active() {
    local f="$STATE_DIR/record.lock"
    [[ -f "$f" ]] || return 1
    ! flock -n "$f" true
}

# True if this station's song logger is running.
logger_active() {
    local pid
    [[ -f "$STATE_DIR/nowplaying.pid" ]] || return 1
    pid=$(<"$STATE_DIR/nowplaying.pid")
    [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null &&
        tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | grep -q nowplaying.py
}

# ---------- recordings ----------
# All recordings in OUT_DIR, oldest first (names sort by time).
list_recordings() {
    local f
    for f in "$OUT_DIR"/*.mp3; do
        [[ -f "$f" && ! -L "$f" ]] || continue
        if [[ "$(basename "$f")" =~ $REC_RE ]]; then echo "$f"; fi
    done
}

# Recordings that are finished: not written in the last 10 minutes and not the
# newest file while radio-record is running.
list_finished() {
    local all newest="" f now mtime
    mapfile -t all < <(list_recordings)
    ((${#all[@]})) || return 0
    if recording_active; then newest="${all[-1]}"; fi
    now=$(date +%s)
    for f in "${all[@]}"; do
        [[ "$f" == "$newest" ]] && continue
        mtime=$(stat -c %Y "$f")
        if (( now - mtime > 600 )); then echo "$f"; fi
    done
    return 0
}

# Unix time a recording started, from its name (read in TZ $2, default NAMING_TZ).
start_epoch() {
    local b; b=$(basename "$1" .mp3)
    TZ="${2:-$NAMING_TZ}" date -d "${b:0:4}-${b:5:2}-${b:8:2} ${b:11:2}:${b:14:2}:${b:17:2}" +%s 2>/dev/null
}

# The slot a recording's name falls in, as a number. Retries after a stream drop
# share their slot. (Reads the name as UTC: only the wall-clock time matters.)
slot_of() {
    local t; t=$(start_epoch "$1" UTC) || return 1
    echo $(( (t + 60) / CHUNK_SECONDS ))
}

# Checked to be a plain number: callers use it in (( )), which would run code in it.
cutover_epoch() {
    local c
    [[ -f "$STATE_DIR/cutover" ]] || return 1
    c=$(<"$STATE_DIR/cutover")
    if [[ ! "$c" =~ ^[1-9][0-9]{0,11}$ ]]; then
        log "WARNING: $STATE_DIR/cutover doesn't hold a Unix time; ignoring it" >&2
        return 1
    fi
    echo "$c"
}

plex_refresh() {
    [[ "$PLEX_REFRESH" == yes ]] || return 0
    if [[ -z "$PLEX_SECTION_ID" || ! -r "$PLEX_TOKEN_FILE" ]]; then
        log "plex refresh skipped: PLEX_SECTION_ID or PLEX_TOKEN_FILE not set up"
        return 0
    fi
    if (( (8#$(stat -L -c %a "$PLEX_TOKEN_FILE") & 8#077) != 0 )); then
        log "WARNING: plex refresh skipped: $PLEX_TOKEN_FILE is open to other users; run: chmod 600 $PLEX_TOKEN_FILE"
        return 0
    fi
    # Plain http would show the token to the network, so only allow it on this machine.
    if [[ ! "$PLEX_URL" =~ ^(https://|http://(localhost|127\.[0-9.]+|\[::1\])(:[0-9]+)?(/|$)) ]]; then
        log "WARNING: plex refresh skipped: PLEX_URL must be https:// unless it's on localhost"
        return 0
    fi
    local token; token=$(<"$PLEX_TOKEN_FILE")
    token="${token//[[:space:]]/}"
    # Plex tokens are letters, digits, - and _. Checking that also keeps the
    # token from breaking out of the curl config line below.
    if [[ ! "$token" =~ ^[A-Za-z0-9_-]+$ ]]; then
        log "WARNING: plex refresh skipped: $PLEX_TOKEN_FILE doesn't hold a valid token"
        return 0
    fi
    if [[ $DRY_RUN == yes ]]; then
        log "would ask Plex to rescan $OUT_DIR (section $PLEX_SECTION_ID)"
        return 0
    fi
    # The token goes in through stdin (-K -), not the command line, where any
    # local user could read it in ps or /proc.
    if curl -fsS -G -o /dev/null --max-time 20 -K - \
        --data-urlencode "path=$OUT_DIR" \
        "$PLEX_URL/library/sections/$PLEX_SECTION_ID/refresh" \
        <<<"header = \"X-Plex-Token: $token\""; then
        log "asked Plex to rescan $OUT_DIR"
    else
        log "WARNING: Plex refresh failed"
    fi
}

# ping_healthcheck ok|fail MESSAGE: report to Healthchecks.io, which emails when a
# station fails, recovers or goes silent. Does nothing if no ping URL is set up.
ping_healthcheck() {
    local result="$1" message="${2:0:2000}" url reply f="$HEALTHCHECK_URL_FILE"
    [[ -e "$f" ]] || return 0
    if [[ ! -r "$f" || ! -O "$f" ]] || (( (8#$(stat -L -c %a "$f") & 8#077) != 0 )); then
        log "WARNING: alert ping skipped: $f must be yours and closed to other users; run: chmod 600 $f"
        return 0
    fi
    url=$(<"$f")
    url="${url//[[:space:]]/}"
    # The strict pattern also keeps the URL from breaking out of the curl config line.
    if [[ ! "$url" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9_-]+)+$ ]]; then
        log "WARNING: alert ping skipped: $f doesn't hold an https:// ping URL"
        return 0
    fi
    if [[ $result == fail ]]; then url+="/fail"; fi
    if [[ $DRY_RUN == yes ]]; then
        log "would send alert ping '$result': $message"
        return 0
    fi
    # The URL works like a password, so it goes in through stdin, as the Plex token does.
    # An unknown URL still gets a 200, with "OK (not found)" as the reply.
    if ! reply=$(curl -q -fsS --proto =https --max-time 15 --retry 3 --retry-connrefused --retry-max-time 60 \
        --data-raw "$message" -K - <<<"url = \"$url\"" 2>/dev/null); then
        log "WARNING: alert ping '$result' could not be sent"
    elif [[ "$reply" != OK ]]; then
        log "WARNING: alert ping '$result' was not accepted: $(tr -cd '[:print:]' <<<"${reply:0:100}")"
    fi
}

human_size() { numfmt --to=iec --suffix=B "$1"; }
