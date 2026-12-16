# rust-mos-sync — Automation Plan

This document is written for **Claude Code**. It describes the goal, the architecture and the implementation phases of `rust-mos-sync`, a project that keeps a Rust toolchain for the MOS 6502 family permanently in sync with **Rust stable**, using the **llvm-mos** backend.

The project is hosted on **GitHub**. CI uses **GitHub Actions** on GitHub-hosted runners (a self-hosted runner can be added later, see §11). Binaries are published as GitHub releases and container images on `ghcr.io` (see `docs/git-and-distribution.md`). The design stays *patches, not forks* (§2): GitHub forks of this repository are welcome, and patched upstream branches may be published for browsing, but they are always regenerated from `patches/`.

When something in this plan is ambiguous or conflicts with reality (e.g. an upstream layout changed), stop and ask the maintainer rather than guessing.

---

## 1. Context

- **llvm-mos** (`github.com/llvm-mos/llvm-mos`) is a fork of LLVM adding a MOS 65xx backend. It tracks upstream LLVM `main` continuously.
- **llvm-mos-sdk** (`github.com/llvm-mos/llvm-mos-sdk`) provides the C runtime, linker scripts, platform targets and the `mos-sim` simulator.
- **rust-mos** (`github.com/mrk-its/rust-mos`) was a fork of `rust-lang/rust` targeting MOS. It is now far behind Rust stable.
- **Rust** pins its LLVM via the `src/llvm-project` submodule, pointing at a branch of `rust-lang/llvm-project` named like `rustc/<llvm-major>.<minor>-<date>`.

**Root cause of rust-mos falling behind:** llvm-mos tracks LLVM `main`, while Rust stable uses an older, pinned LLVM. Building rustc against llvm-mos breaks `compiler/rustc_llvm` (the C++ wrapper) whenever the LLVM C++ API diverges.

## 2. Goals and non-goals

**Goals**

- Produce a MOS-capable Rust toolchain (rustc, cargo, and the `rust-std` distribution component for MOS targets — see §3.2) for **every Rust stable release**, and a preview for every beta.
- Fully automated pipeline; human involvement limited to optional approval.
- Everything reproducible locally with the same scripts the CI runs.
- Keep the patch sets as small as possible.

**Non-goals**

- No long-lived fork of `rust-lang/rust` or `rust-lang/cargo`. This repo stores **patches**, not forks.
- No `std` for MOS: these machines have no OS (no files, threads, network, clock). All MOS code is `#![no_std]` and uses only `core` and, with an allocator, `alloc`. Do not attempt a stub/"unsupported" `std` either.
- No upstreaming work in this repo (tracked separately).

## 3. Key design decisions

1. **Invert the LLVM fork direction.** Do not build rustc against llvm-mos `main`. Instead build an LLVM = *Rust's LLVM branch* + *the MOS backend patch*. The MOS patch is extracted from the llvm-mos merge commit whose upstream LLVM version is closest to Rust's branch, which keeps the diff essentially limited to MOS additions.
2. **Built-in MOS targets in rustc** (patch `compiler/rustc_target/src/spec/`) rather than JSON custom targets, so that `x.py dist` can ship a prebuilt `rust-std` component for MOS targets and users on stable do not need `-Z build-std`. If this proves too invasive, fall back to JSON targets + documented `RUSTC_BOOTSTRAP=1 -Z build-std=core,alloc`. Ask before switching.
   **Naming note:** `rust-std` is the name of the rustup/dist *component* holding the precompiled libraries for a target. For MOS targets it must contain **only `core`, `alloc` and `compiler_builtins` — never `std`** (same as existing `no_std` targets such as `thumbv6m-none-eabi`). Configure the targets and bootstrap accordingly.
3. **No cargo patch.** A vanilla cargo should work. The historical cargo fork only existed to force a patched `compiler-builtins`, which is believed to be no longer necessary. Verify in Phase 1; if a patch turns out to be needed, add `patches/cargo/` and report why.
4. **LLVM build is cached by content hash** (Rust LLVM commit + hash of the channel's `patches/llvm/<NN.N>/` series). Rust-only updates must reuse the cached LLVM.
5. **Beta is tracked, not just stable.** LLVM bumps appear on beta 6–12 weeks before stable; the pipeline must prepare them in advance.

## 4. Repository layout

```
rust-mos-sync/
├── PLAN.md                  # this file
├── CLAUDE.md                # short conventions + pointer to PLAN.md
├── versions.toml            # single source of truth for current state
├── patches/
│   ├── llvm/<NN.N>/         # one git format-patch series per Rust LLVM branch, on top of rust-lang/llvm-project
│   └── rust/<X.Y>/          # one git format-patch series per Rust minor version
├── targets/                 # target definitions (source for rustc spec patch, or JSON fallback)
├── config/
│   └── bootstrap.toml.in    # template for rust's bootstrap config (config.toml on old versions)
├── tests/
│   ├── programs/            # small no_std Rust programs + expected mos-sim output
│   └── size-baseline.json   # code size baseline per test program
├── scripts/
│   ├── lib.sh               # shared helpers (logging, versions.toml read/write)
│   ├── fetch.sh             # clone/fetch upstream sources into work/
│   ├── apply.sh             # apply patch series; exit 2 on conflict
│   ├── build-llvm.sh
│   ├── build-sdk.sh
│   ├── build-rust.sh
│   ├── test.sh
│   ├── dist.sh
│   ├── regen-patches.sh     # re-export patch series from work trees
│   ├── detect.sh            # compare upstream state with versions.toml
│   └── github.sh            # PR / issue / release helpers via the `gh` CLI
├── ci/
│   └── claude/              # prompts used by CI for Claude Code
├── docker/                  # Dockerfile of the ready-to-use MOS toolchain image
└── .github/
    └── workflows/
        ├── watch.yml
        ├── sync-rust.yml
        ├── sync-mos-backend.yml
        ├── llvm-bump.yml
        └── release.yml
```

`work/` (upstream checkouts, build dirs) and `cache/` are git-ignored.

## 5. `versions.toml` schema

```toml
[rust.stable]
tag = "1.xx.y"                # rust-lang/rust tag
llvm_branch = "rustc/NN.N-YYYY-MM-DD"
llvm_commit = "<sha>"         # commit of src/llvm-project at that tag

[rust.beta]
tag = "1.xx.0-beta.N"
llvm_branch = "..."
llvm_commit = "..."

[llvm_mos]
last_synced = "<sha>"         # last llvm-mos commit whose MOS-only changes were cherry-picked
deferred = ["<sha>", ...]     # MOS commits that failed to apply; retried at next LLVM bump

[llvm_mos_sdk]
release = "vNN.N.N"           # prebuilt SDK release used for linking and mos-sim
sha256 = "<sha256>"           # of llvm-mos-linux.tar.xz
sha256_windows = "<sha256>"   # of llvm-mos-windows.7z (x86_64-pc-windows-msvc hosts)
commit = "<sha>"

[release]
mos_revision = 1              # N in 1.xx.y-mos.N; reset to 1 on new Rust tag
```

All scripts read and write this file through helpers in `scripts/lib.sh`. Workflows only change it via commits in pull requests.

## 6. Script contracts

Every script must:

- be POSIX `sh` or `bash` with `set -euo pipefail`;
- be runnable locally with the same result as in CI;
- be idempotent;
- use exit codes: `0` success, `1` error, `2` patch conflict (so CI can hand over to Claude Code), `3` test failure.

Specifics:

- `fetch.sh <component>`: shallow where possible; never re-clone LLVM if `work/` already has the objects.
- `apply.sh <llvm|rust> <base-ref>`: creates a fresh branch from `<base-ref>` and runs `git am -3`. On conflict, leaves the tree in the conflicted state and exits `2`.
- `build-llvm.sh`: computes the cache key, restores from cache if present, otherwise builds with `LLVM_TARGETS_TO_BUILD="MOS;X86"` (add `AArch64` on arm64 hosts), `LLVM_ENABLE_PROJECTS="clang;lld"`, `LLVM_BUILD_LLVM_DYLIB=ON`, `LLVM_LINK_LLVM_DYLIB=ON`, utils installed, then stores in cache. On Windows (MSVC) it builds static LLVM libraries with the static CRT and no zlib instead, as Rust's own bootstrap does there (the dylib build is not supported with MSVC and rustc is always `+crt-static` on `*-pc-windows-msvc`); the static install is still relocatable.
- `build-rust.sh`: renders `bootstrap.toml` from the template pointing `llvm-config` at the cached LLVM, sets `rust.description = "mos"` (or equivalent) and builds rustc, cargo and the host `rust-std` component, plus the MOS `rust-std` components (`core`, `alloc`, `compiler_builtins` only).
- `test.sh`: runs the test tiers of §9; writes a JUnit-style or plain summary to `work/test-report.txt`.
- `regen-patches.sh <llvm|rust>`: regenerates the series with `git format-patch --no-numbered --zero-commit --no-signature` so diffs between regenerations stay minimal.

## 7. Workflows (GitHub Actions)

Workflow files live in `.github/workflows/`. Prefer plain `run:` steps over third-party actions (only official `actions/*` ones). Heavy jobs run on GitHub-hosted `ubuntu-24.04` runners (4 vCPU, 16 GB RAM, ~14 GB free disk, 6 h per job): each workflow first frees disk space, and the build is split into jobs (LLVM, rustc, dist) that pass the LLVM install through the LLVM cache (§11) so no job exceeds 6 h.

### 7.1 `watch.yml` — detection (cron, daily)

1. Run `scripts/detect.sh`, which uses `git ls-remote` against `rust-lang/rust` for tags and the `src/llvm-project` submodule commit of the latest stable and beta tags, and against `llvm-mos/llvm-mos` and `llvm-mos-sdk` for new commits.
2. Depending on the diff with `versions.toml`, dispatch:
   - new Rust tag, same LLVM branch → `sync-rust.yml`
   - new Rust tag (usually beta) with a new LLVM branch → `llvm-bump.yml`
   - new llvm-mos commits touching `llvm/lib/Target/MOS` or `llvm/test/CodeGen/MOS` → `sync-mos-backend.yml`
3. Never run two sync workflows concurrently on the same channel (use a concurrency group).

### 7.2 `sync-rust.yml`

1. Fetch the new Rust tag; `apply.sh rust <tag>`.
2. On exit `2`, run Claude Code (§8) with `ci/claude/resolve-rust.md`.
3. Build LLVM (cache hit expected), SDK, Rust; run tests.
4. Update `versions.toml`, regenerate patches, open a PR with the test summary.

### 7.3 `sync-mos-backend.yml`

1. List new llvm-mos commits since `last_synced`, filtered on MOS-only paths.
2. Cherry-pick each onto the current LLVM work branch. Any commit that does not apply cleanly or breaks the MOS lit tests goes into `deferred` — do **not** involve Claude Code here, do not block.
3. Rebuild LLVM, run tests, regenerate the series in `patches/llvm/<NN.N>/`, open a PR.

### 7.4 `llvm-bump.yml`

1. Resolve the new `rustc/...` branch and its upstream LLVM version.
2. Find in llvm-mos history the upstream merge commit closest to (not newer than, if possible) that version. Record it as `base_merge`.
3. Extract the MOS patch as the diff between that merge commit and its upstream parent, restricted to MOS-relevant changes; list any file touched outside `llvm/lib/Target/MOS`, `llvm/test/*/MOS`, `clang/`, `lld/` in the PR description.
4. Apply onto the Rust LLVM branch; on conflict, Claude Code with `ci/claude/resolve-llvm.md`.
5. Retry `deferred` commits; keep those still failing.
6. Full build and full test suite. Open a PR labelled `llvm-bump` which **requires human approval** (see §10).

### 7.5 `release.yml`

Triggered on merge to `main` when `versions.toml` changed.

1. `dist.sh`: `x.py dist` for each host (`x86_64-unknown-linux-gnu`, `aarch64-unknown-linux-gnu`, `aarch64-apple-darwin` if a macOS runner is available, `x86_64-pc-windows-msvc`).
2. Version string: `<rust-version>-mos.<N>`.
3. Publish as a GitHub release (`gh release create`) plus checksums. Provide `install.sh` that unpacks and runs `rustup toolchain link mos-stable <path>` (and `mos-beta`), and `install-<channel>.ps1` (from `config/install.ps1.in`) for Windows hosts.
4. Build and push the Docker image (`docker/`, toolchain + llvm-mos SDK, ready for `cargo build --target mos-c64-none`) to `ghcr.io`, tagged `<rust-version>-mos.<N>` and `stable`/`beta`.
5. Later phase: generate rustup channel manifests to support `RUSTUP_DIST_SERVER`.

## 8. Claude Code in CI

Claude Code is invoked **only** when a patch series does not apply or a build fails after applying. It runs in headless mode (`claude -p`) on the runner, with the API key stored as a GitHub Actions secret.

Guardrails:

- Runs in an isolated worktree; has no push rights on `main`; the workflow, not Claude, pushes the PR branch.
- Restricted tools: read/edit files, `git` (no push), `scripts/*`. No network access beyond what the scripts need.
- Bounded number of turns; on exhaustion, the workflow opens an issue with logs instead of a PR.
- Must only modify code in the conflicted hunks or the minimal surrounding context. Must not change behaviour of non-MOS targets.
- Must end with the relevant tests green and patches regenerated via `regen-patches.sh`.
- Must write `work/claude-report.md` explaining each conflict and the chosen resolution; the workflow includes it in the PR body.

Prompts are stored in `ci/claude/` and versioned like code.

## 9. Test tiers

1. **LLVM**: `llvm-lit` on `llvm/test/CodeGen/MOS` and `llvm/test/MC/MOS`.
2. **Rust build**: `core` and `alloc` compile for every MOS target.
3. **Runtime**: each program in `tests/programs/` is built for `mos-sim` and executed with the SDK simulator; stdout and exit code are compared with the expected files.
4. **Code size**: size of each test binary compared with `tests/size-baseline.json`; a regression above a threshold (default 5 %) fails the run. Baseline updates require an explicit commit.
5. **Smoke test with vanilla cargo**: create a fresh crate targeting a MOS platform and `cargo build --release` it with the produced toolchain.

A richer test suite is what makes auto-merge safe; grow `tests/programs/` over time (integer widths incl. `i128`, floats, `alloc` collections, panics, interrupts/`asm!` where supported).

## 10. Merge and release policy

- **Rust-only syncs and MOS backend syncs**: auto-merge if all test tiers pass. Released first on the `beta` channel; promoted to `stable` automatically after 7 days without a regression issue.
  *Implemented so far (2026-10-01):* `sync-rust.yml` merges its own PR and dispatches `release.yml` once its test tiers pass (no 7-day beta soak yet - each channel is synced and released independently; the beta->stable promotion delay is still to build). Needs the repo setting "Allow GitHub Actions to create and approve pull requests".
- **LLVM bumps**: always require a human approval on the PR before merge.
- **Failures**: any failed workflow opens (or updates) a single issue per channel with logs and the Claude report; it is closed automatically by the next successful run.

## 11. Infrastructure

- GitHub-hosted runners (free for public repositories) are the default: `ubuntu-24.04` for x86_64 Linux, `ubuntu-24.04-arm` for aarch64 Linux, `macos-14` for aarch64 macOS, `windows-2025` for x86_64 Windows (MSVC; the same bash scripts run from Git Bash after `vcvars64.bat`, `sccache` instead of `ccache`). Free disk space first (remove preinstalled SDKs) and respect the 6 h job limit.
- A self-hosted runner with label `mos-builder` is optional (e.g. the maintainer's machine); workflows must work on both.
- LLVM installs are cached by key (§3.4) as assets of a dedicated release `llvm-cache` of this repository (durable, plain HTTPS download); the GitHub Actions cache is only a short-lived speed-up on top. `sccache` for rustc where useful.
- Upstream sources are fetched with plain `git`; the GitHub API (through `gh`) is used only for this repository (PRs, issues, releases).
- Storage and retention of binaries: see `docs/git-and-distribution.md`.

## 12. Implementation phases

Complete each phase fully, including its acceptance criteria, before starting the next. Commit in small, reviewable steps.

**Phase 1 — Manual bootstrap (local, interactive). ✅ Done 2026-09-27.**
Build the first `rust-X.Y-mos` LLVM as described in §7.4, then patch rustc for the MOS targets.
*Done when:* a toolchain built from `patches/` + `versions.toml` by the scripts compiles and runs `tests/programs/hello` on `mos-sim`, with vanilla cargo.
Verified on GitHub Actions (a clean machine each run):
[run 36344834435](https://github.com/sbechet/rust-mos-sync/actions/runs/36344834435) —
`hello` runs correctly on `mos-sim`, and `cargo` on `PATH` (no fork, no
`-Z build-std`) builds and runs a fresh crate against the toolchain
(tier 5 smoke test). rustc/22.1 + the llvm-mos backend needed 4 backend
patches beyond the extracted merge (an API adaptation, 128-bit div/rem,
saturating float casts, three-way compare) and one target-level opt-out
(f16/f128); see `docs/backlog.md`.

**Phase 2 — Reproducible scripts. ✅ Done 2026-09-29, alongside Phase 1.**
Implement all scripts of §6 and the test tiers of §9.
All of §6 exists and runs unattended in CI except `detect.sh` and
`forgejo.sh`/`github.sh` (not needed before Phase 3). `dist.sh` packages
`build-rust.sh`'s raw stage directory (with a snapshot/restore step working
around a bootstrap quirk, see `docs/backlog.md`) rather than using `x dist`/
`x install`; migrating to those is tracked as a follow-up, not required for
this phase's acceptance criterion. All 5 test tiers of §9 run in `test.sh`.
*Done when:* on a clean machine, `fetch → apply → build-llvm → build-sdk → build-rust → test → dist` succeeds with no manual step.
The packaging logic itself was proven in CI before being factored out into
`dist.sh` ([run 36631014475](https://github.com/sbechet/rust-mos-sync/actions/runs/36631014475));
the refactor should be a no-op but has not been independently re-verified yet.

**Phase 3 — CI for Rust syncs and releases. ✅ In production since 2026-10-02.**
`watch.yml`, `sync-rust.yml`, `release.yml` (including the Docker image), `github.sh`.
*Done when:* a new Rust point release produces a PR and, after merge, a published toolchain without intervention (Claude Code not yet enabled).
First real dispatch of `sync-rust.yml` (channel=beta, 2026-09-30) exercised
detection, branching, the `versions.toml` bump, conditional steps and
failure-issue reporting correctly end to end, but hit a real wall applying
`patches/llvm/` to beta's LLVM branch (`docs/backlog.md` -1, a genuine
Phase 6 dependency, not a Phase 3 bug - fixed `detect.sh`'s classification
so this reports as `llvm-bump` now instead of retrying a doomed build
daily). Stable's success path (build, test, PR) still needs a real new
stable tag to confirm; the maintainer chose to wait for one rather than a
synthetic test.
Two one-time maintainer setup steps needed before this is fully automatic:
1. Create the GitHub labels `sync-rust-failure-stable`, `sync-rust-failure-beta`,
   `llvm-bump-needed-stable`, `llvm-bump-needed-beta`, `watch-pending`,
   `release-failure-stable`, `release-failure-beta` on the repo
   (`gh issue create --label X` errors if the label doesn't exist yet).
2. Optional, for `watch.yml` to dispatch `sync-rust.yml` automatically: add a
   repo secret `WORKFLOW_DISPATCH_TOKEN` holding a fine-grained PAT with this
   repo's Actions read/write (`GITHUB_TOKEN` cannot dispatch another
   workflow's `workflow_dispatch` - a deliberate GitHub restriction).
   Without it, `watch.yml` still runs daily and opens a tracking issue
   listing what's pending, for `sync-rust.yml` to be run by hand instead.

`docker/Dockerfile` and the `docker` job of `build.yml` were built ahead of
the rest of this phase (maintainer's call, 2026-09-30) since a working
toolchain from Phase 1-2 was already enough to build and smoke-test it. Its
steps were later factored out into `.github/workflows/docker-image.yml`, a
reusable (`workflow_call`) workflow, so `release.yml` could call the exact
same build+smoke-test+push logic instead of duplicating it; `build.yml`'s
`docker` job now just calls it too (manual `build_docker` input, still
gated off on `pull_request` events).

`release.yml` is written (2026-09-30): triggers on push-to-`main` when
`versions.toml` changes (or `workflow_dispatch` with an explicit channel,
for a manual re-release), diffs `versions.toml`'s `[rust.stable]`/
`[rust.beta]` sections against the previous commit to decide which
channel(s) actually changed, then per channel: rebuilds LLVM (a cache hit
in the common case, since the `sync-rust.yml` run that produced this
`versions.toml` change just built and cached the same key) and rustc at
`STAGE=2`, runs all 5 test tiers, packages via `dist.sh`, renders
`install.sh` from `config/install.sh.in` (fills in the pinned
`llvm_mos_sdk.release`/`sha256`), and publishes: an immutable
`v<rust.stable.tag>-mos.<release.mos_revision>` GitHub release for stable,
or a rolling pre-release tagged `beta` (assets replaced with `--clobber`)
for beta - then calls `docker-image.yml` to push the matching `ghcr.io`
image tagged `<channel>`, `sha-<commit>` and the version tag. A build
failure opens/updates a `release-failure-<channel>` tracking issue via
`github.sh` (label needs creating like the others below).
**Validated for real (2026-10-02).** `watch.yml` (with the
`WORKFLOW_DISPATCH_TOKEN` secret now set) dispatched `sync-rust.yml` for beta by
itself; it built, tested, opened PR #14, `github-actions[bot]` merged it and
dispatched `release.yml`, which published the rolling `beta` pre-release and
image. The first stable release, `v1.99.0-mos.1` (Rust 1.99.0 on LLVM 23.1),
went out through `release.yml` too, triggered by merging the PR that added
`patches/rust/1.99/` by hand (stable moved to a new LLVM branch, which needs
its Rust patch series first). Setup steps 1 and 2 above are done.
Lessons that changed the workflows: a sync takes about an hour, so a workflow
change merged to `main` meanwhile made its push fail (`GITHUB_TOKEN` cannot push
a branch that differs from `main` in `.github/workflows`) - `sync-rust.yml` now
rebases on `main` before pushing; and the installer, never run before, failed on
the published release (see the checksum fix, PR #15).
`release.yml` also has a *historic* mode (`versions_ref`, 2026-10-02) to
re-publish an old state of `versions.toml` (e.g. stable 1.98.1) without moving
the `stable`/`<X.Y>` image tags or GitHub's "latest".
Still open in this phase: the stable path through `sync-rust.yml` itself (no new
stable tag since 1.99.0), and the 7-day beta soak before stable (PLAN §10; moved
to Phase 7: each channel is synced and released independently for now).

**Phase 4 — MOS backend sync. Implemented 2026-10-22, not yet run for real** (42
new llvm-mos commits pending as of 2026-10-22, up from 31 on 2026-10-02 - watch's
daily tracking issue #4 only ever reported the growing count, since
`sync-mos-backend.yml` did not exist yet to act on it).
`scripts/sync-mos-backend.sh` lists new llvm-mos commits touching MOS paths
since `llvm_mos.last_synced`, plus everything still in `llvm_mos.deferred`
from a previous run (retried every time, like `llvm-bump.sh` §7.4 step 5 -
not in the original §7.3 text, but deferring forever without ever retrying
would make the mechanism a one-way ratchet). A "Merge from upstream LLVM"
commit (llvm-mos periodically merges in further upstream LLVM commits; 8 of
the 42 are these) is never cherry-picked whole - that would drag in
unrelated history going back tens of thousands of commits, the exact trap
`extract-mos-patch.sh` already avoids for the big version-to-version bump.
Only its diff against its first parent, restricted to the MOS paths, is
applied. A regular commit (34 of the 42) is applied whole, non-MOS files and
all: a handful do touch shared LLVM core files (`MIRParser`, `LiveVariables`,
`llvm-mc`) alongside `llvm/lib/Target/MOS` - trimming to MOS-only risks an
incomplete port of the feature, not a safer one, and `patches/llvm/*/0001`
already works the same way. Each application is tried with `git apply
--check -3`/`git am -3`; one that doesn't apply, breaks the incremental LLVM
build, or breaks a MOS lit test is reverted and deferred, never involving
Claude Code and never blocking the rest of the list (PLAN.md §7.3). The
per-commit incremental build reuses `$WORK/llvm-build` via a new
`build-llvm.sh --configure` mode (added alongside this; factored the cmake
invocation into `lib.sh`'s `llvm_cmake_configure` so both share it) rather
than `build-llvm.sh`'s normal cache-keyed path, which asserts the work tree
is exactly base + the committed series - true only after `regen-patches.sh`
re-exports the result, i.e. once per `sync-mos-backend.yml` run, not once
per candidate commit.
`sync-mos-backend.yml` mirrors `sync-rust.yml`'s structure and auto-merge
policy (PLAN.md §10: "MOS backend syncs: auto-merge if all test tiers
pass") - fetch/apply, the script above, `regen-patches.sh`, the full build
and all 5 test tiers, PR, auto-merge, `release.yml` dispatch. `watch.yml`
now dispatches it like `sync-rust.yml` when `WORKFLOW_DISPATCH_TOKEN` is
set (`detect.sh`'s `sync-mos-backend` line has no channel - `llvm_mos.*` is
global, not per-channel - so it dispatches for `stable`; if stable and beta
ever diverge onto different LLVM branches, the maintainer runs it for beta
by hand too). The `sync-mos-backend-failure-stable`/`-beta` labels this
needs were created on the repo (the one-time step Phase 3 already
documents for the other workflows).
*Not done when this was written:* a real run. Locally replaying the 42
candidates' plain-text patches against `work/llvm-project`'s `mos` branch
(outside the script, `git apply --check -3`/`git am -3` only, no build) hit
real conflicts as early as the 1st and 13th candidates, confirming the
deferred-commit mechanism is not theoretical - but the sandbox this was
written in has 2 cores and no verified incremental-LLVM-build timing, so
the build/lit side of the loop is unverified; the first real signal is a
`workflow_dispatch` of `sync-mos-backend.yml`.

**Phase 5 — Claude Code conflict resolution. Not started.** Conflicts that scripts cannot resolve open an issue; the LLVM 23.1 and Rust 1.99/1.100 series were resolved by hand.
Headless invocation, guardrails, prompts in `ci/claude/`, reports in PRs. Test it by replaying a past conflict.

**Phase 6 — LLVM bumps. Done by hand 2026-10-02, workflow not yet run by itself.** The LLVM 23.1 series (beta, then stable) was produced with `scripts/llvm-bump.sh` and fixed by hand to build, pass tier 1 and ship in two releases; `llvm-bump.yml` itself has not been dispatched yet, so the *Done when* ("a simulated bump completes end to end") is not formally met.
`llvm-bump.yml`, driven from beta. One MOS patch series per LLVM version (`patches/llvm/<NN.N>/`, with the llvm-mos merge it was extracted from in `BASE_MERGE`) so stable can stay on the old LLVM while beta's bump is prepared: each channel uses the series of its own `llvm_branch`, `detect.sh` reports `llvm-bump` when a branch has none, `llvm_mos.patched_branch` is gone. `scripts/llvm-bump.sh <channel>` extracts the patch (clang/lld/compiler-rt left out: we build LLVM only), applies it, resolves upstream-drift conflicts in other targets/non-MOS tests to the Rust side, and exits 2 on real ones (resolve in `work/llvm-project`, then `--continue`). **Known gap (2026-10-02):** two `CodeGen/MOS` lit tests (`legalizer.mir`, `shift-rotate.ll`) fail on 23.1 on instruction order in their CHECK lines (same instructions, different order after LLVM 23's changes). They are listed in `patches/llvm/23.1/KNOWN_LIT_FAILURES`, which `test.sh` tier 1 reports as WARN instead of failing, until the generated code is verified on a working example (the maintainer's call: end-to-end `hello` on `mos-sim`, then either fix the CHECKs or prove the output equivalent, then delete the file). Any other failing lit test still fails the tier. `patches/rust/` got the same layout (`<X.Y>/`, the version read from the checkout's `src/version`): beta's Rust 1.100 needed its own series (different `STAGE0_MISSING_TARGETS`, a `va_arg.rs` arm, and bootstrap pins `cc` 1.2.62 where stable pins 1.2.28, so the vendored `cc` of patch 0003 differs per version); `patches/rust/1.98/` is stable's. A new minor with no series yet fails `apply.sh` with exit 2 (copy the nearest series and resolve). The 23.1 series (beta) was produced this way, with 7 hand-resolved conflicts and a port of the MOS `llvm-readobj`/`MOSFlags` code to 23's `EnumStrings` API. *Done when:* a simulated bump (previous → current Rust LLVM branch) completes end to end.

**Phase 7 — Distribution polish.** Done so far: readable image tags and labels, pinned installers, historic re-publish. Open:
Beta→stable promotion, rustup manifests, additional hosts.
*Additional hosts, 2026-12-16:* `x86_64-pc-windows-msvc` builds locally with the same scripts: Git Bash entered through `scripts/win-shell.cmd` (MSVC environment), mixed-form `E:/...` paths throughout, static LLVM + static CRT, the Windows llvm-mos SDK (`llvm-mos-windows.7z`, `llvm_mos_sdk.sha256_windows`) whose platform drivers are `.bat` files, so `CARGO_TARGET_*_LINKER` must point at them (`scripts/lib.sh` `mos_linker_env`, the `mos-env.ps1`/`.cmd` written by `config/install.ps1.in`). CI: `build.yml` and `release.yml` run their `llvm` and `rust` jobs as a matrix over the host, with a `windows-2025` leg next to `ubuntu-24.04` (`actions/setup-python`, vcvars64 through `GITHUB_ENV`, `WORK`/`CACHE` on the emptiest drive, pinned `sccache` for LLVM); each leg publishes its own tarball, `.sha256` and installer (`install-<channel>.sh` or `.ps1`) into the channel's release, and a failed Windows leg reports into the same `release-failure-<channel>` issue from a Linux job (`github.sh` stays Linux-only). With the repository variable `WINDOWS_RUNNER` set, the Windows legs of pushes, dispatches and releases run on a self-hosted `mos-builder` runner instead, with persistent `WORK`/`CACHE` (`docs/windows-runner.md`); pull requests stay on `windows-2025`. Not yet run on GitHub. The Docker image stays Linux-only.

## 13. Conventions for Claude Code

- Read `versions.toml` first in every session to know the current state.
- Never edit files under `work/` as a way to fix something permanently; the fix belongs in `patches/`, `scripts/` or `config/`.
- Commit messages: `<area>: <summary>` where area is one of `llvm`, `rust`, `scripts`, `ci`, `tests`, `docs`.
- Ask the maintainer before: changing a design decision in §3, touching behaviour of non-MOS targets, relaxing a test threshold, or adding a cargo patch.
- Keep this plan up to date when reality diverges from it; propose the edit in the same PR.
