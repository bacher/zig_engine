# Investigation of Zig 0.17.1 Future allocation

Checked on 2026-12-12, aarch64-macos. The cause is a standard-library defect;
the project's use of `Io.concurrent` and `Future.cancel` follows the API contract.
No application implementation change or global toolchain change was made during
this investigation. Candidate fixes were tested in ignored, isolated copies.

The subsequent adapter application adds the array wrapper to the project test.
Its targeted run passes 9/9 tests on unmodified Zig 0.17.1; full CPU validation is
recorded in the [migration report](zig-017-migration.md).

## Confirmed upstream issue

- [Issue #37586](https://codeberg.org/ziglang/zig/issues/37586), closed on 2026-12-05.
- [Fix 6f178a1: Io.Threaded: fix Future allocation size for aligned results](https://codeberg.org/ziglang/zig/commit/6f178a1cc9adfc637180534ed4ec6370b6b5f01e), merged into master on 2026-12-05.
- As checked today, `0.17.x` still points to the 0.17.1 release commit
  `be248cc1fdc3cc654f9ec8ba68514bcb93b204fe` and lacks the fix. The official
  download index still lists 0.17.1 as the latest 0.17 release.

`concurrent` accepts arbitrary result types and passes their size and alignment
to the I/O implementation. There is no documented restriction forbidding a SIMD
result. In our test, the arguments and synchronization state outlive the future,
only one thread awaits/cancels it, and the task propagates `error.Canceled` from
the mutex lock. The original service and a stdlib-only example both reproduce
the failure.

## Cause and measured layout

`std.Io.Threaded.Future.create` reserves space for an internal header, copied
arguments, and the task result. It accounts for possible misalignment of the
arguments, but fails to reserve equivalent slack for the result. The allocation
itself is only required to satisfy the header's alignment.

Instrumentation in a separate copy of Zig 0.17.1's `lib/` measured:

| Component | Bytes |
| --- | --- |
| Internal future header size / alignment | 64 / 8 |
| Arguments size / alignment | 16 / 8 |
| Result error union size / alignment | 48 / 16 |
| Allocated length | 128 |
| Actual result offset when the allocation starts 8 bytes past a 16-byte boundary | 88 |
| Required allocation length at that address | 88 + 48 = 136 |

The missing 8 bytes allow the result write to overwrite allocator metadata.
`SafeAllocator` reports the damage when `cancel` or `await` frees the future.
A bounds assertion placed immediately after calculating the result address
fails inside `Future.create`, before the worker has started. This locates the
defect in allocation sizing rather than in the game's task body.

`await` also reproduces the crash with an immediately successful task and no
cancellation or locked mutex. Passing the 0.16 test is not proof that the old
algorithm was correct: the same sizing algorithm exists in the installed 0.16
stdlib, but the result layout and allocator behavior differ.

## Experiments

All checks below used Zig 0.17.1 on the native Mac unless stated otherwise.
The targeted project command was
`zig build test-world-service -Dtest-filter='canceling a standing-space wait'`.

| Experiment | Outcome |
| --- | --- |
| Original SIMD error-union result, stock stdlib, cancel | Allocator metadata panic |
| Same result, stock stdlib, successful await | Same allocator metadata panic |
| Original reproducer on installed Zig 0.16.0 | Pass |
| Original reproducer, separate stdlib copy with result-alignment slack | Pass, 100 iterations |
| Successful await, same stdlib fix | Pass, 100 iterations |
| Original project cancellation test, same stdlib fix | 9/9 tests pass in the filtered run |
| Array adapter, stock stdlib | Cancellation and returned coordinates pass, 100 iterations each |
| `Future(void)` with output in caller-owned state, stock stdlib | Cancellation and returned coordinates pass, 100 iterations each |
| Original project cancellation test with array adapter, isolated source copy and stock stdlib | 9/9 tests pass in the filtered run |

The stdlib experiment applies the same result-slack calculation as the official
upstream fix. It does not replace the compiler executable, change allocators, or
disable runtime checks. During the investigation, validation was limited to the
identified failure. The subsequent full-suite result with the applied array
adapter is recorded in the migration report.

## Fix options

1. **Use an array adapter at this task boundary.** Keep the existing public
   `Client.waitStandingSpace` API returning `!@Vector(3, f64)`. A small wrapper
   returns the same coordinates as `![3]f64` to `concurrent`, reducing the result
   alignment to 8. Cancellation remains real and the regression assertions stay
   intact. This works with the official unmodified 0.17.1 toolchain. The audit of
   all `concurrent`/`async`/`Future` occurrences found that this SIMD result crosses
   a future boundary only in the cancellation regression test. Production service
   futures return `void`; the mailbox test consumer returns `bool`. See the
   [adapter patch](zig-017-future-array-adapter.patch), now applied in the project.
2. **Return `void` from the worker and store the result in caller-owned state.**
   The caller must keep that state alive and read it after `await`/`cancel` joins
   the worker. This preserves the SIMD value without passing it through the
   broken result allocation. It is a useful pattern for future application
   tasks, but is more code than the array adapter in this particular test.
3. **Backport the official fix into a project-local Zig 0.17.1 toolchain.**
   This fixes aligned future results generally and keeps the application code
   unchanged. It requires reproducibly preparing that stdlib in development and
   CI. Package pins in `build.zig.zon` cannot replace the compiler's stdlib.
   See the [experimental stdlib patch](zig-017-future-stdlib.patch). The tested
   local copy is `tmp/zig017-investigation/lib-probe`; build it with
   `zig build --zig-lib="$PWD/tmp/zig017-investigation/lib-probe" ...` or run a
   standalone test with `zig test --zig-lib-dir ...`.
4. **Wait for a 0.17 backport/release, or adopt a fixed development compiler.**
   No fixed 0.17 release was available at the time of the check. Current master
   contains the fix, but is 0.18 development and would require another dependency
   and language compatibility assessment. No 0.18 migration was attempted.

For this project's 0.17 migration, the array adapter is the smallest change and
allows using the official compiler. A local stdlib backport is the option that
fixes the general allocation defect, at the cost of maintaining a toolchain
patch. Changing the allocator or disabling checks can hide the invalid write;
they do not correct the allocation contract.

Diagnostic logs and experimental source copies remain under the ignored
`tmp/zig017-investigation/` directory. Relevant logs are `instrumented.log`,
`patched-repro.log`, `patched-await.log`, `patched-project.log`,
`workaround-checks.log`, `array-project.log`, and `await-result.log`. Upstream
source snapshots and API responses are retained there too.
