#!/usr/bin/env bash
#
# rec-spotify.sh — record the track currently loaded in Spotify into a clean,
# tagged 320 kbps MP3 (correct title/artist/album, embedded cover art, exact
# length, no crackle).
#
# >> FOR PERSONAL, PRIVATE USE ONLY. Recording Spotify breaks their Terms of
#    Service. Don't share or redistribute the files.
#
# WHAT IT DOES, STEP BY STEP:
#   1. Reads the song's details from Spotify (title, artist, album, length, art).
#   2. Forces the BlackHole virtual audio device to 44.1 kHz so it matches
#      Spotify exactly — a sample-rate mismatch is what caused dropped samples
#      and crackle, so this is essential, not cosmetic.
#   3. Temporarily routes your Mac's sound (output AND input) into BlackHole.
#      You won't hear anything during the recording — that's expected.
#      It also sets BlackHole's volume and Spotify's own volume slider to 100 so
#      the rip is recorded at full level (Spotify's slider is put back after).
#   4. Plays the track from the start and records it with ./recorder, a small
#      real-time audio capture tool that (unlike ffmpeg's built-in capture) does
#      NOT drop samples on a virtual device.
#   5. Waits for the track to finish, restores your normal speakers/mic, then
#      uses ffmpeg to trim the silence, cut to the exact length, encode to MP3,
#      and write the tags + cover art.
#
# REQUIREMENTS (see README.md): BlackHole 2ch, switchaudio-osx, ffmpeg, and the
# helpers ./recorder (compiled: swiftc -O recorder.swift -o recorder) and
# ./set_device_rate.swift. Your terminal app needs Microphone permission.
#
# USAGE:
#   ./rec-spotify.sh                       # record what's loaded in Spotify now
#   OUTDIR=~/Music/Rips ./rec-spotify.sh   # save somewhere else
#   BITRATE=256k ./rec-spotify.sh          # different bitrate
# (Don't play other audio while it records, or it will be mixed in.)
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---- config ----------------------------------------------------------------
CAPTURE_DEV="${CAPTURE_DEV:-BlackHole 2ch}"
OUTDIR="${OUTDIR:-$HOME/Music/SpotifyRips}"
CAP_RATE="${CAP_RATE:-44100}"                # match Spotify's 44.1 kHz source
BITRATE="${BITRATE:-320k}"
CAPTURE_VOL="${CAPTURE_VOL:-100}"            # BlackHole device volume during capture
SPOTIFY_VOL="${SPOTIFY_VOL:-100}"            # Spotify slider during capture (restored after)
POLL="0.4"                                   # seconds between Spotify state polls
RECORDER="$SCRIPT_DIR/recorder"
SETRATE="$SCRIPT_DIR/set_device_rate.swift"
# ----------------------------------------------------------------------------

die() { echo "ERROR: $*" >&2; exit 1; }

spotify() { osascript -e "tell application \"Spotify\" to $1"; }

# One combined poll -> "position|state|trackid"; empty on transient failure.
poll_state() {
  osascript <<'APPLESCRIPT' 2>/dev/null
tell application "Spotify"
  return (player position as string) & "|" & (player state as string) & "|" & (id of current track)
end tell
APPLESCRIPT
}
track_info() {
  osascript <<'APPLESCRIPT'
tell application "Spotify"
  set t to current track
  set out to (name of t) & tab & (artist of t) & tab & (album of t) & tab & ¬
    (album artist of t) & tab & (duration of t) & tab & (track number of t) & tab & ¬
    (artwork url of t) & tab & (id of t)
  return out
end tell
APPLESCRIPT
}

sanitize() { printf '%s' "$1" | tr '/:' '__' | sed 's/[[:cntrl:]]//g'; }

# ---- preflight -------------------------------------------------------------
command -v ffmpeg >/dev/null            || die "ffmpeg not found"
command -v SwitchAudioSource >/dev/null || die "SwitchAudioSource not found (brew install switchaudio-osx)"
[ -x "$RECORDER" ] || die "recorder binary missing — build it: swiftc -O '$SCRIPT_DIR/recorder.swift' -o '$RECORDER'"
[ -f "$SETRATE" ]  || die "set_device_rate.swift missing in $SCRIPT_DIR"
SwitchAudioSource -a 2>/dev/null | grep -qiF "$CAPTURE_DEV" \
  || die "Capture device '$CAPTURE_DEV' not found. Is BlackHole installed + machine rebooted?"
osascript -e 'application "Spotify" is running' | grep -qi true \
  || die "Spotify is not running."

mkdir -p "$OUTDIR"
TMP="$(mktemp -t spotrec.XXXXXX).caf"
COVER="$(mktemp -t spotcover.XXXXXX).jpg"
ORIG_OUT="$(SwitchAudioSource -c)"
ORIG_IN="$(SwitchAudioSource -t input -c 2>/dev/null || true)"
ORIG_SPOT_VOL="$(spotify "sound volume" 2>/dev/null || true)"
RECPID=""

restore_spotify_volume() {
  [ -n "$ORIG_SPOT_VOL" ] && spotify "set sound volume to $ORIG_SPOT_VOL" >/dev/null 2>&1 || true
}

cleanup() {
  [ -n "$RECPID" ] && kill -INT "$RECPID" 2>/dev/null || true
  spotify "pause" 2>/dev/null || true
  restore_spotify_volume
  SwitchAudioSource -s "$ORIG_OUT" >/dev/null 2>&1 || true
  [ -n "$ORIG_IN" ] && SwitchAudioSource -t input -s "$ORIG_IN" >/dev/null 2>&1 || true
  rm -f "$TMP" "$COVER" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

# ---- read metadata ---------------------------------------------------------
IFS=$'\t' read -r TITLE ARTIST ALBUM ALBUM_ARTIST DUR_MS TRACKNO ART_URL TRACK_ID < <(track_info)
[ -n "$TITLE" ] || die "No current track in Spotify."
[ -n "$ALBUM_ARTIST" ] || ALBUM_ARTIST="$ARTIST"
DUR_S=$(LC_ALL=C awk "BEGIN{printf \"%.3f\", $DUR_MS/1000}")    # period decimal (ffmpeg -t)
CAP_S=$(LC_ALL=C awk "BEGIN{printf \"%d\", ($DUR_MS/1000)+15}") # wall-clock backstop (see loop)
echo ">> $ARTIST — $TITLE  [${DUR_S}s]"

# ---- cue + route audio to BlackHole at matched rate ------------------------
spotify "pause"
spotify "set player position to 0"
swift "$SETRATE" "$CAPTURE_DEV" "$CAP_RATE" >/dev/null 2>&1 || true
SwitchAudioSource -s "$CAPTURE_DEV" >/dev/null              # default OUTPUT
SwitchAudioSource -t input -s "$CAPTURE_DEV" >/dev/null     # default INPUT
swift "$SETRATE" "$CAPTURE_DEV" "$CAP_RATE" >/dev/null 2>&1 || true   # re-assert after switch
echo ">> routed to $CAPTURE_DEV @ ${CAP_RATE}Hz (recording silently)"

# ---- volume prep: full level into the recorder -----------------------------
# Both Spotify's own slider and the BlackHole device volume scale the captured
# signal, so anything below 100 makes a quiet rip (50% + 69% cost ~25 dB once).
# BlackHole is now the default output, so "output volume" is BlackHole's. It only
# affects capture, so it is left at full. Spotify's slider is restored after.
osascript -e "set volume output volume $CAPTURE_VOL" -e 'set volume without output muted' >/dev/null 2>&1 || true
spotify "set sound volume to $SPOTIFY_VOL" >/dev/null 2>&1 || true
CUR_DEV_VOL="$(osascript -e 'output volume of (get volume settings)' 2>/dev/null || echo '?')"
CUR_SPOT_VOL="$(spotify "sound volume" 2>/dev/null || echo '?')"
echo ">> levels: $CAPTURE_DEV=$CUR_DEV_VOL  Spotify=$CUR_SPOT_VOL (was ${ORIG_SPOT_VOL:-?}, restored after)"
[ "$CUR_DEV_VOL" = "$CAPTURE_VOL" ] && [ "$CUR_SPOT_VOL" = "$SPOTIFY_VOL" ] \
  || echo ">> WARNING: couldn't set full volume — the rip may come out quiet."

# ---- start capture ---------------------------------------------------------
"$RECORDER" "$TMP" 2>/dev/null &
RECPID=$!
# wait until the recorder is actually writing (file grows past the header)
for _ in $(seq 1 60); do
  [ -f "$TMP" ] && [ "$(stat -f%z "$TMP" 2>/dev/null || echo 0)" -gt 4096 ] && break
  sleep 0.1
done

# ---- play + wait for track end --------------------------------------------
# Stop when player position reaches the track duration (primary, robust), or
# Spotify advances to a different track, or playback stops. Transient osascript
# read failures are IGNORED so a flaky poll never ends a rip early. Backstop:
# wall-clock cap at DUR+15s.
spotify "play"
echo ">> playing… waiting for track to finish"
STALL=0; REASON="?"
START=$SECONDS
while true; do
  sleep "$POLL"
  [ $((SECONDS - START)) -ge "$CAP_S" ] && { REASON="wall-backstop"; break; }
  S="$(poll_state)"
  if [ -z "$S" ]; then
    STALL=$((STALL + 1)); [ "$STALL" -gt 25 ] && { REASON="lost-spotify"; break; }
    continue
  fi
  STALL=0
  POS="${S%%|*}"; REST="${S#*|}"; STATE="${REST%%|*}"; CUR_ID="${REST##*|}"
  POS="${POS//,/.}"   # locale may use comma decimal separator
  LC_ALL=C awk "BEGIN{exit !(($POS)+0.3 >= ($DUR_S))}" && { REASON="position-end"; break; }
  [ -n "$CUR_ID" ] && [ "$CUR_ID" != "$TRACK_ID" ] && { REASON="id-changed"; break; }
  [ "$STATE" = "stopped" ] && { REASON="state-stopped"; break; }
  kill -0 "$RECPID" 2>/dev/null || { REASON="recorder-died"; break; }
done

# ---- stop capture + restore ------------------------------------------------
WALL=$((SECONDS - START))
# Post-roll: keep capturing a few seconds past the natural end. The lead-in gap
# (recorder starts before Spotify actually outputs audio) is variable and gets
# stripped by silenceremove; without a tail margin that can clip the song's end.
# The -t DUR_S cap in the encode step discards this post-roll (and next-track bleed).
sleep "${POST_ROLL:-4}"
kill -INT "$RECPID" 2>/dev/null || true
wait "$RECPID" 2>/dev/null || true
RECPID=""
spotify "pause"
restore_spotify_volume
SwitchAudioSource -s "$ORIG_OUT" >/dev/null
[ -n "$ORIG_IN" ] && SwitchAudioSource -t input -s "$ORIG_IN" >/dev/null 2>&1 || true
echo ">> stopped; audio devices restored (out=$ORIG_OUT)"
RAW_DUR="$(ffprobe -hide_banner -loglevel error -show_entries format=duration -of default=nw=1:nk=1 "$TMP" 2>/dev/null)"
echo ">> stop reason=$REASON  (captured ${RAW_DUR}s of ${DUR_S}s over ${WALL}s)"
LC_ALL=C awk "BEGIN{exit !(($RAW_DUR) < ($DUR_S) - 2)}" \
  && echo ">> WARNING: capture is shorter than the track — playback may have stalled."
[ -n "${DEBUG_KEEP:-}" ] && cp "$TMP" /tmp/lastrec.caf && echo ">> [debug] raw capture kept at /tmp/lastrec.caf"

# ---- cover art -------------------------------------------------------------
HAVE_ART=0
if [ -n "$ART_URL" ]; then
  curl -fsSL "$ART_URL" -o "$COVER" 2>/dev/null && [ -s "$COVER" ] && HAVE_ART=1 || true
fi

# ---- encode + tag ----------------------------------------------------------
# Capture is already clean 44.1 kHz PCM — no resampling. Just strip the lead-in
# gap and cap to the exact track length.
OUT="$OUTDIR/$(sanitize "$ARTIST") - $(sanitize "$TITLE").mp3"
LEAD_TRIM="silenceremove=start_periods=1:start_threshold=-50dB:start_silence=0.05"

if [ "$HAVE_ART" -eq 1 ]; then
  ffmpeg -hide_banner -loglevel error -y -i "$TMP" -i "$COVER" \
    -af "$LEAD_TRIM" -t "$DUR_S" \
    -map 0:a -map 1:v -c:a libmp3lame -b:a "$BITRATE" -id3v2_version 3 \
    -c:v copy -disposition:v attached_pic \
    -metadata title="$TITLE" -metadata artist="$ARTIST" -metadata album="$ALBUM" \
    -metadata album_artist="$ALBUM_ARTIST" -metadata track="$TRACKNO" \
    "$OUT"
else
  ffmpeg -hide_banner -loglevel error -y -i "$TMP" \
    -af "$LEAD_TRIM" -t "$DUR_S" \
    -c:a libmp3lame -b:a "$BITRATE" -id3v2_version 3 \
    -metadata title="$TITLE" -metadata artist="$ARTIST" -metadata album="$ALBUM" \
    -metadata album_artist="$ALBUM_ARTIST" -metadata track="$TRACKNO" \
    "$OUT"
fi

echo ">> wrote: $OUT"
ffprobe -hide_banner -loglevel error -show_entries format=duration -of default=nw=1:nk=1 "$OUT" \
  | awk '{printf ">> output duration: %.2fs (spotify reported '"$DUR_S"'s)\n", $1}'
