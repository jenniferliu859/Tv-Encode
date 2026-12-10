fm_server() {
  curl -fsS --max-time 10 https://filemirage.com/api/servers 2>/dev/null \
    | python3 -c "import sys,json; print(json.load(sys.stdin).get('data',{}).get('server') or 'https://filemirage.com')" 2>/dev/null \
    || echo https://filemirage.com
}
# $1 = file path, $2 = name to show on FileMirage, $3 = file to save the response in
fm_upload() {
  local esc code
  esc=${2//\\/\\\\}
  esc=${esc//\"/\\\"}
  code=$(curl -sS -X POST "$FM_SERVER/upload.php" \
    -H "Authorization: Bearer $FILEMIRAGE_API_TOKEN" \
    -F "file=@$1;filename=\"$esc\"" \
    -o "$3" -w '%{http_code}' --max-time 3600) || return 1
  if [ "$code" = 200 ] || grep -qi success "$3"; then return 0; fi
  echo "Upload failed (HTTP $code): $(cat "$3")"
  return 1
}
