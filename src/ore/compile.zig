//! Compile drivers for ore.
//!
//! File-based compilation loads the entry's complete import graph into one
//! shared frontend and emission context. Source-string compilation remains
//! available for callers that already have one self-contained module.
//!
//!   module graph -> resolver -> typechecker -> Tungsten lowering
//!
//! Output is either textual Tungsten IR or a relocatable object file.

const std = @import("std");
const compiler = @import("compiler");
const api = @import("Tungsten").api;
const ferro = @import("Tungsten").ferro;

const Allocator = std.mem.Allocator;
const lexer_mod = compiler.lexer;
const parser_mod = compiler.parser;
const ast_mod = compiler.ast;
const diag_mod = compiler.diagnostics;
const resolve_mod = compiler.resolve;
const typecheck_mod = compiler.typecheck;
const types_mod = compiler.types;
const lower_mod = compiler.codegen;
const module_graph_mod = compiler.module_graph;

/// What to produce once the module has been type-checked and lowered.
pub const EmitMode = enum {
    /// Run the pipeline only; produce no output.
    none,
    /// Textual Tungsten IR.
    ir,
    /// Relocatable object file (ELF64 on Linux, PE/COFF on Windows).
    obj,
};

pub const Result = struct {
    ok: bool,
    /// Output text when `ok` and `mode != .none`. Owned by the arena.
    text: ?[]const u8,
    /// All diagnostics produced along the way. May be non-empty even when
    /// `ok` (warnings).
    diagnostics: diag_mod.Diagnostics,
};

/// Compile `source` as a single module. All allocations come from `arena`,
/// which must outlive the returned `text` slice.
pub fn compile(arena: Allocator, source: []const u8, mode: EmitMode, target: ferro.Target, test_mode: bool) !Result {
    var diagnostics = diag_mod.Diagnostics.init(arena);
    diagnostics.owns_messages = true;

    var lex = lexer_mod.Lexer.init(arena, source);
    const tokens = lex.tokenize() catch |err| {
        const loc = if (lex.error_pos) |off| diag_mod.locationFromOffset(source, off) else null;
        const msg = std.fmt.allocPrint(arena, "failed to tokenize: {s}", .{@errorName(err)}) catch return error.OutOfMemory;
        try diagnostics.add(.@"error", .lexer, msg, loc);
        return .{ .ok = false, .text = null, .diagnostics = diagnostics };
    };

    var arena_obj = ast_mod.AstArena.init(arena);
    var parser = parser_mod.Parser.init(arena, tokens, source, &arena_obj, &diagnostics);
    const module_node = parser.parseModule();

    var type_pool = types_mod.TypePool.init(arena);
    var resolver = resolve_mod.Resolver.init(arena, &arena_obj, source, &type_pool, &diagnostics, module_node);
    resolver.resolve() catch |err| {
        const msg = std.fmt.allocPrint(arena, "resolution failed: {s}", .{@errorName(err)}) catch return error.OutOfMemory;
        try diagnostics.add(.@"error", .semantic, msg, null);
    };

    var checker = typecheck_mod.TypeChecker.init(arena, &arena_obj, source, &type_pool, &diagnostics, &resolver.scopes, module_node);
    checker.check() catch |err| {
        const msg = std.fmt.allocPrint(arena, "type checking failed: {s}", .{@errorName(err)}) catch return error.OutOfMemory;
        try diagnostics.add(.@"error", .semantic, msg, null);
    };

    if (diagnostics.hasErrors()) {
        return .{ .ok = false, .text = null, .diagnostics = diagnostics };
    }
    if (mode == .none) {
        return .{ .ok = true, .text = null, .diagnostics = diagnostics };
    }

    const ctx = try api.Context.init(arena, target);
    try lower_mod.lowerAll(arena, &arena_obj, source, &type_pool, &diagnostics, &checker, ctx, test_mode);

    if (diagnostics.hasErrors()) {
        return .{ .ok = false, .text = null, .diagnostics = diagnostics };
    }

    switch (mode) {
        .ir => {
            var buf: std.ArrayList(u8) = .empty;
            var allocating: std.Io.Writer.Allocating = .fromArrayList(arena, &buf);
            try ctx.print(&allocating.writer);
            return .{ .ok = true, .text = try allocating.toOwnedSlice(), .diagnostics = diagnostics };
        },
        .obj => {
            const bytes = try ctx.emitObject();
            return .{ .ok = true, .text = bytes, .diagnostics = diagnostics };
        },
        .none => unreachable,
    }
}

/// Compile an entry file and its recursive imports. All source text, graph
/// state, diagnostics, and output bytes are owned by `arena`, which must
/// outlive the returned result.
pub fn compileFile(
    arena: Allocator,
    io: std.Io,
    source_path: []const u8,
    mode: EmitMode,
    target: ferro.Target,
    test_mode: bool,
) !Result {
    return compileFileInDir(arena, io, std.Io.Dir.cwd(), source_path, mode, target, test_mode);
}

pub fn compileFileInDir(
    arena: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    source_path: []const u8,
    mode: EmitMode,
    target: ferro.Target,
    test_mode: bool,
) !Result {
    var diagnostics = diag_mod.Diagnostics.init(arena);
    diagnostics.owns_messages = true;

    var graph = module_graph_mod.ModuleGraph.init(arena, &diagnostics);
    try graph.load(io, dir, source_path);
    if (diagnostics.hasErrors()) {
        return .{ .ok = false, .text = null, .diagnostics = diagnostics };
    }

    var checkers: std.ArrayList(*typecheck_mod.TypeChecker) = .empty;
    for (graph.modules.items) |module| {
        const checker = try arena.create(typecheck_mod.TypeChecker);
        checker.* = typecheck_mod.TypeChecker.initInGraphShared(
            arena,
            &graph.arena,
            module.source,
            &graph.type_pool,
            &diagnostics,
            &graph.scopes,
            module.scope,
            module.node,
            module.source_id,
            &graph.semantic_state,
        );
        try checkers.append(arena, checker);
        checker.check() catch |err| {
            const msg = std.fmt.allocPrint(arena, "type checking failed: {s}", .{@errorName(err)}) catch return error.OutOfMemory;
            try diagnostics.add(.@"error", .semantic, msg, null);
        };
    }

    if (diagnostics.hasErrors()) {
        return .{ .ok = false, .text = null, .diagnostics = diagnostics };
    }
    if (mode == .none) {
        return .{ .ok = true, .text = null, .diagnostics = diagnostics };
    }

    const ctx = try api.Context.init(arena, target);
    try lower_mod.lowerGraph(arena, &graph, checkers.items, ctx, test_mode);
    if (diagnostics.hasErrors()) {
        return .{ .ok = false, .text = null, .diagnostics = diagnostics };
    }

    switch (mode) {
        .ir => {
            var buf: std.ArrayList(u8) = .empty;
            var allocating: std.Io.Writer.Allocating = .fromArrayList(arena, &buf);
            try ctx.print(&allocating.writer);
            return .{ .ok = true, .text = try allocating.toOwnedSlice(), .diagnostics = diagnostics };
        },
        .obj => {
            const bytes = try ctx.emitObject();
            return .{ .ok = true, .text = bytes, .diagnostics = diagnostics };
        },
        .none => unreachable,
    }
}

/// Result of `compileAnnotated`: the relocatable object bytes produced from
/// a single lowering. Used by `ore build --emit-annotated` (asm output
/// removed from the project).
pub const AnnotatedResult = struct {
    ok: bool,
    /// Relocatable object file bytes (ELF64 on Linux, PE/COFF on Windows).
    obj_bytes: []const u8,
    diagnostics: diag_mod.Diagnostics,
};

/// Like `compile`, but emits only the relocatable object file from a single
/// lowering. Used by `ore build --emit-annotated` (asm output removed).
pub fn compileAnnotated(
    arena: Allocator,
    source: []const u8,
    target: ferro.Target,
    test_mode: bool,
) !AnnotatedResult {
    var diagnostics = diag_mod.Diagnostics.init(arena);
    diagnostics.owns_messages = true;

    var lex = lexer_mod.Lexer.init(arena, source);
    const tokens = lex.tokenize() catch |err| {
        const loc = if (lex.error_pos) |off| diag_mod.locationFromOffset(source, off) else null;
        const msg = std.fmt.allocPrint(arena, "failed to tokenize: {s}", .{@errorName(err)}) catch return error.OutOfMemory;
        try diagnostics.add(.@"error", .lexer, msg, loc);
        return .{ .ok = false, .obj_bytes = "", .diagnostics = diagnostics };
    };

    var arena_obj = ast_mod.AstArena.init(arena);
    var parser = parser_mod.Parser.init(arena, tokens, source, &arena_obj, &diagnostics);
    const module_node = parser.parseModule();

    var type_pool = types_mod.TypePool.init(arena);
    var resolver = resolve_mod.Resolver.init(arena, &arena_obj, source, &type_pool, &diagnostics, module_node);
    resolver.resolve() catch |err| {
        const msg = std.fmt.allocPrint(arena, "resolution failed: {s}", .{@errorName(err)}) catch return error.OutOfMemory;
        try diagnostics.add(.@"error", .semantic, msg, null);
    };

    var checker = typecheck_mod.TypeChecker.init(arena, &arena_obj, source, &type_pool, &diagnostics, &resolver.scopes, module_node);
    checker.check() catch |err| {
        const msg = std.fmt.allocPrint(arena, "type checking failed: {s}", .{@errorName(err)}) catch return error.OutOfMemory;
        try diagnostics.add(.@"error", .semantic, msg, null);
    };

    if (diagnostics.hasErrors()) {
        return .{ .ok = false, .obj_bytes = "", .diagnostics = diagnostics };
    }

    const ctx = try api.Context.init(arena, target);
    try lower_mod.lowerAll(arena, &arena_obj, source, &type_pool, &diagnostics, &checker, ctx, test_mode);

    if (diagnostics.hasErrors()) {
        return .{ .ok = false, .obj_bytes = "", .diagnostics = diagnostics };
    }

    const obj_bytes = try ctx.emitObject();

    return .{ .ok = true, .obj_bytes = obj_bytes, .diagnostics = diagnostics };
}

pub fn compileAnnotatedFile(
    arena: Allocator,
    io: std.Io,
    source_path: []const u8,
    target: ferro.Target,
    test_mode: bool,
) !AnnotatedResult {
    const result = try compileFile(arena, io, source_path, .obj, target, test_mode);
    return .{
        .ok = result.ok,
        .obj_bytes = result.text orelse "",
        .diagnostics = result.diagnostics,
    };
}

test "compileFileInDir: recursive imports emit one object" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.wfr", .data =
        \\import math as m
        \\fn main() -> i32 { return m.twice(2, 3) - 10 }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "math.wfr", .data =
        \\import ops
        \\fn twice(a: i32, b: i32) -> i32 { return ops.add(a, b) * 2 }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ops.wfr", .data =
        \\fn add(a: i32, b: i32) -> i32 { return a + b }
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try compileFileInDir(
        arena.allocator(),
        std.testing.io,
        tmp.dir,
        "main.wfr",
        .obj,
        .linux_x86_64,
        false,
    );
    try std.testing.expect(result.ok);
    try std.testing.expect(!result.diagnostics.hasErrors());
    try std.testing.expect(result.text != null);
    try std.testing.expect(result.text.?.len != 0);
}

test "compileFileInDir: imported diagnostics retain their source file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.wfr", .data =
        \\import math
        \\fn main() -> i32 { return math.value() }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "math.wfr", .data =
        \\fn value() -> i32 {
        \\    return "wrong"
        \\}
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try compileFileInDir(
        arena.allocator(),
        std.testing.io,
        tmp.dir,
        "main.wfr",
        .none,
        .linux_x86_64,
        false,
    );
    try std.testing.expect(!result.ok);
    try std.testing.expectEqual(@as(usize, 1), result.diagnostics.count(.@"error"));

    const diagnostic = result.diagnostics.items.items[0];
    const location = diagnostic.location.?;
    const source_file = location.source_file.?;
    try std.testing.expectEqualStrings("math.wfr", source_file.path);
    try std.testing.expectEqual(@as(u32, 2), location.line);
    try std.testing.expectEqual(@as(u32, 12), location.column);

    var buf: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try result.diagnostics.render(&writer, "wrong entry source", "main.wfr");
    const rendered = buf[0..writer.end];
    try std.testing.expect(std.mem.indexOf(u8, rendered, "math.wfr:2:12") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "return \"wrong\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "wrong entry source") == null);
}

test "compileFileInDir: test runner schedules tests from the whole graph" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.wfr", .data =
        \\import math
        \\fn main() -> i32 { return math.value() - 7 }
        \\test "entry" { assert(math.value() == 7) }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "math.wfr", .data =
        \\import ops
        \\fn value() -> i32 { return ops.seven() }
        \\test "imported" { assert(value() == 7) }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ops.wfr", .data =
        \\fn seven() -> i32 { return 7 }
        \\test "transitive" { assert(seven() == 7) }
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try compileFileInDir(
        arena.allocator(),
        std.testing.io,
        tmp.dir,
        "main.wfr",
        .ir,
        .linux_x86_64,
        true,
    );
    try std.testing.expect(result.ok);
    try std.testing.expect(!result.diagnostics.hasErrors());
    const text = result.text.?;
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "fn @main()"));
    try std.testing.expect(std.mem.indexOf(u8, text, "test: \\\"entry\\\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "test: \\\"imported\\\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "test: \\\"transitive\\\"\n") != null);
}
