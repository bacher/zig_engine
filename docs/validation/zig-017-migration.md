# Zig 0.17.1 migration

Checked on 2026-12-12 on aarch64-macos, Apple M4 Max, macOS 26.7.3.
Work is on `codex/migrate-zig-017`. Automated migration validation passes on
the official, unmodified Zig 0.17.1 with the array adapter for the known future
allocation bug applied. Both applications also passed bounded native startup
checks on Metal. System Zig and ZLS remain at 0.16.0.

The [0.17 release notes](https://ziglang.org/download/0.17.0/release-notes.html)
were reviewed. The compiler used for validation is the official 0.17.1 release,
downloaded to the ignored `tmp/zig017-migration/` directory and verified against
SHA256 `75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d`.

## Standard-library allocation bug and applied adapter

Before applying the adapter, the test `canceling a standing-space wait preserves
the endpoint and ignores its late value reply` crashed with `free of invalid memory ... or
corrupted metadata` inside `std.Io.Threaded.Future.destroy`, called by
`std.Io.Future.cancel`. The original targeted run reproduced the crash.

[zig-017-future-repro.zig](zig-017-future-repro.zig) reproduces it using only the
standard library. A concurrent function takes a pointer and a `u64`, waits on a
locked mutex, and returns an error union containing `@Vector(3, f64)`. Canceling
that future corrupts allocator metadata on Zig 0.17.1. The same reproducer passes
on the installed Zig 0.16.0.

| Native type layout | Zig 0.16.0 | Zig 0.17.1 |
| --- | --- | --- |
| `@Vector(3, f64)` size / alignment | 32 / 32 | 32 / 16 |
| Error union size / alignment | 64 / 32 | 48 / 16 |

Follow-up investigation confirmed an allocation-size bug in
`std.Io.Threaded.Future.create`, tracked upstream as
[issue #37586](https://codeberg.org/ziglang/zig/issues/37586). It was fixed in
master on 2026-12-05 by
[commit 6f178a1](https://codeberg.org/ziglang/zig/commit/6f178a1cc9adfc637180534ed4ec6370b6b5f01e),
but the fix is absent from 0.17.1 and the current `0.17.x` branch.

Both a local backport and a small array adapter passed the targeted project test
in isolated experiments. The array adapter is now applied in the main project
source: `Client.waitStandingSpace` retains its public SIMD result, while the
test's concurrent wrapper returns `![3]f64`. The cancellation request and all
regression assertions remain in place. The targeted run passes 9/9 tests using
the official, unmodified Zig 0.17.1 stdlib. See the [investigation and fix
options](zig-017-future-investigation.md). The audit found that the SIMD result
crosses a future boundary only in this regression test; the service's production
futures return `void`.

Run the standalone bug reproducer and the adapted project regression without
changing the system installation. The standalone reproducer intentionally
retains the original failing SIMD boundary; the project regression now passes:

```sh
zig017="$PWD/tmp/zig017-migration/zig-aarch64-macos-0.17.1/zig"
export ZIG_GLOBAL_CACHE_DIR="$PWD/tmp/zig017-migration/cache"
"$zig017" test docs/validation/zig-017-future-repro.zig
"$zig017" build test-world-service -Dtest-filter='canceling a standing-space wait'
```

## Completed checks

| Check on Zig 0.17.1 | Result |
| --- | --- |
| `zig build`, with pinned dependency URLs and no `--fork` | Passed, 50/50 steps; both applications linked |
| `cd gltf_loader && zig build test` | Passed, 9/9 tests |
| `zig build test-gpu -j2` | Passed, 142/142 tests across both engine topologies, using Metal |
| Demo and voxel app native startup | Both stayed running for 20 seconds on Apple M4 Max / Metal without crashes or fatal log messages; voxel used `--ephemeral` and uploaded terrain chunks |
| Interactive screen/input inspection | Not completed: native UI tool failed to attach to the application |
| Adapted standing-space cancellation regression | Passed, 9/9 tests on unmodified Zig 0.17.1 |
| Full CPU suite after applying the adapter | Passed, 91/91 steps; 7386 tests passed, 26 skipped, no failures |
| CPU renderer suite after extracting shared `GPU_Mat` | Passed, 235 tests passed, 1 skipped |
| GPU suite after extracting shared `GPU_Mat` | Passed, 142/142 tests on Metal |
| Standalone cancellation reproducer on Zig 0.16.0 | Passed |

The earlier broad CPU rerun was stopped once the independent cancellation
reproducer confirmed the blocker. The subsequent complete run with the adapter
passed before the shared `GPU_Mat` extraction. After that refactoring, both
applications rebuilt, the CPU renderer suite passed (235 passed, 1 skipped), and
both GPU topologies passed again (142/142). The loader recheck reused its valid
cached 9-test result.

The bounded native startup checks intentionally terminated each test process
after 20 seconds. This confirms startup stability; it does not test interactive
play, menu exit, or a saved-world lifecycle.

The GPU suite includes shader compilation, GPU readbacks, coordinate rebasing,
outlines, held objects, cargo, and resource lifecycle checks. Other operating
systems and ZLS 0.17.0 have not been validated.

Detailed local logs are in the ignored `tmp/zig017-migration/` directory:
`build.log`, `gltf-loader-test.log`, `gpu-test.log`, `voxel-run.log`,
`cancellation-test.log`, `future-alignment.log`, `future-alignment-016.log`, and
the earlier CPU-suite logs `test.log` / `test-final.log`. Validation after applying
the adapter is logged in `adapter-targeted.log`, `adapter-cpu.log`, and
`adapter-build.log`. Final GPU and loader rechecks are in `upgrade-gpu.log` and
`upgrade-gltf-loader.log`; startup results are in `upgrade-app-smoke.json`,
`upgrade-demo-run.log`, and `upgrade-voxel-run.log`.
Checks after extracting the shared matrix type are in `gpu-mat-render.log`,
`gpu-mat-gpu.log`, and `gpu-mat-build.log`.

## Changes retained for review

- Updated build argument forwarding, optimization tags, reflection, bit-set
  initialization, array splats, integer types, and sentinel string APIs for 0.17.
- Replaced persistence `@cImport` with the official `translate-c` package. The
  durability operations themselves retain their previous behavior.
- Made GPU upload records use explicit scalar arrays with their previous sizes
  and alignment. Shared `GPU_Mat` owns the 64-byte column-major matrix layout
  and 16-byte alignment, with `init` / `toMath` conversions at the upload boundary.
- Preserved cleanup and retry behavior when removing error captures from
  `errdefer`; preserved same-file private-method test behavior after the
  `@hasDecl` visibility change.
- Ported `gltf_loader/` and its zstbi initialization. Its separate repository has
  not been updated; the root still uses `.path = "./gltf_loader"`.
- Adjusted the allocation-failure queue test to reject resizing as well as new
  allocations, because the new test allocator can grow an existing allocation.
- Kept the dependency refresh script on explicit commits so it cannot silently
  discard the temporary graphics fixes.

## Dependency pins

| Package | Source / commit |
| --- | --- |
| zgpu | [bacher/zgpu `61fb7c2`](https://github.com/bacher/zgpu/commit/61fb7c2a894dbc2a285512c1b0d40deabec4827b), proposed upstream in [PR #33](https://github.com/zig-gamedev/zgpu/pull/33) |
| zgui | [bacher/zgui `4e5cfca`](https://github.com/bacher/zgui/commit/4e5cfcac3bf57d848dc7432868b085d9f649c64b), local checkout in `~/projects/zgui` |
| zglfw | [zig-gamedev `09da5a3`](https://github.com/zig-gamedev/zglfw/commit/09da5a3e4b4a7837a3b68a709786c3dd96f92005) |
| zmath | [zig-gamedev `4325020`](https://github.com/zig-gamedev/zmath/commit/43250209495cfb8a1a8d56c2977c563139c6eafe) |
| zstbi | [zig-gamedev `6b9bea1`](https://github.com/zig-gamedev/zstbi/commit/6b9bea1fd13eb7c8299f23605b4c6b04fccd9aa7), shared by engine and local loader |
| translate-c | [ziglang `cfac21f`](https://codeberg.org/ziglang/translate-c/commit/cfac21f3199b2b02ce3fd7db652aa456421fe4ab), 0.17-compatible branch |
| Dawn (aarch64-macos) | Existing `d2360cd` binary retained |

The zgui fork aligns its transitive zgpu/zglfw pins with the application and fixes
the removed `bufPrintZ` API. Only this additional fork was needed. Builds use
immutable remote URLs and hashes; neither external checkout is required.

The standalone SIMD reproducer remains useful for checking a future upstream
stdlib release. Interactive game checks remain manual. Publishing the local
loader and updating global Zig/ZLS remain separate user actions.
