#!/usr/bin/env bash
# Smoke test: runs every script against a throwaway station and folder of fake
# recordings. Touches nothing outside WORK_DIR (HOME is pointed there too).
# Needs ffmpeg and openssl. Usage: tests/smoke.sh [WORK_DIR]
set -euo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
W="${1:-$(mktemp -d)}"
mkdir -p "$W/out" "$W/stations" "$W/home"
export HOME="$W/home"
ST="$W/stations/test.conf"
export RADIO_STATION="$ST"
cat >"$ST" <<EOF
STATION_NAME="Test FM"
STREAM_URL="http://127.0.0.1:9/stream.mp3"
OUT_DIR="$W/out"
NAMING_TZ="Europe/Moscow"
CHUNK_SECONDS=120
RETENTION_MAX_FILES=4
RETENTION_MAX_GB=0
TAG_LANG=rus
TRACKS_SKIP_REGEX='JINGLE'
EOF
STATE="$HOME/.local/state/radio-recorder/test"   # the default for a station named "test"
mkdir -p "$STATE"
fail=0
check() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi; }
# Print a setting as the scripts see it after load_config (station: $3, default $RADIO_STATION).
cfg() { RADIO_STATION="${2:-$RADIO_STATION}" bash -c '. "$1/lib/common.sh"; load_config; echo "${!2}"' _ "$ROOT" "$1"; }
# stderr of radio-status run for another station file
errors_for() { "$ROOT/bin/radio-status" --station "$1" 2>&1 >/dev/null || true; }
# A copy of the test station with one more line, at $W/stations/$1.conf
variant() { { cat "$ST"; echo "$2"; } >"$W/stations/$1.conf"; echo "$W/stations/$1.conf"; }
msk() { TZ=Europe/Moscow date -d "@$1" +%Y_%m_%d_%H_%M_%S; }
tone() { ffmpeg -loglevel error -y -f lavfi -i "sine=frequency=440:duration=$2" -b:a 128k -c:a libmp3lame "$1"; }
has_txxx() { python3 -I -c "from mutagen.id3 import ID3; import sys; sys.exit(0 if ID3(sys.argv[1]).getall('TXXX:' + sys.argv[2]) else 1)" "$1" "$2" 2>/dev/null; }

# Fake slots: 2-minute slots aligned to Moscow time, starting 30 minutes ago.
now=$(date +%s)
base=$(( (now - 1800) / 120 * 120 ))
for k in 0 1 2 3 4 5; do
    f="$W/out/$(msk $((base + k * 120))).mp3"
    tone "$f" 120
    touch -d "@$((base + k * 120 + 120))" "$f"
done
# A partial one (20 s in a 120 s slot) and a broken cue like streamripper's
p="$W/out/$(msk $((base + 6 * 120))).mp3"; tone "$p" 20; touch -d "@$((base + 6 * 120 + 20))" "$p"
printf 'FILE "x.mp3" MP3\n  TRACK 01 AUDIO\n    TITLE "\xff\xfe\xd0"\n    INDEX 01 00:00:00\n' >"${p%.mp3}.cue"
# A stream drop in slot 7: 40 s recorded, then a retry 42 s in that runs to the slot end
d1="$W/out/$(msk $((base + 7 * 120))).mp3"; tone "$d1" 40; touch -d "@$((base + 7 * 120 + 40))" "$d1"
d2="$W/out/$(msk $((base + 7 * 120 + 42))).mp3"; tone "$d2" 78; touch -d "@$((base + 8 * 120))" "$d2"
# Songs: one already playing before slot 5, two changes inside it, one jingle
s5=$((base + 5 * 120))
{
    printf 'epoch\tlocal_time\tartist\ttitle\traw\n'
    printf '%s\tx\tКино\tГруппа крови\tКино - Группа крови\n' $((s5 - 30))
    printf '%s\tx\t\tJINGLE\tJINGLE\n' $((s5 + 40))
    printf '%s\tx\tМара\tАдмиралъ\tМара - Адмиралъ\n' $((s5 + 45))
} >"$W/out/tracks.tsv"
echo $((base + 300)) >"$STATE/cutover"   # slot 0 is "before the cutover"

echo "== config"
check "state, log and song list default inside the station's folders" \
    '[[ $(cfg STATE_DIR) == "$STATE" && $(cfg LOG_FILE) == "$STATE/recorder.log" && $(cfg TRACKS_LOG) == "$W/out/tracks.tsv" ]]'
check "--station takes a path and names the station after the file" '[[ $("$ROOT/bin/radio-status" --station "$ST" | grep ^Station:) == *"test ($ST)"* ]]'
check "stream URL comes from the station" '[[ $(cfg STREAM_URL) == http://127.0.0.1:9/stream.mp3 ]]'
check "repo's nashe station has the NASHE stream" '[[ $(grep ^STREAM_URL= "$ROOT/stations/nashe.conf") == *nashe1.hostingradio.ru*nashe-128.mp3* ]]'
check "missing STREAM_URL refused" '[[ $(errors_for "$(variant nourl STREAM_URL=)") == *"STREAM_URL is not set"* ]]'
check "non-http URL refused" '[[ $(errors_for "$(variant badurl "FALLBACK_URLS=\"file:///etc/passwd\"")") == *"not an http(s) URL"* ]]'
cp "$ST" "$W/stations/ww.conf"; chmod 666 "$W/stations/ww.conf"
check "world-writable config refused" '[[ $(errors_for "$W/stations/ww.conf") == *world-writable* ]]'
check "unknown NAMING_TZ refused" '[[ $(errors_for "$(variant badtz NAMING_TZ=Mars/Olympus)") == *"not a known time zone"* ]]'
# Two stations: a recording running for one doesn't count for the other.
other=$(variant other "OUT_DIR=\"$W/out\"")
flock "$STATE/record.lock" sleep 3 &
sleep 0.5
check "stations don't share locks" \
    '[[ $(RADIO_STATION="$other" bash -c ". \"$ROOT/lib/common.sh\"; load_config; recording_active && echo busy || echo free") == free ]]'
wait

echo "== radio-tag --dry-run"
"$ROOT/bin/radio-tag" --dry-run | sed 's/^/  /'
check "dry run changes nothing" '[[ ! -e "$W/out/$(msk $((base + 5 * 120))).lrc" ]]'

echo "== radio-tag"
"$ROOT/bin/radio-tag" >/dev/null
f5="$W/out/$(msk "$s5").mp3"
check "partial recording deleted" '[[ ! -e "$p" && ! -e "${p%.mp3}.cue" ]]'
check "both halves of a stream drop kept" '[[ -e "$d1" && -e "$d2" ]]'
check "pre-cutover recording left for backfill" '! has_txxx "$W/out/$(msk "$base").mp3" radio_tagged'
check ".lrc written with songs, jingle skipped" 'grep -q "Мара – Адмиралъ" "${f5%.mp3}.lrc" && grep -q "^\[00:00.00\]Кино – Группа крови" "${f5%.mp3}.lrc" && ! grep -q JINGLE "${f5%.mp3}.lrc"'
python3 -I - "$f5" <<'EOF' >"$W/tags.txt"
import sys
from mutagen.id3 import ID3
t = ID3(sys.argv[1])
print("TITLE", t["TIT2"].text[0]); print("ALBUM", t["TALB"].text[0]); print("ARTIST", t["TPE1"].text[0])
c = t.getall("COMM")[0]
print("COMMENT", c.lang, c.text[0].replace("\n", " | "))
for c in t.getall("CHAP"):
    print("CHAP", c.element_id, c.start_time, c.end_time, c.sub_frames["TIT2"].text[0])
EOF
sed 's/^/  /' "$W/tags.txt"
check "artist and album default to the station name" 'grep -qx "ARTIST Test FM" "$W/tags.txt" && grep -qx "ALBUM Test FM $(TZ=Europe/Moscow date -d "@$s5" +%Y-%m)" "$W/tags.txt"'
check "comment has all 3 songs incl. jingle, in TAG_LANG" 'grep -q "COMMENT rus 00:00 Кино – Группа крови | 00:40 JINGLE | 00:45 Мара – Адмиралъ" "$W/tags.txt"'
check "2 chapters, second starts at 45 s" '[[ $(grep -c ^CHAP "$W/tags.txt") == 2 ]] && grep -q "CHAP ch001 45000" "$W/tags.txt"'

echo "== radio-prune (limit 4 files)"
"$ROOT/bin/radio-prune" | sed 's/^/  /'
check "4 slots left (5 files: both halves of the drop count once), oldest gone" \
    '[[ $(ls "$W/out"/*.mp3 | wc -l) == 5 && -e "$d1" && -e "$d2" && ! -e "$W/out/$(msk "$base").mp3" ]]'
check "tracks.tsv kept" '[[ -s "$W/out/tracks.tsv" ]]'

echo "== radio-backfill (from UTC names)"
sed -i 's/^RETENTION_MAX_FILES=4/RETENTION_MAX_FILES=0/' "$ST"
check "backfill needs --from-tz" '[[ $("$ROOT/bin/radio-backfill" 2>&1 >/dev/null || true) == *"--from-tz is required"* ]]'
old="$W/out/$(TZ=UTC date -d "@$((base - 600))" +%Y_%m_%d_%H_%M_%S).mp3"
tone "$old" 120; touch -d "@$((base - 480))" "$old"
"$ROOT/bin/radio-backfill" --from-tz UTC | sed 's/^/  /'
new="$W/out/$(msk $((base - 600))).mp3"
check "old file renamed to Moscow time and tagged" '[[ -e "$new" && ! -e "$old" ]] && has_txxx "$new" radio_tz && has_txxx "$new" radio_tagged'
"$ROOT/bin/radio-backfill" --from-tz UTC >/dev/null
check "second backfill run renames nothing" '[[ -e "$new" ]]'

echo "== radio-backfill with tagging off, run twice"
old2="$W/out/$(TZ=UTC date -d "@$((base - 14400))" +%Y_%m_%d_%H_%M_%S).mp3"
tone "$old2" 120; touch -d "@$((base - 14280))" "$old2"
echo TAG_ENABLED=no >>"$ST"
"$ROOT/bin/radio-backfill" --from-tz UTC >/dev/null
"$ROOT/bin/radio-backfill" --from-tz UTC >/dev/null
sed -i '/^TAG_ENABLED=no$/d' "$ST"
# Read as UTC, the Moscow name would map to base-3600: it must not have moved there.
check "renamed exactly once" '[[ -e "$W/out/$(msk $((base - 14400))).mp3" && ! -e "$old2" && ! -e "$W/out/$(msk $((base - 3600))).mp3" ]]'

echo "== radio-backfill after an interrupted run"
"$ROOT/bin/radio-backfill" --from-tz UTC >/dev/null
check "renamed but untagged recording gets tagged" 'has_txxx "$W/out/$(msk $((base - 14400))).mp3" radio_tagged'
old3="$W/out/$(TZ=UTC date -d "@$((base - 1200))" +%Y_%m_%d_%H_%M_%S).mp3"
tone "$old3" 120; touch -d "@$((base - 1080))" "$old3"
NAMING_TZ=Europe/Moscow python3 -I "$ROOT/lib/tagger.py" rename --from-tz UTC "$old3" >/dev/null 2>&1   # ...and stop here
new3="$W/out/$(msk $((base - 1200))).mp3"
"$ROOT/bin/radio-backfill" --from-tz UTC >/dev/null
check "same for one renamed just before the cutover" '[[ -e "$new3" && ! -e "$old3" ]] && has_txxx "$new3" radio_tagged'

echo "== Plex refresh"
# A fake Plex that records the token it got, and whether any process had it on its command line.
(umask 077; echo "tok$RANDOM$RANDOM" >"$W/plex.token")
rm -f "$W/plex.port" "$W/plex.seen"
python3 -I "$ROOT/tests/fake_plex.py" "$W" &
for _ in $(seq 50); do [[ -s "$W/plex.port" ]] && break; sleep 0.1; done
plex=$(variant plex "PLEX_REFRESH=yes
PLEX_SECTION_ID=1
PLEX_URL=http://127.0.0.1:$(<"$W/plex.port")
PLEX_TOKEN_FILE=$W/plex.token
STATE_DIR=$STATE")
RADIO_STATION="$plex" bash -c '. "$1/lib/common.sh"; load_config; plex_refresh' _ "$ROOT"
wait
check "token sent as a header, never on a command line" '[[ "$(<"$W/plex.seen")" == "$(<"$W/plex.token") leaked=False" ]]'

cp "$W/plex.token" "$W/open.token"; chmod 644 "$W/open.token"
refresh_log() { RADIO_STATION="$1" DRY_RUN=yes bash -c '. "$1/lib/common.sh"; load_config; plex_refresh' _ "$ROOT"; }
plex_open=$(variant plexopen "PLEX_REFRESH=yes
PLEX_SECTION_ID=1
PLEX_TOKEN_FILE=$W/open.token")
plex_http=$(variant plexhttp "PLEX_REFRESH=yes
PLEX_SECTION_ID=1
PLEX_URL=http://plex.example:32400
PLEX_TOKEN_FILE=$W/plex.token")
check "token file open to others refused" '[[ $(refresh_log "$plex_open") == *"open to other users"* ]]'
check "plain http to a remote Plex refused" '[[ $(refresh_log "$plex_http") == *"must be https"* ]]'

echo "== radio-record (12 s, from a local https station)"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$W/key.pem" -out "$W/cert.pem" -days 2 \
    -subj /CN=localhost -addext subjectAltName=DNS:localhost 2>/dev/null
tone "$W/loop.mp3" 20
rm -f "$W/stream.port" "$W/http.port"
python3 -I "$ROOT/tests/fake_stream.py" "$W" "$W/loop.mp3" 2>/dev/null &
stream_pid=$!
python3 -I "$ROOT/tests/fake_stream.py" "$W" "$W/loop.mp3" http 2>/dev/null &
http_pid=$!
for _ in $(seq 50); do [[ -s "$W/stream.port" && -s "$W/http.port" ]] && break; sleep 0.1; done
url="https://localhost:$(<"$W/stream.port")/live.mp3"
mkdir -p "$W/rec_ok" "$W/rec_bad" "$W/rec_http" "$W/rec_redir"
rec_ok=$(variant rec_ok "OUT_DIR=$W/rec_ok
STREAM_URL=$url
TLS_CA_FILE=$W/cert.pem")
rec_bad=$(variant rec_bad "OUT_DIR=$W/rec_bad
STREAM_URL=$url")
rec_http=$(variant rec_http "OUT_DIR=$W/rec_http
STREAM_URL=http://127.0.0.1:$(<"$W/http.port")/live.mp3")
rec_redir=$(variant rec_redir "OUT_DIR=$W/rec_redir
STREAM_URL=http://127.0.0.1:$(<"$W/http.port")/redirect")
timeout 12 "$ROOT/bin/radio-record" --station "$rec_http" & r3=$!
timeout 12 "$ROOT/bin/radio-record" --station "$rec_redir" & r4=$!
timeout 12 "$ROOT/bin/radio-record" --station "$rec_ok" & r1=$!
timeout 12 "$ROOT/bin/radio-record" --station "$rec_bad" & r2=$!
wait "$r1" "$r2" "$r3" "$r4" || true
kill "$stream_pid" "$http_pid" 2>/dev/null || true
seconds() { python3 -I -c 'import sys; from mutagen.mp3 import MP3; print(int(sum(MP3(f).info.length for f in sys.argv[1:])))' "$@"; }
check "trusted https stream recorded" '(( $(seconds "$W/rec_ok"/*.mp3) >= 7 ))'
check "plain http stream recorded" '(( $(seconds "$W/rec_http"/*.mp3) >= 7 ))'
check "redirect not followed" '[[ -z "$(ls "$W/rec_redir" | grep mp3)" ]]'
check "untrusted certificate refused, nothing recorded" \
    '[[ -z "$(ls "$W/rec_bad" | grep mp3)" ]] && grep -q "ffmpeg stopped with code" "$HOME/.local/state/radio-recorder/rec_bad/recorder.log"'

echo "== alert pings"
rm -f "$W/hc.port" "$W/pings"
python3 -I "$ROOT/tests/fake_healthcheck.py" "$W" 2>/dev/null &
hc_pid=$!
for _ in $(seq 50); do [[ -s "$W/hc.port" ]] && break; sleep 0.1; done
hc="https://localhost:$(<"$W/hc.port")"
# A station of its own with one fresh recording and no cutover, so it has no problems.
mkdir -p "$W/hc_out"
hc_st=$(variant hc "OUT_DIR=$W/hc_out
DISK_MIN_FREE_GB=0
HEALTHCHECK_URL_FILE=$W/hc.ping")
ping_run() { CURL_CA_BUNDLE="$W/cert.pem" "$ROOT/bin/radio-status" --station "$hc_st" --check --ping "$@" 2>&1 || true; }
hc_log="$HOME/.local/state/radio-recorder/hc/recorder.log"
ping_run >/dev/null
check "no URL file, no ping" '[[ ! -e "$W/pings" ]]'
(umask 077; echo "$hc/secret-id" >"$W/hc.ping")
check "dry run shows the ping but doesn't send it" '[[ $(ping_run --dry-run) == *"would send alert ping"* && ! -e "$W/pings" ]]'
ping_run >/dev/null
check "problem sent to /fail with its text, URL not on a command line" 'grep -q "^/secret-id/fail leaked=False .*hc: no recordings in" "$W/pings"'
touch "$W/hc_out/$(msk "$now").mp3"; ping_run >/dev/null
check "recovery sent to the plain URL" 'tail -n 1 "$W/pings" | grep -q "^/secret-id leaked=False .*no problems"'
n=$(wc -l <"$W/pings")
chmod 644 "$W/hc.ping"; ping_run >/dev/null; chmod 600 "$W/hc.ping"
check "URL file open to others refused" '[[ $(wc -l <"$W/pings") == "$n" ]] && grep -q "closed to other users" "$hc_log"'
echo "http://localhost/secret-id" >"$W/hc.ping"; ping_run >/dev/null
check "plain http ping URL refused" 'grep -q "hold an https:// ping URL" "$hc_log"'
echo "$hc/wrong-id" >"$W/hc.ping"; ping_run >/dev/null
check "unknown ping URL noticed" 'grep -q "not accepted: OK (not found)" "$hc_log"'
kill "$hc_pid"; wait "$hc_pid" 2>/dev/null || true
echo "$hc/secret-id" >"$W/hc.ping"; ping_run >/dev/null
check "unreachable server logged, URL kept out of the log" 'grep -q "could not be sent" "$hc_log" && ! grep -q secret-id "$hc_log"'
check "low disk space is a problem" '[[ $(errors_for "$(variant disk DISK_MIN_FREE_GB=x)") == *DISK_MIN_FREE_GB* && $("$ROOT/bin/radio-status" --station "$(variant disk DISK_MIN_FREE_GB=99999999)" --check || true) == *"almost full"* ]]'

echo "== hostile input"
echo untouched >"$W/victim"; mkdir -p "$W/links"
ln -s "$W/victim" "$W/links/tracks.tsv"
check "symlinked song list refused" '[[ $(errors_for "$(variant links "OUT_DIR=$W/links")") == *"is a symlink"* && $(<"$W/victim") == untouched ]]'
mkdir -p "$W/evil"; echo "now[\$(touch $W/evil/ran)]" >"$W/evil/cutover"
evil=$(variant evil "STATE_DIR=$W/evil")
"$ROOT/bin/radio-status" --station "$evil" >/dev/null 2>&1 || true
check "code in the cutover file is not run" '[[ ! -e "$W/evil/ran" ]]'
check "song logger: escape codes, title floods, redirects" 'python3 -I "$ROOT/tests/test_nowplaying.py"'

echo "== radio-status"
"$ROOT/bin/radio-status" | sed 's/^/  /'

echo
[[ $fail == 0 ]] && echo "ALL PASSED ($W)" || { echo "SOME FAILED ($W)"; exit 1; }
