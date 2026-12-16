# rust-mos-sync

A Rust toolchain for the MOS 6502 family (Commodore 64, NES, Atari, …), built on
the [llvm-mos](https://github.com/llvm-mos/llvm-mos) backend and kept in sync
with every Rust stable release (and a preview for each beta).

This repository contains no fork: it stores **patches** on top of
`rust-lang/rust` and Rust's `rust-lang/llvm-project` branch, the scripts that
apply and build them, and the tests. `versions.toml` pins the exact upstream
commits of the current toolchain.

MOS targets are `#![no_std]`: they ship `core` and `alloc`, never `std`.

**Status (2026-10-02): in production.** Stable **Rust 1.99.0** and the current
**beta** (1.100) are published as GitHub releases and `ghcr.io` images, built on
LLVM 23.1 for 37 MOS platform targets, and a daily check follows upstream: a new
Rust version is built, tested, merged and released by CI without intervention
(see [PLAN.md](PLAN.md) §12 for what is built and what is not: syncing the llvm-mos
backend and automatic conflict resolution are still manual). See
[docs/git-and-distribution.md](docs/git-and-distribution.md) for how binaries are
distributed.

## Using the Docker image

The quickest way to compile a MOS crate needs nothing installed locally but
Docker. The image bundles the Rust toolchain (rustc, cargo, and `core`/`alloc`
for every built-in MOS target - no `std`) and the llvm-mos SDK (the linker for
each target, the C runtime, the `mos-sim` simulator) on `PATH`; nothing gets
compiled when the image itself is built, and nothing needs to be installed to
use it.

Tags (the Rust version and the channel are in every versioned tag):

| Tag | Example | Meaning |
|---|---|---|
| `stable` | | latest stable toolchain (moving) |
| `beta` | | latest beta preview (moving) |
| `<X.Y>` | `1.99` | latest revision of that stable Rust version (moving) |
| `<X.Y.Z>-mos.<N>` | `1.99.0-mos.1` | one stable release, immutable |
| `<X.Y.Z>-beta-mos.<commit>` | `1.100.0-beta-mos.e3feeb5` | one beta build, immutable |

Use a versioned tag in CI and for anything that must be reproducible; `stable`
and `beta` move. `sha-<commit>` tags (this repository's commit) exist for
debugging only. Each image also carries labels with the channel, the Rust
version, the LLVM version and commit, and the llvm-mos SDK release:
`docker inspect --format '{{json .Config.Labels}}' ghcr.io/sbechet/rust-mos:stable`.

### Example: building a crate `foo` for the Commodore 64

```sh
cargo new foo
cd foo
```

Replace `src/main.rs` with a `#![no_std]`, `#![no_main]` program with a
C-style entry point (there is no `std::env`/`println!`, and no `#[start]`
either - MOS is a bare-metal target, `main` is called directly by the SDK's
C runtime):

```rust
// src/main.rs
#![no_std]
#![no_main]

use core::panic::PanicInfo;

#[unsafe(no_mangle)]
pub extern "C" fn main() -> core::ffi::c_int {
    // ... your program ...
    0
}

#[panic_handler]
fn panic(_: &PanicInfo) -> ! {
    loop {}
}
```

Add this to `Cargo.toml` - MOS has no stack unwinding:

```toml
[profile.release]
panic = "abort"
```

Then build it with the image. No `.cargo/config.toml` is needed: the image
already sets the linker for every built-in target as a `CARGO_TARGET_*_LINKER`
environment variable.

```sh
docker run --rm -v "$PWD":/src -w /src ghcr.io/sbechet/rust-mos:stable \
    cargo build --release --target mos-c64-none
```

`target/mos-c64-none/release/foo` is a real Commodore 64 `.prg` file (a `01
08` load-address header, then the standard llvm-mos `SYS` BASIC stub, then
your code) - load it straight into [VICE](https://vice-emu.sourceforge.io/)
or onto real hardware.

### Running it without an emulator: `mos-sim-none`

`mos-sim-none` targets llvm-mos's own simulator, which the image can also
*run* (not just build for) - useful to check a program actually works before
reaching for VICE or hardware:

```sh
docker run --rm -v "$PWD":/src -w /src ghcr.io/sbechet/rust-mos:stable \
    sh -c 'cargo build --release --target mos-sim-none &&
           mos-sim target/mos-sim-none/release/foo'
```

`tests/programs/hello` in this repository is a minimal, known-working example
of exactly this (`putchar`-based output, no platform needed) if you want a
reference to start from.

### Built-in targets

Every platform of the llvm-mos SDK is a built-in target, named
`mos-<platform>-none` after the SDK driver `mos-<platform>-clang` that links
it (the image already points each `CARGO_TARGET_*_LINKER` at the right one):

| Platform | Targets |
|---|---|
| Commodore | `mos-c64-none`, `mos-c128-none`, `mos-vic20-none`, `mos-pet-none`, `mos-geos-cbm-none` |
| Nintendo NES | `mos-nes-<mapper>-none` with mapper `nrom`, `cnrom`, `gtrom`, `mmc1`, `mmc3`, `unrom`, `unrom-512` or `action53`; `mos-fds-none` (Famicom Disk System) |
| Atari 8-bit | `mos-atari8-dos-none`, `mos-atari8-cart-std-none`, `mos-atari8-cart-xegs-none`, `mos-atari8-cart-megacart-none` |
| Other Atari | `mos-atari2600-4k-none`, `mos-atari2600-3e-none`, `mos-atari5200-supercart-none`, `mos-lynx-bll-none` |
| Other machines | `mos-a2-none` (Apple II; not `apple2`, see below), `mos-cx16-none` (Commander X16), `mos-mega65-none`, `mos-pce-none` / `mos-pce-cd-none` (PC Engine), `mos-osi-c1p-none`, `mos-supervision-none`, `mos-neo6502-none`, `mos-rp6502-none`, `mos-rpc8e-none`, `mos-eater-none`, `mos-dodo-none`, `mos-cpm65-none` |
| No platform | `mos-sim-none` (llvm-mos simulator), `mos-unknown-none` (your own linker script, fully self-contained program) |

Each target sets the CPU its platform's SDK driver uses by default (plain
`mos6502` for most; 65C02, 65EL02, 45GS02 or HuC6280 where the machine has
one). Notes:

- `mos-a2-none` is not called `mos-apple2-none` because rustc's bootstrap
  treats any target name containing "apple" as an Apple platform.
- Building for another platform works exactly like the C64 example above,
  only `--target` changes; the output file is whatever format that SDK driver
  produces. Not every platform has a console: `putchar` does not link on the
  Atari 2600, for instance, so `tests/programs/hello` is `mos-sim-none` only.
  `tests/link-check` (no libc call) is what CI links on every platform.
- A crate whose `build.rs` uses the `cc` crate will not find a C compiler for
  these targets (`cc` does not know the `mos` architecture upstream yet).

To list what the image supports:

```sh
docker run --rm ghcr.io/sbechet/rust-mos:stable rustc --print target-list | grep ^mos-
```

## Install without Docker

Linux x86_64. Downloads the toolchain and the llvm-mos SDK it was built against
(linkers, C runtime, `mos-sim`), verifies them, unpacks under
`~/.local/share/rust-mos/` and, if `rustup` is installed, links it as a toolchain:

```sh
# latest stable
curl -fsSL https://github.com/sbechet/rust-mos-sync/releases/latest/download/install-stable.sh | bash
# the rolling beta preview
curl -fsSL https://github.com/sbechet/rust-mos-sync/releases/download/beta/install-beta.sh | bash
# one specific release (its installer installs that release)
curl -fsSL https://github.com/sbechet/rust-mos-sync/releases/download/v1.99.0-mos.1/install-stable.sh | bash
```

Then `cargo +mos-stable build --release --target mos-c64-none` (add the SDK's
`bin/`, printed by the installer, to `PATH`, or set the
`CARGO_TARGET_*_LINKER` variables as the Docker image does).

## Install on Windows

Windows 10/11 x64 (`x86_64-pc-windows-msvc`), PowerShell 5.1 or 7. Downloads
the toolchain and the Windows llvm-mos SDK it was built against, verifies them,
unpacks under `%LOCALAPPDATA%\rust-mos\` and, if `rustup` is installed, links
it as a toolchain. It changes nothing else: no `PATH` edit, no
`~/.cargo/config.toml`, and the SDK `bin\` is never put on `PATH` (the SDK warns
it conflicts with an installed LLVM).

```powershell
# latest stable
irm https://github.com/sbechet/rust-mos-sync/releases/latest/download/install-stable.ps1 | iex
# the rolling beta preview
irm https://github.com/sbechet/rust-mos-sync/releases/download/beta/install-beta.ps1 | iex
```

The Windows SDK ships its platform linker drivers as `.bat` files
(`mos-c64-clang.bat`), which rustc does not find by the name built into the
target specs. The installer therefore writes `mos-env.ps1` and `mos-env.cmd`
into the SDK directory; they set `CARGO_TARGET_<TARGET>_LINKER` for every MOS
target in the current shell only:

```powershell
. "$env:LOCALAPPDATA\rust-mos\sdk-v23.2.0\mos-env.ps1"     # cmd.exe: call ...\mos-env.cmd
cargo +mos-stable build --release --target mos-c64-none
```

`mos-sim.exe`, the simulator, is in the SDK's `bin\` (run it by its full path).
The Docker image stays Linux-only.

## Building the toolchain from source

```sh
scripts/fetch.sh llvm && scripts/apply.sh llvm base-stable
scripts/fetch.sh rust && scripts/apply.sh rust base-stable
STAGE=1 scripts/build-rust.sh     # builds LLVM and fetches the llvm-mos SDK first
scripts/test.sh
```

### Building the toolchain on Windows

The same bash scripts run on Windows from Git Bash, with MSVC as the host
compiler (`x86_64-pc-windows-msvc`). Prerequisites:

- Visual Studio 2022 or its Build Tools, with "Desktop development with C++"
  and a Windows 11 SDK (CMake and Ninja come with it);
- Git for Windows ≥ 2.40 (bash, coreutils, `cygpath`, `sha256sum`, `xz`, `curl`);
- Python ≥ 3.11 from python.org (not the Microsoft Store alias, not MSYS);
- 7-Zip (`7z.exe` on `PATH`), rustup with a current stable toolchain;
- optional: LLVM for Windows (`clang-cl`, `lld-link`) and `sccache`;
- long paths enabled
  (`HKLM\SYSTEM\CurrentControlSet\Control\FileSystem\LongPathsEnabled = 1`),
  about 80 GB free, ideally a short work root excluded from Defender.

Enter the build shell with `scripts\win-shell.cmd` (from `cmd.exe` or
PowerShell): it loads the MSVC environment and starts Git Bash in the
repository; the scripts refuse to run without it. Then the same commands as on
Linux:

```sh
export WORK=E:/rms/work CACHE=E:/rms/cache     # optional: a short work root
scripts/fetch.sh llvm && scripts/apply.sh llvm base-stable
scripts/fetch.sh rust && scripts/apply.sh rust base-stable
STAGE=1 scripts/build-rust.sh
scripts/test.sh
STAGE=1 scripts/dist.sh                        # rust-mos-stable-x86_64-pc-windows-msvc.tar.xz
```

LLVM is built with static libraries and the static CRT, as Rust's own
bootstrap does for MSVC. `scripts/test.sh` sets the `CARGO_TARGET_*_LINKER`
variables to the SDK's `.bat` drivers itself.

## Licence

Same licences as the upstream projects:

- `patches/llvm/`: Apache License v2.0 with LLVM Exceptions, like LLVM and
  llvm-mos (see [patches/llvm/LICENSE.TXT](patches/llvm/LICENSE.TXT)).
- Everything else, including `patches/rust/`: MIT or Apache License 2.0, at
  your option, like Rust (see [LICENSE-MIT](LICENSE-MIT) and
  [LICENSE-APACHE](LICENSE-APACHE)).

Unless you explicitly state otherwise, any contribution intentionally submitted
for inclusion in this repository shall be licensed as above, without any
additional terms or conditions.
