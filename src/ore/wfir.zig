//! Frontend-independent wfr_abi input support for ore.
//!
//! This module deliberately imports only Tungsten. A `.wfir` file is parsed
//! and verified by the backend reader, then emitted as a relocatable object;
//! no Wolframite lexer, parser, resolver, typechecker, or lowering pass runs.

const std = @import("std");
const api = @import("Tungsten").api;
const reader = @import("Tungsten").reader;

pub const Diagnostic = reader.Diagnostic;

/// Whether `path` selects the serialized-IR pipeline rather than the Wolframite
/// source pipeline. The extension is case-sensitive, like the format keywords.
pub fn isWfirPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".wfir");
}

/// Parse and verify one serialized module. The returned context owns its IR and
/// records the target from the file header; the caller must call `deinit`.
pub fn parse(gpa: std.mem.Allocator, source: []const u8, diagnostic: ?*Diagnostic) !*api.Context {
    return reader.parse(gpa, source, diagnostic);
}

test "wfir path detection is exact" {
    try std.testing.expect(isWfirPath("hello.wfir"));
    try std.testing.expect(isWfirPath("examples/nested/hello.wfir"));
    try std.testing.expect(!isWfirPath("hello.wfr"));
    try std.testing.expect(!isWfirPath("hello.WFIR"));
    try std.testing.expect(!isWfirPath("hello.wfir.txt"));
}

test "checked-in wfir examples parse and emit target objects" {
    const Case = struct {
        path: []const u8,
        target: @import("Tungsten").ferro.Target,
    };
    const cases = [_]Case{
        .{ .path = "examples/wfr_abi_hello_linux.wfir", .target = .linux_x86_64 },
        .{ .path = "examples/wfr_abi_hello_windows.wfir", .target = .windows_x86_64 },
    };

    for (cases) |case| {
        const source = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, case.path, std.testing.allocator, .unlimited);
        defer std.testing.allocator.free(source);
        var diagnostic: Diagnostic = .{};
        const ctx = try parse(std.testing.allocator, source, &diagnostic);
        defer ctx.deinit();
        try std.testing.expectEqual(case.target, ctx.target);

        const object = try ctx.emitObject();
        defer std.testing.allocator.free(object);
        try std.testing.expect(object.len > 4);
        switch (case.target) {
            .linux_x86_64 => try std.testing.expectEqualSlices(u8, &.{ 0x7f, 'E', 'L', 'F' }, object[0..4]),
            .windows_x86_64 => try std.testing.expectEqualSlices(u8, &.{ 0x64, 0x86 }, object[0..2]),
        }
    }
}
