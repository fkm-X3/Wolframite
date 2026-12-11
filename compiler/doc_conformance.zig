const std = @import("std");
const api = @import("Tungsten").api;
const verify_ir = @import("Tungsten").verify_ir;
const ast = @import("parser/ast.zig");
const diag = @import("diagnostics.zig");
const lexer_mod = @import("lexer/lexer.zig");
const parser_mod = @import("parser/parser.zig");
const resolve_mod = @import("semantic/resolve.zig");
const typecheck_mod = @import("semantic/typecheck.zig");
const types_mod = @import("semantic/types.zig");
const lower_mod = @import("codegen/lower.zig");
const module_graph_mod = @import("semantic/module_graph.zig");

const Allocator = std.mem.Allocator;

const Document = struct {
    path: []const u8,
    contents: []const u8,
    expected_examples: usize,
};

const ExampleKind = enum {
    module,
    body,
    imports,
};

fn exampleKind(info: []const u8) ?ExampleKind {
    if (std.mem.eql(u8, info, "wfr")) return .module;
    if (std.mem.eql(u8, info, "wfr-body")) return .body;
    if (std.mem.eql(u8, info, "wfr-imports")) return .imports;
    return null;
}

fn printDiagnostics(document: []const u8, example_line: usize, diagnostics: *const diag.Diagnostics) void {
    for (diagnostics.items.items) |item| {
        if (item.location) |location| {
            std.debug.print("{s}:{d} (example line {d}): {s} [{s}]: {s}\n", .{
                document,
                location.line,
                example_line,
                @tagName(item.severity),
                @tagName(item.phase),
                item.message,
            });
        } else {
            std.debug.print("{s} (example line {d}): {s} [{s}]: {s}\n", .{
                document,
                example_line,
                @tagName(item.severity),
                @tagName(item.phase),
                item.message,
            });
        }
    }
}

fn moduleHasTests(arena: *const ast.AstArena, module_node: ast.NodeIdx) bool {
    for (arena.get(module_node).module.decls.indices) |decl| {
        if (arena.get(decl).* == .test_decl) return true;
    }
    return false;
}

fn verifyContext(allocator: Allocator, document: []const u8, example_line: usize, ctx: *api.Context) !void {
    var verifier = verify_ir.init(allocator, &ctx.module);
    defer verify_ir.deinit(&verifier);
    const report_count = try verify_ir.verifyAll(&verifier);
    if (report_count != 0) {
        for (verifier.reports.items) |report| {
            std.debug.print("{s}:{d}: IR verification: {s}: {s}\n", .{
                document,
                example_line,
                report.function,
                report.message,
            });
        }
        return error.DocumentationExampleFailed;
    }

    const bytes = try ctx.emitObject();
    if (bytes.len == 0) return error.DocumentationExampleFailed;
}

fn compileModule(document: []const u8, example_line: usize, source: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var diagnostics = diag.Diagnostics.init(allocator);
    diagnostics.owns_messages = true;

    var lex = lexer_mod.Lexer.init(allocator, source);
    const tokens = lex.tokenize() catch |err| {
        std.debug.print("{s}:{d}: tokenization failed: {s}\n", .{ document, example_line, @errorName(err) });
        return error.DocumentationExampleFailed;
    };
    var ast_arena = ast.AstArena.init(allocator);
    var parser = parser_mod.Parser.init(allocator, tokens, source, &ast_arena, &diagnostics);
    const module_node = parser.parseModule();

    var type_pool = types_mod.TypePool.init(allocator);
    var resolver = resolve_mod.Resolver.init(allocator, &ast_arena, source, &type_pool, &diagnostics, module_node);
    try resolver.resolve();
    var checker = typecheck_mod.TypeChecker.init(allocator, &ast_arena, source, &type_pool, &diagnostics, &resolver.scopes, module_node);
    try checker.check();
    if (diagnostics.hasErrors()) {
        printDiagnostics(document, example_line, &diagnostics);
        std.debug.print("source:\n{s}\n", .{source});
        return error.DocumentationExampleFailed;
    }

    const ctx = try api.Context.init(allocator, .linux_x86_64);
    try lower_mod.lowerAll(allocator, &ast_arena, source, &type_pool, &diagnostics, &checker, ctx, moduleHasTests(&ast_arena, module_node));
    if (diagnostics.hasErrors()) {
        printDiagnostics(document, example_line, &diagnostics);
        std.debug.print("source:\n{s}\n", .{source});
        return error.DocumentationExampleFailed;
    }
    try verifyContext(allocator, document, example_line, ctx);
}

fn compileBody(allocator: Allocator, document: []const u8, example_line: usize, source: []const u8) !void {
    const wrapped = try std.fmt.allocPrint(allocator, "fn doc_example() {{\n{s}\n}}\n", .{source});
    defer allocator.free(wrapped);
    try compileModule(document, example_line, wrapped);
}

fn compileImports(document: []const u8, example_line: usize, source: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "os");
    try tmp.dir.createDirPath(std.testing.io, "util");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.wfr", .data = source });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "math.wfr", .data =
        \\fn abs(value: i32) -> i32 = if value < 0 { -value } else { value }
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "os/path.wfr", .data =
        \\fn increment(value: i32) -> i32 = value + 1
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "util/helpers.wfr", .data =
        \\fn increment(value: i32) -> i32 = value + 1
    });

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var diagnostics = diag.Diagnostics.init(allocator);
    diagnostics.owns_messages = true;
    var graph = module_graph_mod.ModuleGraph.init(allocator, &diagnostics);
    try graph.load(std.testing.io, tmp.dir, "main.wfr");

    var checkers: std.ArrayList(*typecheck_mod.TypeChecker) = .empty;
    for (graph.modules.items) |module| {
        const checker = try allocator.create(typecheck_mod.TypeChecker);
        checker.* = typecheck_mod.TypeChecker.initInGraphShared(
            allocator,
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
        try checkers.append(allocator, checker);
        try checker.check();
    }
    if (diagnostics.hasErrors()) {
        printDiagnostics(document, example_line, &diagnostics);
        return error.DocumentationExampleFailed;
    }

    const ctx = try api.Context.init(allocator, .linux_x86_64);
    try lower_mod.lowerGraph(allocator, &graph, checkers.items, ctx, false);
    if (diagnostics.hasErrors()) {
        printDiagnostics(document, example_line, &diagnostics);
        return error.DocumentationExampleFailed;
    }
    try verifyContext(allocator, document, example_line, ctx);
}

fn checkDocument(allocator: Allocator, document: Document) !void {
    var lines = std.mem.splitScalar(u8, document.contents, '\n');
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);

    var in_fence = false;
    var fence_info: []const u8 = "";
    var fence_line: usize = 0;
    var line_number: usize = 0;
    var compiled_examples: usize = 0;

    while (lines.next()) |raw_line| {
        line_number += 1;
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (!in_fence) {
            if (!std.mem.startsWith(u8, line, "```")) continue;
            in_fence = true;
            fence_info = std.mem.trim(u8, line[3..], " \t");
            fence_line = line_number;
            if (fence_info.len == 0) {
                std.debug.print("{s}:{d}: opening code fence needs an explicit language\n", .{ document.path, line_number });
                return error.DocumentationExampleFailed;
            }
            if (exampleKind(fence_info) == null and !std.mem.eql(u8, fence_info, "text")) {
                std.debug.print("{s}:{d}: unsupported code-fence language '{s}'\n", .{ document.path, line_number, fence_info });
                return error.DocumentationExampleFailed;
            }
            continue;
        }

        if (std.mem.eql(u8, line, "```")) {
            if (exampleKind(fence_info)) |kind| {
                switch (kind) {
                    .module => try compileModule(document.path, fence_line, source.items),
                    .body => try compileBody(allocator, document.path, fence_line, source.items),
                    .imports => try compileImports(document.path, fence_line, source.items),
                }
                compiled_examples += 1;
            }
            source.clearRetainingCapacity();
            in_fence = false;
            continue;
        }

        try source.appendSlice(allocator, line);
        try source.append(allocator, '\n');
    }

    if (in_fence) {
        std.debug.print("{s}:{d}: unterminated code fence\n", .{ document.path, fence_line });
        return error.DocumentationExampleFailed;
    }
    if (compiled_examples != document.expected_examples) {
        std.debug.print("{s}: compiled {d} examples, expected {d}\n", .{
            document.path,
            compiled_examples,
            document.expected_examples,
        });
        return error.DocumentationExampleFailed;
    }
}

test "documentation: every marked Wolframite example compiles to a verified object" {
    const documents = [_]Document{
        .{
            .path = "docs/syntax.md",
            .contents = @import("docs").syntax,
            .expected_examples = 26,
        },
        .{
            .path = "docs/semantics.md",
            .contents = @import("docs").semantics,
            .expected_examples = 1,
        },
    };
    for (documents) |document| try checkDocument(std.testing.allocator, document);
}
