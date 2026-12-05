#!/usr/bin/env bash
# One-time scoped sudoers installer for AndroidBridge's macOS awdl0 wireless anti-stall guard.
# Grants passwordless permission for ONLY `/sbin/ifconfig awdl0 down` and `/sbin/ifconfig awdl0 up` (nothing else).
# Usage:
#   ./tools/setup_awdl_guard.sh           # install
#   ./tools/setup_awdl_guard.sh --remove  # uninstall
set -euo pipefail

SUDOERS_FILE="/etc/sudoers.d/androidbridge-awdl"
CURRENT_USER="$(id -un)"

if [ "${1:-}" = "--remove" ]; then
  if [ -f "$SUDOERS_FILE" ]; then
    sudo rm -f "$SUDOERS_FILE"
    echo "[setup_awdl_guard] Removed $SUDOERS_FILE"
  else
    echo "[setup_awdl_guard] Already removed ($SUDOERS_FILE not found)"
  fi
  exit 0
fi

echo "[setup_awdl_guard] Installing scoped rule for user '$CURRENT_USER' -> /sbin/ifconfig awdl0 down, /sbin/ifconfig awdl0 up"
TMP_RULE="$(mktemp /tmp/androidbridge_awdl_rule.XXXXXX)"
trap 'rm -f "$TMP_RULE"' EXIT

cat > "$TMP_RULE" <<EOF
# Managed by AndroidBridge (tools/setup_awdl_guard.sh)
# Allows AndroidBridgeMac to suppress macOS awdl0 channel-hop stalls ONLY during active wireless casts.
${CURRENT_USER} ALL=(root) NOPASSWD: /sbin/ifconfig awdl0 down, /sbin/ifconfig awdl0 up
EOF

# Validate syntax BEFORE installing into /etc/sudoers.d
if ! visudo -cf "$TMP_RULE" >/dev/null 2>&1; then
  echo "[setup_awdl_guard] ERROR: generated sudoers rule failed visudo syntax check" >&2
  exit 1
fi

sudo install -o root -g wheel -m 0440 "$TMP_RULE" "$SUDOERS_FILE"
if ! sudo visudo -cf "$SUDOERS_FILE" >/dev/null 2>&1; then
  sudo rm -f "$SUDOERS_FILE"
  echo "[setup_awdl_guard] ERROR: installed rule failed visudo check and was rolled back" >&2
  exit 1
fi

if sudo -n /sbin/ifconfig awdl0 down 2>/dev/null; then
  sudo -n /sbin/ifconfig awdl0 up 2>/dev/null || true
  echo "[setup_awdl_guard] SUCCESS — passwordless awdl0 suppression is active and verified."
  echo "[setup_awdl_guard] To undo at any time: ./tools/setup_awdl_guard.sh --remove"
else
  echo "[setup_awdl_guard] WARNING: rule installed, but 'sudo -n /sbin/ifconfig awdl0 down' returned non-zero." >&2
  exit 1
fi
