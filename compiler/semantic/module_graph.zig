const std = @import("std");
const ast = @import("../parser/ast.zig");
const lexer_mod = @import("../lexer/lexer.zig");
const parser_mod = @import("../parser/parser.zig");
const diag = @import("../diagnostics.zig");
const resolve_mod = @import("resolve.zig");
const scope_mod = @import("scope.zig");
const types_mod = @import("types.zig");
const typecheck_mod = @import("typecheck.zig");

const Allocator = std.mem.Allocator;
const NodeIdx = ast.NodeIdx;
const TypePool = types_mod.TypePool;

pub const Module = struct {
    path: []const u8,
    source: []const u8,
    source_id: ast.SourceId,
    node: NodeIdx,
    scope: u32,
    state: State = .visiting,

    const State = enum { visiting, done };
};

pub const ModuleGraph = struct {
    allocator: Allocator,
    arena: ast.AstArena,
    type_pool: TypePool,
    scopes: scope_mod.ScopeStack,
    semantic_state: typecheck_mod.SharedState,
    diagnostics: *diag.Diagnostics,
    modules: std.ArrayListUnmanaged(Module) = .empty,
    by_path: std.StringHashMapUnmanaged(u32) = .empty,
    load_stack: std.ArrayListUnmanaged(u32) = .empty,
    entry_module: ?u32 = null,

    pub fn init(allocator: Allocator, diagnostics: *diag.Diagnostics) ModuleGraph {
        return .{
            .allocator = allocator,
            .arena = ast.AstArena.init(allocator),
            .type_pool = TypePool.init(allocator),
            .scopes = scope_mod.ScopeStack.init(allocator),
            .semantic_state = typecheck_mod.SharedState.init(allocator),
            .diagnostics = diagnostics,
        };
    }

    pub fn deinit(self: *ModuleGraph) void {
        self.semantic_state.deinit();
        self.scopes.deinit();
        self.type_pool.deinit();
        self.arena.deinit();
        self.by_path.deinit(self.allocator);
        self.load_stack.deinit(self.allocator);
        for (self.modules.items) |module| {
            self.allocator.free(module.path);
            self.allocator.free(module.source);
        }
        self.modules.deinit(self.allocator);
    }

    pub fn entry(self: *const ModuleGraph) ?*const Module {
        const id = self.entry_module orelse return null;
        return &self.modules.items[id];
    }

    pub fn load(self: *ModuleGraph, io: std.Io, dir: std.Io.Dir, entry_path: []const u8) !void {
        std.debug.assert(self.modules.items.len == 0);
        var resolver = resolve_mod.Resolver.init(
            self.allocator,
            &self.arena,
            "",
            &self.type_pool,
            self.diagnostics,
            NodeIdx.none,
        );
        defer resolver.deinit();

        self.entry_module = try self.loadModule(io, dir, &resolver, entry_path, null, null);
        self.scopes = resolver.scopes;
        resolver.scopes = scope_mod.ScopeStack.init(self.allocator);
    }

    fn loadModule(
        self: *ModuleGraph,
        io: std.Io,
        dir: std.Io.Dir,
        resolver: *resolve_mod.Resolver,
        requested_path: []const u8,
        importer: ?u32,
        import_decl: ?NodeIdx,
    ) anyerror!?u32 {
        const path = try std.fs.path.resolveAlloc(self.allocator, &.{requested_path});
        if (self.by_path.get(path)) |existing| {
            self.allocator.free(path);
            if (self.modules.items[existing].state == .visiting) {
                try self.reportCycle(existing, importer.?, import_decl.?);
            }
            return existing;
        }

        const source = dir.readFileAlloc(io, path, self.allocator, .unlimited) catch |err| {
            defer self.allocator.free(path);
            if (importer) |importer_id| {
                const module = self.modules.items[importer_id];
                try self.errorAt(
                    module.source,
                    import_decl.?,
                    "cannot import '{s}': {s}",
                    .{ path, @errorName(err) },
                );
            } else {
                const msg = try std.fmt.allocPrint(self.allocator, "cannot read entry '{s}': {s}", .{ path, @errorName(err) });
                try self.diagnostics.add(.@"error", .semantic, msg, null);
            }
            return null;
        };

        const source_id = try self.arena.addSource(path, source);
        var lex = lexer_mod.Lexer.init(self.allocator, source);
        defer lex.deinit();
        const tokens = lex.tokenize() catch |err| {
            var loc = diag.locationFromOffset(source, lex.error_pos orelse 0);
            loc.source_file = .{ .path = path, .text = source };
            const msg = try std.fmt.allocPrint(self.allocator, "failed to tokenize: {s}", .{@errorName(err)});
            try self.diagnostics.add(.@"error", .lexer, msg, loc);
            const failed_id: u32 = @intCast(self.modules.items.len);
            try self.modules.append(self.allocator, .{
                .path = path,
                .source = source,
                .source_id = source_id,
                .node = NodeIdx.none,
                .scope = 0,
            });
            try self.by_path.put(self.allocator, path, failed_id);
            return null;
        };

        var parser = parser_mod.Parser.initWithSourceId(
            self.allocator,
            tokens,
            source,
            &self.arena,
            self.diagnostics,
            source_id,
            path,
        );
        const module_node = parser.parseModule();

        const module_id: u32 = @intCast(self.modules.items.len);
        try self.modules.append(self.allocator, .{
            .path = path,
            .source = source,
            .source_id = source_id,
            .node = module_node,
            .scope = 0,
        });
        try self.by_path.put(self.allocator, path, module_id);

        const module_scope = try resolver.beginModule(source, module_node);
        self.modules.items[module_id].scope = module_scope;
        self.semantic_state.registerModule(.{
            .source = source,
            .source_id = source_id,
            .scope = module_scope,
            .node = module_node,
        });
        try self.load_stack.append(self.allocator, module_id);

        if (!self.diagnostics.hasErrors()) {
            const imports = self.arena.get(module_node).module.decls.indices;
            for (imports) |decl_idx| {
                const decl = self.arena.get(decl_idx);
                if (decl.* != .import_decl) continue;
                const imp = decl.import_decl;
                if (imp.path.indices.len == 0) continue;

                var path_parts = std.ArrayList([]const u8).empty;
                defer path_parts.deinit(self.allocator);
                try path_parts.append(self.allocator, std.fs.path.dirname(path) orelse "");
                for (imp.path.indices[0 .. imp.path.indices.len - 1]) |part_idx| {
                    const part = self.arena.get(part_idx).identifier;
                    try path_parts.append(self.allocator, part.slice(source));
                }
                const last_part = self.arena.get(imp.path.indices[imp.path.indices.len - 1]).identifier;
                const filename = try std.fmt.allocPrint(self.allocator, "{s}.wfr", .{last_part.slice(source)});
                defer self.allocator.free(filename);
                try path_parts.append(self.allocator, filename);
                const child_path = try std.fs.path.join(self.allocator, path_parts.items);
                defer self.allocator.free(child_path);

                const child = try self.loadModule(io, dir, resolver, child_path, module_id, decl_idx);
                resolver.activateModule(source, module_node, module_scope);
                if (child) |child_id| {
                    const target = self.modules.items[child_id];
                    resolver.bindImport(module_scope, decl_idx, target.scope, target.node);
                }
            }
        }

        resolver.activateModule(source, module_node, module_scope);
        if (!self.diagnostics.hasErrors()) try resolver.resolveCurrentModule();

        _ = self.load_stack.pop();
        self.modules.items[module_id].state = .done;
        return module_id;
    }

    fn reportCycle(self: *ModuleGraph, target: u32, importer: u32, import_decl: NodeIdx) !void {
        var text: std.ArrayList(u8) = .empty;
        var allocating: std.Io.Writer.Allocating = .fromArrayList(self.allocator, &text);
        const writer = &allocating.writer;
        try writer.writeAll("import cycle detected: ");

        var start: usize = 0;
        while (self.load_stack.items[start] != target) : (start += 1) {}
        for (self.load_stack.items[start..], 0..) |module_id, i| {
            if (i != 0) try writer.writeAll(" -> ");
            try writer.writeAll(std.fs.path.basename(self.modules.items[module_id].path));
        }
        try writer.writeAll(" -> ");
        try writer.writeAll(std.fs.path.basename(self.modules.items[target].path));

        const msg = try allocating.toOwnedSlice();
        const module = self.modules.items[importer];
        const loc = diag.locationFromNode(&self.arena, module.source, import_decl);
        try self.diagnostics.add(.@"error", .semantic, msg, loc);
    }

    fn errorAt(self: *ModuleGraph, source: []const u8, node: NodeIdx, comptime fmt: []const u8, args: anytype) !void {
        const msg = try std.fmt.allocPrint(self.allocator, fmt, args);
        const loc = diag.locationFromNode(&self.arena, source, node);
        try self.diagnostics.add(.@"error", .semantic, msg, loc);
    }
};

fn writeTestFile(dir: std.Io.Dir, path: []const u8, source: []const u8) !void {
    try dir.writeFile(std.testing.io, .{ .sub_path = path, .data = source });
}

fn hasMessage(diagnostics: *const diag.Diagnostics, needle: []const u8) bool {
    for (diagnostics.items.items) |item| {
        if (std.mem.indexOf(u8, item.message, needle) != null) return true;
    }
    return false;
}

test "module graph: recursive imports share one arena and bind aliases" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "main.wfr",
        \\import math as m
        \\fn main() -> i32 { return m.twice(2, 3) }
    );
    try writeTestFile(tmp.dir, "math.wfr",
        \\import ops
        \\fn twice(a: i32, b: i32) -> i32 { return ops.add(a, b) * 2 }
    );
    try writeTestFile(tmp.dir, "ops.wfr",
        \\fn add(a: i32, b: i32) -> i32 { return a + b }
    );

    var diagnostics = diag.Diagnostics.init(std.testing.allocator);
    diagnostics.owns_messages = true;
    defer diagnostics.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &diagnostics);
    defer graph.deinit();
    try graph.load(std.testing.io, tmp.dir, "main.wfr");

    try std.testing.expect(!diagnostics.hasErrors());
    for (graph.modules.items) |module| {
        var checker = typecheck_mod.TypeChecker.initInGraphShared(
            std.testing.allocator,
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
        defer checker.deinit();
        try checker.check();
    }
    try std.testing.expect(!diagnostics.hasErrors());
    try std.testing.expectEqual(@as(usize, 3), graph.modules.items.len);
    try std.testing.expectEqual(@as(usize, 3), graph.arena.sources.items.len);
    const main_module = graph.entry().?;
    const import_decl = graph.arena.get(main_module.node).module.decls.indices[0];
    const alias = graph.scopes.scopes.items[main_module.scope].symbols.get("m").?;
    try std.testing.expectEqual(graph.modules.items[1].scope, alias.module_scope.?);
    try std.testing.expectEqual(graph.modules.items[1].node, alias.module_node);
    try std.testing.expectEqual(import_decl, alias.decl_node);
}

test "module graph: prelude enums share one nominal type across modules" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "main.wfr",
        \\import ops
        \\fn main() -> i32 {
        \\    let value = ops.make_some()
        \\    return match value {
        \\        Some(item) => item,
        \\        None => 0,
        \\    }
        \\}
    );
    try writeTestFile(tmp.dir, "ops.wfr",
        \\fn make_some() -> Option[i32] { return Some(42) }
    );

    var diagnostics = diag.Diagnostics.init(std.testing.allocator);
    diagnostics.owns_messages = true;
    defer diagnostics.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &diagnostics);
    defer graph.deinit();
    try graph.load(std.testing.io, tmp.dir, "main.wfr");

    for (graph.modules.items) |module| {
        var checker = typecheck_mod.TypeChecker.initInGraphShared(
            std.testing.allocator,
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
        defer checker.deinit();
        try checker.check();
    }
    try std.testing.expect(!diagnostics.hasErrors());
    try std.testing.expectEqual(@as(usize, 2), graph.arena.implicit_enum_decls.indices.len);
}

test "module graph: comptime calls evaluate in the defining module" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "main.wfr",
        \\import math as m
        \\let count = comptime m.triangular(3)
        \\let values: [count]i32 = [1, 2, 3, 4, 5, 6]
        \\fn main() -> i32 {
        \\    return match 6 {
        \\        comptime m.triangular(3) => values[5],
        \\        _ => 0,
        \\    }
        \\}
    );
    try writeTestFile(tmp.dir, "math.wfr",
        \\fn triangular(n: i32) -> i32 {
        \\    if n <= 0 { return 0 }
        \\    return n + triangular(n - 1)
        \\}
    );

    var diagnostics = diag.Diagnostics.init(std.testing.allocator);
    diagnostics.owns_messages = true;
    defer diagnostics.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &diagnostics);
    defer graph.deinit();
    try graph.load(std.testing.io, tmp.dir, "main.wfr");

    for (graph.modules.items) |module| {
        var checker = typecheck_mod.TypeChecker.initInGraphShared(
            std.testing.allocator,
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
        defer checker.deinit();
        try checker.check();
    }
    try std.testing.expect(!diagnostics.hasErrors());
}

test "module graph: nested imports bind final components and aliases" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "util");
    try writeTestFile(tmp.dir, "main.wfr",
        \\import util::math
        \\import util::text as strings
        \\fn main() -> i32 { return math.twice(3) + strings.extra() - 8 }
    );
    try writeTestFile(tmp.dir, "util/math.wfr",
        \\import ops
        \\fn twice(value: i32) -> i32 { return ops.add(value, value) }
    );
    try writeTestFile(tmp.dir, "util/ops.wfr",
        \\fn add(a: i32, b: i32) -> i32 { return a + b }
    );
    try writeTestFile(tmp.dir, "util/text.wfr",
        \\fn extra() -> i32 { return 2 }
    );

    var diagnostics = diag.Diagnostics.init(std.testing.allocator);
    diagnostics.owns_messages = true;
    defer diagnostics.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &diagnostics);
    defer graph.deinit();
    try graph.load(std.testing.io, tmp.dir, "main.wfr");

    try std.testing.expect(!diagnostics.hasErrors());
    try std.testing.expectEqual(@as(usize, 4), graph.modules.items.len);
    for (graph.modules.items) |module| {
        var checker = typecheck_mod.TypeChecker.initInGraphShared(
            std.testing.allocator,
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
        defer checker.deinit();
        try checker.check();
    }
    try std.testing.expect(!diagnostics.hasErrors());

    const main_module = graph.entry().?;
    const root_symbols = graph.scopes.scopes.items[main_module.scope].symbols;
    try std.testing.expectEqual(graph.modules.items[1].scope, root_symbols.get("math").?.module_scope.?);
    try std.testing.expectEqual(graph.modules.items[3].scope, root_symbols.get("strings").?.module_scope.?);
    const math_suffix = try std.fs.path.join(std.testing.allocator, &.{ "util", "math.wfr" });
    defer std.testing.allocator.free(math_suffix);
    const text_suffix = try std.fs.path.join(std.testing.allocator, &.{ "util", "text.wfr" });
    defer std.testing.allocator.free(text_suffix);
    try std.testing.expect(std.mem.endsWith(u8, graph.modules.items[1].path, math_suffix));
    try std.testing.expect(std.mem.endsWith(u8, graph.modules.items[3].path, text_suffix));
}

test "module graph: diamond imports are loaded once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "main.wfr", "import a\nimport b\nfn main() -> i32 { return 0 }\n");
    try writeTestFile(tmp.dir, "a.wfr", "import ops\nfn a() -> i32 { return 1 }\n");
    try writeTestFile(tmp.dir, "b.wfr", "import ops\nfn b() -> i32 { return 2 }\n");
    try writeTestFile(tmp.dir, "ops.wfr", "fn value() -> i32 { return 3 }\n");

    var diagnostics = diag.Diagnostics.init(std.testing.allocator);
    diagnostics.owns_messages = true;
    defer diagnostics.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &diagnostics);
    defer graph.deinit();
    try graph.load(std.testing.io, tmp.dir, "main.wfr");

    try std.testing.expect(!diagnostics.hasErrors());
    try std.testing.expectEqual(@as(usize, 4), graph.modules.items.len);
}

test "module graph: import cycle reports its chain" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "main.wfr", "import math\nfn main() -> i32 { return 0 }\n");
    try writeTestFile(tmp.dir, "math.wfr", "import main\nfn value() -> i32 { return 1 }\n");

    var diagnostics = diag.Diagnostics.init(std.testing.allocator);
    diagnostics.owns_messages = true;
    defer diagnostics.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &diagnostics);
    defer graph.deinit();
    try graph.load(std.testing.io, tmp.dir, "main.wfr");

    try std.testing.expectEqual(@as(usize, 1), diagnostics.count(.@"error"));
    try std.testing.expect(hasMessage(&diagnostics, "import cycle detected: main.wfr -> math.wfr -> main.wfr"));
}

test "module graph: cycle diagnostic renders the importing module source" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "main.wfr", "import math\nfn main() -> i32 { return 0 }\n");
    try writeTestFile(tmp.dir, "math.wfr", "import main\nfn value() -> i32 { return 1 }\n");

    var diagnostics = diag.Diagnostics.init(std.testing.allocator);
    diagnostics.owns_messages = true;
    defer diagnostics.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &diagnostics);
    defer graph.deinit();
    try graph.load(std.testing.io, tmp.dir, "main.wfr");

    var buf: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try diagnostics.render(&writer, "wrong entry", "wrong-entry.wfr");
    const rendered = buf[0..writer.end];
    try std.testing.expect(std.mem.indexOf(u8, rendered, "math.wfr:1:8") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "import main") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "wrong entry") == null);
}

test "module graph: self import is a cycle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "self.wfr", "import self\nfn value() -> i32 { return 0 }\n");

    var diagnostics = diag.Diagnostics.init(std.testing.allocator);
    diagnostics.owns_messages = true;
    defer diagnostics.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &diagnostics);
    defer graph.deinit();
    try graph.load(std.testing.io, tmp.dir, "self.wfr");

    try std.testing.expectEqual(@as(usize, 1), diagnostics.count(.@"error"));
    try std.testing.expect(hasMessage(&diagnostics, "self.wfr -> self.wfr"));
}

test "module graph: duplicate aliases are diagnosed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "main.wfr",
        \\import math as m
        \\import other as m
        \\fn main() -> i32 { return 0 }
    );
    try writeTestFile(tmp.dir, "math.wfr", "fn value() -> i32 { return 1 }\n");
    try writeTestFile(tmp.dir, "other.wfr", "fn value() -> i32 { return 2 }\n");

    var diagnostics = diag.Diagnostics.init(std.testing.allocator);
    diagnostics.owns_messages = true;
    defer diagnostics.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &diagnostics);
    defer graph.deinit();
    try graph.load(std.testing.io, tmp.dir, "main.wfr");

    try std.testing.expect(diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&diagnostics, "import name 'm' is already declared"));
}

test "module graph: nested imports with the same final component are ambiguous" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "main.wfr",
        \\import left::util
        \\import right::util
        \\fn main() -> i32 { return 0 }
    );

    var diagnostics = diag.Diagnostics.init(std.testing.allocator);
    diagnostics.owns_messages = true;
    defer diagnostics.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &diagnostics);
    defer graph.deinit();
    try graph.load(std.testing.io, tmp.dir, "main.wfr");

    try std.testing.expectEqual(@as(usize, 1), diagnostics.count(.@"error"));
    try std.testing.expect(hasMessage(&diagnostics, "import name 'util' is already declared"));
    try std.testing.expect(hasMessage(&diagnostics, "qualified access is ambiguous"));
    try std.testing.expect(hasMessage(&diagnostics, "rename one import with 'as'"));
}

test "module graph: unknown imported member is diagnosed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "main.wfr", "import math\nfn main() -> i32 { return math.missing() }\n");
    try writeTestFile(tmp.dir, "math.wfr", "fn value() -> i32 { return 1 }\n");

    var diagnostics = diag.Diagnostics.init(std.testing.allocator);
    diagnostics.owns_messages = true;
    defer diagnostics.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &diagnostics);
    defer graph.deinit();
    try graph.load(std.testing.io, tmp.dir, "main.wfr");

    try std.testing.expect(diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&diagnostics, "module 'math' has no member 'missing'"));
}

test "module graph: declaration cannot replace an import alias" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "main.wfr", "import math\nfn math() -> i32 { return 0 }\n");
    try writeTestFile(tmp.dir, "math.wfr", "fn value() -> i32 { return 1 }\n");

    var diagnostics = diag.Diagnostics.init(std.testing.allocator);
    diagnostics.owns_messages = true;
    defer diagnostics.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &diagnostics);
    defer graph.deinit();
    try graph.load(std.testing.io, tmp.dir, "main.wfr");

    try std.testing.expect(diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&diagnostics, "conflicts with an imported module"));
}

test "module graph: missing import is a located diagnostic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "main.wfr", "import absent\nfn main() -> i32 { return 0 }\n");

    var diagnostics = diag.Diagnostics.init(std.testing.allocator);
    diagnostics.owns_messages = true;
    defer diagnostics.deinit();
    var graph = ModuleGraph.init(std.testing.allocator, &diagnostics);
    defer graph.deinit();
    try graph.load(std.testing.io, tmp.dir, "main.wfr");

    try std.testing.expectEqual(@as(usize, 1), diagnostics.count(.@"error"));
    try std.testing.expect(hasMessage(&diagnostics, "cannot import"));
    try std.testing.expect(diagnostics.items.items[0].location != null);
}
