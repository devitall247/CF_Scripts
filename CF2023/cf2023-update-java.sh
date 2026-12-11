#!/usr/bin/env bash
#
# cf2023-update-java.sh
# Download Adobe's JDK RPM, install it, and point ColdFusion 2023's jvm.config at it.
# Target: RHEL 9, ColdFusion 2023.
#
# Usage:
#   sudo ./cf2023-update-java.sh
#   sudo INSTALL_MODE=extract JAVA_HOME_DIR=/opt/java/jdk-17.0.21.1 ./cf2023-update-java.sh
#   sudo RESTART_CF=yes ./cf2023-update-java.sh
#
set -euo pipefail

# ---------- Configuration (override any of these via environment) ----------
: "${JAVA_VERSION:=17.0.21.1}"
: "${JAVA_URL:=https://cfdownload.adobe.com/pub/adobe/coldfusion/java/java17/java170211/jdk-${JAVA_VERSION}_linux-x64_bin.rpm}"
: "${JAVA_SHA256:=}"                              # optional: expected sha256 of the RPM
: "${DOWNLOAD_DIR:=/opt/installers/java}"         # where the .rpm is kept
: "${INSTALL_MODE:=rpm}"                          # rpm = dnf install | extract = unpack to JAVA_HOME_DIR
: "${JAVA_HOME_DIR:=/opt/java/jdk-${JAVA_VERSION}}"  # used only when INSTALL_MODE=extract
: "${CF_HOME:=/opt/coldfusion2023}"
: "${CF_INSTANCE:=cfusion}"                       # run again per instance if you have several
: "${RESTART_CF:=no}"                             # yes = restart this CF instance when done
# ---------------------------------------------------------------------------

CF_JVM_CONFIG="${CF_HOME}/${CF_INSTANCE}/bin/jvm.config"
CF_CTL="${CF_HOME}/${CF_INSTANCE}/bin/coldfusion"
RPM_FILE="${DOWNLOAD_DIR}/$(basename "$JAVA_URL")"

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

# ---- Preflight ----------------------------------------------------------------
[[ $EUID -eq 0 ]] || die "Run as root (sudo)."
grep -q '^9' <(rpm -E '%{rhel}') || log "WARNING: this doesn't look like RHEL 9 - continuing anyway."
[[ -f "$CF_JVM_CONFIG" ]] || die "ColdFusion 2023 jvm.config not found at $CF_JVM_CONFIG (check CF_HOME / CF_INSTANCE)."
[[ "$INSTALL_MODE" == rpm || "$INSTALL_MODE" == extract ]] || die "INSTALL_MODE must be 'rpm' or 'extract'."
command -v curl >/dev/null || dnf install -y curl
[[ "$INSTALL_MODE" == extract ]] && { command -v cpio >/dev/null || dnf install -y cpio; }

# ---- 1. Download --------------------------------------------------------------
mkdir -p "$DOWNLOAD_DIR"
if [[ -s "$RPM_FILE" ]] && rpm -K --nosignature "$RPM_FILE" >/dev/null 2>&1; then
  log "RPM already downloaded: $RPM_FILE"
else
  log "Downloading $JAVA_URL"
  curl -fL --retry 3 --connect-timeout 30 -o "${RPM_FILE}.part" "$JAVA_URL" \
    || { rm -f "${RPM_FILE}.part"; die "Download failed."; }
  mv "${RPM_FILE}.part" "$RPM_FILE"
fi

if [[ -n "$JAVA_SHA256" ]]; then
  echo "${JAVA_SHA256}  ${RPM_FILE}" | sha256sum -c - >/dev/null || die "Checksum mismatch."
  log "sha256 verified."
fi
rpm -K --nosignature "$RPM_FILE" >/dev/null || die "RPM failed integrity check (corrupt download?)."

# Java home inside the package = the folder containing bin/java
PKG_JAVA_HOME="$(rpm -qlp "$RPM_FILE" 2>/dev/null | awk '/\/bin\/java$/ && !f {sub(/\/bin\/java$/,""); print; f=1}')"
[[ -n "$PKG_JAVA_HOME" ]] || die "Couldn't find bin/java inside the RPM."
log "Package Java home: $PKG_JAVA_HOME"

# ---- 2. Install ---------------------------------------------------------------
if [[ "$INSTALL_MODE" == rpm ]]; then
  PKG_NVR="$(rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}' "$RPM_FILE" 2>/dev/null)"
  if rpm -q "$PKG_NVR" >/dev/null 2>&1; then
    log "$PKG_NVR already installed."
  else
    log "Installing $PKG_NVR"
    dnf install -y "$RPM_FILE"
  fi
  NEW_JAVA_HOME="$PKG_JAVA_HOME"
else
  if [[ -x "$JAVA_HOME_DIR/bin/java" ]]; then
    log "Already extracted at $JAVA_HOME_DIR"
  else
    STAGE="$(mktemp -d)"; trap 'rm -rf "$STAGE"' EXIT
    log "Extracting RPM to $JAVA_HOME_DIR"
    ( cd "$STAGE" && rpm2cpio "$RPM_FILE" | cpio -idm --quiet )
    mkdir -p "$(dirname "$JAVA_HOME_DIR")"
    mv "${STAGE}${PKG_JAVA_HOME}" "$JAVA_HOME_DIR"
    chown -R root:root "$JAVA_HOME_DIR"
    chmod -R a+rX "$JAVA_HOME_DIR"
    command -v restorecon >/dev/null && restorecon -R "$JAVA_HOME_DIR" || true
  fi
  NEW_JAVA_HOME="$JAVA_HOME_DIR"
fi

# Resolve symlinks so jvm.config gets a stable real path
NEW_JAVA_HOME="$(readlink -f "$NEW_JAVA_HOME")"

# ---- 3. Sanity check ----------------------------------------------------------
[[ -x "$NEW_JAVA_HOME/bin/java" ]] || die "No java at $NEW_JAVA_HOME/bin/java"
log "New Java:"
"$NEW_JAVA_HOME/bin/java" -version 2>&1 | sed 's/^/    /'
"$NEW_JAVA_HOME/bin/java" -version 2>&1 | grep -q "\"${JAVA_VERSION}\"" \
  || log "WARNING: java -version doesn't report ${JAVA_VERSION} - check the output above."

# ---- 4. Update jvm.config -----------------------------------------------------
if grep -qxF "java.home=${NEW_JAVA_HOME}" "$CF_JVM_CONFIG"; then
  log "jvm.config already points at $NEW_JAVA_HOME - nothing to change."
  exit 0
fi
BACKUP="${CF_JVM_CONFIG}.bak.$(date +%Y%m%d%H%M%S)"
cp -p "$CF_JVM_CONFIG" "$BACKUP"
log "Backed up jvm.config to $BACKUP"

OLD_LINE="$(grep -E '^[[:space:]]*java\.home[[:space:]]*=' "$CF_JVM_CONFIG" || true)"
if [[ -n "$OLD_LINE" ]]; then
  sed -i -E "s|^[[:space:]]*java\.home[[:space:]]*=.*$|java.home=${NEW_JAVA_HOME}|" "$CF_JVM_CONFIG"
  log "Was: $OLD_LINE"
else
  printf '\njava.home=%s\n' "$NEW_JAVA_HOME" >> "$CF_JVM_CONFIG"
  log "No java.home line existed - appended one."
fi
log "Now: $(grep -E '^java\.home=' "$CF_JVM_CONFIG")"

# ---- 5. Restart (optional) ----------------------------------------------------
if [[ "$RESTART_CF" == yes ]]; then
  [[ -x "$CF_CTL" ]] || die "CF control script not found: $CF_CTL"
  log "Restarting ColdFusion 2023 ($CF_INSTANCE)"
  "$CF_CTL" restart || die "Restart failed. Roll back: cp -p '$BACKUP' '$CF_JVM_CONFIG'"
else
  log "Done. Restart ColdFusion to load the new JVM:  $CF_CTL restart"
fi
log "Rollback: cp -p '$BACKUP' '$CF_JVM_CONFIG' && $CF_CTL restart"
