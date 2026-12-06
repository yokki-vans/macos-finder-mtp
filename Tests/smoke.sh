#!/bin/bash
set -euo pipefail

if [[ "$#" != 1 ]]; then
    printf 'Usage: %s /path/to/MTP\ Finder.app\n' "$0" >&2
    exit 2
fi
app=$1
codesign --verify --strict --deep "$app"
work=$(mktemp -d "${TMPDIR:-/tmp}/mtpfinder-test.XXXXXX")
work=$(cd "$work" && pwd -P)
mountpoint="$work/mount"
log="$work/server.log"
worker=
is_mounted() { /sbin/mount | /usr/bin/grep -Fq " on $mountpoint (webdav,"; }
cleanup() {
    if is_mounted; then /sbin/umount "$mountpoint" || true; fi
    if [[ -n "$worker" ]]; then kill "$worker" 2>/dev/null || true; wait "$worker" 2>/dev/null || true; fi
    if ! is_mounted; then rm -rf -- "$work"; fi
}
trap cleanup EXIT
mkdir "$mountpoint"
resources="$app/Contents/Resources"
MTP_FINDER_LANGUAGE=en "$resources/Python/bin/python3" -I -B "$resources/server.py" \
    "$app/Contents/MacOS/MTPBridge" demo "$mountpoint" >"$log" 2>&1 &
worker=$!
for attempt in {1..30}; do
    if grep -Fq '"ready": true' "$log"; then break; fi
    if ! kill -0 "$worker" 2>/dev/null; then cat "$log" >&2; exit 1; fi
    sleep 1
done
if ! is_mounted; then cat "$log" >&2; exit 1; fi
volume="$mountpoint/Demo Volume"
/usr/bin/grep -Fq 'MTP Finder demo' "$volume/Example/Example.txt"
folder="$volume/Smoke – 東京"
mkdir "$folder"
dd if=/dev/urandom of="$work/source" bs=65536 count=17 2>/dev/null
cp "$work/source" "$folder/first.bin"
cmp "$work/source" "$folder/first.bin"
mv "$folder/first.bin" "$folder/second.bin"
cmp "$work/source" "$folder/second.bin"
printf 'replacement\n' > "$folder/second.bin"
[[ $(cat "$folder/second.bin") == replacement ]]
rm "$folder/second.bin"
rmdir "$folder"
address=$(/sbin/mount | awk -v fragment=" on $mountpoint (webdav," 'index($0, fragment) {print $1}')
[[ "$address" == http://127.0.0.1:* ]]
[[ $(curl -sS -o /dev/null -w '%{http_code}' -X PROPFIND "$address") == 401 ]]
/sbin/umount "$mountpoint"
wait "$worker"
worker=
printf 'Passed demo mount, USB backend simulation, read/write, rename, overwrite, delete, HTTP authentication, eject.\n'
