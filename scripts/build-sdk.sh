#!/usr/bin/env bash
# build-sdk.sh
#
# Provides the llvm-mos SDK (platform Clang drivers, C runtime, linker
# scripts, mos-sim) in $CACHE/sdk/<release>/llvm-mos and prints that path.
#
# The SDK is the official prebuilt release pinned by llvm_mos_sdk.release and
# checked against llvm_mos_sdk.sha256. Building it from source would need a
# full llvm-mos Clang of its own (the SDK tracks llvm-mos main), which is not
# the LLVM rustc is built against; see PLAN.md §6.
. "$(dirname "$0")/lib.sh"
need curl tar sha256sum

release=$(ver_get llvm_mos_sdk.release)
[ -n "$release" ] || die "llvm_mos_sdk.release is not set in versions.toml"

# The Windows asset is a 7z archive with its own hash (sha256_windows); the
# other hosts share the tarball layout and llvm_mos_sdk.sha256.
sha_key=sha256
case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) asset=llvm-mos-linux.tar.xz ;;
    Linux-aarch64) asset=llvm-mos-linux-arm64.tar.xz ;;
    Darwin-arm64) asset=llvm-mos-macos.tar.xz ;;
    MINGW*-x86_64|MSYS*-x86_64) asset=llvm-mos-windows.7z; sha_key=sha256_windows ;;
    *) die "no prebuilt llvm-mos SDK for $(uname -s)-$(uname -m)" ;;
esac
sha=$(ver_get "llvm_mos_sdk.$sha_key")

dest="$CACHE/sdk/$release"
if [ -x "$dest/llvm-mos/bin/mos-sim$EXE" ]; then
    log "SDK $release already installed"
    echo "$dest/llvm-mos"
    exit 0
fi

tarball="$CACHE/sdk/${asset%%.*}-$release.${asset#*.}"
mkdir -p "$CACHE/sdk"
if [ ! -f "$tarball" ]; then
    log "downloading llvm-mos SDK $release ($asset)"
    curl -sSfL --retry 3 -o "$tarball.tmp" \
        "$LLVM_MOS_SDK_URL_RELEASES/download/$release/$asset"
    mv "$tarball.tmp" "$tarball"
fi
if [ -n "$sha" ]; then
    echo "$sha  $tarball" | sha256sum -c --quiet - || die "SDK checksum mismatch for $tarball"
else
    warn "llvm_mos_sdk.$sha_key unset; got $(sha256sum "$tarball" | cut -d' ' -f1)"
fi

rm -rf "$dest.tmp"
mkdir -p "$dest.tmp"
case "$asset" in
    *.7z)
        if command -v 7z >/dev/null; then
            7z x -y -bd -o"$dest.tmp" "$tarball" >/dev/null || die "7z could not extract $tarball"
        else
            # Windows' own bsdtar reads 7z too.
            "$(unix_path "$SYSTEMROOT")/System32/tar.exe" -xf "$tarball" -C "$dest.tmp" \
                || die "neither 7z nor $SYSTEMROOT\\System32\\tar.exe could extract $tarball"
        fi ;;
    *) tar -xJf "$tarball" -C "$dest.tmp" ;;
esac
[ -x "$dest.tmp/llvm-mos/bin/mos-sim$EXE" ] || die "unexpected SDK layout in $asset"
rm -rf "$dest"
mv "$dest.tmp" "$dest"
log "SDK $release installed in $dest/llvm-mos"
echo "$dest/llvm-mos"
