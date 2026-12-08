#!/usr/bin/env bash

set -euo pipefail

# Detect architecture
ARCH="$(uname -m)"

# Check if architecture is x86_64 / amd64
if [ "$ARCH" != "x86_64" ] && [ "$ARCH" != "amd64" ]; then
    echo "Your arch isn't supported by Wolframite yet"
    exit 1
fi

URL="https://github.com/Iron-Based/Wolframite/releases/download/dev/ore-linux-x86_64.tar.gz"

# Determine default install target directory (toolchain convention: ~/.local/share for user, /usr/local for root)
if [ -z "${INSTALL_DIR:-}" ]; then
    if [ "${EUID:-$(id -u)}" -eq 0 ]; then
        INSTALL_DIR="/usr/local/wolframite"
    else
        XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
        INSTALL_DIR="$XDG_DATA_HOME/wolframite"
    fi
fi

BIN_DIR="$INSTALL_DIR/bin"
TARGET="$BIN_DIR/ore"

# Find nearest existing path to test writability
CHECK_PATH="$INSTALL_DIR"
while [ ! -e "$CHECK_PATH" ] && [ "$CHECK_PATH" != "/" ]; do
    CHECK_PATH="$(dirname "$CHECK_PATH")"
done

SUDO=()
if [ ! -w "$CHECK_PATH" ]; then
    if command -v sudo >/dev/null 2>&1; then
        echo "$INSTALL_DIR is not writable by the current user; using sudo..."
        SUDO=(sudo)
    else
        echo "Error: $INSTALL_DIR is not writable and sudo is not available." >&2
        exit 1
    fi
fi

"${SUDO[@]}" mkdir -p "$BIN_DIR"

echo "Downloading latest dev build archive of Wolframite..."
TEMP_TAR="$(mktemp)"
trap 'rm -f "$TEMP_TAR"' EXIT
curl -fsSL "$URL" -o "$TEMP_TAR"

echo "Extracting archive to $INSTALL_DIR..."
"${SUDO[@]}" tar -xzf "$TEMP_TAR" -C "$INSTALL_DIR"

# Handle archives that extract ore into INSTALL_DIR/ore instead of INSTALL_DIR/bin/ore
if [ ! -f "$TARGET" ] && [ -f "$INSTALL_DIR/ore" ]; then
    "${SUDO[@]}" mv "$INSTALL_DIR/ore" "$TARGET"
fi

echo "Setting executable permissions..."
"${SUDO[@]}" chmod +x "$TARGET"

echo "Successfully installed Wolframite to $INSTALL_DIR"

# Determine shell rc file for user PATH updates
SHELL_RC=""
if [[ "${SHELL:-}" == */zsh ]]; then
    SHELL_RC="$HOME/.zshrc"
elif [[ "${SHELL:-}" == */bash ]]; then
    SHELL_RC="$HOME/.bashrc"
else
    SHELL_RC="$HOME/.profile"
fi

# Add BIN_DIR to environment PATH
if [ "${EUID:-$(id -u)}" -eq 0 ] || [ "${#SUDO[@]}" -gt 0 ]; then
    # For system-wide / sudo installs, symlink into /usr/local/bin if available
    if [ -d /usr/local/bin ] && [ -w /usr/local/bin ]; then
        ln -sf "$TARGET" /usr/local/bin/ore
        echo "Linked $TARGET to /usr/local/bin/ore"
    elif [ -d /usr/local/bin ] && command -v sudo >/dev/null 2>&1; then
        sudo ln -sf "$TARGET" /usr/local/bin/ore
        echo "Linked $TARGET to /usr/local/bin/ore"
    fi
fi

if [ -n "${HOME:-}" ] && [ "${EUID:-$(id -u)}" -ne 0 ]; then
    touch "$SHELL_RC"
    if ! grep -qF "$BIN_DIR" "$SHELL_RC"; then
        {
            echo ""
            echo "# Added by Wolframite installer"
            echo "export PATH=\"\$PATH:$BIN_DIR\""
        } >> "$SHELL_RC"
        echo "Added $BIN_DIR to $SHELL_RC"
    fi
    echo "Installation complete! Restart your terminal or run 'source $SHELL_RC' to update your current session."
else
    echo "Installation complete!"
fi

export PATH="$PATH:$BIN_DIR"