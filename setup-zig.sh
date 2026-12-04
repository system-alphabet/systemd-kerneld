#!/usr/bin/env bash
# Install the pinned Zig toolchain into .zig-toolchain/ziglang.
set -euo pipefail

ZIG_VERSION="0.14.1"
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
TOOLCHAIN="$ROOT/.zig-toolchain"
ZIG_DIR="$TOOLCHAIN/ziglang"
ZIG_BIN="$ZIG_DIR/zig"
VENV="$TOOLCHAIN/venv"

die() {
    echo "setup-zig.sh: $*" >&2
    exit 1
}

if [[ -x "$ZIG_BIN" ]] && [[ "$("$ZIG_BIN" version 2>/dev/null)" == "$ZIG_VERSION" ]]; then
    echo "Zig $ZIG_VERSION is already installed at $ZIG_BIN"
    exit 0
fi

command -v python3 >/dev/null 2>&1 || die "python3 is required"
python3 -c 'import venv' >/dev/null 2>&1 || die "the python3 venv module is required"

mkdir -p "$TOOLCHAIN"
if [[ ! -x "$VENV/bin/python" ]]; then
    echo "Creating Python virtual environment at $VENV"
    python3 -m venv "$VENV"
fi

echo "Installing ziglang==$ZIG_VERSION"
"$VENV/bin/python" -m pip install --disable-pip-version-check --no-input "ziglang==$ZIG_VERSION"

SITE_DIR="$("$VENV/bin/python" -c 'import pathlib, ziglang; print(pathlib.Path(ziglang.__file__).resolve().parent)')"
[[ -n "$SITE_DIR" && -x "$SITE_DIR/zig" ]] || die "the ziglang package did not provide a zig executable"

TMP_DIR="$TOOLCHAIN/.ziglang.tmp.$$"
trap 'rm -rf "$TMP_DIR"' EXIT
rm -rf "$TMP_DIR"
cp -a "$SITE_DIR" "$TMP_DIR"
chmod +x "$TMP_DIR/zig"
rm -rf "$ZIG_DIR"
mv "$TMP_DIR" "$ZIG_DIR"
trap - EXIT

echo "Installed Zig $("$ZIG_BIN" version) at $ZIG_BIN"
echo "Activate it with: source \"$ROOT/activate-zig.sh\""
