//! The prelude roster: names that resolve without a declaration, and what
//! they mean.
//!
//! A prelude function is not a `fn` the program can introspect, shadow, or pass
//! around — it is a row in this table, plus the three passes that read it: the
//! resolver predeclares the name, the typechecker checks the call, and the
//! lowerer emits it. The generic enums instead use shared implicit AST
//! declarations so ordinary construction, matching, and `?` lowering apply.
//!
//! Two kinds of entry live here. A runtime entry (`print` and the string
//! helpers) names a symbol the lowerer calls directly. A **composition** entry
//! (`id`, `pipe`, `compose`, `curry`, `uncurry`) has no runtime identity at all: it is a
//! source expansion over ordinary functions and closures (docs/semantics.md
//! §9.2 R31), so the typechecker derives its result type from the operands and
//! the lowerer expands it into direct calls and stack env records.

const std = @import("std");

/// Compiler-provided generic enum declarations. The resolver parses this
/// virtual source once per AST arena and shares the declarations across all
/// modules; it is never a source module and emits no functions or globals.
pub const generic_enum_source =
    \\enum Option[T] { Some(T), None }
    \\enum Result[T, E] { Ok(T), Err(E) }
;

/// What a prelude entry is.
pub const Kind = enum {
    /// An IO entry point: a runtime symbol the lowerer calls directly.
    io,
    /// A composition entry point: a source expansion over functions and
    /// closures, lowered through the closure machinery (R31).
    composition,
};

/// The expansion of a composition prelude entry (R31).
///
/// Every shape is generic: the typechecker instantiates it per concrete
/// operand type, and the lowerer expands it per call site.
pub const Shape = enum {
    /// `id(x)` ≡ `x`.
    id,
    /// `pipe(x, f)` ≡ `f(x)`.
    pipe,
    /// `compose(f, g)(x)` ≡ `f(g(x))` — right-to-left, exactly 2-ary.
    compose,
    /// `curry(f)(a)(b)` ≡ `f(a, b)` — front-to-left, exactly 2-ary.
    curry,
    /// `uncurry(h)(a, b)` ≡ `h(a)(b)` — exactly 2-ary.
    uncurry,
};

/// The parameter types an IO prelude function can accept. Kept as an enum
/// rather than a `TypeIdx` because the roster is `comptime` data and type-pool
/// indices do not exist until a program is being checked.
pub const ParamType = enum {
    string,
    bool,
    i64,
    u64,
    i32,
    f64,
    void,
};

/// One prelude entry: the name a program writes, what kind of thing it is,
/// and the signature the typechecker enforces.
pub const PreludeFn = struct {
    name: []const u8,
    kind: Kind,
    /// The runtime symbol an IO entry lowers to; null for a composition entry,
    /// which has no runtime identity (R31c).
    symbol: ?[]const u8,
    /// The composition expansion shape; null for an IO entry.
    shape: ?Shape,
    /// The parameter types an IO entry accepts. A composition entry is generic
    /// and has no fixed parameter list.
    params: []const ParamType,
    /// The IO entry's return type. A composition entry is generic and derives
    /// its result type from the operands.
    return_type: ParamType,

    /// Whether the call has no result to use. `print` is `void`; a
    /// composition entry's result type depends on its operands.
    pub fn returnsVoid(self: PreludeFn) bool {
        return self.kind == .io and self.return_type == .void;
    }
};

/// Every prelude function the compiler knows about, in roster order.
///
/// Order is stable so diagnostics and tests can refer to an index. New entries
/// are appended; removing one is a language change.
pub const roster: []const PreludeFn = &.{
    .{
        .name = "print",
        .kind = .io,
        .symbol = "wfr_std_print",
        .shape = null,
        .params = &.{.string},
        .return_type = .void,
    },
    .{
        .name = "assert",
        .kind = .io,
        .symbol = "wfr_std_assert",
        .shape = null,
        .params = &.{.bool},
        .return_type = .void,
    },
    .{
        .name = "string_len",
        .kind = .io,
        .symbol = "wfr_std_string_len",
        .shape = null,
        .params = &.{.string},
        .return_type = .i64,
    },
    .{
        .name = "string_concat",
        .kind = .io,
        .symbol = "wfr_std_string_concat",
        .shape = null,
        .params = &.{ .string, .string },
        .return_type = .string,
    },
    .{
        .name = "string_compare",
        .kind = .io,
        .symbol = "wfr_std_string_compare",
        .shape = null,
        .params = &.{ .string, .string },
        .return_type = .i32,
    },
    .{
        .name = "string_eq",
        .kind = .io,
        .symbol = "wfr_std_string_eq",
        .shape = null,
        .params = &.{ .string, .string },
        .return_type = .bool,
    },
    .{
        .name = "id",
        .kind = .composition,
        .symbol = null,
        .shape = .id,
        .params = &.{},
        .return_type = .void,
    },
    .{
        .name = "pipe",
        .kind = .composition,
        .symbol = null,
        .shape = .pipe,
        .params = &.{},
        .return_type = .void,
    },
    .{
        .name = "compose",
        .kind = .composition,
        .symbol = null,
        .shape = .compose,
        .params = &.{},
        .return_type = .void,
    },
    .{
        .name = "curry",
        .kind = .composition,
        .symbol = null,
        .shape = .curry,
        .params = &.{},
        .return_type = .void,
    },
    .{
        .name = "uncurry",
        .kind = .composition,
        .symbol = null,
        .shape = .uncurry,
        .params = &.{},
        .return_type = .void,
    },
    .{
        .name = "itoa",
        .kind = .io,
        .symbol = "wfr_std_itoa",
        .shape = null,
        .params = &.{.i64},
        .return_type = .string,
    },
    .{
        .name = "utoa",
        .kind = .io,
        .symbol = "wfr_std_utoa",
        .shape = null,
        .params = &.{.u64},
        .return_type = .string,
    },
    .{
        .name = "panic",
        .kind = .io,
        .symbol = "wfr_std_panic",
        .shape = null,
        .params = &.{.string},
        .return_type = .void,
    },
};

/// The prelude entry named `name`, or null when `name` is ordinary.
pub fn lookup(name: []const u8) ?PreludeFn {
    for (roster) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

/// Whether `name` is one of the compiler-provided generic enum types.
pub fn isReservedType(name: []const u8) bool {
    return std.mem.eql(u8, name, "Option") or std.mem.eql(u8, name, "Result");
}

/// Whether `name` is reserved by the prelude and therefore cannot be declared
/// or bound by a program. Function names protect the direct-call fast path;
/// generic enum names protect their single graph-wide nominal identity.
pub fn isReserved(name: []const u8) bool {
    return lookup(name) != null or isReservedType(name);
}

/// The expansion shape of the composition entry named `name`, or null when the
/// name is not a composition entry.
pub fn compositionShape(name: []const u8) ?Shape {
    const entry = lookup(name) orelse return null;
    if (entry.kind != .composition) return null;
    return entry.shape;
}

const testing = std.testing;

test "print is the roster's IO entry point" {
    const print = lookup("print").?;
    try testing.expectEqual(Kind.io, print.kind);
    try testing.expectEqualStrings("wfr_std_print", print.symbol.?);
    try testing.expectEqual(@as(usize, 1), print.params.len);
    try testing.expectEqual(ParamType.string, print.params[0]);
    try testing.expect(print.returnsVoid());
}

test "string helpers are runtime entries with value results" {
    const concat = lookup("string_concat").?;
    try testing.expectEqual(Kind.io, concat.kind);
    try testing.expectEqualStrings("wfr_std_string_concat", concat.symbol.?);
    try testing.expectEqual(ParamType.string, concat.return_type);
    try testing.expect(!concat.returnsVoid());

    const compare = lookup("string_compare").?;
    try testing.expectEqual(ParamType.i32, compare.return_type);
    const eq = lookup("string_eq").?;
    try testing.expectEqual(ParamType.bool, eq.return_type);
    const len = lookup("string_len").?;
    try testing.expectEqual(ParamType.i64, len.return_type);
}

test "panic is a runtime entry that writes a String and exits" {
    const panic_fn = lookup("panic").?;
    try testing.expectEqual(Kind.io, panic_fn.kind);
    try testing.expectEqualStrings("wfr_std_panic", panic_fn.symbol.?);
    try testing.expectEqual(@as(usize, 1), panic_fn.params.len);
    try testing.expectEqual(ParamType.string, panic_fn.params[0]);
    try testing.expect(panic_fn.returnsVoid());
}

test "integer conversion helpers are runtime entries returning Strings" {
    const signed = lookup("itoa").?;
    try testing.expectEqual(Kind.io, signed.kind);
    try testing.expectEqualStrings("wfr_std_itoa", signed.symbol.?);
    try testing.expectEqual(@as(usize, 1), signed.params.len);
    try testing.expectEqual(ParamType.i64, signed.params[0]);
    try testing.expectEqual(ParamType.string, signed.return_type);
    try testing.expect(!signed.returnsVoid());

    const unsigned = lookup("utoa").?;
    try testing.expectEqual(Kind.io, unsigned.kind);
    try testing.expectEqualStrings("wfr_std_utoa", unsigned.symbol.?);
    try testing.expectEqual(@as(usize, 1), unsigned.params.len);
    try testing.expectEqual(ParamType.u64, unsigned.params[0]);
    try testing.expectEqual(ParamType.string, unsigned.return_type);
    try testing.expect(!unsigned.returnsVoid());
}

test "the composition roster is the five ADR-0001 entries" {
    const expected = [_]struct { name: []const u8, shape: Shape }{
        .{ .name = "id", .shape = .id },
        .{ .name = "pipe", .shape = .pipe },
        .{ .name = "compose", .shape = .compose },
        .{ .name = "curry", .shape = .curry },
        .{ .name = "uncurry", .shape = .uncurry },
    };
    var seen: usize = 0;
    for (roster) |entry| {
        if (entry.kind != .composition) continue;
        try testing.expect(seen < expected.len);
        try testing.expectEqualStrings(expected[seen].name, entry.name);
        try testing.expectEqual(expected[seen].shape, entry.shape.?);
        seen += 1;
    }
    try testing.expectEqual(expected.len, seen);
}

test "a composition entry has no runtime symbol" {
    for (roster) |entry| {
        if (entry.kind != .composition) continue;
        try testing.expectEqual(@as(?[]const u8, null), entry.symbol);
        try testing.expect(entry.shape != null);
        try testing.expect(!entry.returnsVoid());
    }
}

test "an ordinary name is not in the roster" {
    try testing.expectEqual(@as(?PreludeFn, null), lookup("println"));
    try testing.expectEqual(@as(?PreludeFn, null), lookup("add"));
    try testing.expectEqual(@as(?PreludeFn, null), lookup(""));
    try testing.expect(!isReserved("println"));
}

test "Result and Option are reserved generic enum types" {
    try testing.expect(isReservedType("Result"));
    try testing.expect(isReservedType("Option"));
    try testing.expect(isReserved("Result"));
    try testing.expect(isReserved("Option"));
    try testing.expect(!isReservedType("Choice"));
    try testing.expect(!isReserved("Choice"));
    try testing.expectEqual(@as(?PreludeFn, null), lookup("Result"));
    try testing.expectEqual(@as(?PreludeFn, null), lookup("Option"));
}

test "manual allocation lifetime operations stay out of the prelude" {
    try testing.expectEqual(@as(?PreludeFn, null), lookup("alloc"));
    try testing.expectEqual(@as(?PreludeFn, null), lookup("free"));
    try testing.expect(!isReserved("alloc"));
    try testing.expect(!isReserved("free"));
}

test "every prelude name is reserved" {
    for (roster) |entry| {
        try testing.expect(isReserved(entry.name));
    }
    try testing.expectEqual(Shape.curry, compositionShape("curry").?);
    try testing.expectEqual(@as(?Shape, null), compositionShape("print"));
    try testing.expectEqual(@as(?Shape, null), compositionShape("add"));
}

test "roster entries have unique names and non-empty symbols" {
    for (roster, 0..) |entry, i| {
        try testing.expect(entry.name.len > 0);
        if (entry.kind == .io) try testing.expect(entry.symbol.?.len > 0);
        for (roster[i + 1 ..]) |other| {
            try testing.expect(!std.mem.eql(u8, entry.name, other.name));
        }
    }
}

test "every IO roster symbol lives in the runtime's namespace" {
    for (roster) |entry| {
        if (entry.kind != .io) continue;
        try testing.expect(std.mem.startsWith(u8, entry.symbol.?, "wfr_std_"));
    }
}
