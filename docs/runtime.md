# Wolframite Runtime Contract

`wfr_std` is the libc-free runtime linked into every Wolframite executable. Ore emits
undefined `wfr_std_*` symbols for runtime calls; Ferro resolves them against the static
archive in `zig-out/lib` (`wfr_std.lib` for Windows, `libwfr_std.a` for Linux).

The implementation lives in `libs/std/src`. This document is the stable program-facing
contract for allocation, memory operations, standard I/O, and process exit.

## Calling convention and representation

Every entry point uses the selected target's native x86-64 C ABI. An `extern fn` call has
only its visible arguments: there is no closure environment, hidden return-slot parameter,
varargs support, or libc dependency. On the supported targets:

- `usize` and `isize` are 64-bit unsigned and signed integers;
- an address or reference occupies one 64-bit register-class slot;
- `i64` results are returned in the integer result register;
- omitted Wolframite return types mean `void`;
- `wfr_std_exit` never returns, although the source declaration below uses `void` because
  Wolframite has no separate `noreturn` return type. Follow it with `unreachable` when the
  surrounding function must return a value.

Runtime names may be declared explicitly with `extern fn`. A body-bearing function cannot
redefine a `wfr_std_*` name, and duplicate declarations are rejected.

## Core contract

The following declarations show the source-level types. Their C representations are given
where the distinction matters.

### Allocation

```wfr
extern fn wfr_std_alloc(size: usize) -> usize
extern fn wfr_std_free(address: usize)
```

- `wfr_std_alloc` returns the address of at least `size` writable bytes, aligned to at
  least 16 bytes. It returns `0` when `size == 0`, when `size` overflows the runtime's
  internal bookkeeping, or when the OS cannot satisfy the request.
- The returned storage is uninitialized. Use `wfr_std_memset` when zeroing or another
  initial value is required.
- Windows uses `GetProcessHeap` + `HeapAlloc`; Linux uses a private anonymous `mmap` with
  a two-word mapping header. Neither path calls libc.
- `wfr_std_free(0)` does nothing. Every other non-region argument must be the unchanged
  result of a successful `wfr_std_alloc` or non-region outer-region allocation, and each
  allocation may be freed at most once.
  Windows uses `HeapFree`; Linux recovers the mapping length and calls `munmap`.
- Allocation contents remain valid until `free`, their owning region's reset, or process
  exit. Passing any other address, using storage after its release, and double-freeing
  violate the runtime contract. An individual `free` of region-owned storage is a no-op;
  only the region reset releases it.

The address is an integer rather than a safe non-null reference so failure is representable.
Check for zero before converting it with an unsafe `as &T` or `as &mut T` cast. Integer /
pointer conversion and raw-pointer dereference remain subject to the normal `unsafe` rules.

**`free` is not in the prelude.** Neither `free` nor `alloc` is predeclared. Manual lifetime
operations are available only through explicit extern declarations; ordinary programs use
runtime-owned storage and scoped allocation facilities instead. The compiler cannot verify
allocation provenance or lifetime across an extern boundary, so these declarations are a
deliberate low-level review surface.

### Region arenas and allocation accounting

```wfr
extern fn wfr_std_region_new() -> usize
extern fn wfr_std_region_reset(region: usize)
extern fn wfr_std_region_alloc_outer(size: usize, levels: usize) -> usize
extern fn wfr_std_allocation_count() -> usize
```

- `wfr_std_region_new` creates an arena, makes it the active allocation scope, and returns
  its opaque handle. Creation failure terminates through the runtime panic path because a
  source-level region has no fallible result.
- While an arena is active, every successful nonzero `wfr_std_alloc` takes 16-byte-aligned
  storage from that arena. This routing has dynamic extent: allocations made by callees and
  runtime helpers, including string concatenation, integer-to-string conversion, and
  compiler-emitted closure records, use the same innermost arena. Arena chunks come directly
  from the OS and do not consume their parent arena.
- `wfr_std_region_reset` releases all storage owned by the handle and reactivates its parent.
  The handle must name the innermost active region; any other handle terminates with a
  runtime panic rather than corrupting the arena stack. Region storage must not be used
  after reset.
- `wfr_std_region_alloc_outer` skips `levels` innermost arenas and allocates in the nearest
  enclosing arena instead. If no arena remains, it uses the ordinary non-region OS allocator.
  Its alignment, zero-size, failure, accounting, and `free` behavior match `wfr_std_alloc`.
  The compiler uses it to construct escaping closure env/fn-value records directly in storage
  that outlives every region active at the literal site. Skipping more levels than are active
  terminates through the runtime panic path because it indicates invalid compiler cleanup
  bookkeeping. An outer allocation owned by an enclosing arena is still released only by that
  arena's reset; an individual `free` while it is region-owned is a no-op.
- `wfr_std_allocation_count` returns the number of live, nonzero allocations returned by
  `wfr_std_alloc` and `wfr_std_region_alloc_outer`. Region handles and chunk metadata are
  excluded. Each region allocation increments the count, an ordinary `free` decrements it,
  and resetting a region subtracts exactly that region's outstanding allocations. Thus the
  count after a balanced region is the same as immediately before its creation, apart from
  independent allocations and allocations explicitly placed in an enclosing lifetime.
- The compiler emits the create/reset calls for `region` blocks. These low-level hooks and
  the counter may also be declared explicitly for diagnostics and conformance tests; none
  is added to the safe prelude.

### Memory operations

```wfr
extern fn wfr_std_memcpy(dst: &mut u8, src: &u8, len: usize) -> i64
extern fn wfr_std_memset(dst: &mut u8, value: u8, len: usize) -> i64
```

Their C signatures are respectively `i64 (u8 *, const u8 *, usize)` and
`i64 (u8 *, u8, usize)`.

- `memcpy` copies exactly `len` bytes and returns `len` as `i64`. Source and destination
  must be valid for `len` bytes and must not overlap.
- `memset` writes the low eight-bit `value` to exactly `len` bytes and returns `len` as
  `i64`.
- A zero length performs no memory access and returns `0`.
- Buffer validity, allocation bounds, and non-overlap are caller invariants. Aggregate
  copies emitted by the compiler satisfy them by construction; explicit extern callers
  must establish them themselves.

### Standard input and output

```wfr
extern fn wfr_std_write(fd: i64, src: &u8, len: usize) -> i64
extern fn wfr_std_read(fd: i64, dst: &mut u8, len: usize) -> i64
```

Descriptors `0`, `1`, and `2` are portable stdin, stdout, and stderr identifiers on both
Windows and Linux. Other values retain their target-native meaning: a POSIX descriptor on
Linux or a Win32 handle represented as `i64` on Windows. Invalid descriptors fail rather
than being silently redirected.

- `write` repeatedly calls the OS until all `len` bytes have been accepted. It returns
  `len`, or `-1` if the transfer cannot be completed. A zero-length write returns `0`.
  Interrupted transfers are retried, and individual OS transfers are capped at 1 MiB.
- `read` attempts to fill the supplied buffer, returning the number of bytes read. It may
  return a short count at end of input, returns `0` at immediate EOF or for a zero-length
  request, and returns `-1` on an OS error. Interrupted transfers are retried.
- For nonzero lengths, the supplied range must be valid for reading (`write`) or writing
  (`read`). The runtime does not add NUL terminators or interpret the bytes as text.

### Process exit

```wfr
extern fn wfr_std_exit(code: i32)
```

`wfr_std_exit` terminates the process immediately with the selected status. It does not
return, run Wolframite defers, reset regions, or flush user-space buffers. The runtime's
standard output functions are unbuffered across calls, so completed writes need no flush.
Linux receives the status directly through the exit syscall; Windows passes its bits to
`ExitProcess`.

## `print` and convenience entry points

The prelude exposes `print(String)`, `assert(bool)`, `panic(String)`, and the string helpers
below, but no generic allocation, free, read, write, or exit wrapper. `print` lowers to
`wfr_std_print` and is routed through the same I/O contract as explicit callers:

```text
print(s)
  -> wfr_std_print(s)
  -> wfr_std_write_bytes(s.bytes) + wfr_std_write_bytes("\n")
  -> wfr_std_write(1, ...)
```

`print` retains its `void` signature, so output errors are intentionally ignored. `panic`
lowers directly to `wfr_std_panic`: the runtime writes `panic: <message>\n` to descriptor
`2` and terminates with status `1`, without running defers or resetting regions. Compiler-
generated match fallbacks use this same entry point with a message containing the original
`match` keyword's source location. The runtime also exports these convenience functions:

| Symbol | Behavior |
|---|---|
| `wfr_std_write_string(String)` | Write a string without a newline through `wfr_std_write`. |
| `wfr_std_write_bytes(ptr, len)` | Write bytes to stdout through `wfr_std_write`; return no status. |
| `wfr_std_print_i64`, `wfr_std_print_u64`, `wfr_std_print_f64`, `wfr_std_print_hex` | Format into stack storage, then write the value and newline. |
| `wfr_std_string_len(String)` | Return the slice descriptor's byte length as `i64`. |
| `wfr_std_string_compare(String, String)` | Return `-1`, `0`, or `1` for lexicographic byte order. |
| `wfr_std_string_eq(String, String)` | Return `1` for equal bytes and `0` otherwise; the prelude's `string_eq` normalizes this to `bool`. |
| `wfr_std_string_concat(String, String)` | Allocate and return a new descriptor and copied byte range containing both inputs. |
| `wfr_std_itoa(i64)`, `wfr_std_utoa(u64)` | Allocate and return a String containing the complete decimal representation, including `-` for negative signed values. |
| `wfr_std_assert(bool)` | Write an assertion panic and exit with status `1` when false. |
| `wfr_std_panic(String)` | Write `panic: ` and the message to stderr, then exit with status `1`. |
| `wfr_std_flush()` | No-op; runtime writes are not buffered across calls. |

`wfr_std_init_tls` is a Ferro/Linux startup implementation detail, not a general program
API. `String` is exactly `[]u8`: a 16-byte `[data pointer][i64 len]` slice descriptor.
Runtime string calls receive the descriptor's address in the C ABI. The length is
authoritative and embedded NUL bytes are preserved.

Concatenation allocates the descriptor and byte range as one runtime-owned allocation and
returns the descriptor pointer. The copied bytes never alias either input. Size overflow
or allocation failure writes a panic and exits with status `1`, since a safe slice cannot
represent a null result. The runtime owns this storage; manual `free` is not exposed by the
prelude.

Integer conversion uses the same ownership model. `wfr_std_itoa` covers the full signed
64-bit range, including `-9223372036854775808`; `wfr_std_utoa` covers the full unsigned
64-bit range through `18446744073709551615`. Each call copies the complete decimal text into
a new descriptor-and-data allocation. Allocation failure terminates through the runtime
panic path. The prelude exposes these as `itoa(i64) -> String` and `utoa(u64) -> String`.

## Building and verification

Build the host archive and toolchain with:

```sh
zig build
zig build test-std
```

Build a cross-target archive before linking for that target:

```sh
zig build -Dtarget=x86_64-linux
zig build -Dtarget=x86_64-windows
```

`examples/runtime.wfr` declares and references all seven core entry points. It allocates
and initializes a source buffer, copies it with `memcpy`, performs a nonblocking zero-length
`read`, writes the destination to portable stdout, frees the allocation, and exits with
status `23`:

```sh
zig build ore -- build examples/runtime.wfr
zig build ore -- run examples/runtime.wfr   # writes "========\n", then returns 23
```

To prove cross-target symbol resolution, build the corresponding archive and add
`--target <triple> --emit-bin` to the `ore build` command. The resulting executable still
requires its target OS to run.
