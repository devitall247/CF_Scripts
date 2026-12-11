#!/usr/bin/env bash
#
# Tests cf-convert-to-utf8.ps1 in a PowerShell 7 container against sample files
# written byte by byte (windows-1252, UTF-8, mixed, ...).
#
# Usage: test/run-convert-tests.sh
#
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# The .NET SDK image ships PowerShell 7 and has native amd64 and arm64 builds.
# (mcr.microsoft.com/powershell has no arm64 build, and pwsh crashes under emulation.)
IMAGE=mcr.microsoft.com/dotnet/sdk:8.0
PLATFORM="linux/$(uname -m | sed -e s/x86_64/amd64/ -e s/aarch64/arm64/)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
PASS=0; FAIL=0

check() {  # check "name" command...
  local name="$1"; shift
  if "$@"; then echo "PASS  $name"; PASS=$((PASS+1)); else echo "FAIL  $name"; FAIL=$((FAIL+1)); fi
}
hex() { od -An -tx1 "$1" | tr -d ' \n'; }
has_hex() { [[ "$(hex "$1")" == *"$2"* ]]; }
lacks_hex() { [[ "$(hex "$1")" != *"$2"* ]]; }
same() { cmp -s "$1" "$2"; }

make_fixtures() {
  local s="$WORK/site"
  mkdir -p "$s/sub dir"
  printf 'Donn\xe9es d\xe9taill\xe9es \x80'                                  > "$s/legacy.cfm"
  printf '<cfprocessingdirective pageencoding="iso-8859-1">Donn\xe9es'       > "$s/legacy_directive.cfm"
  printf '<html><head><meta http-equiv="Content-Type" content="text/html; charset=iso-8859-1"></head><body>Donn\xe9es</body></html>' > "$s/legacy_meta.html"
  printf '<cfcontent type="text/html; charset=windows-1252">Donn\xe9es'      > "$s/legacy_cfcontent.cfm"
  printf 'Donn\xc3\xa9es'                                                     > "$s/utf8.cfm"
  printf '\xef\xbb\xbfDonn\xc3\xa9es'                                         > "$s/utf8_bom.cfm"
  printf 'Donnees'                                                            > "$s/ascii.cfm"
  printf ''                                                                   > "$s/empty.cfm"
  printf 'Donn\xc3\xa9es caf\xe9'                                             > "$s/mixed.cfm"
  printf '<cfprocessingdirective pageencoding="iso-8859-1">Donn\xc3\xa9es'   > "$s/utf8_latin1_directive.cfm"
  printf 'Donn\xe9es\r\nligne 2\r\n'                                          > "$s/sub dir/page [1].cfc"
  printf 'Donn\xe9es'                                                         > "$s/notes.txt"
  cp -R "$s" "$WORK/original"
}

pwsh_run() {
  docker run --rm --platform "$PLATFORM" -v "$ROOT":/scripts:ro -v "$WORK":/work "$IMAGE" \
    pwsh -NoProfile -File /scripts/cf-convert-to-utf8.ps1 -Path /work/site "$@"
}

make_fixtures
docker pull -q --platform "$PLATFORM" "$IMAGE" >/dev/null || exit 1

echo "--- report only"
OUT="$(pwsh_run -ReportPath /work/report.csv 2>&1)"; RC=$?
echo "$OUT" | sed 's/^/      /'
check "report mode exits 0"                    test $RC -eq 0
check "report mode changes no files"           diff -r "$WORK/original" "$WORK/site"
check "report: legacy.cfm is legacy"            grep -q '"legacy.cfm","legacy"' "$WORK/report.csv"
check "report: utf8.cfm is utf8"                grep -q '"utf8.cfm","utf8"' "$WORK/report.csv"
check "report: utf8_bom.cfm is utf8-bom"        grep -q '"utf8_bom.cfm","utf8-bom"' "$WORK/report.csv"
check "report: ascii.cfm is ascii"              grep -q '"ascii.cfm","ascii"' "$WORK/report.csv"
check "report: mixed.cfm is mixed"              grep -q '"mixed.cfm","mixed"' "$WORK/report.csv"
check "report: bad directive flagged"           grep -q '"utf8_latin1_directive.cfm","check-directive"' "$WORK/report.csv"
check "report: subfolder file found"            grep -q 'page \[1\].cfc","legacy"' "$WORK/report.csv"
check "report: .txt not scanned"                bash -c "! grep -q notes.txt '$WORK/report.csv'"

echo "--- apply with -FixDirectives"
OUT="$(pwsh_run -Apply -FixDirectives -BackupDir /work/backup 2>&1)"; RC=$?
echo "$OUT" | sed 's/^/      /'
S="$WORK/site"
check "apply exits 0"                           test $RC -eq 0
check "legacy é and € become UTF-8"             has_hex "$S/legacy.cfm" "446f6e6ec3a96573"
check "legacy € (0x80) becomes e282ac"          has_hex "$S/legacy.cfm" "e282ac"
check "no BOM written"                          bash -c "[[ \$(od -An -tx1 -N3 '$S/legacy.cfm' | tr -d ' ') != efbbbf ]]"
check "pageencoding rewritten to utf-8"         grep -q 'pageencoding="utf-8"' "$S/legacy_directive.cfm"
check "meta charset rewritten to utf-8"         grep -q 'charset=utf-8' "$S/legacy_meta.html"
check "cfcontent charset left alone"            grep -q 'charset=windows-1252' "$S/legacy_cfcontent.cfm"
check "CRLF line endings kept"                  has_hex "$S/sub dir/page [1].cfc" "c3a965730d0a6c69676e6520320d0a"
check "utf8 file untouched"                     same "$WORK/original/utf8.cfm" "$S/utf8.cfm"
check "utf8 BOM file untouched"                 same "$WORK/original/utf8_bom.cfm" "$S/utf8_bom.cfm"
check "ascii file untouched"                    same "$WORK/original/ascii.cfm" "$S/ascii.cfm"
check "empty file untouched"                    same "$WORK/original/empty.cfm" "$S/empty.cfm"
check "mixed file untouched"                    same "$WORK/original/mixed.cfm" "$S/mixed.cfm"
check "bad-directive file untouched"            same "$WORK/original/utf8_latin1_directive.cfm" "$S/utf8_latin1_directive.cfm"
check ".txt file untouched"                     same "$WORK/original/notes.txt" "$S/notes.txt"
check "backup holds original bytes"             same "$WORK/original/legacy.cfm" "$WORK/backup/legacy.cfm"
check "backup keeps subfolder path"             same "$WORK/original/sub dir/page [1].cfc" "$WORK/backup/sub dir/page [1].cfc"
check "only converted files backed up"          test ! -e "$WORK/backup/utf8.cfm"

echo "--- second apply"
OUT="$(pwsh_run -Apply -FixDirectives -BackupDir /work/backup2 2>&1)"; RC=$?
check "second run converts nothing"             bash -c "[[ ! -e '$WORK/backup2' ]] && ! grep -q 'legacy=' <<< \"\$1\"" _ "$OUT"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
