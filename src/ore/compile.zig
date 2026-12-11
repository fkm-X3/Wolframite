//! Compile drivers for ore.
//!
//! File-based compilation loads the entry's complete import graph into one
//! shared frontend and emission context. Source-string compilation remains
//! available for callers that already have one self-contained module.
//!
//!   module graph -> resolver -> typechecker -> Tungsten lowering
//!
//! Output is textual Tungsten IR, one relocatable object, or a separate
//! relocatable object for each module in the graph.

const std = @import("std");
const compiler = @import("compiler");
const api = @import("Tungsten").api;
const ferro = @import("Tungsten").ferro;
const wfr_abi_reader = @import("Tungsten").reader;
const verify_ir = @import("Tungsten").verify_ir;
const sim = @import("Tungsten").sim;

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

pub const ModuleObject = struct {
    module_path: []const u8,
    bytes: []const u8,
};

pub const Result = struct {
    ok: bool,
    /// Output text when `ok` and `mode != .none`. Owned by the arena.
    text: ?[]const u8,
    /// Per-module objects for separate-object compilation. Owned by the arena.
    objects: []const ModuleObject = &.{},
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
    return compileFileInDirImpl(arena, io, dir, source_path, mode, target, test_mode, false);
}

pub fn compileFileSeparate(
    arena: Allocator,
    io: std.Io,
    source_path: []const u8,
    target: ferro.Target,
    test_mode: bool,
) !Result {
    return compileFileSeparateInDir(arena, io, std.Io.Dir.cwd(), source_path, target, test_mode);
}

pub fn compileFileSeparateInDir(
    arena: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    source_path: []const u8,
    target: ferro.Target,
    test_mode: bool,
) !Result {
    return compileFileInDirImpl(arena, io, dir, source_path, .obj, target, test_mode, true);
}

fn compileFileInDirImpl(
    arena: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    source_path: []const u8,
    mode: EmitMode,
    target: ferro.Target,
    test_mode: bool,
    separate_objects: bool,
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
    var ownership: ?lower_mod.GraphOwnership = null;
    defer if (ownership) |*owned| owned.deinit(arena);
    if (separate_objects) {
        ownership = try lower_mod.lowerGraphTracked(arena, &graph, checkers.items, ctx, test_mode);
    } else {
        try lower_mod.lowerGraph(arena, &graph, checkers.items, ctx, test_mode);
    }
    if (diagnostics.hasErrors()) {
        return .{ .ok = false, .text = null, .diagnostics = diagnostics };
    }

    if (separate_objects) {
        std.debug.assert(mode == .obj);
        const owned = ownership.?;
        const objects = try arena.alloc(ModuleObject, graph.modules.items.len);
        const selected_functions = try arena.alloc(bool, owned.functions.len);
        const selected_globals = try arena.alloc(bool, owned.globals.len);
        for (graph.modules.items, 0..) |module, module_idx| {
            @memset(selected_functions, false);
            @memset(selected_globals, false);
            for (owned.functions, 0..) |owner, function_idx| {
                selected_functions[function_idx] = owner == module_idx;
            }
            for (owned.globals, 0..) |owner, global_idx| {
                selected_globals[global_idx] = owner == module_idx;
            }
            objects[module_idx] = .{
                .module_path = module.path,
                .bytes = try ctx.emitObjectSubset(.{
                    .functions = selected_functions,
                    .globals = selected_globals,
                }),
            };
        }
        return .{ .ok = true, .text = null, .objects = objects, .diagnostics = diagnostics };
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

test "compileFileInDir: nested modules support qualified aliases and separate objects" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "support");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.wfr", .data =
        \\import support::math
        \\import support::text as words
        \\fn main() -> i32 { return math.calculate(4) + words.bias() - 11 }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "support/math.wfr", .data =
        \\import ops
        \\fn calculate(value: i32) -> i32 { return ops.add(value, 2) }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "support/ops.wfr", .data =
        \\fn add(a: i32, b: i32) -> i32 { return a + b }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "support/text.wfr", .data =
        \\fn bias() -> i32 { return 5 }
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const unified = try compileFileInDir(gpa, std.testing.io, tmp.dir, "main.wfr", .ir, .linux_x86_64, false);
    try std.testing.expect(unified.ok);
    try std.testing.expect(!unified.diagnostics.hasErrors());
    try std.testing.expect(std.mem.indexOf(u8, unified.text.?, "fn @main()") != null);
    try std.testing.expect(std.mem.indexOf(u8, unified.text.?, "__wfr_m1_calculate") != null);

    const separated = try compileFileSeparateInDir(gpa, std.testing.io, tmp.dir, "main.wfr", .linux_x86_64, false);
    try std.testing.expect(separated.ok);
    try std.testing.expect(!separated.diagnostics.hasErrors());
    try std.testing.expectEqual(@as(usize, 4), separated.objects.len);
    for (separated.objects) |object| try std.testing.expect(object.bytes.len != 0);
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
    try std.testing.expect(std.mem.indexOf(u8, text, "test: \\\"entry\\\"\\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "test: \\\"imported\\\"\\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "test: \\\"transitive\\\"\\n") != null);
}

test "compileFileSeparateInDir: five modules emit five linked-symbol objects" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.wfr", .data =
        \\import m1
        \\fn main() -> i32 { return m1.value() - 3 }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "m1.wfr", .data =
        \\import m2
        \\let str_0: i32 = 42
        \\fn value() -> i32 { return m2.value() + 1 }
        \\fn label() -> String { return "one" }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "m2.wfr", .data =
        \\import m3
        \\fn value() -> i32 { return m3.value() + 1 }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "m3.wfr", .data =
        \\import m4
        \\fn value() -> i32 { return m4.value() + 1 }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "m4.wfr", .data =
        \\fn value() -> i32 { return 0 }
        \\fn label() -> String { return "four" }
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const result = try compileFileSeparateInDir(gpa, std.testing.io, tmp.dir, "main.wfr", .linux_x86_64, false);
    try std.testing.expect(result.ok);
    try std.testing.expect(!result.diagnostics.hasErrors());
    try std.testing.expectEqual(@as(usize, 5), result.objects.len);

    var definitions = std.StringHashMap(void).init(gpa);
    for (result.objects, 0..) |object, module_idx| {
        try std.testing.expect(object.bytes.len != 0);
        const filename = try std.fmt.allocPrint(gpa, "module_{d}.o", .{module_idx});
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = filename, .data = object.bytes });
        const object_path = try std.fs.path.join(gpa, &.{ ".zig-cache", "tmp", tmp.sub_path[0..], filename });
        var parsed = try ferro.readObject(std.testing.io, gpa, object_path);
        defer parsed.deinit(gpa);

        var owner_buf: [128]u8 = undefined;
        const owner_name = if (module_idx == 0)
            "_main"
        else
            try std.fmt.bufPrint(&owner_buf, "___wfr_m{d}_value", .{module_idx});
        var dependency_buf: [128]u8 = undefined;
        const dependency_name = if (module_idx < 4)
            try std.fmt.bufPrint(&dependency_buf, "___wfr_m{d}_value", .{module_idx + 1})
        else
            "";

        var owner_defined = false;
        var dependency_undefined = false;
        for (parsed.symbols.items) |symbol| {
            if (std.mem.eql(u8, symbol.name, owner_name) and symbol.section != null) owner_defined = true;
            if (dependency_name.len != 0 and std.mem.eql(u8, symbol.name, dependency_name) and symbol.section == null) {
                dependency_undefined = true;
            }
            if (symbol.section != null and symbol.name.len > 0 and symbol.name[0] != '.') {
                try std.testing.expect(!definitions.contains(symbol.name));
                try definitions.put(try gpa.dupe(u8, symbol.name), {});
            }
        }
        try std.testing.expect(owner_defined);
        if (module_idx < 4) try std.testing.expect(dependency_undefined);
    }
}

const example_opcode_count = @typeInfo(api.Opcode).@"enum".field_names.len;
const ExampleOpcodeCoverage = [example_opcode_count]bool;

fn expectExampleWfrAbiRoundTrip(
    dir: std.Io.Dir,
    path: []const u8,
    opcodes: *ExampleOpcodeCoverage,
    simulated_count: *usize,
) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    const ir_result = try compileFileInDir(gpa, std.testing.io, dir, path, .ir, .linux_x86_64, false);
    if (!ir_result.ok) std.debug.print("IR compilation failed for example '{s}'\n", .{path});
    try std.testing.expect(ir_result.ok);

    const object_result = try compileFileInDir(gpa, std.testing.io, dir, path, .obj, .linux_x86_64, false);
    if (!object_result.ok) std.debug.print("object compilation failed for example '{s}'\n", .{path});
    try std.testing.expect(object_result.ok);

    var diagnostic: wfr_abi_reader.Diagnostic = .{};
    const parsed = wfr_abi_reader.parse(gpa, ir_result.text.?, &diagnostic) catch |err| {
        std.debug.print("wfr_abi parsing failed for example '{s}' at {d}:{d}: {s}\n", .{
            path,
            diagnostic.line,
            diagnostic.column,
            diagnostic.message,
        });
        return err;
    };
    defer parsed.deinit();

    var verifier = verify_ir.init(gpa, &parsed.module);
    defer verify_ir.deinit(&verifier);
    const report_count = try verify_ir.verifyAll(&verifier);
    if (report_count != 0) {
        std.debug.print("IR verification failed for example '{s}':\n", .{path});
        for (verifier.reports.items) |report| {
            std.debug.print("  {s} %{d}.{d}: {s}\n", .{ report.function, report.inst, report.operand, report.message });
        }
    }
    try std.testing.expectEqual(@as(u32, 0), report_count);

    var main_function: ?usize = null;
    for (parsed.module.functions.items, 0..) |function, function_idx| {
        if (std.mem.eql(u8, parsed.module.strings.get(function.name), "main")) main_function = function_idx;
        for (function.instructions.items) |inst| {
            opcodes[@backingInt(inst.opcode)] = true;
        }
    }

    if (main_function) |function_idx| {
        var simulator = try sim.Simulator.init(gpa, &parsed.module, function_idx);
        defer simulator.deinit();
        simulator.instruction_limit = 1_000_000;
        simulator.run() catch |err| switch (err) {
            error.Trap, error.ExternalCallUnimplemented, error.InstructionLimitExceeded => {},
            else => {
                const failed_function = parsed.module.functions.items[simulator.current_func];
                const failed_opcode = if (simulator.pc < failed_function.instructions.items.len)
                    @tagName(failed_function.instructions.items[simulator.pc].opcode)
                else
                    "<out of range>";
                std.debug.print("simulation failed for example '{s}' after {d} instructions: {s} in {s} at pc {d} ({s}), bb{d}\n", .{
                    path,
                    simulator.instructions_executed,
                    @errorName(err),
                    parsed.module.strings.get(failed_function.name),
                    simulator.pc,
                    failed_opcode,
                    simulator.current_block,
                });
                if (simulator.pc < failed_function.instructions.items.len and failed_function.instructions.items[simulator.pc].opcode == .load) {
                    const load_ops = failed_function.getOperands(failed_function.instructions.items[simulator.pc].operands);
                    const pointer_slot = load_ops[0];
                    if (pointer_slot < simulator.slots.items.len) {
                        const address: u64 = @bitCast(simulator.slots.items[pointer_slot]);
                        const memory_slot = address / 8;
                        std.debug.print("  load pointer %{d} = {d}; memory words {d}, target word {d}, defined {any}\n", .{
                            pointer_slot,
                            address,
                            simulator.memory.items.len,
                            memory_slot,
                            if (memory_slot < simulator.memory_defined.items.len) simulator.memory_defined.items[memory_slot] else false,
                        });
                    }
                }
                return err;
            },
        };
        try std.testing.expect(simulator.instructions_executed != 0);
        simulated_count.* += 1;
    }

    const round_tripped = try parsed.emitObject();
    try std.testing.expectEqualSlices(u8, object_result.text.?, round_tripped);
}

test "examples round trip verify and execute through the IR simulator" {
    var examples = try std.Io.Dir.cwd().openDir(std.testing.io, "examples", .{ .iterate = true });
    defer examples.close(std.testing.io);
    var opcodes: ExampleOpcodeCoverage = undefined;
    @memset(&opcodes, false);
    var simulated_count: usize = 0;
    var example_count: usize = 0;

    var iterator = examples.iterate();
    while (try iterator.next(std.testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".wfr")) continue;
        try expectExampleWfrAbiRoundTrip(examples, entry.name, &opcodes, &simulated_count);
        example_count += 1;
    }
    try expectExampleWfrAbiRoundTrip(examples, "bootstrap/main.wfr", &opcodes, &simulated_count);
    example_count += 1;

    var observed_opcodes: usize = 0;
    for (opcodes) |observed| {
        if (observed) observed_opcodes += 1;
    }
    try std.testing.expect(example_count > 40);
    try std.testing.expect(simulated_count > 30);
    try std.testing.expect(observed_opcodes > 20);
}
