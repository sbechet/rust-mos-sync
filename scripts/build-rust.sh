#!/usr/bin/env bash
# build-rust.sh [<channel>]
#
# Renders config/bootstrap.toml.in into $WORK/rust/bootstrap.toml, pointing
# llvm-config at the cached patched LLVM and the MOS targets at the SDK, then
# builds a toolchain: rustc, cargo, the host rust-std and the MOS rust-std
# components (core, alloc, compiler_builtins only).
# The toolchain ends up in $WORK/rust/build/<host>/stage$STAGE; prints it.
#
# Environment:
#   MOS_TARGETS  default: every mos-* target of the patched rustc
#   STAGE        default 2 (what x.py dist ships); 1 halves the build time
#                for local iteration.
. "$(dirname "$0")/lib.sh"
need_python

channel="${1:-stable}"
src="$WORK/rust"
[ -d "$src/.git" ] || die "$src missing; run fetch.sh rust and apply.sh rust first"
host=$(host_triple)
STAGE="${STAGE:-2}"

llvm=$("$ROOT/scripts/build-llvm.sh" "$channel")
sdk=$("$ROOT/scripts/build-sdk.sh")

# Every built-in MOS target defined by patches/rust.
if [ -z "${MOS_TARGETS:-}" ]; then
    MOS_TARGETS=$(sed -n 's/^ *("\(mos-[a-z0-9_-]*\)", .*/\1/p' \
        "$src/compiler/rustc_target/src/spec/mod.rs" | tr '\n' ' ')
fi
[ -n "${MOS_TARGETS// }" ] || die "no MOS target found in rustc_target"
log "MOS targets: $MOS_TARGETS"

rustc_channel=$channel
[ "$channel" = beta ] && rustc_channel=beta

# Windows: the SDK tools get .exe and each MOS target its real linker driver
# (the platform drivers are .bat files there), passed as <target>=<driver>.
# Every path is in mixed form (E:/...), as lib.sh hands them out.
target_args=()
for t in $MOS_TARGETS; do
    if [ "$IS_WINDOWS" = 1 ]; then
        driver=$(mos_driver "$sdk" "$t") || exit "$EXIT_ERROR"
        target_args+=("$t=$driver")
    else
        target_args+=("$t")
    fi
done
"$PYTHON" - "$ROOT/config/bootstrap.toml.in" "$src/bootstrap.toml" \
    "$host" "$rustc_channel" "$llvm/bin/llvm-config$EXE" "$sdk" "$JOBS" "$EXE" "${target_args[@]}" <<'PY'
import sys
tmpl, out, host, channel, llvm_config, sdk, jobs, exe, *target_args = sys.argv[1:]
targets = [a.partition("=")[0] for a in target_args]
text = open(tmpl, encoding="utf-8").read()
for k, v in {"@HOST@": host, "@CHANNEL@": channel, "@LLVM_CONFIG@": llvm_config,
             "@SDK@": sdk, "@JOBS@": jobs,
             "@OMIT_GIT_HASH@": "true" if channel == "beta" else "false",
             "@MOS_TARGETS@": ", ".join(f'"{t}"' for t in targets)}.items():
    text = text.replace(k, v)
for t, _, linker in (a.partition("=") for a in target_args):
    if not linker:
        vendor = t.split("-")[1]
        driver = "mos-clang" if vendor == "unknown" else f"mos-{vendor}-clang"
        linker = f"{sdk}/bin/{driver}"
    text += (f'\n[target.{t}]\n'
             f'cc = "{sdk}/bin/mos-clang{exe}"\n'
             f'cxx = "{sdk}/bin/mos-clang++{exe}"\n'
             f'ar = "{sdk}/bin/llvm-ar{exe}"\n'
             f'ranlib = "{sdk}/bin/llvm-ranlib{exe}"\n'
             f'linker = "{linker}"\n'
             f'no-std = true\n')
open(out, "w", encoding="utf-8", newline="\n").write(text)
PY

export PATH="$(unix_path "$sdk/bin"):$PATH"
cd "$src"
# bootstrap's --target takes one comma-separated list, not a repeated flag
# (clap: "the argument '--target <TARGET>' cannot be used multiple times").
targets_args=(--target "$(echo "$MOS_TARGETS" | tr ' ' ',')")

stage_dir="$src/build/$host/stage$STAGE"
host_snapshot="$WORK/host-sysroot-snapshot"

log "building rustc + cargo (stage $STAGE) — log: $WORK/rust-build.log"
"$PYTHON" x.py build --stage "$STAGE" -j "$JOBS" compiler/rustc library/std src/tools/cargo --target "$host" \
    >"$WORK/rust-build.log" 2>&1 || { tail -60 "$WORK/rust-build.log" >&2; die "rustc build failed"; }

# bootstrap's Sysroot step unconditionally does `rm -rf` on the whole
# stage$STAGE dir every time it re-assembles a compiler ("Removing sysroot
# ... to avoid caching bugs", compiler.rs), which a later `./x build` for the
# MOS-only targets below triggers again - wiping out everything this first
# invocation just installed for the host (rustc/cargo still work, being
# already loaded in memory by the shell that ran them, but libstd-*.rlib and
# friends vanish from disk). Snapshot the host sysroot now and restore it
# after the MOS build so the final package has both.
# copy_sysroot <from> <to>: cp -a, but on Windows without the junctions
# bootstrap puts in the sysroot (lib.sh win_links), which MSYS would
# deep-copy; bootstrap recreates them in $stage_dir anyway.
copy_sysroot() {
    if [ "$IS_WINDOWS" = 1 ]; then
        tar -C "$1" --exclude-from=<(win_links "$1") -cf - . | tar -C "$2" -xf -
    else
        cp -a "$1/." "$2/"
    fi
}
rm -rf "$host_snapshot"
mkdir -p "$host_snapshot"
copy_sysroot "$stage_dir" "$host_snapshot"

log "building MOS core/alloc: $MOS_TARGETS"
"$PYTHON" x.py build --stage "$STAGE" -j "$JOBS" library/alloc "${targets_args[@]}" \
    >>"$WORK/rust-build.log" 2>&1 || { tail -60 "$WORK/rust-build.log" >&2; die "MOS library build failed"; }

log "restoring the host sysroot snapshot over $stage_dir"
copy_sysroot "$host_snapshot" "$stage_dir"

log "toolchain ready in $stage_dir"
echo "$stage_dir"
