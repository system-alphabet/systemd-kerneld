# shellcheck shell=bash
# Source this file to put the pinned Zig toolchain first on PATH:
#   source ./activate-zig.sh

# Resolve this file's directory whether sourced from bash or zsh.
if [ -n "${BASH_SOURCE:-}" ]; then
    _zig_script="${BASH_SOURCE[0]}"
elif [ -n "${ZSH_VERSION:-}" ]; then
    eval '_zig_script="${(%):-%x}"'
else
    _zig_script="$0"
fi

# Executing the script would export PATH only in a throwaway shell.
if [ -n "${BASH_SOURCE:-}" ] && [ "${BASH_SOURCE[0]}" = "$0" ]; then
    echo "activate-zig.sh: source this file instead of executing it:" >&2
    echo "  source $_zig_script" >&2
    unset _zig_script
    return 1 2>/dev/null || exit 1
fi
if [ -n "${ZSH_VERSION:-}" ]; then
    case "${ZSH_EVAL_CONTEXT:-}" in
        *:file*) ;;
        *)
            echo "activate-zig.sh: source this file instead of executing it:" >&2
            echo "  source $_zig_script" >&2
            unset _zig_script
            return 1 2>/dev/null || exit 1
            ;;
    esac
fi

_zig_root="$(cd "$(dirname "$_zig_script")" && pwd)"
_zig_home="$_zig_root/.zig-toolchain/ziglang"

if [ ! -x "$_zig_home/zig" ]; then
    echo "activate-zig.sh: Zig toolchain not found at $_zig_home/zig" >&2
    echo "Run '$_zig_root/setup-zig.sh' first." >&2
    unset _zig_script _zig_root _zig_home
    return 1 2>/dev/null || exit 1
fi

case ":$PATH:" in
    *":$_zig_home:"*) ;;
    *) PATH="$_zig_home:$PATH" ;;
esac
export PATH

unset _zig_script _zig_root _zig_home
