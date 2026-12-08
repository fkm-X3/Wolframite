# Wolframite Runtime (`wfr_std`)

The libc-free Wolframite runtime, developed at
[Iron-Based/wfr_std](https://github.com/Iron-Based/wfr_std) and consumed by the
[Wolframite](https://github.com/fkm-X3/Wolframite) toolchain as a git submodule at
`libs/std`. This is what a compiled program links against: every entry point in
`src/std.zig` is `export`ed with the platform's native C ABI, which is the shape the
compiler's extern-call lowering expects. Prelude functions such as `print` lower to
direct calls into this archive, and `ore` links it alongside the program's
Tungsten-emitted relocatable object files.

There is no libc here. I/O and allocation go directly to the OS, while formatting and
panic paths use fixed-size stack buffers. See `docs/runtime.md` in the Wolframite
repository for the normative allocation, memory, I/O, and exit contract.

## Building

The Wolframite root `build.zig` builds this as the static library `wfr_std` and
installs it to `zig-out/lib` (`wfr_std.lib` on Windows, `libwfr_std.a` on ELF
targets). `src/ore/link.zig` looks for that archive and passes it to Ferro.

The library also builds standalone:

```bash
zig build          # wfr_std.lib
zig build test     # runtime tests
```

Requires Zig **0.17.1**.

## Export surface

Symbol names are `wfr_std_<name>`. The mapping from a Wolframite name to one of these
lives in `compiler/prelude.zig`, so renaming anything here is a breaking change there.

Conventions:

- `void` really returns void.
- Fallible entry points return `i64`: a nonnegative byte count, or `-1` when the OS
  refused the transfer.
- Predicates return `i32` (`1`/`0`), since an extern signature has no portable bool.

| Symbol | Signature | Notes |
|---|---|---|
| `wfr_std_print` | `void (*const String)` | The prelude's `print`. Writes the bytes plus a newline to stdout. |
| `wfr_std_write_string` | `void (*const String)` | Same, without the newline. |
| `wfr_std_write_bytes` | `void ([*]const u8, usize)` | Raw byte write to stdout. |
| `wfr_std_print_i64` | `void (i64)` | Decimal plus newline. |
| `wfr_std_print_u64` | `void (u64)` | Decimal plus newline. |
| `wfr_std_print_f64` | `void (f64)` | Decimal plus newline. |
| `wfr_std_print_hex` | `void (u64)` | `0x`-prefixed hex plus newline. |
| `wfr_std_alloc` | `usize (usize)` | Allocate writable storage; address or `0` on failure. Uses the active region when present. |
| `wfr_std_free` | `void (usize)` | Release an ordinary allocation; `free(0)` and region-owned addresses are no-ops. |
| `wfr_std_region_new` | `usize ()` | Create and activate a nested arena; return its opaque handle. |
| `wfr_std_region_reset` | `void (usize)` | Release the innermost arena and restore its parent. |
| `wfr_std_allocation_count` | `usize ()` | Number of live nonzero `wfr_std_alloc` results, excluding arena metadata. |
| `wfr_std_write` | `i64 (i64, [*]const u8, usize)` | Write the full buffer; bytes written or `-1`. |
| `wfr_std_read` | `i64 (i64, [*]u8, usize)` | Read into a buffer; bytes read, `0` at EOF, or `-1`. |
| `wfr_std_flush` | `void ()` | No-op — the runtime never buffers across calls. |
| `wfr_std_exit` | `noreturn (i32)` | Terminate with an exit status. |
| `wfr_std_string_len` | `i64 (*const String)` | Slice length field. |
| `wfr_std_string_compare` | `i32 (*const String, *const String)` | Lexicographic byte order: `-1`/`0`/`1`. |
| `wfr_std_string_eq` | `i32 (*const String, *const String)` | Byte-wise equality, not address equality. |
| `wfr_std_string_concat` | `*String (*const String, *const String)` | Runtime-owned descriptor and copied bytes. |
| `wfr_std_itoa` | `*String (i64)` | Runtime-owned decimal String, including the sign of negative values. |
| `wfr_std_utoa` | `*String (u64)` | Runtime-owned decimal String across the full unsigned range. |
| `wfr_std_panic` | `noreturn (*const String)` | `panic: <msg>` to stderr, exit status `1`. |
| `wfr_std_memcpy` | `i64 ([*]u8, [*]const u8, usize)` | Non-overlapping byte copy, returns the count. |
| `wfr_std_memset` | `i64 ([*]u8, u8, usize)` | Byte fill, returns the count. |

Descriptors `0`/`1`/`2` are portable stdin/stdout/stderr on both targets. `print` routes
through `wfr_std_write`. The prelude exposes `print`, `assert`, the string helpers, `itoa`,
and `utoa`; `alloc`, `free`, and the other low-level operations require explicit extern declarations.

## String and slice layout

A Wolframite `String` is exactly a `[]u8` slice with a 16-byte descriptor:

```text
[offset 0]  [*]u8 data
[offset 8]  i64   len
```

`abi.zig` defines it plus `stringFrom`/`bytesOf`. The compiler emits this exact
representation for both strings and byte slices. `len` is authoritative: nothing here
looks for a trailing NUL, so embedded NULs survive a round trip. Concatenation allocates
one descriptor-and-data block, copies both inputs, and never returns a null safe slice;
overflow or allocation failure terminates through the runtime panic path.

## Platform notes

`os.zig` is the only platform-aware file.

- **Windows**: direct `extern "kernel32"` imports — `GetStdHandle`, `WriteFile`,
  `ReadFile`, `ExitProcess`, `GetProcessHeap`, `HeapAlloc`, `HeapFree`.
- **Linux**: `std.os.linux` raw syscalls — `write`, `read`, `exit`, `mmap`, `munmap`.

`writeAll` loops over short writes, which is normal on a pipe, and retries `EINTR`
rather than reporting a truncated write. Transfers are capped at 1 MiB per OS call so
the loop behaves identically on both platforms. Windows-only targets are otherwise
unsupported and fail at comptime.

## Tests

`zig build test-std` from the Wolframite repository root, or `zig build test` in this
repository, runs tests covering the String ABI, allocation/free, nested region reset and accounting,
memory operations, integer/hex/float formatting, short-write and error paths on rejected
handles, and the platform handle layer.
Cross-target archive builds compile the other platform's OS paths.

There is deliberately no test that writes to stdout: the runtime writes straight to
the process's real stdout, which the Zig test runner is itself using for its
protocol, so such a test deadlocks the runner. Printing is covered end to end by
`ore run examples/hello.wfr` instead.
