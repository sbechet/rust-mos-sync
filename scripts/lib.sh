# shellcheck shell=bash
# Shared helpers for rust-mos-sync scripts. Source it, do not execute it.
#   . "$(dirname "$0")/lib.sh"

set -euo pipefail

# Windows host: Git for Windows' bash (MINGW64) with MSVC, entered through
# scripts/win-shell.cmd. Native programs (git, cmake, python, rustc, cargo)
# cannot resolve MSYS paths such as /e/src/..., so every path this library
# hands out is in mixed form (E:/src/...): both bash and native programs
# understand it, and it never contains backslashes.
case "$(uname -s)" in
    MINGW*|MSYS*) IS_WINDOWS=1; EXE=.exe ;;
    *) IS_WINDOWS=0; EXE= ;;
esac

# native_path <path>: the form native programs take (E:/x on Windows).
# unix_path <path>: the form for PATH entries (/e/x on Windows; a mixed path
# would be split at its drive colon).
# Both are the identity on other hosts.
native_path() { if [ "$IS_WINDOWS" = 1 ]; then cygpath -m "$1"; else printf '%s\n' "$1"; fi; }
unix_path()   { if [ "$IS_WINDOWS" = 1 ]; then cygpath -u "$1"; else printf '%s\n' "$1"; fi; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${WORK:-$ROOT/work}"
CACHE="${CACHE:-$ROOT/cache}"
VERSIONS="${VERSIONS:-$ROOT/versions.toml}"
if [ "$IS_WINDOWS" = 1 ]; then
    ROOT=$(native_path "$ROOT")
    WORK=$(native_path "$WORK")
    CACHE=$(native_path "$CACHE")
    VERSIONS=$(native_path "$VERSIONS")
fi

# GNU tar reads an archive name with a colon (E:/x.tar) as host:file and
# tries rsh; on Windows every `tar -f <path>` needs --force-local.
TAR_LOCAL=()
if [ "$IS_WINDOWS" = 1 ]; then TAR_LOCAL=(--force-local); fi

# Exit codes (PLAN.md §6)
EXIT_OK=0
EXIT_ERROR=1
EXIT_CONFLICT=2
EXIT_TEST=3

# Upstream remotes, fetched with plain git (PLAN.md §11)
RUST_URL="${RUST_URL:-https://github.com/rust-lang/rust.git}"
RUST_LLVM_URL="${RUST_LLVM_URL:-https://github.com/rust-lang/llvm-project.git}"
LLVM_MOS_URL="${LLVM_MOS_URL:-https://github.com/llvm-mos/llvm-mos.git}"
LLVM_MOS_SDK_URL="${LLVM_MOS_SDK_URL:-https://github.com/llvm-mos/llvm-mos-sdk.git}"
LLVM_MOS_SDK_URL_RELEASES="${LLVM_MOS_SDK_URL_RELEASES:-https://github.com/llvm-mos/llvm-mos-sdk/releases}"

# This repository on GitHub; LLVM installs are cached as assets of its
# `llvm-cache` release (docs/git-and-distribution.md §2.3). LLVM_CACHE_URL
# is a space-separated list, tried in order: in a fork's CI (GITHUB_REPOSITORY
# set by GitHub Actions) the fork's own cache first, then this one's.
GITHUB_REPO="${GITHUB_REPO:-sbechet/rust-mos-sync}"
_llvm_cache_urls="https://github.com/$GITHUB_REPO/releases/download/llvm-cache"
if [ -n "${GITHUB_REPOSITORY:-}" ] && [ "$GITHUB_REPOSITORY" != "$GITHUB_REPO" ]; then
    _llvm_cache_urls="https://github.com/$GITHUB_REPOSITORY/releases/download/llvm-cache $_llvm_cache_urls"
fi
LLVM_CACHE_URL="${LLVM_CACHE_URL:-$_llvm_cache_urls}"

# Parallelism: default to the number of cores; link jobs are kept low because
# linking LLVM is memory bound.
JOBS="${JOBS:-$(nproc 2>/dev/null || echo "${NUMBER_OF_PROCESSORS:-4}")}"

_ts() { date -u +%H:%M:%S; }
log()  { printf '[%s] %s\n' "$(_ts)" "$*" >&2; }
warn() { printf '[%s] warning: %s\n' "$(_ts)" "$*" >&2; }
die()  { printf '[%s] error: %s\n' "$(_ts)" "$*" >&2; exit "${2:-$EXIT_ERROR}"; }

need() {
    local t
    for t in "$@"; do
        command -v "$t" >/dev/null 2>&1 || die "missing required tool: $t"
    done
}

# PYTHON: one executable path or command name of a Python >= 3.11 (tomllib).
# The first of python3, python, `py -3` that can import tomllib; `py -3` is
# resolved to its interpreter so "$PYTHON" stays a single word. On Windows
# python3 is often the Microsoft Store stub, which fails this test. Exported,
# so scripts run from scripts resolve it once. Empty if none: need_python dies.
if [ -z "${PYTHON:-}" ]; then
    for _py in python3 python; do
        if "$_py" -c "import tomllib" >/dev/null 2>&1; then PYTHON=$_py; break; fi
    done
    if [ -z "${PYTHON:-}" ] && py -3 -c "import tomllib" >/dev/null 2>&1; then
        PYTHON=$(py -3 -c "import sys; print(sys.executable)" | tr -d '\r')
    fi
    unset _py
fi
export PYTHON="${PYTHON:-}"
need_python() {
    [ -n "$PYTHON" ] || die "no Python >= 3.11 found (tried python3, python, py -3; each must 'import tomllib'). Install one or set PYTHON."
}

# Windows: refuse to run outside the shell scripts/win-shell.cmd sets up.
win_sanity() {
    command -v cl.exe >/dev/null 2>&1 \
        || die "cl.exe is not on PATH: start the build shell with scripts\\win-shell.cmd"
    local t
    for t in find sort tar timeout; do
        [ "$(command -v "$t")" = "/usr/bin/$t" ] \
            || die "'$t' resolves to $(command -v "$t" || echo nothing), not /usr/bin/$t: start the build shell with scripts\\win-shell.cmd"
    done
}
if [ "$IS_WINDOWS" = 1 ]; then
    win_sanity
    # Git's /usr/bin/link.exe (coreutils) precedes MSVC's on the login PATH,
    # and rustc/cc-rs (find-msvc-tools) take the first link.exe on PATH when
    # VCINSTALLDIR is set: put the MSVC bin directory (cl.exe, link.exe) first.
    _msvc_bin=$(dirname "$(command -v cl.exe)")
    case ":$PATH:" in
        ":$_msvc_bin:"*) ;;
        *) PATH="$_msvc_bin:$PATH" ;;
    esac
    export PATH
    unset _msvc_bin
fi

# llvm_version_of_branch <rustc/NN.N-date>  ->  NN.N
llvm_version_of_branch() { sed -n 's#^rustc/\([0-9]*\.[0-9]*\)-.*#\1#p' <<<"$1"; }

# llvm_series_dir <channel> [--allow-missing]
# patches/llvm/<NN.N>: the MOS patch series for that channel's LLVM branch.
# Dies if there is none (that channel needs an llvm-bump first) unless
# --allow-missing: building LLVM with no series would silently drop MOS.
# One directory per LLVM version, so stable can stay on the old branch while
# beta's bump is prepared (PLAN.md §3.5).
llvm_series_dir() {
    local channel="$1" branch ver
    branch=$(ver_get "rust.$1.llvm_branch")
    ver=$(llvm_version_of_branch "$branch")
    [ -n "$ver" ] || die "rust.$1.llvm_branch ('$branch') is not a rustc/NN.N-date branch"
    if [ "${2:-}" != --allow-missing ] && ! ls "$ROOT/patches/llvm/$ver"/*.patch >/dev/null 2>&1; then
        die "no MOS patch series for $channel's LLVM branch $branch (patches/llvm/$ver); it needs an llvm-bump" "$EXIT_CONFLICT"
    fi
    echo "$ROOT/patches/llvm/$ver"
}

# rust_series_dir <channel> [--allow-missing]
# patches/rust/<X.Y>: the series for the Rust version of that channel's
# checkout (work/rust at base-<channel>, from its src/version file). One
# directory per Rust minor version because the patches (and the vendored cc of
# 0003) depend on bootstrap's pinned crate versions and on nearby code that
# changes between minors.
rust_series_dir() {
    local channel="$1" full ver
    full=$(git -C "$WORK/rust" show "base-$channel:src/version" 2>/dev/null) \
        || die "work/rust has no base-$channel; run fetch.sh rust $channel first"
    ver=$(cut -d. -f1,2 <<<"$full")
    if [ "${2:-}" != --allow-missing ] && ! ls "$ROOT/patches/rust/$ver"/*.patch >/dev/null 2>&1; then
        die "no rust patch series for $channel (Rust $ver): copy the nearest patches/rust/<X.Y> and resolve conflicts" "$EXIT_CONFLICT"
    fi
    echo "$ROOT/patches/rust/$ver"
}

# ver_get <dotted.key>        e.g. ver_get rust.stable.tag
# Prints the value; arrays are printed one element per line. Empty if unset.
ver_get() {
    need_python
    "$PYTHON" - "$VERSIONS" "$1" <<'PY'
import sys, tomllib
sys.stdout.reconfigure(encoding="utf-8", newline="\n")  # no \r\n on Windows
path, key = sys.argv[1], sys.argv[2]
with open(path, "rb") as f:
    node = tomllib.load(f)
for part in key.split("."):
    if not isinstance(node, dict) or part not in node:
        sys.exit(0)
    node = node[part]
if isinstance(node, list):
    print("\n".join(str(x) for x in node))
elif isinstance(node, bool):
    print("true" if node else "false")
else:
    print(node)
PY
}

# ver_set <dotted.key> <value>
# Sets a scalar (strings are quoted, integers kept bare) inside an existing
# [section]; the key is added to the section if missing. Comments are kept.
# For arrays pass a TOML literal and prefix it with "raw:", e.g. raw:["a","b"].
ver_set() {
    need_python
    "$PYTHON" - "$VERSIONS" "$1" "$2" <<'PY'
import re, sys
path, key, value = sys.argv[1], sys.argv[2], sys.argv[3]
section, name = key.rsplit(".", 1)
if value.startswith("raw:"):
    literal = value[4:]
elif re.fullmatch(r"-?\d+", value):
    literal = value
else:
    literal = '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'
lines = open(path, encoding="utf-8").read().split("\n")
header = f"[{section}]"
try:
    start = next(i for i, l in enumerate(lines) if l.strip() == header)
except StopIteration:
    sys.exit(f"versions.toml: section {header} not found")
end = next((i for i in range(start + 1, len(lines)) if lines[i].lstrip().startswith("[")), len(lines))
pat = re.compile(rf"^(\s*{re.escape(name)}\s*=\s*)(.*?)(\s*#.*)?$")
for i in range(start + 1, end):
    m = pat.match(lines[i])
    if m:
        lines[i] = m.group(1) + literal + (m.group(3) or "")
        break
else:
    ins = end
    while ins > start + 1 and lines[ins - 1].strip() == "":
        ins -= 1
    lines.insert(ins, f"{name} = {literal}")
open(path, "w", encoding="utf-8", newline="\n").write("\n".join(lines))
PY
}

# LLVM version ("22.1") from a rustc/NN.N-YYYY-MM-DD branch name.
llvm_version_of_branch() {
    local b="${1#rustc/}"
    printf '%s\n' "${b%%-*}"
}

# llvm_cmake_configure <src> <build> <prefix>
# Configures (cmake only, no build) LLVM+MOS in <build> from <src>/llvm,
# installing to <prefix>. A no-op if <build> is already configured for that
# exact prefix (ninja's own build.ninja.d rule still reconfigures on a
# CMakeLists.txt change, e.g. a new MOS source file, so this is only about
# not re-running cmake itself needlessly) - but a *different* prefix (a new
# build-llvm.sh cache key after sync-mos-backend.sh's loop changed the
# series) must reconfigure, or `ninja install` would silently install into
# the stale one. Callers (build-llvm.sh, sync-mos-backend.sh's per-commit
# rebuild loop) can call it unconditionally. Shares every flag with
# build-llvm.sh's own configure step so a key computed there still describes
# the result.
llvm_cmake_configure() {
    local src="$1" build="$2" prefix="$3"
    if [ -f "$build/build.ninja" ] \
        && grep -qFx "CMAKE_INSTALL_PREFIX:PATH=$prefix" "$build/CMakeCache.txt" 2>/dev/null; then
        return 0
    fi
    need cmake
    if [ "$IS_WINDOWS" = 1 ]; then _llvm_cmake_configure_msvc "$src" "$build" "$prefix"; return; fi
    local targets="X86"
    case "$(uname -m)" in aarch64|arm64) targets="X86;AArch64" ;; esac
    local cc=cc cxx=c++ linker_flags=() launcher=()
    if command -v clang >/dev/null && command -v clang++ >/dev/null; then cc=clang; cxx=clang++; fi
    command -v ld.lld >/dev/null && linker_flags=(-DLLVM_USE_LINKER=lld)
    if command -v sccache >/dev/null; then launcher=(-DCMAKE_C_COMPILER_LAUNCHER=sccache -DCMAKE_CXX_COMPILER_LAUNCHER=sccache)
    elif command -v ccache >/dev/null; then launcher=(-DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache); fi
    log "configuring LLVM ($build, targets $targets;MOS, projects '${LLVM_PROJECTS-}')"
    cmake -S "$src/llvm" -B "$build" -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$prefix" \
        -DCMAKE_C_COMPILER="$cc" -DCMAKE_CXX_COMPILER="$cxx" \
        "${linker_flags[@]}" "${launcher[@]}" \
        -DLLVM_TARGETS_TO_BUILD="$targets" \
        -DLLVM_EXPERIMENTAL_TARGETS_TO_BUILD=MOS \
        -DLLVM_ENABLE_PROJECTS="${LLVM_PROJECTS-}" \
        -DLLVM_BUILD_LLVM_DYLIB=ON -DLLVM_LINK_LLVM_DYLIB=ON \
        -DLLVM_INSTALL_UTILS=ON -DLLVM_INCLUDE_TESTS=ON \
        -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_DOCS=OFF \
        -DLLVM_ENABLE_ASSERTIONS=OFF -DLLVM_ENABLE_ZLIB=ON -DLLVM_ENABLE_ZSTD=OFF \
        -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_TERMINFO=OFF -DLLVM_ENABLE_BINDINGS=OFF \
        -DLLVM_PARALLEL_COMPILE_JOBS="$JOBS" -DLLVM_PARALLEL_LINK_JOBS="${LINK_JOBS:-1}" \
        -DLLVM_VERSION_SUFFIX="-rust-mos" \
        >"$WORK/llvm-cmake.log" 2>&1 || { tail -40 "$WORK/llvm-cmake.log" >&2; die "cmake failed"; }
}

# Windows (MSVC) variant of llvm_cmake_configure, mirroring what Rust's own
# bootstrap does for *-pc-windows-msvc (src/bootstrap/src/core/build_steps/
# llvm.rs): static LLVM libraries (it refuses a shared LLVM on Windows; the
# dylib build is not supported with MSVC), the static CRT (rustc is always
# built +crt-static on MSVC, and rustc_llvm links these libraries into it)
# and no zlib. Same targets, projects, tests, utils and version suffix as on
# Linux. Compiler: clang-cl + lld-link if both are on PATH and target
# windows-msvc (never the llvm-mos SDK's clang), else cl + the link.exe next
# to it (Git's /usr/bin/link.exe comes first on PATH). Full mixed-form paths.
_llvm_cmake_configure_msvc() {
    local src="$1" build="$2" prefix="$3"
    local cc cxx linker launcher=() clang_cl lld_link cl
    clang_cl=$(command -v clang-cl.exe 2>/dev/null || true)
    lld_link=$(command -v lld-link.exe 2>/dev/null || true)
    if [ -n "$clang_cl" ] && [ -n "$lld_link" ] \
        && "$clang_cl" --version 2>/dev/null | grep -q 'Target: .*-windows-msvc'; then
        cc=$(native_path "$clang_cl"); cxx=$cc; linker=$(native_path "$lld_link")
    else
        cl=$(command -v cl.exe) || die "cl.exe is not on PATH: start the build shell with scripts\\win-shell.cmd"
        cc=$(native_path "$cl"); cxx=$cc; linker=$(native_path "$(dirname "$cl")/link.exe")
        [ -f "$linker" ] || die "no link.exe next to $cc"
    fi
    # Never ccache on Windows.
    if command -v sccache >/dev/null; then
        launcher=(-DCMAKE_C_COMPILER_LAUNCHER=sccache -DCMAKE_CXX_COMPILER_LAUNCHER=sccache)
    fi
    log "configuring LLVM ($build, MSVC: $cc, targets X86;MOS, projects '${LLVM_PROJECTS-}')"
    cmake -S "$src/llvm" -B "$build" -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX="$prefix" \
        -DCMAKE_C_COMPILER="$cc" -DCMAKE_CXX_COMPILER="$cxx" \
        -DCMAKE_LINKER="$linker" \
        -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded \
        -DPython3_EXECUTABLE="$(native_path "$(command -v "$PYTHON")")" \
        "${launcher[@]}" \
        -DLLVM_TARGETS_TO_BUILD=X86 \
        -DLLVM_EXPERIMENTAL_TARGETS_TO_BUILD=MOS \
        -DLLVM_ENABLE_PROJECTS="${LLVM_PROJECTS-}" \
        -DLLVM_BUILD_LLVM_DYLIB=OFF -DLLVM_LINK_LLVM_DYLIB=OFF \
        -DLLVM_INSTALL_UTILS=ON -DLLVM_INCLUDE_TESTS=ON \
        -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_DOCS=OFF \
        -DLLVM_ENABLE_ASSERTIONS=OFF -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF \
        -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_TERMINFO=OFF -DLLVM_ENABLE_BINDINGS=OFF \
        -DLLVM_LIT_TOOLS_DIR="$(native_path /usr/bin)" \
        -DLLVM_PARALLEL_COMPILE_JOBS="$JOBS" -DLLVM_PARALLEL_LINK_JOBS="${LINK_JOBS:-1}" \
        -DLLVM_VERSION_SUFFIX="-rust-mos" \
        >"$WORK/llvm-cmake.log" 2>&1 || { tail -40 "$WORK/llvm-cmake.log" >&2; die "cmake failed"; }
}

# win_links <dir>: on Windows, the links (NTFS junctions/symlinks) under
# <dir>, one ./relative path per line, for tar --exclude-from; nothing
# elsewhere. Bootstrap links lib/rustlib/{src,rustc-src}/rust in a stage
# sysroot to the source tree with junctions; MSYS cp/tar cannot recreate
# them without privileges and deep-copy their target (all of work/rust)
# instead, so copies of a sysroot must leave them out.
win_links() {
    [ "$IS_WINDOWS" = 1 ] || return 0
    (cd "$1" && find . -type l)
}

# mos_driver <sdk> <mos-target>
# Full path (mixed form on Windows) of the llvm-mos SDK clang driver that
# links <mos-target>, with its real extension: the target's platform is the
# name between "mos-" and "-none" (mos-nes-nrom-none -> mos-nes-nrom-clang),
# as in the target specs of patches/rust and docker/Dockerfile, except
# mos-unknown-none -> mos-clang and mos-a2-none -> mos-apple2-clang.
# The Windows SDK ships the platform drivers as .bat wrappers around
# mos-clang.exe; it is tried after .exe. Dies if no such file exists.
mos_driver() {
    local sdk="$1" t="$2" platform d f
    platform=${t#mos-}; platform=${platform%-none}
    case "$platform" in
        unknown) d=mos-clang ;;
        a2) d=mos-apple2-clang ;;
        *) d="mos-$platform-clang" ;;
    esac
    if [ "$IS_WINDOWS" = 1 ]; then
        for f in "$sdk/bin/$d.exe" "$sdk/bin/$d.bat" "$sdk/bin/$d.cmd"; do
            [ -f "$f" ] && { native_path "$f"; return 0; }
        done
    elif [ -x "$sdk/bin/$d" ]; then
        echo "$sdk/bin/$d"; return 0
    fi
    die "no SDK driver $d for $t in $sdk/bin"
}

# mos_linker_env <sdk> <mos-target>...
# Windows only (a no-op elsewhere): exports CARGO_TARGET_<TRIPLE>_LINKER=
# <mos_driver> for each target. The linker name in the target specs has no
# extension and rustc on Windows only appends .exe to a bare linker name, so
# it cannot find the SDK's .bat platform drivers by itself.
mos_linker_env() {
    [ "$IS_WINDOWS" = 1 ] || return 0
    local sdk="$1" t var driver; shift
    for t in "$@"; do
        var="CARGO_TARGET_$(tr 'a-z-' 'A-Z_' <<<"$t")_LINKER"
        driver=$(mos_driver "$sdk" "$t") || exit "$EXIT_ERROR"
        export "$var=$driver"
    done
}

# Host triple as rustc names it.
host_triple() {
    case "$(uname -s)-$(uname -m)" in
        Linux-x86_64)  echo x86_64-unknown-linux-gnu ;;
        Linux-aarch64) echo aarch64-unknown-linux-gnu ;;
        Darwin-arm64)  echo aarch64-apple-darwin ;;
        MINGW*-x86_64|MSYS*-x86_64) echo x86_64-pc-windows-msvc ;;
        *) die "unsupported host $(uname -s)-$(uname -m)" ;;
    esac
}
