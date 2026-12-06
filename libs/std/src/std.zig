//! The Wolframite runtime library.
//!
//! This is what a compiled program links against. Every entry point here is
//! `export`ed with the platform's native C ABI, which is exactly the shape the
//! compiler's `extern_call` opcode expects — the lowerer names the symbol and
//! pushes arguments, there is no dynamic dispatch or bookkeeping in between.
//!
//! Symbol names are `wfr_std_<name>`. The compiler owns the mapping from a
//! Wolframite name to one of these, so renaming anything here is a breaking
//! change in `compiler/prelude.zig`.
//!
//! There is no libc here. I/O and memory allocation go to the OS directly;
//! formatting and panic paths use fixed-size stack buffers.
//!
//! Conventions:
//!   - `void` really returns void.
//!   - Fallible entry points return `i64` — a nonnegative byte count, or `-1`
//!     when the OS refused the transfer.
//!   - Predicates return `i32`, `1` for true and `0` for false, because there
//!     is no portable zero-cost `bool` in an extern signature.

const std = @import("std");
const builtin = @import("builtin");

const abi = @import("abi.zig");
const fmt = @import("fmt.zig");
const os = @import("os.zig");

// Keep Zig's safety checks without pulling the default stack-trace reporter and
// its threaded I/O implementation into this libc-free runtime.
pub const panic = std.debug.FullPanic(runtimePanic);

pub const String = abi.String;

/// `print(value: String)` — the one function the prelude injects into every
/// program. Writes `value` followed by a newline to stdout.
///
/// This is the ADR-0001 contract: the compiler emits a direct call to
/// `wfr_std_print` for the prelude name `print`, with no import statement and
/// no module resolution step.
export fn wfr_std_print(s: *const String) void {
    const bytes = bytesOf(s);
    wfr_std_write_bytes(bytes.ptr, bytes.len);
    wfr_std_write_bytes("\n", 1);
}

/// Write raw bytes to stdout with no trailing newline and no formatting.
export fn wfr_std_write_bytes(ptr: [*]const u8, len: usize) void {
    _ = wfr_std_write(1, ptr, len);
}

/// Write `s` to stdout with no trailing newline.
export fn wfr_std_write_string(s: *const String) void {
    const bytes = bytesOf(s);
    wfr_std_write_bytes(bytes.ptr, bytes.len);
}

/// Write a decimal integer and a newline to stdout.
export fn wfr_std_print_i64(value: i64) void {
    var buf: [fmt.i64_max_len + 1]u8 = undefined;
    const digits = fmt.decimalI64(buf[0..fmt.i64_max_len], value);
    _ = os.writeAll(os.stdoutHandle(), digits);
    _ = os.writeAll(os.stdoutHandle(), "\n");
}

/// Write a decimal integer and a newline to stdout.
export fn wfr_std_print_u64(value: u64) void {
    var buf: [fmt.u64_max_len + 1]u8 = undefined;
    const digits = fmt.decimalU64(buf[0..fmt.u64_max_len], value);
    _ = os.writeAll(os.stdoutHandle(), digits);
    _ = os.writeAll(os.stdoutHandle(), "\n");
}

/// Write a decimal float and a newline to stdout.
export fn wfr_std_print_f64(value: f64) void {
    var buf: [64]u8 = undefined;
    const digits = fmt.decimalF64(&buf, value);
    _ = os.writeAll(os.stdoutHandle(), digits);
    _ = os.writeAll(os.stdoutHandle(), "\n");
}

/// Write a `0x`-prefixed hexadecimal integer and a newline to stdout.
export fn wfr_std_print_hex(value: u64) void {
    var buf: [2 + fmt.u64_max_len + 1]u8 = undefined;
    const digits = fmt.hexU64(buf[0 .. 2 + fmt.u64_max_len], value);
    _ = os.writeAll(os.stdoutHandle(), digits);
    _ = os.writeAll(os.stdoutHandle(), "\n");
}

/// Write all `len` bytes to a stream. Returns `len` or `-1` on failure.
///
/// Descriptors 0, 1, and 2 name stdin, stdout, and stderr on every target.
/// Other values are target-native handles.
export fn wfr_std_write(fd: i64, ptr: [*]const u8, len: usize) i64 {
    const done = os.writeAll(handleFrom(fd), ptr[0..len]);
    if (done != len) return -1;
    return @intCast(done);
}

/// Read up to `len` bytes from a file descriptor into `ptr`.
///
/// Returns the byte count, `0` at end of input, or `-1` on error.
export fn wfr_std_read(fd: i64, ptr: [*]u8, len: usize) i64 {
    const got = os.readSome(handleFrom(fd), ptr[0..len]);
    if (got == os.read_error) return -1;
    return @intCast(got);
}

/// Flush is a no-op: this runtime never buffers across entry points.
export fn wfr_std_flush() void {}

/// End the process with `code` as its exit status.
export fn wfr_std_exit(code: i32) noreturn {
    os.exit(code);
}

/// Initialize Linux TLS from Ferro's ELF program-header table. Other targets
/// have loader-managed TLS and never call this entry point.
export fn wfr_std_init_tls(phdrs: [*]std.elf.ElfN.Phdr, phnum: usize) void {
    if (builtin.os.tag == .linux) os.initThreadLocalStorage(phdrs[0..phnum]);
}

/// The length of a `String` header, as seen from inside a program.
export fn wfr_std_string_len(s: *const String) i64 {
    return s.len;
}

/// Compare two byte slices lexicographically. Returns `-1`, `0`, or `1`.
export fn wfr_std_string_compare(a: *const String, b: *const String) i32 {
    const left = bytesOf(a);
    const right = bytesOf(b);
    const common_len = @min(left.len, right.len);
    for (left[0..common_len], right[0..common_len]) |left_byte, right_byte| {
        if (left_byte < right_byte) return -1;
        if (left_byte > right_byte) return 1;
    }
    if (left.len < right.len) return -1;
    if (left.len > right.len) return 1;
    return 0;
}

/// Compare two byte slices by content. Returns `1` or `0`.
export fn wfr_std_string_eq(a: *const String, b: *const String) i32 {
    return if (wfr_std_string_compare(a, b) == 0) 1 else 0;
}

/// Allocate a runtime-owned String containing `value` in decimal.
export fn wfr_std_itoa(value: i64) *String {
    var buf: [fmt.i64_max_len]u8 = undefined;
    return copyDecimalString(fmt.decimalI64(&buf, value));
}

/// Allocate a runtime-owned String containing `value` in decimal.
export fn wfr_std_utoa(value: u64) *String {
    var buf: [fmt.u64_max_len]u8 = undefined;
    return copyDecimalString(fmt.decimalU64(&buf, value));
}

fn copyDecimalString(bytes: []const u8) *String {
    const allocation = wfr_std_alloc(@sizeOf(String) + bytes.len);
    if (allocation == 0) terminateWithPanic("integer conversion allocation failed");
    const result: *String = @ptrFromInt(allocation);
    const data: [*]u8 = @ptrFromInt(allocation + @sizeOf(String));
    result.* = .{ .data = data, .len = @intCast(bytes.len) };
    std.mem.copyForwards(u8, data[0..bytes.len], bytes);
    return result;
}

/// Allocate one runtime-owned descriptor and byte range containing `a ++ b`.
/// The returned pointer is the representation expected by a Wolframite slice
/// value. Allocation failure is fatal because the safe String type cannot
/// represent a null descriptor.
export fn wfr_std_string_concat(a: *const String, b: *const String) *String {
    const left = bytesOf(a);
    const right = bytesOf(b);
    if (left.len > std.math.maxInt(usize) - right.len) {
        terminateWithPanic("string concatenation size overflow");
    }
    const total_len = left.len + right.len;
    if (total_len > @as(usize, std.math.maxInt(i64)) or
        total_len > std.math.maxInt(usize) - @sizeOf(String))
    {
        terminateWithPanic("string concatenation size overflow");
    }

    const allocation = wfr_std_alloc(@sizeOf(String) + total_len);
    if (allocation == 0) terminateWithPanic("string concatenation allocation failed");
    const result: *String = @ptrFromInt(allocation);
    const data: [*]u8 = @ptrFromInt(allocation + @sizeOf(String));
    result.* = .{ .data = data, .len = @intCast(total_len) };
    if (left.len != 0) std.mem.copyForwards(u8, data[0..left.len], left);
    if (right.len != 0) std.mem.copyForwards(u8, data[left.len..total_len], right);
    return result;
}

/// Assert that `cond` is nonzero; panic otherwise.
export fn wfr_std_assert(cond: i64) void {
    if (cond != 0) return;
    const msg = abi.stringFrom("assertion failed");
    _ = os.writeAll(os.stderrHandle(), "panic: ");
    _ = os.writeAll(os.stderrHandle(), abi.bytesOf(&msg));
    _ = os.writeAll(os.stderrHandle(), "\n");
    os.exit(1);
}

/// Write a runtime panic message to stderr and terminate with status `1`.
///
/// This is the only failure path the runtime owns. It cannot return, and it
/// never allocates, so it stays usable from anywhere — including a panic
/// raised while the program is already unwinding nothing.
export fn wfr_std_panic(s: *const String) noreturn {
    terminateWithPanic(bytesOf(s));
}

fn runtimePanic(message: []const u8, _: ?usize) noreturn {
    terminateWithPanic(message);
}

fn terminateWithPanic(message: []const u8) noreturn {
    _ = os.writeAll(os.stderrHandle(), "panic: ");
    _ = os.writeAll(os.stderrHandle(), message);
    _ = os.writeAll(os.stderrHandle(), "\n");
    os.exit(1);
}

const windows_heap = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn GetProcessHeap() callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn HeapAlloc(heap: ?*anyopaque, flags: u32, size: usize) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn HeapFree(heap: ?*anyopaque, flags: u32, address: ?*anyopaque) callconv(.winapi) i32;
} else struct {};

// Linux mappings start at page alignment. A two-word header preserves at
// least 16-byte alignment for the address returned to the program and records
// the length needed by munmap.
const allocation_header_size: usize = 2 * @sizeOf(usize);

const region_alignment: usize = 16;
const region_chunk_capacity: usize = 64 * 1024;

const RegionChunk = struct {
    next: ?*RegionChunk,
    used: usize,
    capacity: usize,
};

const Region = struct {
    parent: ?*Region,
    chunks: ?*RegionChunk = null,
    allocations: usize = 0,
};

const region_chunk_header_size = (@sizeOf(RegionChunk) + region_alignment - 1) & ~(region_alignment - 1);

/// The active arena is dynamic so allocations made by callees and runtime
/// helpers join the region of their caller. The language currently exposes no
/// threads, so one stack is sufficient.
var active_region: ?*Region = null;
var live_allocation_count: usize = 0;

/// Allocate directly from the OS, bypassing both arena routing and the live
/// allocation counter. Region metadata uses this path so creating an inner
/// region cannot consume storage in its parent.
fn allocateRaw(size: usize) usize {
    if (size == 0) return 0;
    if (builtin.os.tag == .windows) {
        const heap = windows_heap.GetProcessHeap() orelse return 0;
        const p = windows_heap.HeapAlloc(heap, 0, size) orelse return 0;
        return @intFromPtr(p);
    }

    if (size > std.math.maxInt(usize) - allocation_header_size) return 0;
    const mapping_len = size + allocation_header_size;
    const base = std.os.linux.mmap(
        null,
        mapping_len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    if (std.os.linux.errno(base) != .SUCCESS) return 0;
    const header: *usize = @ptrFromInt(base);
    header.* = mapping_len;
    return base + allocation_header_size;
}

fn freeRaw(address: usize) void {
    if (builtin.os.tag == .windows) {
        const heap = windows_heap.GetProcessHeap() orelse return;
        _ = windows_heap.HeapFree(heap, 0, @ptrFromInt(address));
        return;
    }

    const base = address - allocation_header_size;
    const header: *const usize = @ptrFromInt(base);
    const mapping_len = header.*;
    const mapping: [*]const u8 = @ptrFromInt(base);
    _ = std.os.linux.munmap(mapping, mapping_len);
}

fn allocateFromChunk(chunk: *RegionChunk, size: usize) usize {
    const data_start = @intFromPtr(chunk) + region_chunk_header_size;
    const current = data_start + chunk.used;
    const aligned = (current + region_alignment - 1) & ~(region_alignment - 1);
    const offset = aligned - data_start;
    if (offset > chunk.capacity or size > chunk.capacity - offset) return 0;
    chunk.used = offset + size;
    return aligned;
}

fn allocateFromRegion(region: *Region, size: usize) usize {
    if (region.chunks) |chunk| {
        const allocation = allocateFromChunk(chunk, size);
        if (allocation != 0) return allocation;
    }

    const capacity = @max(region_chunk_capacity, size);
    if (capacity > std.math.maxInt(usize) - region_chunk_header_size) return 0;
    const address = allocateRaw(region_chunk_header_size + capacity);
    if (address == 0) return 0;
    const chunk: *RegionChunk = @ptrFromInt(address);
    chunk.* = .{ .next = region.chunks, .used = 0, .capacity = capacity };
    region.chunks = chunk;
    return allocateFromChunk(chunk, size);
}

fn activeRegionOwns(address: usize) bool {
    var region = active_region;
    while (region) |current_region| : (region = current_region.parent) {
        var chunk = current_region.chunks;
        while (chunk) |current_chunk| : (chunk = current_chunk.next) {
            const data_start = @intFromPtr(current_chunk) + region_chunk_header_size;
            const data_end = data_start + current_chunk.used;
            if (address >= data_start and address < data_end) return true;
        }
    }
    return false;
}

/// Create and activate a fresh arena. Failure is fatal because a Wolframite
/// region has no fallible result to inspect.
export fn wfr_std_region_new() usize {
    const address = allocateRaw(@sizeOf(Region));
    if (address == 0) terminateWithPanic("region creation allocation failed");
    const region: *Region = @ptrFromInt(address);
    region.* = .{ .parent = active_region };
    active_region = region;
    return address;
}

/// Release every allocation in the active arena and restore its parent.
/// Resetting any region other than the innermost one indicates mismatched
/// compiler cleanup and is rejected rather than corrupting the arena stack.
export fn wfr_std_region_reset(region_address: usize) void {
    const region: *Region = @ptrFromInt(region_address);
    const current = active_region orelse terminateWithPanic("invalid region reset");
    if (current != region) terminateWithPanic("out-of-order region reset");

    active_region = region.parent;
    live_allocation_count -= region.allocations;
    var chunk = region.chunks;
    while (chunk) |current_chunk| {
        const next = current_chunk.next;
        freeRaw(@intFromPtr(current_chunk));
        chunk = next;
    }
    freeRaw(region_address);
}

/// Number of live allocations returned by `wfr_std_alloc`. Region metadata is
/// excluded; resetting a region removes exactly its outstanding allocations.
export fn wfr_std_allocation_count() usize {
    return live_allocation_count;
}

/// Allocate `size` bytes, returning their address or `0` on failure.
///
/// A zero-sized request returns `0`. The allocation is not zero-initialized;
/// use `wfr_std_memset` when its initial contents matter. While a region is
/// active, storage comes from that region and is released by its reset.
export fn wfr_std_alloc(size: usize) usize {
    if (size == 0) return 0;
    if (active_region) |region| {
        const allocation = allocateFromRegion(region, size);
        if (allocation != 0) {
            region.allocations += 1;
            live_allocation_count += 1;
        }
        return allocation;
    }

    const allocation = allocateRaw(size);
    if (allocation != 0) live_allocation_count += 1;
    return allocation;
}

/// Release an address returned by `wfr_std_alloc`. `free(0)` is a no-op.
/// Region-owned addresses remain live until their region reset, so an
/// individual free of one is deliberately a no-op.
///
/// As with C `free`, any other address must have come from `wfr_std_alloc` and
/// must not have been freed already. The runtime deliberately does not expose
/// this operation through the safe prelude.
export fn wfr_std_free(address: usize) void {
    if (address == 0 or activeRegionOwns(address)) return;
    freeRaw(address);
    live_allocation_count -= 1;
}

/// Copy `len` bytes from `src` into `dst` and return the count, or `-1`.
///
/// The non-overlapping case is all the runtime promises; nothing here checks
/// for overlap because no internal caller can produce it.
export fn wfr_std_memcpy(dst: [*]u8, src: [*]const u8, len: usize) i64 {
    if (len == 0) return 0;
    std.mem.copyForwards(u8, dst[0..len], src[0..len]);
    return @intCast(len);
}

/// Set `len` bytes at `dst` to `value` and return the count.
export fn wfr_std_memset(dst: [*]u8, value: u8, len: usize) i64 {
    if (len == 0) return 0;
    @memset(dst[0..len], value);
    return @intCast(len);
}

fn bytesOf(s: *const String) []const u8 {
    return abi.bytesOf(s);
}

/// Convert the portable standard descriptors to OS handles. Other values keep
/// their target-native representation and fail in the OS operation if invalid.
fn handleFrom(fd: i64) os.Handle {
    switch (fd) {
        0 => return os.stdinHandle(),
        1 => return os.stdoutHandle(),
        2 => return os.stderrHandle(),
        else => {},
    }
    return switch (builtin.os.tag) {
        .windows => @ptrFromInt(@as(usize, @bitCast(fd))),
        .linux => blk: {
            if (fd < std.math.minInt(i32) or fd > std.math.maxInt(i32)) break :blk os.invalidHandle();
            break :blk @intCast(fd);
        },
        else => unreachable,
    };
}

const testing = std.testing;

test "string_len reads the header field programs rely on" {
    const s = abi.stringFrom("abc");
    try testing.expectEqual(@as(i64, 3), wfr_std_string_len(&s));
}

test "string_eq compares bytes, not header addresses" {
    const a = abi.stringFrom("same");
    const b = abi.stringFrom("same");
    const c = abi.stringFrom("other");
    try testing.expectEqual(@as(i32, 1), wfr_std_string_eq(&a, &b));
    try testing.expectEqual(@as(i32, 0), wfr_std_string_eq(&a, &c));

    const empty_a = abi.stringFrom("");
    const empty_b = abi.stringFrom("");
    try testing.expectEqual(@as(i32, 1), wfr_std_string_eq(&empty_a, &empty_b));
}

test "string_eq treats equal content of differing capacity as equal" {
    var first: [16]u8 = undefined;
    var second: [16]u8 = undefined;
    @memcpy(first[0..5], "hello");
    @memcpy(second[0..5], "hello");
    const a = String{ .len = 5, .data = &first };
    const b = String{ .len = 5, .data = &second };
    try testing.expectEqual(@as(i32, 1), wfr_std_string_eq(&a, &b));
}

test "string_compare uses lexicographic byte order" {
    const empty = abi.stringFrom("");
    const prefix = abi.stringFrom("abc");
    const longer = abi.stringFrom("abcd");
    const other = abi.stringFrom("abd");
    try testing.expectEqual(@as(i32, 0), wfr_std_string_compare(&prefix, &prefix));
    try testing.expectEqual(@as(i32, -1), wfr_std_string_compare(&empty, &prefix));
    try testing.expectEqual(@as(i32, -1), wfr_std_string_compare(&prefix, &longer));
    try testing.expectEqual(@as(i32, 1), wfr_std_string_compare(&longer, &prefix));
    try testing.expectEqual(@as(i32, -1), wfr_std_string_compare(&prefix, &other));
    try testing.expectEqual(@as(i32, 1), wfr_std_string_compare(&other, &prefix));
}

test "string_concat copies both byte ranges into runtime-owned storage" {
    var left_bytes = [_]u8{ 'a', 0, 'b' };
    const left = abi.stringFrom(&left_bytes);
    const right = abi.stringFrom("cd");
    const joined = wfr_std_string_concat(&left, &right);
    defer wfr_std_free(@intFromPtr(joined));

    try testing.expectEqual(@as(i64, 5), joined.len);
    try testing.expectEqualSlices(u8, &.{ 'a', 0, 'b', 'c', 'd' }, bytesOf(joined));
    left_bytes[0] = 'z';
    try testing.expectEqual(@as(u8, 'a'), joined.data[0]);

    const empty = abi.stringFrom("");
    const empty_joined = wfr_std_string_concat(&empty, &empty);
    defer wfr_std_free(@intFromPtr(empty_joined));
    try testing.expectEqual(@as(i64, 0), empty_joined.len);
    try testing.expectEqual(@as(usize, 0), bytesOf(empty_joined).len);
}

test "integer conversion returns runtime-owned decimal strings" {
    const zero = wfr_std_itoa(0);
    defer wfr_std_free(@intFromPtr(zero));
    try testing.expectEqualStrings("0", bytesOf(zero));

    const negative = wfr_std_itoa(std.math.minInt(i64));
    defer wfr_std_free(@intFromPtr(negative));
    try testing.expectEqualStrings("-9223372036854775808", bytesOf(negative));

    const positive = wfr_std_itoa(std.math.maxInt(i64));
    defer wfr_std_free(@intFromPtr(positive));
    try testing.expectEqualStrings("9223372036854775807", bytesOf(positive));

    const unsigned = wfr_std_utoa(std.math.maxInt(u64));
    defer wfr_std_free(@intFromPtr(unsigned));
    try testing.expectEqualStrings("18446744073709551615", bytesOf(unsigned));
}

test "regions reclaim nested allocations and restore the live counter" {
    const baseline = wfr_std_allocation_count();
    const outer = wfr_std_region_new();
    const first = wfr_std_alloc(24);
    const second = wfr_std_alloc(80);

    const inner = wfr_std_region_new();
    const third = wfr_std_alloc(32);
    const during_inner = wfr_std_allocation_count();
    wfr_std_region_reset(inner);
    const after_inner = wfr_std_allocation_count();

    const fourth = wfr_std_alloc(48);
    wfr_std_free(first);
    const before_outer_reset = wfr_std_allocation_count();
    wfr_std_region_reset(outer);

    try testing.expect(first != 0);
    try testing.expect(second != 0);
    try testing.expect(third != 0);
    try testing.expect(fourth != 0);
    try testing.expectEqual(baseline + 3, during_inner);
    try testing.expectEqual(baseline + 2, after_inner);
    // Individual frees do not invalidate arena-owned storage early.
    try testing.expectEqual(baseline + 3, before_outer_reset);
    try testing.expectEqual(baseline, wfr_std_allocation_count());
}

test "region chunks align allocations and support oversized requests" {
    const baseline = wfr_std_allocation_count();
    const region = wfr_std_region_new();
    const sizes = [_]usize{ 1, 17, 4096, region_chunk_capacity + 123 };
    var addresses: [sizes.len]usize = undefined;
    for (sizes, 0..) |size, i| addresses[i] = wfr_std_alloc(size);
    const during = wfr_std_allocation_count();
    wfr_std_region_reset(region);

    try testing.expectEqual(baseline + sizes.len, during);
    for (addresses) |address| {
        try testing.expect(address != 0);
        try testing.expectEqual(@as(usize, 0), address % region_alignment);
    }
    try testing.expectEqual(baseline, wfr_std_allocation_count());
}

test "string and integer helpers allocate in the active region" {
    const baseline = wfr_std_allocation_count();
    const region = wfr_std_region_new();
    const left = abi.stringFrom("region");
    const right = abi.stringFrom(" storage");
    const joined = wfr_std_string_concat(&left, &right);
    const signed = wfr_std_itoa(-42);
    const unsigned = wfr_std_utoa(42);
    const joined_ok = std.mem.eql(u8, bytesOf(joined), "region storage");
    const signed_ok = std.mem.eql(u8, bytesOf(signed), "-42");
    const unsigned_ok = std.mem.eql(u8, bytesOf(unsigned), "42");
    const during = wfr_std_allocation_count();
    wfr_std_region_reset(region);

    try testing.expect(joined_ok);
    try testing.expect(signed_ok);
    try testing.expect(unsigned_ok);
    try testing.expectEqual(baseline + 3, during);
    try testing.expectEqual(baseline, wfr_std_allocation_count());
}

test "write and read report failure on a bad descriptor" {
    var scratch: [4]u8 = undefined;
    try testing.expectEqual(@as(i64, -1), wfr_std_write(-1, &scratch, 4));
    try testing.expectEqual(@as(i64, -1), wfr_std_read(-1, &scratch, 4));
}

test "write reports failure on a bad descriptor only when short" {
    var scratch: [4]u8 = undefined;
    try testing.expectEqual(@as(i64, 0), wfr_std_write(-1, &scratch, 0));
}

test "alloc and free support independent live allocations" {
    try testing.expectEqual(@as(usize, 0), wfr_std_alloc(0));
    wfr_std_free(0);

    const first = wfr_std_alloc(128);
    try testing.expect(first != 0);
    defer wfr_std_free(first);
    const second = wfr_std_alloc(128);
    try testing.expect(second != 0);
    defer wfr_std_free(second);

    try testing.expect(first != second);
    try testing.expectEqual(@as(usize, 0), first % 16);
    try testing.expectEqual(@as(usize, 0), second % 16);

    const first_bytes: [*]u8 = @ptrFromInt(first);
    const second_bytes: [*]u8 = @ptrFromInt(second);
    try testing.expectEqual(@as(i64, 128), wfr_std_memset(first_bytes, 0x11, 128));
    try testing.expectEqual(@as(i64, 128), wfr_std_memset(second_bytes, 0x22, 128));
    try testing.expectEqual(@as(u8, 0x11), first_bytes[0]);
    try testing.expectEqual(@as(u8, 0x11), first_bytes[127]);
    try testing.expectEqual(@as(u8, 0x22), second_bytes[0]);
    try testing.expectEqual(@as(u8, 0x22), second_bytes[127]);
}

test "alloc rejects a size that overflows its mapping header" {
    try testing.expectEqual(@as(usize, 0), wfr_std_alloc(std.math.maxInt(usize)));
}

test "write and read reject descriptors outside the native range" {
    var scratch: [1]u8 = undefined;
    try testing.expectEqual(@as(i64, -1), wfr_std_write(std.math.maxInt(i64), &scratch, 1));
    try testing.expectEqual(@as(i64, -1), wfr_std_read(std.math.maxInt(i64), &scratch, 1));
}

test "memcpy copies and reports the count" {
    var dst: [5]u8 = undefined;
    const src = "wfr!";
    try testing.expectEqual(@as(i64, 5), wfr_std_memcpy(&dst, src, 5));
    try testing.expectEqualStrings("wfr!\x00", &dst);
    try testing.expectEqual(@as(i64, 0), wfr_std_memcpy(&dst, src, 0));
}

test "memset fills and reports the count" {
    var dst = [_]u8{ 0, 0, 0, 0, 0 };
    try testing.expectEqual(@as(i64, 5), wfr_std_memset(&dst, 0xa5, 5));
    try testing.expectEqualSlices(u8, &[_]u8{ 0xa5, 0xa5, 0xa5, 0xa5, 0xa5 }, &dst);
    try testing.expectEqual(@as(i64, 0), wfr_std_memset(&dst, 0, 0));
}

test "integer formatting goes through the runtime, not std.fmt" {
    var buf: [fmt.i64_max_len]u8 = undefined;
    try testing.expectEqualStrings("-1", fmt.decimalI64(&buf, -1));
}
