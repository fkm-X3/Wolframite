const std = @import("std");
const api = @import("Tungsten").api;
const ast = @import("parser/ast.zig");
const diag = @import("diagnostics.zig");
const lexer_mod = @import("lexer/lexer.zig");
const parser_mod = @import("parser/parser.zig");
const resolve_mod = @import("semantic/resolve.zig");
const typecheck_mod = @import("semantic/typecheck.zig");
const types_mod = @import("semantic/types.zig");
const lower_mod = @import("codegen/lower.zig");

const NodeTag = std.meta.Tag(ast.Node);
const Disposition = enum {
    handled,
    contextual,
    rejected,
    structural,
};

const NodeCoverage = struct {
    tag: NodeTag,
    typecheck: Disposition,
    lowering: Disposition,
};

/// Every AST tag has an explicit semantic and lowering disposition. Contextual
/// nodes are handled by a parent (for example match arms), or are valid only in
/// particular statement/type/comptime positions.
const node_coverage = [_]NodeCoverage{
    .{ .tag = .int_literal, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .float_literal, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .string_literal, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .char_literal, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .bool_literal, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .null_literal, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .identifier, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .binary_op, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .unary_op, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .deref, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .call, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .field_access, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .index_access, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .array_literal, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .array_type, .typecheck = .handled, .lowering = .rejected },
    .{ .tag = .generic_app, .typecheck = .handled, .lowering = .rejected },
    .{ .tag = .paren_expr, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .struct_init, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .range_expr, .typecheck = .contextual, .lowering = .contextual },
    .{ .tag = .fn_type, .typecheck = .handled, .lowering = .rejected },
    .{ .tag = .fn_ref, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .closure, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .comptime_block, .typecheck = .handled, .lowering = .contextual },
    .{ .tag = .comptime_expr, .typecheck = .handled, .lowering = .contextual },
    .{ .tag = .unsafe_block, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .pipeline, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .try_propagate, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .region_expr, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .move_expr, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .cast_expr, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .comptime_call, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .let_stmt, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .return_stmt, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .break_stmt, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .continue_stmt, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .unreachable_stmt, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .expr_stmt, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .defer_stmt, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .fn_decl, .typecheck = .handled, .lowering = .structural },
    .{ .tag = .test_decl, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .struct_decl, .typecheck = .structural, .lowering = .structural },
    .{ .tag = .enum_decl, .typecheck = .handled, .lowering = .structural },
    .{ .tag = .import_decl, .typecheck = .structural, .lowering = .structural },
    .{ .tag = .if_expr, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .while_expr, .typecheck = .contextual, .lowering = .contextual },
    .{ .tag = .for_range, .typecheck = .contextual, .lowering = .contextual },
    .{ .tag = .for_each, .typecheck = .contextual, .lowering = .contextual },
    .{ .tag = .match_expr, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .block, .typecheck = .handled, .lowering = .handled },
    .{ .tag = .module, .typecheck = .structural, .lowering = .structural },
    .{ .tag = .param, .typecheck = .structural, .lowering = .structural },
    .{ .tag = .field, .typecheck = .structural, .lowering = .structural },
    .{ .tag = .enum_variant, .typecheck = .contextual, .lowering = .contextual },
    .{ .tag = .match_arm, .typecheck = .contextual, .lowering = .contextual },
    .{ .tag = .struct_init_field, .typecheck = .contextual, .lowering = .contextual },
};

test "coverage: every AST node kind has exactly one semantic and lowering disposition" {
    const field_names = @typeInfo(ast.Node).@"union".field_names;
    try std.testing.expectEqual(field_names.len, node_coverage.len);
    inline for (field_names) |field_name| {
        var matches: usize = 0;
        for (node_coverage) |entry| {
            if (std.mem.eql(u8, field_name, @tagName(entry.tag))) matches += 1;
        }
        if (matches != 1) std.debug.print("AST coverage for {s}: {d} entries\n", .{ field_name, matches });
        try std.testing.expectEqual(@as(usize, 1), matches);
    }
}

fn expectNegative(source: []const u8, phase: diag.Phase, message: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var diagnostics = diag.Diagnostics.init(allocator);
    diagnostics.owns_messages = true;

    var lex = lexer_mod.Lexer.init(allocator, source);
    const tokens = try lex.tokenize();
    var ast_arena = ast.AstArena.init(allocator);
    var parser = parser_mod.Parser.init(allocator, tokens, source, &ast_arena, &diagnostics);
    const module_node = parser.parseModule();

    if (!diagnostics.hasErrors()) {
        var type_pool = types_mod.TypePool.init(allocator);
        var resolver = resolve_mod.Resolver.init(allocator, &ast_arena, source, &type_pool, &diagnostics, module_node);
        try resolver.resolve();

        var checker = typecheck_mod.TypeChecker.init(allocator, &ast_arena, source, &type_pool, &diagnostics, &resolver.scopes, module_node);
        try checker.check();

        if (!diagnostics.hasErrors()) {
            const ctx = try api.Context.init(allocator, .linux_x86_64);
            try lower_mod.lowerAll(allocator, &ast_arena, source, &type_pool, &diagnostics, &checker, ctx, false);
        }
    }

    var found = false;
    for (diagnostics.items.items) |item| {
        if (item.phase == phase and std.mem.indexOf(u8, item.message, message) != null) found = true;
    }
    if (!found) {
        std.debug.print("missing {s} diagnostic containing '{s}' for source:\n{s}\n", .{ @tagName(phase), message, source });
        for (diagnostics.items.items) |item| {
            std.debug.print("  [{s}] {s}\n", .{ @tagName(item.phase), item.message });
        }
    }
    try std.testing.expect(found);
}

test "negative: logical not requires bool" {
    try expectNegative(
        \\fn main() -> i32 { let value = !1; return 0 }
    , .semantic, "operator '!' requires a bool operand, got 'i32'");
}

test "negative: unary minus requires a numeric operand" {
    try expectNegative(
        \\fn main() -> i32 { let value = -true; return 0 }
    , .semantic, "operator '-' requires a numeric operand, got 'bool'");
}

test "negative: bitwise not requires an integer operand" {
    try expectNegative(
        \\fn main() -> i32 { let value = ~1.0; return 0 }
    , .semantic, "operator '~' requires an integer operand, got 'f64'");
}

test "negative: expected-type inference does not bypass unary validation" {
    try expectNegative(
        \\fn main() -> i32 { let value: i32 = -true; return 0 }
    , .semantic, "operator '-' requires a numeric operand, got 'bool'");
}

test "negative: integer match guards require bool" {
    try expectNegative(
        \\fn main() -> i32 {
        \\    let value = match 1 { 1 if 2 => 3, _ => 4 }
        \\    return value
        \\}
    , .semantic, "match guard must be bool, got 'i32'");
}

test "negative: statement match guards require bool" {
    try expectNegative(
        \\fn main() -> i32 {
        \\    match 1 { 1 if 2 => { return 3 }, _ => { return 4 } }
        \\}
    , .semantic, "match guard must be bool, got 'i32'");
}

test "negative: range loop start must be an integer" {
    try expectNegative(
        \\fn main() -> i32 { for i in false..3 {} return 0 }
    , .semantic, "range loop bounds must be integers, got 'bool'");
}

test "negative: range loop end must be an integer" {
    try expectNegative(
        \\fn main() -> i32 { for i in 0..1.5 {} return 0 }
    , .semantic, "range loop bounds must be integers, got 'f64'");
}

test "negative: range loop bounds must have matching widths" {
    try expectNegative(
        \\fn main() -> i32 { let end: i64 = 3; for i in 0..end {} return 0 }
    , .semantic, "range loop bounds must have the same integer type, got 'i32' and 'i64'");
}

test "negative: scalar indexing is rejected" {
    try expectNegative(
        \\fn main() -> i32 { return 1[0] }
    , .semantic, "cannot index a value of type 'i32'");
}

test "negative: scalar slicing is rejected" {
    try expectNegative(
        \\fn main() -> i32 { let value = 1[0..1]; return 0 }
    , .semantic, "cannot slice a value of type 'i32'");
}

test "negative: standalone range cannot be lowered as a value" {
    try expectNegative(
        \\fn main() -> i32 { let value = 0..3; return 0 }
    , .codegen, "range expression outside of a for loop");
}

test "negative: array ascription checks length" {
    try expectNegative(
        \\fn main() -> i32 { let values: [3]i32 = [1, 2]; return 0 }
    , .semantic, "array length mismatch: expected 3 element(s), got 2");
}

test "negative: constant array index is bounds checked" {
    try expectNegative(
        \\fn main() -> i32 { let values = [1, 2, 3]; return values[3] }
    , .semantic, "array index 3 is out of bounds for length 3");
}

test "negative: mixed integer widths point to explicit casts" {
    try expectNegative(
        \\fn main() -> i32 {
        \\    let small: i32 = 1
        \\    let large: i64 = 2
        \\    let sum = small + large
        \\    return 0
        \\}
    , .semantic, "integer widths differ, use `as`");
}

test "negative: pointer integer casts require unsafe" {
    try expectNegative(
        \\fn address(p: &i32) -> usize { return p as usize }
    , .semantic, "requires an 'unsafe' block");
}

test "negative: computed pointer dereference requires unsafe" {
    try expectNegative(
        \\fn main() -> i32 { let value = 1; let p = &value; return (p + 1).* }
    , .semantic, "dereferencing a computed pointer requires an 'unsafe' block");
}

test "negative: globals require initializers" {
    try expectNegative(
        \\let answer: i32
    , .semantic, "module-level binding 'answer' requires an initializer");
}

test "negative: extern calls cannot initialize globals" {
    try expectNegative(
        \\extern fn value() -> i32
        \\let answer = value()
    , .semantic, "extern function 'value' cannot be called at comptime");
}

test "negative: comptime rejects runtime-only values" {
    try expectNegative(
        \\fn main() -> i32 { let runtime = 42; return comptime runtime }
    , .semantic, "comptime expression must be known at compile time");
}

test "negative: comptime assertion messages reach diagnostics" {
    try expectNegative(
        \\comptime { @assert(false, "coverage assertion") }
    , .semantic, "coverage assertion");
}

test "negative: propagation rejects non-enum operands" {
    try expectNegative(
        \\fn main() -> i32 { let value = 1?; return value }
    , .semantic, "'?' needs a Result or Option value, got 'i32'");
}

test "negative: unsupported custom region allocators are diagnosed" {
    try expectNegative(
        \\fn main() -> i32 { region work: i32 {} return 0 }
    , .semantic, "custom region allocators are not supported; omit the allocator annotation");
}

test "negative: immutable globals reject writes" {
    try expectNegative(
        \\let locked = 1
        \\fn main() -> i32 { locked = 2; return 0 }
    , .semantic, "cannot assign to immutable global 'locked'");
}

test "negative: address-of rejects temporary values" {
    try expectNegative(
        \\fn main() -> i32 { let p = &1; return 0 }
    , .semantic, "cannot take the address of an rvalue");
}

test "negative: local references cannot escape through return" {
    try expectNegative(
        \\fn bad() -> &i32 { let value = 1; return &value }
    , .semantic, "reference to local 'value' escapes its block through return");
}

test "negative: moved aggregates cannot be read again" {
    try expectNegative(
        \\struct Box { value: i32 }
        \\fn main() -> i32 {
        \\    let source = Box{ .value = 42 }
        \\    let destination = move source
        \\    return source.value
        \\}
    , .semantic, "use of moved value 'source'");
}

test "negative: initialized local let bindings reject reassignment" {
    try expectNegative(
        \\fn main() -> i32 { let value = 1; value = 2; return value }
    , .semantic, "cannot assign to immutable binding 'value'; declare it with 'mut'");
}

test "negative: delayed let bindings reject a second assignment" {
    try expectNegative(
        \\fn main() -> i32 { let value: i32; value = 1; value = 2; return value }
    , .semantic, "cannot assign to immutable binding 'value'; declare it with 'mut'");
}

test "negative: local let bindings reject compound assignment" {
    try expectNegative(
        \\fn main() -> i32 { let value = 1; value += 1; return value }
    , .semantic, "cannot assign to immutable binding 'value'; declare it with 'mut'");
}

test "negative: return types are checked" {
    try expectNegative(
        \\fn main() -> i32 { return true }
    , .semantic, "return type mismatch: expected 'i32' but got 'bool'");
}

test "negative: if conditions require bool" {
    try expectNegative(
        \\fn main() -> i32 { if 1 {} return 0 }
    , .semantic, "if condition must be bool, got 'i32'");
}

test "negative: value-if branches must agree" {
    try expectNegative(
        \\fn main() -> i32 { let value = if true { 1 } else { true }; return 0 }
    , .semantic, "if branches have different types");
}

test "negative: extern calls enforce arity" {
    try expectNegative(
        \\extern fn value(input: i32) -> i32
        \\fn main() -> i32 { return value() }
    , .semantic, "call has 0 arguments but the function takes 1");
}

test "negative: extern functions reject generic parameters" {
    try expectNegative(
        \\extern fn identity[T](value: T) -> T
    , .parser, "extern function 'identity' cannot have generic parameters");
}

test "negative: main cannot be extern" {
    try expectNegative(
        \\extern fn main() -> i32
    , .parser, "'main' cannot be an extern function");
}

test "negative: nested loops reject duplicate labels" {
    try expectNegative(
        \\fn main() -> i32 {
        \\    outer: while true { outer: while true { break } }
        \\    return 0
        \\}
    , .semantic, "duplicate loop label 'outer' in enclosing loop scope");
}

test "negative: break outside a loop is rejected" {
    try expectNegative(
        \\fn main() -> i32 { break; return 0 }
    , .semantic, "'break' used outside a loop");
}

test "negative: slice length is read-only" {
    try expectNegative(
        \\fn main() -> i32 { let text = "abc"; text.len = 4; return 0 }
    , .semantic, "cannot assign to read-only '.len'");
}

test "negative: scalar field access is rejected" {
    try expectNegative(
        \\fn main() -> i32 { let value = 1; return value.field }
    , .semantic, "cannot access field on type 'i32'");
}

test "negative: dereference requires a reference" {
    try expectNegative(
        \\fn main() -> i32 { let value = 1; return value.* }
    , .semantic, "cannot dereference non-reference type 'i32'");
}

test "negative: null cannot satisfy a plain reference" {
    try expectNegative(
        \\fn read(p: &i32) -> i32 { return p.* }
        \\fn main() -> i32 { return read(null) }
    , .semantic, "'null' cannot be used as a non-null reference");
}

test "negative: aggregate numeric casts are rejected" {
    try expectNegative(
        \\struct Box { value: i32 }
        \\fn main() -> i32 { let box = Box{ .value = 1 }; return box as i32 }
    , .semantic, "invalid cast from 'Box' to 'i32'");
}

test "negative: closure parameter inference failure is actionable" {
    try expectNegative(
        \\fn main() -> i32 { let f = |x| 1; return 0 }
    , .semantic, "cannot infer parameter type of closure parameter 'x'");
}
