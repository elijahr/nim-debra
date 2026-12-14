# AGENTS.md — nim-debra

Project-specific guidance for AI coding agents working on this repo. Loaded by
Claude Code, Codex, OpenCode, etc. at session start; overrides any conflicting
global agent config.

## PR Review Bot

This repo uses **gemini-code-assist[bot]** for PR reviews. NOT styleseatbot,
NOT any other bot the operator's global CLAUDE.md may reference for other
projects.

- Bot username: `gemini-code-assist[bot]`
- Re-review comment: `@gemini-code-assist please re-review`
- Auto-reviews on PR creation: **yes** — the bot fires automatically on PR
  open; on subsequent push cycles, tag explicitly via the re-review comment

If the operator's global config disagrees (e.g., recently updated for a
different project), this file is authoritative for nim-debra.

## Release tagging

Releases are CI-gated, never direct. Standard flow:

1. PR opened against `main` (target branch).
2. PR-dance with gemini-code-assist until clean approval on the LATEST
   commits — any new commit voids prior approval.
3. ALL bot feedback addressed (no out-of-scope hand-waves).
4. CI release workflow tags from `main` post-merge — no developer/agent
   ever runs `git tag vX.Y.Z` directly.

## Build / test conventions

- Nim 2.2.10 minimum (pinned in `debra.nimble`).
- Backends supported: `c`, `cpp` (Linux + macOS); `c` only on Windows MSVC
  (cpp blocked by upstream Nim/MSVC stdlib `/std:c++20` incompatibility).
- Memory managers: arc, orc, refc, atomicArc — all in CI matrix.
- Compilers: GCC, Clang, LLVM-GCC, MSVC (vcc), Nintendo Switch toolchain.

## CI matrix

`.github/workflows/ci.yml` exercises 3 OS (ubuntu-24.04, ubuntu-24.04-arm,
macos-15) × 4 MM × 2 backend on POSIX cells, plus windows-2022 × 4 MM × 1
backend (c-only — cpp upstream-blocked). Plus lint cell.

## Architecture overview (for first-time agents)

`nim-debra` is a zero-overhead compatibility facade around canonical `lockfree`.
Under the hood, `src/debra.nim` re-exports `lockfree/smr/nebr`.

- Canonical development: [https://github.com/elijahr/lockfree](https://github.com/elijahr/lockfree)
- Canonical documentation: [https://elijahr.github.io/lockfree/](https://elijahr.github.io/lockfree/)
- Algorithm: NEBR Safe Memory Reclamation (inspired by Brown 2015 DEBRA+ with documented deviations). Legacy docs archived in `lockfree/docs/legacy/nim-debra/`.

## Gotchas for AI agents

- **Bounded test suites:** every Nim test task routes through `runSuite` in `debra.nimble`, which runs each compiled suite under GNU `timeout --kill-after=10 <secs>` (default 300s) with stdin from the null device. Never add raw `nim c -r` / `nim r` calls to test tasks. Give heavy suites an explicit budget (`runSuite(file, timeoutSec = 600)`). `DEBRA_TEST_TIMEOUT=<secs>` overrides the budget; `=0` is the only opt-out and is for local debugging only. Without GNU `timeout`/`gtimeout` (stock macOS, Windows) the runner falls back to the portable `scripts/bounded_run.nim` (compiled once into `nimcache/tools/`), so suites stay bounded with no extra installs; `DEBRA_FORCE_PORTABLE_TIMEOUT=1` forces that fallback (used to test it where GNU `timeout` exists). The task only refuses to run if that helper fails to compile.
- **Fast bundled unit tests (`just test-fast` / `nimble testFast`):** nim-debra bundles only `tests/test.nim` (which aggregates the unit suites) into one binary under `nimcache/megatest.nim` with the same wall-clock timeout, under the default memory manager. The other `tests/t*.nim` files are negative/compile-fail harnesses and must not be bundled; `just test` runs everything (4 MMs, C++, `nim check` negative test, `should_fail` runner).
- **Cross-workspace compiler caching:** `config.nims`, `.envrc`, and CMake apply `-ffile-prefix-map` (mapping the physical checkout root to `/debra`) and configure `ccache` with `CCACHE_BASEDIR` and `CCACHE_NOHASHDIR=1`, while keeping `NIMCACHE` isolated per workspace (`nimcache/`). Set `CCACHE_DISABLE=1` or `POLYFORM_NO_CCACHE=1` to bypass `ccache`.
- **Dependencies:** Automated exclusively via Renovate (`.github/renovate.json`) with necessary-only `rangeStrategy: "update-lockfile"` and `**/*.nimble` rules for `elijahr/renovate` (GitHub native Dependabot security alerts remain enabled at the repository level).

- **GCC `__atomic_*_n` at 16 bytes silently calls libatomic** — even with
  `-mcx16` / `-march=armv8.1-a+lse`. Use `__sync_val_compare_and_swap` on
  GCC paths (any arch). CI's objdump regression test catches accidental
  reintroduction (`.github/workflows/ci.yml` libatomic-fallback step).
- **MSVC `_InterlockedCompareExchange128` requires 16-byte aligned
  ComparandResult** — use `__declspec(align(16))` on stack arrays.
- **ARM64 Windows DWCAS** uses `__dmb(_ARM64_BARRIER_SY)`; x64 uses
  `_mm_mfence()` — both wrap the intrinsic for explicit seq_cst.
- **DuplicateHandle leaks** on Windows if not closed — `scanAndSignal` uses
  the non-allocating `isCurrent(tid)` helper to avoid per-iteration leak.
- The atomics module is **C-only emit**; works under both `c` and `cpp`
  Nim backends via `static_assert` (cpp) vs `_Static_assert` (c) gating.

## Upstream Nim issues we depend on

If working on Windows compatibility, check these known upstream bugs first
(linked from `CHANGELOG.md` `### Known Gaps`):

- Nim cpp + MSVC + `/std:c++20`: `const char[N] → char*` errors collide
  with designated-initializer requirements
- Nim orc + Windows: `addToSharedFreeList` SIGSEGV at process teardown
  (cross-thread reclaim path)
