#!/usr/bin/env bash
set -Eeuo pipefail

# ==============================================================================
# Astral v2.9.10 installer for Steam Deck / SteamOS
#
# Recommended:
#   bash <(curl -fsSL https://cdn.jsdelivr.net/gh/USER/REPO@main/astral.sh)
#
# What it does:
#   - downloads official Astral Linux x64 release
#   - installs to persistent /home storage (does not disable SteamOS readonly mode)
#   - installs a root-owned privileged launcher
#   - grants passwordless sudo ONLY to that fixed root-owned launcher
#   - creates a KDE application entry
#   - tries to add Astral to Steam as a Non-Steam Game
# ==============================================================================

VERSION="2.9.10"
ASSET="astral-linux-x64.tar.gz"
DOWNLOAD_URL="https://github.com/ldoubil/astral/releases/download/v${VERSION}/${ASSET}"

INSTALL_USER="$(id -un)"
INSTALL_UID="$(id -u)"
USER_HOME="$HOME"

SYSTEM_BASE="/home/.astral-system"
SYSTEM_APP="${SYSTEM_BASE}/app"
SYSTEM_ROOT_HOME="${SYSTEM_BASE}/root-home"
SYSTEM_LAUNCHER="${SYSTEM_BASE}/launch"
SUDOERS_FILE="/etc/sudoers.d/astral-steamdeck"

USER_BIN="${USER_HOME}/.local/bin"
USER_LAUNCHER="${USER_BIN}/astral-steamdeck"
APPS_DIR="${USER_HOME}/.local/share/applications"
DESKTOP_FILE="${APPS_DIR}/astral-steamdeck.desktop"

TMP_DIR=""
STEP="initializing"

cleanup() {
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

die() {
    echo
    echo "============================================================"
    echo "ERROR: Astral installation failed"
    echo "Step: ${STEP}"
    echo "$1"
    echo "============================================================"
    exit 1
}

on_error() {
    local rc=$?
    local line="${BASH_LINENO[0]:-?}"
    echo
    echo "============================================================"
    echo "ERROR: Astral installer stopped"
    echo "Step: ${STEP}"
    echo "Exit code: ${rc}"
    echo "Script line: ${line}"
    echo
    echo "The message above is the original command error."
    echo "============================================================"
    exit "$rc"
}
trap on_error ERR

echo
echo "============================================================"
echo " Astral v${VERSION} - Steam Deck Installer"
echo "============================================================"
echo

# ------------------------------------------------------------------------------
# 1. Environment checks
# ------------------------------------------------------------------------------

STEP="checking SteamOS environment"

[[ "$(uname -s)" == "Linux" ]] || die "This installer only supports Linux."

case "$(uname -m)" in
    x86_64|amd64) ;;
    *) die "This build requires x86_64 (Steam Deck)." ;;
esac

[[ "$INSTALL_UID" -ne 0 ]] || \
    die "Run this installer as the normal deck user, not with sudo."

command -v curl >/dev/null 2>&1 || die "curl was not found."
command -v tar  >/dev/null 2>&1 || die "tar was not found."
command -v sudo >/dev/null 2>&1 || die "sudo was not found."

echo "User: ${INSTALL_USER}"
echo "UID:  ${INSTALL_UID}"
echo "Arch: $(uname -m)"
echo

# ------------------------------------------------------------------------------
# 2. Ask sudo normally
#
# Do NOT try to guess whether the password is right or wrong.
# sudo prints its own real error.
# With:
#   bash <(curl -fsSL URL)
# stdin is still the terminal, so sudo can prompt normally.
# ------------------------------------------------------------------------------

STEP="requesting administrator permission"

echo "Astral requires root networking privileges on Linux."
echo "sudo may ask for your SteamOS desktop password once."
echo

sudo -v

echo
echo "Administrator permission OK."
echo

# Keep the sudo timestamp alive only while installing.
(
    while true; do
        sudo -n true 2>/dev/null || exit 0
        sleep 40
    done
) &
SUDO_KEEPALIVE_PID=$!

stop_keepalive() {
    kill "${SUDO_KEEPALIVE_PID:-0}" 2>/dev/null || true
}
trap 'stop_keepalive; cleanup' EXIT

# ------------------------------------------------------------------------------
# 3. Download official release
# ------------------------------------------------------------------------------

STEP="downloading Astral"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/astral-install.XXXXXX")"
ARCHIVE="${TMP_DIR}/${ASSET}"
BUNDLE_DIR="${TMP_DIR}/bundle"
ROOT_HELPER="${TMP_DIR}/root-install.sh"

mkdir -p "$BUNDLE_DIR"

echo "Downloading:"
echo "${DOWNLOAD_URL}"
echo

curl \
    --fail \
    --location \
    --retry 3 \
    --retry-delay 2 \
    --connect-timeout 20 \
    --progress-bar \
    --output "$ARCHIVE" \
    "$DOWNLOAD_URL"

[[ -s "$ARCHIVE" ]] || die "The downloaded file is empty."

echo
echo "Download complete: $(du -h "$ARCHIVE" | awk '{print $1}')"
echo

# ------------------------------------------------------------------------------
# 4. Validate and extract
# ------------------------------------------------------------------------------

STEP="validating release archive"

tar -tzf "$ARCHIVE" >/dev/null || \
    die "The downloaded tar.gz is damaged or invalid."

# Reject path traversal.
if tar -tzf "$ARCHIVE" | grep -Eq '(^/|(^|/)\.\.(/|$))'; then
    die "The archive contains an unsafe path."
fi

STEP="extracting Astral"

tar -xzf "$ARCHIVE" -C "$BUNDLE_DIR"

[[ -f "${BUNDLE_DIR}/astral" ]] || die "astral binary not found in release."
[[ -d "${BUNDLE_DIR}/lib" ]]    || die "lib directory not found in release."
[[ -d "${BUNDLE_DIR}/data" ]]   || die "data directory not found in release."

chmod +x "${BUNDLE_DIR}/astral"

echo "Release bundle OK."
echo

# ------------------------------------------------------------------------------
# 5. Root-side installation helper
# ------------------------------------------------------------------------------

STEP="preparing privileged installation"

cat > "$ROOT_HELPER" <<'ROOT_HELPER_EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

INSTALL_USER="$1"
SOURCE_DIR="$2"

SYSTEM_BASE="/home/.astral-system"
SYSTEM_APP="${SYSTEM_BASE}/app"
SYSTEM_ROOT_HOME="${SYSTEM_BASE}/root-home"
SYSTEM_LAUNCHER="${SYSTEM_BASE}/launch"
SUDOERS_FILE="/etc/sudoers.d/astral-steamdeck"

[[ "$(id -u)" -eq 0 ]] || {
    echo "root helper was not started as root" >&2
    exit 30
}

[[ -f "${SOURCE_DIR}/astral" ]] || {
    echo "Astral source bundle disappeared" >&2
    exit 31
}

# Never trust an existing symlink at the privileged base path.
if [[ -L "$SYSTEM_BASE" ]]; then
    echo "${SYSTEM_BASE} is unexpectedly a symlink" >&2
    exit 32
fi

# /home is persistent across normal SteamOS system updates.
install -d -o root -g root -m 0755 "$SYSTEM_BASE"

NEW_APP="${SYSTEM_BASE}/app.new"
OLD_APP="${SYSTEM_BASE}/app.old"

rm -rf "$NEW_APP"
install -d -o root -g root -m 0755 "$NEW_APP"

cp -a "${SOURCE_DIR}/." "${NEW_APP}/"
chown -R root:root "$NEW_APP"

# A NOPASSWD target must not be writable by the normal user.
find "$NEW_APP" -type d -exec chmod go-w {} +
find "$NEW_APP" -type f -exec chmod go-w {} +
chmod 0755 "${NEW_APP}/astral"

rm -rf "$OLD_APP"

if [[ -d "$SYSTEM_APP" ]]; then
    mv "$SYSTEM_APP" "$OLD_APP"
fi

mv "$NEW_APP" "$SYSTEM_APP"

# Give the root GUI its own persistent HOME.
install -d -o root -g root -m 0700 "$SYSTEM_ROOT_HOME"
install -d -o root -g root -m 0700 \
    "${SYSTEM_ROOT_HOME}/.config" \
    "${SYSTEM_ROOT_HOME}/.cache" \
    "${SYSTEM_ROOT_HOME}/.local" \
    "${SYSTEM_ROOT_HOME}/.local/share"

# Fixed root-owned launcher.
cat > "$SYSTEM_LAUNCHER" <<'ROOT_LAUNCH_EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

SYSTEM_BASE="/home/.astral-system"
APP_DIR="${SYSTEM_BASE}/app"
ROOT_HOME="${SYSTEM_BASE}/root-home"

[[ "$(id -u)" -eq 0 ]] || exit 40

# A harmless mode used by the installer to verify the sudoers rule.
if [[ "${1:-}" == "--check" ]]; then
    exit 0
fi

# sudo sets SUDO_UID to the original user's UID.
ORIGINAL_UID="${SUDO_UID:-}"
[[ "$ORIGINAL_UID" =~ ^[0-9]+$ ]] || exit 41

DISPLAY_VALUE="${1:-}"

# Steam Deck local X11/XWayland displays are normally :N or :N.N.
if [[ -n "$DISPLAY_VALUE" ]] &&
   [[ ! "$DISPLAY_VALUE" =~ ^:[0-9]+(\.[0-9]+)?$ ]]; then
    echo "Refusing unexpected DISPLAY value: $DISPLAY_VALUE" >&2
    exit 42
fi

export USER=root
export LOGNAME=root
export HOME="$ROOT_HOME"

export XDG_CONFIG_HOME="${ROOT_HOME}/.config"
export XDG_CACHE_HOME="${ROOT_HOME}/.cache"
export XDG_DATA_HOME="${ROOT_HOME}/.local/share"

# Keep access to the logged-in user's graphical/session services.
export XDG_RUNTIME_DIR="/run/user/${ORIGINAL_UID}"
export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${ORIGINAL_UID}/bus"

if [[ -n "$DISPLAY_VALUE" ]]; then
    export DISPLAY="$DISPLAY_VALUE"
fi

# Flutter Linux uses GTK. XWayland is the simplest way to display a
# privileged GUI in both Steam Deck Desktop Mode and Gaming Mode.
export GDK_BACKEND=x11
export XDG_SESSION_TYPE=x11

cd "$APP_DIR"
exec "$APP_DIR/astral"
ROOT_LAUNCH_EOF

chown root:root "$SYSTEM_LAUNCHER"
chmod 0755 "$SYSTEM_LAUNCHER"

# Only this fixed, root-owned launcher can be started passwordlessly.
cat > "$SUDOERS_FILE" <<EOF
# Astral Steam Deck launcher
${INSTALL_USER} ALL=(root) NOPASSWD: ${SYSTEM_LAUNCHER}
EOF

chown root:root "$SUDOERS_FILE"
chmod 0440 "$SUDOERS_FILE"

# Validate sudoers syntax before keeping it.
if command -v visudo >/dev/null 2>&1; then
    if ! visudo -cf "$SUDOERS_FILE"; then
        rm -f "$SUDOERS_FILE"
        echo "sudoers validation failed; configuration rolled back" >&2
        exit 33
    fi
elif [[ -x /usr/bin/visudo ]]; then
    if ! /usr/bin/visudo -cf "$SUDOERS_FILE"; then
        rm -f "$SUDOERS_FILE"
        echo "sudoers validation failed; configuration rolled back" >&2
        exit 33
    fi
fi

# Security check: the unprivileged user must not be able to modify
# the privileged launcher or Astral binary.
if command -v runuser >/dev/null 2>&1; then
    if runuser -u "$INSTALL_USER" -- test -w "$SYSTEM_LAUNCHER" 2>/dev/null ||
       runuser -u "$INSTALL_USER" -- test -w "${SYSTEM_APP}/astral" 2>/dev/null; then
        rm -f "$SUDOERS_FILE"
        echo "privileged Astral files are unexpectedly user-writable" >&2
        exit 34
    fi
fi

rm -rf "$OLD_APP"

echo "Privileged installation complete."
ROOT_HELPER_EOF

chmod 0700 "$ROOT_HELPER"

# ------------------------------------------------------------------------------
# 6. Install privileged files
# ------------------------------------------------------------------------------

STEP="installing privileged Astral files"

sudo /usr/bin/bash \
    "$ROOT_HELPER" \
    "$INSTALL_USER" \
    "$BUNDLE_DIR"

echo

# Verify that passwordless access is limited and working.
STEP="verifying privileged launcher"

sudo -n "$SYSTEM_LAUNCHER" --check

echo "Privileged launcher OK."
echo

# ------------------------------------------------------------------------------
# 7. User-side launcher
# ------------------------------------------------------------------------------

STEP="creating user launcher"

mkdir -p "$USER_BIN" "$APPS_DIR"

cat > "$USER_LAUNCHER" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail

XHOST_GRANTED=0

# Let the local root GUI connect to this user's XWayland display.
if [[ -n "\${DISPLAY:-}" ]]; then
    if [[ -x /usr/bin/xhost ]]; then
        if /usr/bin/xhost +SI:localuser:root >/dev/null 2>&1; then
            XHOST_GRANTED=1
        fi
    elif command -v xhost >/dev/null 2>&1; then
        if xhost +SI:localuser:root >/dev/null 2>&1; then
            XHOST_GRANTED=1
        fi
    fi
fi

cleanup_xhost() {
    if [[ "\$XHOST_GRANTED" -eq 1 ]]; then
        if [[ -x /usr/bin/xhost ]]; then
            /usr/bin/xhost -SI:localuser:root >/dev/null 2>&1 || true
        elif command -v xhost >/dev/null 2>&1; then
            xhost -SI:localuser:root >/dev/null 2>&1 || true
        fi
    fi
}

trap cleanup_xhost EXIT

exec sudo -n "$SYSTEM_LAUNCHER" "\${DISPLAY:-}"
EOF

chmod 0755 "$USER_LAUNCHER"

# ------------------------------------------------------------------------------
# 8. KDE application entry
# ------------------------------------------------------------------------------

STEP="creating KDE application entry"

ICON="${SYSTEM_APP}/data/flutter_assets/assets/logo.png"
if [[ ! -r "$ICON" ]]; then
    ICON="network-vpn"
fi

cat > "$DESKTOP_FILE" <<EOF
[Desktop Entry]
Type=Application
Version=1.0
Name=Astral
GenericName=Astral P2P Network
Comment=Decentralized P2P networking
Exec=${USER_LAUNCHER}
Icon=${ICON}
Terminal=false
Categories=Network;
StartupNotify=true
StartupWMClass=astral
EOF

chmod 0644 "$DESKTOP_FILE"

if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "$APPS_DIR" >/dev/null 2>&1 || true
fi

echo "KDE application entry created."
echo

# ------------------------------------------------------------------------------
# 9. Add to Steam
# ------------------------------------------------------------------------------

STEP="adding Astral to Steam"

ADD_TO_STEAM=""

if command -v steamos-add-to-steam >/dev/null 2>&1; then
    ADD_TO_STEAM="$(command -v steamos-add-to-steam)"
elif [[ -x /usr/bin/steamos-add-to-steam ]]; then
    ADD_TO_STEAM="/usr/bin/steamos-add-to-steam"
fi

if [[ -n "$ADD_TO_STEAM" ]]; then
    # Let SteamOS handle shortcuts.vdf itself instead of editing it manually.
    if "$ADD_TO_STEAM" "$DESKTOP_FILE"; then
        echo "Astral was sent to Steam as a Non-Steam Game."
    else
        echo "WARNING: automatic Add to Steam failed."
        echo "Astral is still installed and available in Desktop Mode."
    fi
else
    echo "WARNING: steamos-add-to-steam was not found."
    echo "Astral is still installed and available in Desktop Mode."
fi

echo

# ------------------------------------------------------------------------------
# 10. Done
# ------------------------------------------------------------------------------

STEP="finished"

stop_keepalive

echo "============================================================"
echo " Astral v${VERSION} installed successfully"
echo "============================================================"
echo
echo "Desktop Mode:"
echo "  Applications -> Astral"
echo
echo "Gaming Mode:"
echo "  Library -> Non-Steam -> Astral"
echo
echo "Astral's fixed launcher no longer asks for a sudo password."
echo

# First launch is best-effort; installation remains successful if the GUI
# cannot be displayed in the current session.
echo "Starting Astral..."
nohup "$USER_LAUNCHER" >/tmp/astral-first-start.log 2>&1 & disown || true

echo
echo "Done."
