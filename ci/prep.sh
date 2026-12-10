#!/usr/bin/env bash
# Prep step: snapshot links, test CRF on video 1, wait for CRF from the page,
# encode + upload video 1, and publish CRF + link list for the shards.
set -euo pipefail

STATE_URL="https://ubiquitous-kulfi-0d2ac9.netlify.app/api/state"
RUN_NUM="${BUILDKITE_BUILD_NUMBER:-0}"

# Fail before any download/encode work if uploads can't work.
if [ -z "${FILEMIRAGE_API_TOKEN:-}" ]; then
  FILEMIRAGE_API_TOKEN=$(buildkite-agent secret get FILEMIRAGE_API_TOKEN) || true
fi
export FILEMIRAGE_API_TOKEN
: "${FILEMIRAGE_API_TOKEN:?FILEMIRAGE_API_TOKEN not available (check the cluster secret and agent version)}"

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
MAXRATE=$(md maxrate 1180k)
BUFSIZE=$(md bufsize 2400k)
TAGS=$(md tags "")
THREADS=$(nproc)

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
    zip -qr "logs-prep-${RUN_NUM}.zip" logs
    buildkite-agent artifact upload "logs/*" 2>/dev/null
    if [ -n "${FILEMIRAGE_API_TOKEN:-}" ] && \
       fm_upload "logs-prep-${RUN_NUM}.zip" "logs-prep-${RUN_NUM}.zip" resp_logs.txt; then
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

# ---- links: fetch, tag-filter, de-dup ----
curl -fsS --retry 3 "$STATE_URL" \
  | python3 -c 'import sys,json; print(json.load(sys.stdin).get("urls",""))' > work/all.txt
grep . work/all.txt > work/all2.txt || true
if [ -n "$TAGS" ]; then
  : > work/filtered.txt
  IFS=',' read -ra T <<< "$TAGS"
  for t in "${T[@]}"; do
    t=$(echo "$t" | xargs); [ -n "$t" ] || continue
    grep -iF -- "$t" work/all2.txt >> work/filtered.txt || true
  done
  awk '!seen[$0]++' work/filtered.txt > work/all2.txt
fi
[ -s work/all2.txt ] || { echo "No video links found"; exit 1; }
total=$(grep -c . work/all2.txt)
echo "Found $total link(s)"

# Snapshot NOW so edits on the page during the CRF wait can't desync the shards.
buildkite-agent meta-data set links "$(cat work/all2.txt)"

# ---- download video 1 ----
first=$(head -n1 work/all2.txt)
wget --content-disposition --tries=5 --retry-connrefused \
     --progress=dot:giga -P dl -- "$first"
f=$(find dl -type f | head -n1)
[ -n "$f" ] || { echo "Download failed"; exit 1; }
base=$(basename -- "$f"); name="${base%.*}.mkv"
mv -- "$f" work/src
echo "Downloaded as: $base"
df -h .

# ---- CRF test + wait ----
if [ "$RUN_TEST" = "true" ]; then
  python3 scripts/crf.py test
fi
python3 scripts/crf.py poll

CRF=$(tr -d '[:space:]' < work/crf.txt)
[[ "$CRF" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { echo "Bad CRF: $CRF"; exit 1; }
echo "Chosen CRF: $CRF"
# Set BEFORE encoding so shards can still run if video 1 fails.
buildkite-agent meta-data set crf "$CRF"

# ---- encode + upload video 1 ----
echo "--- Encoding $name (CRF $CRF, maxrate $MAXRATE, bufsize $BUFSIZE)"
ffmpeg -nostdin -y -hide_banner -loglevel error -stats -stats_period 60 \
  -i work/src -map 0 -c:v libx265 \
  -crf "$CRF" -maxrate "$MAXRATE" -bufsize "$BUFSIZE" \
  -scodec copy -vf scale=1280:720 -c:a copy -threads "$THREADS" \
  work/out.mkv 2> >(tee logs/encode_first.log >&2)
rm -f work/src
ls -lh work/out.mkv

fm_upload work/out.mkv "$name" logs/upload_first.txt
echo "Uploaded: $(cat logs/upload_first.txt)"
printf '**Uploaded (CRF %s)**\n\n- %s\n' "$CRF" "$name" \
  | buildkite-agent annotate --style success --context uploads-first
