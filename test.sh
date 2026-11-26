#!/bin/bash
# Local standalone test - no tracker, no upload, no backfeed.
# Runs inside the grab-base container. Usage:
#   bash test.sh post:8413273 post:4000000
# Output goes to data/test-<timestamp>/ (WARC, console log, discovered items).
# Keep the wget-at arguments in sync with WgetArgs in pipeline.py.

set -u
cd "$(dirname "$0")"

if [ $# -eq 0 ]; then
  echo "Usage: bash test.sh post:ID [post:ID ...]"
  exit 1
fi

WGET_AT="${WGET_AT:-/home/warrior/data/wget-at-nss}"
for candidate in "$WGET_AT" ./wget-at /usr/local/bin/wget-lua "$(command -v wget-at || true)"; do
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    WGET_AT="$candidate"
    break
  fi
done
if [ ! -x "$WGET_AT" ]; then
  WGET_AT=""
fi
if [ -z "$WGET_AT" ]; then
  echo "No wget-at found."
  exit 1
fi
"$WGET_AT" --version | head -n 1

stamp="$(date +%Y%m%d-%H%M%S)"
export item_dir="$PWD/data/test-$stamp"
export warc_file_base="pillowfort-test-$stamp"
export concurrency=1
export PF_LOCAL_TEST=1
mkdir -p "$item_dir"

args=(
  -nv
  --no-hsts
  --host-lookups dns
  --hosts-file /dev/null
  --resolvconf-file /dev/null
  --dns-servers 1.1.1.1,1.0.0.1,2606:4700:4700::1111,2606:4700:4700::1001
  --reject-reserved-subnets
  --content-on-error
  --lua-script pillowfort.lua
  --output-document "$item_dir/wget.tmp"
  --truncate-output
  -e robots=off
  --recursive --level=inf
  --no-parent
  --page-requisites
  --timeout 60
  --connect-timeout 10
  --tries inf
  --span-hosts
  --waitretry 30
  --warc-file "$item_dir/$warc_file_base"
  --warc-header "operator: Archive Team"
  --warc-header "x-wget-at-project-version: local-test"
  --warc-header "x-wget-at-project-name: pillowfort"
  --warc-dedup-url-agnostic
  --http-impersonate firefox148-h1
  --header "Accept-Encoding: identity"
)

for item in "$@"; do
  type="${item%%:*}"
  value="${item#*:}"
  args+=(--warc-header "x-wget-at-project-item-name: $item" "item-name://$item")
  case "$type" in
    post)
      args+=(--warc-header "pillowfort-post: $value")
      args+=("https://www.pillowfort.social/posts/$value")
      args+=("https://www.pillowfort.social/posts/$value/json/")
      ;;
    *)
      echo "Unknown item type: $type"
      exit 1
      ;;
  esac
done

"$WGET_AT" "${args[@]}" 2>&1 | tee "$item_dir/console.log"
echo "Exit code: ${PIPESTATUS[0]}  (0, 4 and 8 are accepted by the pipeline)"
echo "Output: $item_dir"
