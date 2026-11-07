#!/usr/bin/env bash
#
# album2mp4.sh — turn a public iCloud shared album into an MP4 with a song
# (e.g. one of your rips) as its only audio track.
#
# WHAT IT DOES, STEP BY STEP:
#   1. Looks the album up through iCloud's public CloudKit web API (the same
#      calls photos.icloud.com makes) — no Apple ID sign-in needed, as long as
#      the album is shared by public link.
#   2. Downloads every item at original quality (the edited version if the item
#      was edited), in the album's date order.
#   3. Builds the picture track:
#        - album is ONE video  -> that video is used as-is (no re-encode, no
#          quality loss);
#        - anything else       -> each photo is shown PHOTO_SECS seconds and
#          each video plays in full, all fitted onto one canvas (portrait or
#          landscape, whichever most items are) over a blurred fill, then
#          joined together.
#   4. Adds the song as the ONLY audio track (the videos' own sound is dropped)
#      with a short fade-in and a FADE-second fade-out.
#
# LENGTH (FIT):
#   FIT=video (default) the MP4 is as long as the pictures; the song is cut
#                       and faded out at the end.
#   FIT=audio           the MP4 is as long as the song; the pictures loop.
#
# REQUIREMENTS: ffmpeg/ffprobe, curl, python3, sips (built into macOS; converts
# HEIC photos).
#
# USAGE:
#   ./album2mp4.sh <shared-album-url> <song.mp3> [output.mp4]
#   FIT=audio ./album2mp4.sh <url> <song.mp3>      # loop pictures to song length
#   PHOTO_SECS=6 ./album2mp4.sh <url> <song.mp3>   # slower slideshow
#   KEEP=1 ./album2mp4.sh ...                      # keep the work folder
# Without an output path the MP4 goes next to the song, named
# "<album title> - <song name>.mp4".
#
set -euo pipefail
export LC_ALL=C   # period decimals for awk/ffmpeg (this Mac's locale uses a comma)

# ---- config ----------------------------------------------------------------
FIT="${FIT:-video}"                 # video | audio
PHOTO_SECS="${PHOTO_SECS:-4}"       # seconds per photo
FADE="${FADE:-3}"                   # audio fade-out seconds
FPS="${FPS:-30}"
AUDIO_BITRATE="${AUDIO_BITRATE:-256k}"
CRF="${CRF:-18}"                    # x264 quality for the slideshow path
KEEP="${KEEP:-0}"
# ----------------------------------------------------------------------------

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo ">> $*" >&2; }

[[ $# -ge 2 && $# -le 3 ]] || { sed -n '3,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 1; }
URL="$1"; AUDIO="$2"; OUT="${3:-}"
[[ -f "$AUDIO" ]] || die "song not found: $AUDIO"
[[ "$FIT" == video || "$FIT" == audio ]] || die "FIT must be 'video' or 'audio'"
for t in ffmpeg ffprobe curl python3 sips; do command -v "$t" >/dev/null || die "missing $t"; done

# Album token = last path segment (photos.icloud.com/shared/album/<token>/).
TOKEN="$(printf '%s' "$URL" | sed -E 's|[?#].*$||; s|/+$||; s|.*/||')"
[[ "$TOKEN" =~ ^[A-Za-z0-9_-]{10,}$ ]] || die "can't find the album token in: $URL"

WORK="$(mktemp -d -t album2mp4.XXXXXX)"
ITEMS="$WORK/items"; SEGS="$WORK/segs"; mkdir -p "$ITEMS" "$SEGS"
cleanup() { if [[ "$KEEP" == 1 ]]; then log "work folder kept: $WORK"; else rm -rf "$WORK"; fi; }
trap cleanup EXIT

dur() { ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 "$1"; }

# ---- 1. list the album -----------------------------------------------------
# Prints "TITLE<TAB>title", then one "kind<TAB>ext<TAB>url" line per item.
log "Reading album $TOKEN"
python3 -I - "$TOKEN" > "$WORK/manifest.tsv" <<'PY'
import json, subprocess, sys, urllib.parse

token = sys.argv[1]
CK = "https://{host}/database/1/com.apple.photos.cloud/production/{scope}/records/{op}"

def post(url, body):
    out = subprocess.run(
        ["curl", "-sS", "--fail", "-X", "POST", "-H", "Content-Type: text/plain",
         "-H", "Origin: https://photos.icloud.com", "--data-binary", json.dumps(body), url],
        check=True, capture_output=True).stdout
    return json.loads(out)

q = "remapEnums=true&sharing_url_key=" + token
res = post(CK.format(host="ckdatabasews.icloud.com", scope="public", op="resolve") + "?" + q,
           {"shortGUIDs": [{"value": token}]})["results"][0]
if "zoneID" not in res:
    sys.exit("album not found or not public: %s" % res.get("reason", res))
share = res.get("share", {}).get("fields", {})
title = share.get("cloudkit.title", {}).get("value") or token
access = res["anonymousPublicAccess"]
host = access["databasePartition"].split("//", 1)[1].split(":")[0]
zone = res["zoneID"]
qurl = (CK.format(host=host, scope="shared", op="query") + "?" + q +
        "&publicAccessAuthToken=" + urllib.parse.quote(access["token"], safe=""))

assets, masters, marker = [], {}, None
while True:
    body = {"query": {"recordType": "CPLAssetAndMasterByAssetDateWithoutHiddenOrDeleted",
                      "filterBy": [
                          {"fieldName": "direction", "comparator": "EQUALS",
                           "fieldValue": {"type": "STRING", "value": "ASCENDING"}},
                          {"fieldName": "startRank", "comparator": "EQUALS",
                           "fieldValue": {"type": "INT64", "value": 0}}]},
            "zoneID": zone, "resultsLimit": 200}
    if marker:
        body["continuationMarker"] = marker
    page = post(qurl, body)
    for r in page.get("records", []):
        if r.get("recordType") == "CPLAsset":
            assets.append(r)
        elif r.get("recordType") == "CPLMaster":
            masters[r["recordName"]] = r
    marker = page.get("continuationMarker")
    if not marker:
        break

VIDEO_TYPES = ("movie", "mpeg-4", "video")
def kind_of(uti):
    return "video" if any(v in (uti or "").lower() for v in VIDEO_TYPES) else "image"

def ext_of(uti):
    u = (uti or "").lower()
    for k, e in (("quicktime", "mov"), ("mpeg-4", "mp4"), ("heic", "heic"), ("heif", "heic"),
                 ("png", "png"), ("jpeg", "jpg"), ("tiff", "tif"), ("gif", "gif")):
        if k in u:
            return e
    return "bin"

def sortkey(a):
    f = a.get("fields", {})
    return (f.get("assetDate", {}).get("value", 0), a["recordName"])

print("TITLE\t" + title.replace("\t", " ").replace("\n", " "))
seen = set()
for a in sorted(assets, key=sortkey):
    af = a.get("fields", {})
    mref = af.get("masterRef", {}).get("value", {}).get("recordName")
    m = masters.get(mref)
    if not m or mref in seen:
        continue
    seen.add(mref)
    mf = m["fields"]
    kind = kind_of(mf.get("itemType", {}).get("value"))
    # Prefer the edited rendition if the item was edited in Photos.
    if kind == "video" and "resVidFullRes" in af:
        res_, uti = af["resVidFullRes"], af.get("resVidFullFileType", {}).get("value", "mov")
    elif kind == "image" and "resJPEGFullRes" in af:
        res_, uti = af["resJPEGFullRes"], "public.jpeg"
    else:
        res_, uti = mf["resOriginalRes"], mf.get("resOriginalFileType", {}).get("value") \
                                          or mf.get("itemType", {}).get("value")
    url = res_["value"]["downloadURL"].replace("${f}", "item")
    print("%s\t%s\t%s" % (kind, ext_of(uti), url))
PY

ALBUM_TITLE="$(head -1 "$WORK/manifest.tsv" | cut -f2-)"
N=$(($(wc -l < "$WORK/manifest.tsv") - 1))
(( N > 0 )) || die "album is empty"
log "Album \"$ALBUM_TITLE\": $N item(s)"

if [[ -z "$OUT" ]]; then
  SONG="$(basename "${AUDIO%.*}")"
  OUT="$(dirname "$AUDIO")/${ALBUM_TITLE//\//-} - ${SONG}.mp4"
fi

# ---- 2. download -----------------------------------------------------------
FILES=(); KINDS=()
i=0
while IFS=$'\t' read -r kind ext url; do
  i=$((i + 1)); f="$ITEMS/$(printf '%03d' "$i").$ext"
  log "Downloading $i/$N ($kind)"
  curl -sS --fail -o "$f" "$url" || die "download failed for item $i"
  FILES+=("$f"); KINDS+=("$kind")
done < <(tail -n +2 "$WORK/manifest.tsv")

# ---- 3. picture track ------------------------------------------------------
if (( N == 1 )) && [[ "${KINDS[0]}" == video ]]; then
  VISUAL="${FILES[0]}"                      # used untouched
else
  # Canvas: portrait or landscape by majority of items.
  portrait=0
  for idx in "${!FILES[@]}"; do
    f="${FILES[$idx]}"
    if [[ "${KINDS[$idx]}" == image ]]; then
      jpg="${f%.*}.conv.jpg"
      sips -s format jpeg "$f" --out "$jpg" >/dev/null 2>&1 || die "can't convert ${f##*/}"
      FILES[$idx]="$jpg"; f="$jpg"
    fi
    # Display size after rotation metadata.
    wh=$(ffprobe -v error -select_streams v:0 -show_entries stream=width,height:stream_side_data=rotation \
           -of default=nw=1 "$f" | awk -F= '/^width/{w=$2}/^height/{h=$2}/^rotation/{r=$2}
           END{if(r==90||r==-90||r==270||r==-270){t=w;w=h;h=t}; print w, h}')
    read -r w h <<< "$wh"
    (( h > w )) && portrait=$((portrait + 1))
  done
  if (( portrait * 2 >= N )); then W=1080; H=1920; else W=1920; H=1080; fi
  log "Building slideshow on a ${W}x${H} canvas"

  VF="split[a][b];[a]scale=${W}:${H}:force_original_aspect_ratio=increase,crop=${W}:${H},boxblur=40:5[bg];\
[b]scale=${W}:${H}:force_original_aspect_ratio=decrease[fg];[bg][fg]overlay=(W-w)/2:(H-h)/2,\
setsar=1,fps=${FPS},format=yuv420p"
  : > "$WORK/concat.txt"
  for idx in "${!FILES[@]}"; do
    f="${FILES[$idx]}"; seg="$SEGS/$(printf '%03d' "$idx").mp4"
    log "Rendering item $((idx + 1))/$N"
    if [[ "${KINDS[$idx]}" == image ]]; then
      ffmpeg -v error -y -loop 1 -t "$PHOTO_SECS" -i "$f" -filter_complex "$VF" \
        -c:v libx264 -crf "$CRF" -preset medium -an "$seg"
    else
      ffmpeg -v error -y -i "$f" -filter_complex "$VF" \
        -c:v libx264 -crf "$CRF" -preset medium -an "$seg"
    fi
    echo "file '$seg'" >> "$WORK/concat.txt"
  done
  VISUAL="$WORK/visual.mp4"
  ffmpeg -v error -y -f concat -safe 0 -i "$WORK/concat.txt" -c copy "$VISUAL"
fi

# ---- 4. add the song -------------------------------------------------------
V=$(dur "$VISUAL"); A=$(dur "$AUDIO")
if [[ "$FIT" == audio ]]; then LEN="$A"; LOOP=(-stream_loop -1); else LEN="$V"; LOOP=(); fi
# Shorter of the song and the target length gets the fade-out at its end.
END=$(awk -v l="$LEN" -v a="$A" 'BEGIN{printf "%.3f", (a < l ? a : l)}')
FADE_ST=$(awk -v e="$END" -v f="$FADE" 'BEGIN{s=e-f; printf "%.3f", (s < 0 ? 0 : s)}')

VCODEC=$(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$VISUAL")
TAG=(); [[ "$VCODEC" == hevc ]] && TAG=(-tag:v hvc1)   # so QuickTime/iOS play HEVC

mkdir -p "$(dirname "$OUT")"
log "Writing $(basename "$OUT") (${LEN%.*}s, FIT=$FIT)"
ffmpeg -v error -y ${LOOP[@]+"${LOOP[@]}"} -i "$VISUAL" -i "$AUDIO" \
  -map 0:v:0 -map 1:a:0 -c:v copy ${TAG[@]+"${TAG[@]}"} \
  -c:a aac -b:a "$AUDIO_BITRATE" -af "afade=t=in:d=1,afade=t=out:st=${FADE_ST}:d=${FADE}" \
  -t "$LEN" -movflags +faststart "$OUT"

echo "$OUT"
