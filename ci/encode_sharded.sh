#!/usr/bin/env bash
# Sharded encode: CRF and link list come from the prep step.
# Link 1 was already done by prep; each job takes every Nth of the rest.
set -euo pipefail

JOB="${BUILDKITE_PARALLEL_JOB:-0}"
COUNT="${BUILDKITE_PARALLEL_JOB_COUNT:-1}"

# Fail before any download/encode work if uploads can't work.
if [ -z "${FILEMIRAGE_API_TOKEN:-}" ]; then
  FILEMIRAGE_API_TOKEN=$(buildkite-agent secret get FILEMIRAGE_API_TOKEN) || true
fi
export FILEMIRAGE_API_TOKEN
: "${FILEMIRAGE_API_TOKEN:?FILEMIRAGE_API_TOKEN not available (check the cluster secret and agent version)}"

if ! command -v ffmpeg >/dev/null || ! command -v python3 >/dev/null \
   || ! command -v zip >/dev/null || ! command -v wget >/dev/null; then
  SUDO=""; [ "$(id -u)" -eq 0 ] || SUDO="sudo"
  export DEBIAN_FRONTEND=noninteractive TZ=Etc/UTC
  $SUDO env DEBIAN_FRONTEND=noninteractive TZ=Etc/UTC apt-get update -qq
  $SUDO env DEBIAN_FRONTEND=noninteractive TZ=Etc/UTC apt-get install -y -qq \
    ffmpeg python3 zip wget curl ca-certificates tzdata
fi

md() { buildkite-agent meta-data get "$1" --default "$2"; }
# Strict: fails loudly if prep never set a CRF.
CRF=$(buildkite-agent meta-data get crf)
MAXRATE=$(md maxrate 1180k)
BUFSIZE=$(md bufsize 2400k)
THREADS=$(nproc)
[[ "$CRF" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { echo "Bad CRF: $CRF"; exit 1; }

mkdir -p dl work logs
source ci/fm.sh
FM_SERVER=$(fm_server)

upload_logs() {
  local rc=$?
  set +e
  buildkite-agent artifact upload "logs/*" 2>/dev/null
  exit $rc
}
trap upload_logs EXIT

# ---- links: prep's snapshot, skip link 1, then this job's share ----
buildkite-agent meta-data get links > work/all2.txt
tail -n +2 work/all2.txt \
  | awk -v j="$JOB" -v c="$COUNT" 'NF && ((++n-1)%c==j)' > work/urls.txt
total=$(grep -c . work/urls.txt || true)
echo "Job $((JOB+1))/$COUNT: $total link(s). CRF $CRF, maxrate $MAXRATE, bufsize $BUFSIZE, threads $THREADS"
[ "$total" -gt 0 ] || { echo "Nothing for this job"; exit 0; }

download() {
  rm -rf dl; mkdir -p dl
  wget --content-disposition --tries=5 --retry-connrefused \
       --progress=dot:giga -P dl -- "$1" || return 1
  local f="" base stem
  IFS= read -r -d '' f < <(find dl -type f -print0) || true
  [ -n "$f" ] || return 1
  base=$(basename -- "$f"); stem="${base%.*}"
  mv -- "$f" work/src || return 1
  printf '%s.mkv' "$stem" | tr -d '\r\n' > work/out_name.txt
}

fail=0; i=0; uploaded=""
while IFS= read -r url <&3; do
  [ -n "$url" ] || continue
  i=$((i+1))
  echo "--- [$i/$total] downloading"
  download "$url" || { echo "download failed"; fail=1; continue; }
  name=$(cat work/out_name.txt)
  echo "--- [$i/$total] encoding $name"
  t0=$(date +%s)
  if ffmpeg -nostdin -y -hide_banner -loglevel error -stats -stats_period 60 \
      -i work/src -map 0 -c:v libx265 \
      -crf "$CRF" -maxrate "$MAXRATE" -bufsize "$BUFSIZE" \
      -scodec copy -vf scale=1280:720 -c:a copy -threads "$THREADS" \
      work/out.mkv 2> >(tee "logs/job${JOB}_$i.log" >&2); then
    echo "encoded in $(( $(date +%s) - t0 ))s"
  else
    echo "encode failed"; fail=1; rm -f work/src work/out.mkv; continue
  fi
  rm -f work/src
  ls -lh work/out.mkv
  if fm_upload work/out.mkv "$name" "logs/upload_${JOB}_$i.txt"; then
    echo "uploaded: $(cat "logs/upload_${JOB}_$i.txt")"
    uploaded+="- $name"$'\n'
  else
    echo "upload failed"; fail=1
  fi
  rm -f work/out.mkv
done 3< work/urls.txt

if [ -n "$uploaded" ]; then
  printf '**Shard %s uploaded (CRF %s)**\n\n%s' "$((JOB+1))" "$CRF" "$uploaded" \
    | buildkite-agent annotate --style success --context "uploads-$JOB"
fi
exit $fail
