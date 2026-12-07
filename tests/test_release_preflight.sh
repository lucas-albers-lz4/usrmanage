#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../scripts/lib/feed-publish.sh
source "$ROOT/scripts/lib/feed-publish.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/stage" "$work/bin"
for i in 1 2 3 4; do printf 'asset%s' "$i" >"$work/stage/$i.apk"; done
python3 - "$work/stage" "$work/assets" <<'PY'
import hashlib, json, pathlib, sys
files = pathlib.Path(sys.argv[1]).iterdir()
json.dump([[{'name': p.name, 'digest': 'sha256:' + hashlib.sha256(p.read_bytes()).hexdigest(), 'state': 'uploaded'} for p in files]], open(sys.argv[2], 'w'))
PY
cat > "$work/bin/gh" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *'/assets?'*) cat "$MOCK_ASSETS" ;;
  *) case "$MOCK_STATUS" in
      200) printf 'HTTP/2 200 OK\r\nContent-Type: application/json\r\n\r\n{"id":1,"immutable":%s,"draft":%s}\n' "${MOCK_IMMUTABLE:-true}" "${MOCK_DRAFT:-false}" ;;
      404) printf 'HTTP/2 404 Not Found\r\n\r\n{}\n'; exit 1 ;;
      *) printf 'HTTP/2 500 Error\r\n\r\n{}\n'; exit 1 ;;
     esac ;;
esac
SH
chmod +x "$work/bin/gh"
export PATH="$work/bin:$PATH" MOCK_ASSETS="$work/assets"
export MOCK_STATUS=200
[[ "$(feed_publish_preflight_release v1 "$work/stage")" == immutable ]]
cp "$work/assets" "$work/original-assets"
jq '.[0] |= .[:-1]' "$work/original-assets" > "$work/assets"
if feed_publish_preflight_release v1 "$work/stage" 2>/dev/null; then echo 'FAIL: missing asset accepted' >&2; exit 1; fi
cp "$work/original-assets" "$work/assets"
python3 - "$work/assets" <<'PYCODE'
import json, sys
p = sys.argv[1]
a = json.load(open(p)); a[0][0]['digest'] = None
json.dump(a, open(p, 'w'))
PYCODE
if feed_publish_preflight_release v1 "$work/stage" 2>/dev/null; then echo 'FAIL: missing digest accepted' >&2; exit 1; fi
cp "$work/original-assets" "$work/assets"
printf changed > "$work/stage/1.apk"
if feed_publish_preflight_release v1 "$work/stage" 2>/dev/null; then echo 'FAIL: changed digest accepted' >&2; exit 1; fi
[[ "$(MOCK_IMMUTABLE=false feed_publish_preflight_release v1 "$work/stage")" == mutable ]]
[[ "$(MOCK_DRAFT=true feed_publish_preflight_release v1 "$work/stage")" == draft ]]
[[ "$(MOCK_STATUS=404 feed_publish_preflight_release v1 "$work/stage")" == absent ]]
export MOCK_STATUS=500
if feed_publish_preflight_release v1 "$work/stage" 2>/dev/null; then echo 'FAIL: API error accepted' >&2; exit 1; fi
echo 'release preflight tests passed'
