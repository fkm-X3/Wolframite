//! String literal support.
//!
//! Literal bytes are interned into a per-module pool and emitted NUL-terminated
//! in the `.data` section by the backend. The terminator is convenience storage
//! only: a `String` is a `[]u8` view, so its explicit length remains
//! authoritative and embedded NUL bytes are preserved.

const std = @import("std");
const api = @import("Tungsten").api;
const ast = @import("../parser/ast.zig");

const Allocator = std.mem.Allocator;

/// Interns string literals into module globals so equal literals share one
/// copy of their bytes.
pub const LiteralPool = struct {
    gpa: Allocator,
    ctx: *api.Context,
    globals: std.StringHashMapUnmanaged(api.GlobalIdx),
    module_id: ?u32 = null,

    pub fn init(gpa: Allocator, ctx: *api.Context) LiteralPool {
        return .{
            .gpa = gpa,
            .ctx = ctx,
            .globals = .empty,
        };
    }

    pub fn initModule(gpa: Allocator, ctx: *api.Context, module_id: ?u32) LiteralPool {
        var pool = init(gpa, ctx);
        pool.module_id = module_id;
        return pool;
    }

    pub fn deinit(self: *LiteralPool) void {
        var it = self.globals.keyIterator();
        while (it.next()) |key| {
            self.gpa.free(key.*);
        }
        self.globals.deinit(self.gpa);
    }

    /// Return (creating if needed) the global holding the NUL-terminated
    /// bytes of `bytes`. The pool owns a copy of the key.
    pub fn globalFor(self: *LiteralPool, bytes: []const u8) !api.GlobalIdx {
        if (self.globals.get(bytes)) |g| return g;
        // `$` cannot appear in a source identifier, so literal symbols cannot
        // collide with user globals or other source-derived mangled names.
        const name = if (self.module_id) |module_id|
            try std.fmt.allocPrint(self.gpa, "__wfr_m{d}_$str_{d}", .{ module_id, self.globals.count() })
        else
            try std.fmt.allocPrint(self.gpa, "__wfr_$str_{d}", .{self.globals.count()});
        defer self.gpa.free(name);
        const owned = try self.gpa.dupe(u8, bytes);
        errdefer self.gpa.free(owned);
        const g = try self.ctx.addStringGlobal(name, bytes);
        try self.globals.put(self.gpa, owned, g);
        return g;
    }
};

/// Decode a string token body (raw source slice between the quotes, escapes
/// unprocessed) into the literal bytes.
pub fn unescape(gpa: Allocator, raw: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);

    var i: usize = 0;
    while (i < raw.len) {
        const ch = raw[i];
        if (ch != '\\' or i + 1 >= raw.len) {
            try out.append(gpa, ch);
            i += 1;
            continue;
        }
        const esc = raw[i + 1];
        const decoded: u8 = switch (esc) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            '0' => 0,
            '\\' => '\\',
            '"' => '"',
            '\'' => '\'',
            else => blk: {
                // Unknown escape: keep both characters verbatim.
                try out.append(gpa, '\\');
                break :blk esc;
            },
        };
        try out.append(gpa, decoded);
        i += 2;
    }

    return out.toOwnedSlice(gpa);
}

test "unescape: common escapes" {
    const a = std.testing.allocator;
    const bytes = try unescape(a, "a\\nb\\t\\\\\\\"");
    defer a.free(bytes);
    try std.testing.expectEqualStrings("a\nb\t\\\"", bytes);
}

test "unescape: empty and plain strings" {
    const a = std.testing.allocator;
    const empty = try unescape(a, "");
    defer a.free(empty);
    try std.testing.expectEqualSlices(u8, "", empty);

    const plain = try unescape(a, "hello world");
    defer a.free(plain);
    try std.testing.expectEqualStrings("hello world", plain);
}
