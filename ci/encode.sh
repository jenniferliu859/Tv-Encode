#!/usr/bin/env bash
set -euo pipefail

STATE_URL="https://ubiquitous-kulfi-0d2ac9.netlify.app/api/state"
RUN_NUM="${BUILDKITE_BUILD_NUMBER:-0}"

# ---- tools (skip if the image already has them) ----
if ! command -v ffmpeg >/dev/null || ! command -v python3 >/dev/null \
   || ! command -v zip >/dev/null || ! command -v wget >/dev/null; then
  SUDO=""; [ "$(id -u)" -eq 0 ] || SUDO="sudo"
  export DEBIAN_FRONTEND=noninteractive TZ=Etc/UTC
  $SUDO env DEBIAN_FRONTEND=noninteractive TZ=Etc/UTC apt-get update -qq
  $SUDO env DEBIAN_FRONTEND=noninteractive TZ=Etc/UTC apt-get install -y -qq \
    ffmpeg python3 zip wget curl ca-certificates tzdata
fi

# ---- inputs from the block step ----
md() { buildkite-agent meta-data get "$1" --default "$2"; }
RUN_TEST=$(md run_test true)
export TEST_CRFS=$(md test_crfs "23,24,25,26")
export FRESH_ONLY=$(md fresh_only false)
export DEFAULT_CRF=$(md default_crf 23)
export POLL_MINUTES=$(md poll_minutes 180)

mkdir -p dl work logs
source ci/fm.sh
FM_SERVER=$(fm_server)
echo "FileMirage server: $FM_SERVER"

# ---- always upload logs on exit ----
upload_logs() {
  local rc=$?
  set +e
  cp work/test/*.log work/test/summary.txt work/crf.txt logs/ 2>/dev/null
  if [ -n "$(ls -A logs 2>/dev/null)" ]; then
    zip -qr "logs-${RUN_NUM}.zip" logs
    buildkite-agent artifact upload "logs/*" 2>/dev/null
    if [ -n "${FILEMIRAGE_API_TOKEN:-}" ] && \
       fm_upload "logs-${RUN_NUM}.zip" "logs-${RUN_NUM}.zip" resp_logs.txt; then
      echo "Logs uploaded: $(cat resp_logs.txt)"
    else
      echo "Log upload to FileMirage skipped/failed"
    fi
  fi
  if [ -f work/test/summary.txt ]; then
    { echo "**CRF test results**"; echo '```'; cat work/test/summary.txt; echo '```'; } \
      | buildkite-agent annotate --style info --context crf-test
  fi
  exit $rc
}
trap upload_logs EXIT

# ---- get links ----
curl -fsS --retry 3 "$STATE_URL" \
  | python3 -c 'import sys,json; print(json.load(sys.stdin).get("urls",""))' > work/urls.txt
total=$(grep -c . work/urls.txt || true)
[ "$total" -gt 0 ] || { echo "No video links saved on the site"; exit 1; }
echo "Found $total link(s)"

download() {   # $1 = url -> work/src + work/out_name.txt
  rm -rf dl; mkdir -p dl
  wget --content-disposition --tries=5 --retry-connrefused \
       --progress=dot:giga -P dl -- "$1" || return 1
  local f="" base stem
  IFS= read -r -d '' f < <(find dl -type f -print0) || true
  [ -n "$f" ] || return 1
  base=$(basename -- "$f"); stem="${base%.*}"
  mv -- "$f" work/src || return 1
  printf '%s.mkv' "$stem" | tr -d '\r\n' > work/out_name.txt
  echo "Downloaded as: $base"
}

# ---- first video (needed for the test) ----
download "$(grep -m1 . work/urls.txt)" || { echo "First download failed"; exit 1; }
df -h .

# ---- CRF test + wait ----
if [ "$RUN_TEST" = "true" ]; then
  python3 scripts/crf.py test
fi
python3 scripts/crf.py poll

# ---- encode + upload all ----
CRF=$(tr -d '[:space:]' < work/crf.txt)
[[ "$CRF" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { echo "Bad CRF: $CRF"; exit 1; }
echo "Using CRF $CRF for $total video(s)"
buildkite-agent meta-data set chosen_crf "$CRF" || true

encode() {
  ffmpeg -y -hide_banner -nostdin -stats_period 30 -i work/src \
    -map 0 -c:v libx265 -crf "$CRF" \
    -vf scale=1280:720 -c:a copy -c:s copy \
    work/out.mkv 2> >(tee "logs/encode_$i.log" >&2) || return 1
}

fail=0; i=0; uploaded=""
while IFS= read -r url <&3; do
  [ -n "$url" ] || continue
  i=$((i+1))
  echo "--- Video $i/$total"
  if [ "$i" -gt 1 ]; then
    download "$url" || { echo "^^^ +++"; echo "Video $i: download failed"; fail=1; continue; }
  fi
  echo "Name: $(cat work/out_name.txt)"
  if ! encode; then
    echo "Video $i: encode failed"; fail=1
    rm -f work/src work/out.mkv; continue
  fi
  rm -f work/src
  ls -lh work/out.mkv
  if fm_upload work/out.mkv "$(cat work/out_name.txt)" "logs/upload_$i.txt"; then
    echo "Video $i: uploaded. Response: $(cat "logs/upload_$i.txt")"
    uploaded+="- $(cat work/out_name.txt)"$'\n'
  else
    echo "Video $i: upload failed"; fail=1
  fi
  rm -f work/out.mkv
done 3< work/urls.txt

if [ -n "$uploaded" ]; then
  printf '**Uploaded (CRF %s)**\n\n%s' "$CRF" "$uploaded" \
    | buildkite-agent annotate --style success --context uploads
fi
exit $fail
