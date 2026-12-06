#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."

locales='ar ca cs da de el en en_AU en_CA en_GB en_IN en_PH es es_419 es_US fi fr fr_CA he hi hr hu id it ja ko ms nl no pl pt_BR pt_PT ro ru sk sl sv th tr uk vi zh_CN zh_HK zh_TW'
expected=$(printf '%s\n' $locales | LC_ALL=C sort)
actual=$(for directory in Resources/*.lproj; do basename "$directory" .lproj; done | LC_ALL=C sort)
if [[ "$actual" != "$expected" ]]; then
    diff -u <(printf '%s\n' "$expected") <(printf '%s\n' "$actual")
    exit 1
fi

keys() { sed -nE 's/^"([^" ]+)" = ".+";$/\1/p' "$1" | LC_ALL=C sort; }
reference=$(keys Resources/en.lproj/Localizable.strings)
for strings in Resources/*.lproj/Localizable.strings; do
    plutil -lint "$strings" >/dev/null
    actual_keys=$(keys "$strings")
    if [[ "$actual_keys" != "$reference" ]]; then
        printf 'String keys differ in %s\n' "$strings" >&2
        diff -u <(printf '%s\n' "$reference") <(printf '%s\n' "$actual_keys")
        exit 1
    fi
done
printf 'Validated %s localizations with identical keys.\n' "$(wc -w <<< "$locales" | tr -d ' ')"
