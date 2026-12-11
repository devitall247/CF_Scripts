#!/usr/bin/env bash
#
# Runs cf2023-update-java.sh inside a RHEL 9 (UBI) x86_64 container against a
# mock ColdFusion 2023 layout. Each test starts from a fresh container.
#
# Usage: test/run-tests.sh
#
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE=cf2023-java-test
CACHE="$ROOT/test/.rpm-cache"        # keeps the ~180 MB RPM between runs
JVM=/opt/coldfusion2023/cfusion/bin/jvm.config
PASS=0; FAIL=0

mkdir -p "$CACHE"
echo "Building $IMAGE ..."
docker build -q --platform linux/amd64 -t "$IMAGE" -f "$ROOT/test/Dockerfile" "$ROOT" >/dev/null || exit 1

# run_case "name" "bash commands; every command must succeed for a pass"
run_case() {
  local name="$1" cmds="$2" out
  # set -e so every check counts; `fails` asserts a command exits non-zero
  local prelude='set -e; fails() { if "$@" >/dev/null 2>&1; then echo "expected failure: $*"; return 1; fi; }'
  if out="$(docker run --rm --platform linux/amd64 -v "$CACHE":/opt/installers/java "$IMAGE" bash -c "$prelude
$cmds" 2>&1)"; then
    echo "PASS  $name"; PASS=$((PASS+1))
  else
    echo "FAIL  $name"; echo "$out" | tail -20 | sed 's/^/      /'; FAIL=$((FAIL+1))
  fi
}

run_case "rpm mode installs JDK and updates jvm.config" "
  RESTART_CF=yes ./cf2023-update-java.sh >/tmp/out 2>&1 || { cat /tmp/out; exit 1; }
  grep -qx 'java.home=/usr/lib/jvm/jdk-17.0.21.1-oracle-x64' $JVM
  grep -q '^java.args=-server' $JVM
  ls ${JVM}.bak.* >/dev/null
  grep -q 'mock coldfusion\] restart OK' /tmp/out
  /usr/lib/jvm/jdk-17.0.21.1-oracle-x64/bin/java -version 2>&1 | grep -q '\"17.0.21.1\"'"

run_case "second run changes nothing" "
  ./cf2023-update-java.sh >/dev/null 2>&1
  ./cf2023-update-java.sh 2>&1 | grep -q 'nothing to change'
  [ \$(ls ${JVM}.bak.* | wc -l) -eq 1 ]"

run_case "extract mode installs to JAVA_HOME_DIR without the package" "
  INSTALL_MODE=extract JAVA_HOME_DIR=/opt/java/jdk-17.0.21.1 ./cf2023-update-java.sh >/tmp/out 2>&1 || { cat /tmp/out; exit 1; }
  grep -qx 'java.home=/opt/java/jdk-17.0.21.1' $JVM
  /opt/java/jdk-17.0.21.1/bin/java -version 2>&1 | grep -q '\"17.0.21.1\"'
  fails rpm -q jdk-17"

run_case "wrong CF_HOME fails and changes nothing" "
  fails env CF_HOME=/opt/coldfusion2021 ./cf2023-update-java.sh
  grep -qx 'java.home=/opt/coldfusion2023/jre' $JVM"

run_case "bad URL fails and leaves no partial file" "
  fails env JAVA_URL=https://cfdownload.adobe.com/pub/adobe/coldfusion/java/nope.rpm DOWNLOAD_DIR=/tmp/dl ./cf2023-update-java.sh
  [ -z \"\$(ls -A /tmp/dl)\" ]
  grep -qx 'java.home=/opt/coldfusion2023/jre' $JVM"

run_case "bad checksum fails and changes nothing" "
  fails env JAVA_SHA256=0000 ./cf2023-update-java.sh
  grep -qx 'java.home=/opt/coldfusion2023/jre' $JVM"

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
