const std = @import("std");
const ast = @import("../parser/ast.zig");
const diag = @import("../diagnostics.zig");
const types_mod = @import("types.zig");

const Allocator = std.mem.Allocator;
const AstArena = ast.AstArena;
const NodeIdx = ast.NodeIdx;
const NodeList = ast.NodeList;
const StringRef = ast.StringRef;
const TypePool = types_mod.TypePool;
const TypeIdx = types_mod.TypeIdx;

const ComptimeBranches = std.AutoHashMapUnmanaged(NodeIdx, bool);

const Certainty = enum {
    moved,
    maybe_moved,
};

const MoveInfo = struct {
    site: NodeIdx,
    certainty: Certainty,
};

const StateMap = std.AutoHashMapUnmanaged(u32, MoveInfo);

const Place = struct {
    root: NodeIdx,
    /// Struct field declaration nodes, outermost first. Array and reference
    /// projections conservatively use their base place.
    path: []const NodeIdx,
};

const Binding = struct {
    decl_node: NodeIdx,
};

const Scope = struct {
    bindings: std.StringHashMapUnmanaged(Binding) = .empty,
    defers: std.ArrayListUnmanaged(NodeIdx) = .empty,

    fn deinit(self: *Scope, allocator: Allocator) void {
        self.bindings.deinit(allocator);
        self.defers.deinit(allocator);
    }
};

const Flow = struct {
    states: StateMap = .empty,
    reachable: bool = false,

    fn deinit(self: *Flow, allocator: Allocator) void {
        self.states.deinit(allocator);
        self.states = .empty;
    }
};

const LoopContext = struct {
    label: ?StringRef,
    breaks: std.ArrayListUnmanaged(Flow) = .empty,
    continues: std.ArrayListUnmanaged(Flow) = .empty,

    fn deinit(self: *LoopContext, allocator: Allocator) void {
        for (self.breaks.items) |*flow| flow.deinit(allocator);
        for (self.continues.items) |*flow| flow.deinit(allocator);
        self.breaks.deinit(allocator);
        self.continues.deinit(allocator);
    }
};

const DiagnosticKey = struct {
    use_site: NodeIdx,
    move_site: NodeIdx,
    partial: bool,
};

const FoundMove = struct {
    id: u32,
    info: MoveInfo,
};

/// Check explicit moves after expression types have been inferred. Each
/// function, test, and monomorphized instance is checked independently so the
/// analysis sees concrete types without re-running name or type resolution.
pub fn checkFunction(
    allocator: Allocator,
    arena: *AstArena,
    source: []const u8,
    type_pool: *TypePool,
    diagnostics: *diag.Diagnostics,
    module_node: NodeIdx,
    node_types: []const TypeIdx,
    comptime_branches: *const ComptimeBranches,
    params: NodeList,
    body: NodeIdx,
) void {
    var analyzer = Analyzer{
        .allocator = allocator,
        .arena = arena,
        .source = source,
        .type_pool = type_pool,
        .diagnostics = diagnostics,
        .module_node = module_node,
        .node_types = node_types,
        .comptime_branches = comptime_branches,
    };
    defer analyzer.deinit();
    analyzer.checkBoundary(params, body);
}

const Analyzer = struct {
    allocator: Allocator,
    arena: *AstArena,
    source: []const u8,
    type_pool: *TypePool,
    diagnostics: *diag.Diagnostics,
    module_node: NodeIdx,
    node_types: []const TypeIdx,
    comptime_branches: *const ComptimeBranches,

    scopes: std.ArrayListUnmanaged(Scope) = .empty,
    places: std.ArrayListUnmanaged(Place) = .empty,
    states: StateMap = .empty,
    loops: std.ArrayListUnmanaged(LoopContext) = .empty,
    reported: std.AutoHashMapUnmanaged(DiagnosticKey, void) = .empty,
    reachable: bool = true,

    fn deinit(self: *Analyzer) void {
        for (self.scopes.items) |*scope| scope.deinit(self.allocator);
        self.scopes.deinit(self.allocator);
        for (self.places.items) |place| self.allocator.free(place.path);
        self.places.deinit(self.allocator);
        self.states.deinit(self.allocator);
        for (self.loops.items) |*loop| loop.deinit(self.allocator);
        self.loops.deinit(self.allocator);
        self.reported.deinit(self.allocator);
    }

    fn nameSlice(self: *const Analyzer, ref: StringRef) []const u8 {
        return self.arena.sourceSlice(ref, self.source);
    }

    fn errorAt(self: *Analyzer, node: NodeIdx, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.allocator, fmt, args) catch |err| {
            std.debug.panic("OOM in move checker: {s}", .{@errorName(err)});
        };
        const loc = diag.locationFromNode(self.arena, self.source, node);
        self.diagnostics.add(.@"error", .semantic, msg, loc) catch {};
    }

    fn noteAt(self: *Analyzer, node: NodeIdx, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.allocator, fmt, args) catch |err| {
            std.debug.panic("OOM in move checker: {s}", .{@errorName(err)});
        };
        const loc = diag.locationFromNode(self.arena, self.source, node);
        self.diagnostics.add(.note, .semantic, msg, loc) catch {};
    }

    fn nodeType(self: *const Analyzer, node: NodeIdx) TypeIdx {
        const idx = node.toInt();
        if (idx < self.node_types.len) return self.node_types[idx];
        return .none;
    }

    /// Scalars and shared references retain ordinary copy behavior under an
    /// explicit `move`. Aggregates, fn values, slices, and exclusive references
    /// make the source place unavailable instead.
    fn isCopyType(self: *const Analyzer, ty: TypeIdx) bool {
        return switch (self.type_pool.get(ty)) {
            .void, .bool_type, .int, .float, .type_value, .inferred => true,
            .pointer => |pointer| !pointer.mutable,
            .generic_param => true,
            .struct_type,
            .applied_struct,
            .enum_type,
            .applied_enum,
            .applied_fn,
            .function,
            .array,
            .slice,
            => false,
        };
    }

    fn pushScope(self: *Analyzer) void {
        self.scopes.append(self.allocator, .{}) catch @panic("OOM");
    }

    fn popScope(self: *Analyzer) void {
        var scope = self.scopes.pop() orelse unreachable;

        // Deferred expressions execute while their scope's bindings are still
        // available, including on an early-exit path.
        const saved_reachable = self.reachable;
        var i = scope.defers.items.len;
        while (i > 0) {
            i -= 1;
            self.reachable = true;
            self.checkExpr(scope.defers.items[i]);
        }
        self.reachable = saved_reachable;

        var removed: std.ArrayListUnmanaged(u32) = .empty;
        defer removed.deinit(self.allocator);
        for (self.places.items, 0..) |place, place_id| {
            if (!self.states.contains(@intCast(place_id))) continue;
            var bindings = scope.bindings.valueIterator();
            while (bindings.next()) |binding| {
                if (binding.decl_node == place.root) {
                    removed.append(self.allocator, @intCast(place_id)) catch @panic("OOM");
                    break;
                }
            }
        }
        for (removed.items) |place_id| _ = self.states.remove(place_id);
        scope.deinit(self.allocator);
    }

    fn declare(self: *Analyzer, name: StringRef, decl_node: NodeIdx) void {
        const text = self.nameSlice(name);
        if (std.mem.eql(u8, text, "_")) return;
        const scope = &self.scopes.items[self.scopes.items.len - 1];
        scope.bindings.put(self.allocator, text, .{ .decl_node = decl_node }) catch @panic("OOM");
    }

    fn lookup(self: *const Analyzer, name: []const u8) ?Binding {
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scopes.items[i].bindings.get(name)) |binding| return binding;
        }
        return null;
    }

    fn storageName(self: *const Analyzer, storage: NodeIdx) []const u8 {
        const node = self.arena.get(storage);
        return switch (node.*) {
            .let_stmt => |l| self.nameSlice(l.name),
            .param => |p| self.nameSlice(p.name),
            .for_range => |f| self.nameSlice(f.var_name),
            .for_each => |f| self.nameSlice(f.var_name),
            .identifier => |id| self.nameSlice(id),
            else => "<local>",
        };
    }

    fn internPlace(self: *Analyzer, root: NodeIdx, path: []const NodeIdx) u32 {
        for (self.places.items, 0..) |place, i| {
            if (place.root == root and std.mem.eql(NodeIdx, place.path, path)) return @intCast(i);
        }
        const owned = self.allocator.dupe(NodeIdx, path) catch @panic("OOM");
        self.places.append(self.allocator, .{ .root = root, .path = owned }) catch @panic("OOM");
        return @intCast(self.places.items.len - 1);
    }

    fn extendPlace(self: *Analyzer, base: u32, field: NodeIdx) u32 {
        const place = self.places.items[base];
        const path = self.allocator.alloc(NodeIdx, place.path.len + 1) catch @panic("OOM");
        defer self.allocator.free(path);
        @memcpy(path[0..place.path.len], place.path);
        path[place.path.len] = field;
        return self.internPlace(place.root, path);
    }

    fn structDeclForType(self: *const Analyzer, ty: TypeIdx) ?NodeIdx {
        var sem = self.type_pool.get(ty);
        if (sem == .pointer) sem = self.type_pool.get(sem.pointer.elem);
        return switch (sem) {
            .struct_type => |decl| decl,
            .applied_struct => |applied| applied.decl,
            else => null,
        };
    }

    fn fieldDecl(self: *const Analyzer, object: NodeIdx, name: StringRef) ?NodeIdx {
        const decl_idx = self.structDeclForType(self.nodeType(object)) orelse return null;
        const declaration = self.arena.get(decl_idx);
        if (declaration.* != .struct_decl) return null;
        for (declaration.struct_decl.fields.indices) |field_idx| {
            const field = self.arena.get(field_idx);
            if (field.* != .field) continue;
            if (std.mem.eql(u8, self.nameSlice(field.field.name), self.nameSlice(name))) return field_idx;
        }
        return null;
    }

    /// Return a stable identity for a local place. Moving an array element or
    /// through a dereference conservatively moves its base place; struct field
    /// paths retain enough precision for independent sibling fields.
    fn placeFor(self: *Analyzer, expr_idx: NodeIdx) ?u32 {
        const node = self.arena.get(expr_idx);
        return switch (node.*) {
            .identifier => |id| blk: {
                const binding = self.lookup(self.nameSlice(id)) orelse break :blk null;
                break :blk self.internPlace(binding.decl_node, &.{});
            },
            .field_access => |field| blk: {
                const base = self.placeFor(field.object) orelse break :blk null;
                const decl = self.fieldDecl(field.object, field.field) orelse break :blk null;
                break :blk self.extendPlace(base, decl);
            },
            .index_access => |index| if (self.arena.get(index.index).* == .range_expr)
                null
            else
                self.placeFor(index.object),
            .deref => |operand| self.placeFor(operand),
            .paren_expr => |inner| self.placeFor(inner),
            else => null,
        };
    }

    fn pathStartsWith(path: []const NodeIdx, prefix: []const NodeIdx) bool {
        return prefix.len <= path.len and std.mem.eql(NodeIdx, path[0..prefix.len], prefix);
    }

    fn reportUse(self: *Analyzer, use_site: NodeIdx, place_id: u32, move_site: NodeIdx, certainty: Certainty, partial: bool) void {
        const key = DiagnosticKey{ .use_site = use_site, .move_site = move_site, .partial = partial };
        const gop = self.reported.getOrPut(self.allocator, key) catch @panic("OOM");
        if (gop.found_existing) return;

        const place = self.places.items[place_id];
        const name = self.storageName(place.root);
        if (partial) {
            if (certainty == .moved) {
                self.errorAt(use_site, "use of partially moved value '{s}'", .{name});
            } else {
                self.errorAt(use_site, "use of possibly partially moved value '{s}'; not every path leaves it whole", .{name});
            }
        } else {
            if (certainty == .moved) {
                self.errorAt(use_site, "use of moved value '{s}'", .{name});
            } else {
                self.errorAt(use_site, "use of possibly moved value '{s}'; not every path leaves it available", .{name});
            }
        }
        self.noteAt(move_site, "'{s}' was moved here", .{name});
    }

    /// Check both a previously moved place and a whole aggregate containing a
    /// moved-out field. Sibling field projections remain usable.
    fn readPlace(self: *Analyzer, use_site: NodeIdx, place_id: u32) bool {
        const place = self.places.items[place_id];
        var direct: ?FoundMove = null;
        var partial: ?FoundMove = null;
        var states = self.states.iterator();
        while (states.next()) |entry| {
            const other_id = entry.key_ptr.*;
            const other = self.places.items[other_id];
            if (other.root != place.root) continue;
            const candidate = FoundMove{ .id = other_id, .info = entry.value_ptr.* };
            if (pathStartsWith(place.path, other.path)) {
                if (direct == null or other.path.len > self.places.items[direct.?.id].path.len or
                    (other.path.len == self.places.items[direct.?.id].path.len and other_id < direct.?.id))
                {
                    direct = candidate;
                }
            } else if (pathStartsWith(other.path, place.path)) {
                if (partial == null or other.path.len < self.places.items[partial.?.id].path.len or
                    (other.path.len == self.places.items[partial.?.id].path.len and other_id < partial.?.id))
                {
                    partial = candidate;
                }
            }
        }

        if (direct) |found| {
            self.reportUse(use_site, place_id, found.info.site, found.info.certainty, false);
            return false;
        }
        if (partial) |found| {
            self.reportUse(use_site, place_id, found.info.site, found.info.certainty, true);
            return false;
        }
        return true;
    }

    fn markMoved(self: *Analyzer, place_id: u32, site: NodeIdx) void {
        self.states.put(self.allocator, place_id, .{ .site = site, .certainty = .moved }) catch @panic("OOM");
    }

    /// A fresh assignment restores the destination and every projection within
    /// it. Restoring one field does not implicitly restore any moved ancestor.
    fn markAssigned(self: *Analyzer, place_id: u32) void {
        const destination = self.places.items[place_id];
        var removed: std.ArrayListUnmanaged(u32) = .empty;
        defer removed.deinit(self.allocator);
        var states = self.states.iterator();
        while (states.next()) |entry| {
            const other_id = entry.key_ptr.*;
            const other = self.places.items[other_id];
            if (other.root == destination.root and pathStartsWith(other.path, destination.path)) {
                removed.append(self.allocator, other_id) catch @panic("OOM");
            }
        }
        for (removed.items) |other_id| _ = self.states.remove(other_id);
    }

    fn checkProjectionIndices(self: *Analyzer, expr_idx: NodeIdx) void {
        const node = self.arena.get(expr_idx);
        switch (node.*) {
            .field_access => |field| self.checkProjectionIndices(field.object),
            .index_access => |index| {
                self.checkProjectionIndices(index.object);
                self.checkExpr(index.index);
            },
            .deref => |operand| self.checkProjectionIndices(operand),
            .paren_expr => |inner| self.checkProjectionIndices(inner),
            else => {},
        }
    }

    fn cloneStates(self: *const Analyzer) StateMap {
        return self.states.clone(self.allocator) catch @panic("OOM");
    }

    fn captureFlow(self: *const Analyzer) Flow {
        return .{ .states = self.cloneStates(), .reachable = self.reachable };
    }

    fn takeFlow(self: *Analyzer) Flow {
        const flow = Flow{ .states = self.states, .reachable = self.reachable };
        self.states = .empty;
        return flow;
    }

    fn restoreFlow(self: *Analyzer, flow: *Flow) void {
        self.states.deinit(self.allocator);
        self.states = flow.states;
        flow.states = .empty;
        self.reachable = flow.reachable;
    }

    fn restoreClone(self: *Analyzer, flow: Flow) void {
        self.states.deinit(self.allocator);
        self.states = flow.states.clone(self.allocator) catch @panic("OOM");
        self.reachable = flow.reachable;
    }

    fn mergeInfo(a: MoveInfo, b: MoveInfo) MoveInfo {
        if (a.site == b.site and a.certainty == b.certainty) return a;
        // Different move sites are still definite when both paths moved the
        // place. A maybe-moved incoming state always stays conservative.
        return .{
            .site = NodeIdx.fromInt(@min(a.site.toInt(), b.site.toInt())),
            .certainty = if (a.certainty == .moved and b.certainty == .moved) .moved else .maybe_moved,
        };
    }

    fn mergeInto(self: *Analyzer, destination: *Flow, source: *Flow) void {
        if (!source.reachable) return;
        if (!destination.reachable) {
            destination.states.deinit(self.allocator);
            destination.states = source.states;
            source.states = .empty;
            destination.reachable = true;
            return;
        }

        var destination_it = destination.states.iterator();
        while (destination_it.next()) |entry| {
            if (source.states.get(entry.key_ptr.*)) |incoming| {
                entry.value_ptr.* = mergeInfo(entry.value_ptr.*, incoming);
            } else {
                entry.value_ptr.certainty = .maybe_moved;
            }
        }
        var source_it = source.states.iterator();
        while (source_it.next()) |entry| {
            if (destination.states.getPtr(entry.key_ptr.*)) |current| {
                current.* = mergeInfo(current.*, entry.value_ptr.*);
            } else {
                var incoming = entry.value_ptr.*;
                incoming.certainty = .maybe_moved;
                destination.states.put(self.allocator, entry.key_ptr.*, incoming) catch @panic("OOM");
            }
        }
    }

    fn mergeCopyInto(self: *Analyzer, destination: *Flow, source: Flow) void {
        var copy = Flow{
            .states = source.states.clone(self.allocator) catch @panic("OOM"),
            .reachable = source.reachable,
        };
        defer copy.deinit(self.allocator);
        self.mergeInto(destination, &copy);
    }

    fn checkBoundary(self: *Analyzer, params: NodeList, body: NodeIdx) void {
        var saved = self.takeFlow();
        self.states = saved.states.clone(self.allocator) catch @panic("OOM");
        self.reachable = saved.reachable;
        defer {
            self.states.deinit(self.allocator);
            self.states = saved.states;
            self.reachable = saved.reachable;
        }

        self.pushScope();
        defer self.popScope();
        for (params.indices) |param_idx| {
            const param = self.arena.get(param_idx).param;
            self.declare(param.name, param_idx);
        }
        if (body != .none) self.checkExpr(body);
    }

    fn checkBlock(self: *Analyzer, block: ast.Node) void {
        self.pushScope();
        defer self.popScope();
        for (block.block.stmts.indices) |stmt| {
            if (!self.reachable) break;
            self.checkStmt(stmt);
        }
    }

    fn checkStmt(self: *Analyzer, stmt_idx: NodeIdx) void {
        if (!self.reachable) return;
        const stmt = self.arena.get(stmt_idx);
        switch (stmt.*) {
            .block => self.checkBlock(stmt.*),
            .let_stmt => |l| {
                if (l.init_expr) |init| self.checkExpr(init);
                self.declare(l.name, stmt_idx);
            },
            .return_stmt => |r| {
                if (r.value) |value| self.checkExpr(value);
                self.reachable = false;
            },
            .break_stmt => |control| self.checkLoopControl(control, true),
            .continue_stmt => |control| self.checkLoopControl(control, false),
            .unreachable_stmt => self.reachable = false,
            .expr_stmt => |e| self.checkExpr(e.expr),
            .defer_stmt => |d| {
                const scope = &self.scopes.items[self.scopes.items.len - 1];
                scope.defers.append(self.allocator, d.expr) catch @panic("OOM");
            },
            .if_expr => self.checkIf(stmt_idx),
            .while_expr => self.checkWhile(stmt_idx),
            .for_range, .for_each => self.checkFor(stmt_idx),
            .match_expr => self.checkMatch(stmt_idx),
            // Function declarations are checked independently by the semantic
            // pipeline. Closures, in contrast, are boundaries within this walk.
            .fn_decl, .test_decl => {},
            else => self.checkExpr(stmt_idx),
        }
    }

    fn checkExpr(self: *Analyzer, expr_idx: NodeIdx) void {
        if (!self.reachable) return;
        const expr = self.arena.get(expr_idx);
        switch (expr.*) {
            .int_literal,
            .float_literal,
            .string_literal,
            .char_literal,
            .bool_literal,
            .null_literal,
            .fn_ref,
            .fn_type,
            .array_type,
            .generic_app,
            => {},
            .identifier => {
                if (self.placeFor(expr_idx)) |place| _ = self.readPlace(expr_idx, place);
            },
            .binary_op => |b| self.checkBinary(b.op, b.left, b.right),
            .unary_op => |u| self.checkExpr(u.operand),
            .deref,
            .field_access,
            => {
                if (self.placeFor(expr_idx)) |place| {
                    _ = self.readPlace(expr_idx, place);
                } else switch (expr.*) {
                    .deref => |operand| self.checkExpr(operand),
                    .field_access => |field| self.checkExpr(field.object),
                    else => unreachable,
                }
            },
            .index_access => |index| {
                if (self.placeFor(expr_idx)) |place| {
                    _ = self.readPlace(expr_idx, place);
                } else {
                    self.checkExpr(index.object);
                }
                self.checkExpr(index.index);
            },
            .paren_expr,
            .try_propagate,
            => |inner| self.checkExpr(inner),
            .comptime_expr => |inner| self.checkComptimeExpr(inner),
            .move_expr => |inner| {
                if (self.placeFor(inner)) |place| {
                    self.checkProjectionIndices(inner);
                    const available = self.readPlace(inner, place);
                    if (available and !self.isCopyType(self.nodeType(expr_idx))) {
                        self.markMoved(place, expr_idx);
                    }
                } else {
                    self.checkExpr(inner);
                }
            },
            .cast_expr => |c| self.checkExpr(c.operand),
            .call => |c| {
                self.checkExpr(c.func);
                for (c.args.indices) |arg| self.checkExpr(arg);
            },
            .array_literal => |elements| {
                for (elements.indices) |element| self.checkExpr(element);
            },
            .struct_init => |s| {
                for (s.fields.indices) |field_idx| {
                    self.checkExpr(self.arena.get(field_idx).struct_init_field.value);
                }
            },
            .range_expr => |r| {
                if (r.start != .none) self.checkExpr(r.start);
                if (r.end != .none) self.checkExpr(r.end);
            },
            .closure => |c| self.checkBoundary(c.params, c.body),
            .comptime_block,
            .unsafe_block,
            => |inner| self.checkStmt(inner),
            .comptime_call => |c| {
                for (c.args.indices) |arg| self.checkExpr(arg);
            },
            .pipeline => |p| {
                self.checkExpr(p.lhs);
                self.checkExpr(p.rhs);
            },
            .region_expr => |r| self.checkStmt(r.body),
            .block,
            .if_expr,
            .while_expr,
            .for_range,
            .for_each,
            .match_expr,
            .let_stmt,
            .return_stmt,
            .break_stmt,
            .continue_stmt,
            .unreachable_stmt,
            .expr_stmt,
            .defer_stmt,
            .fn_decl,
            .test_decl,
            => self.checkStmt(expr_idx),
            .param,
            .field,
            .enum_variant,
            .match_arm,
            .struct_init_field,
            .module,
            .struct_decl,
            .enum_decl,
            .import_decl,
            => {},
        }
    }

    fn isRestorableTarget(self: *Analyzer, target: NodeIdx) bool {
        const node = self.arena.get(target);
        return switch (node.*) {
            .identifier => self.placeFor(target) != null,
            .field_access => |field| self.type_pool.get(self.nodeType(field.object)) != .pointer and
                self.isRestorableTarget(field.object),
            .paren_expr => |inner| self.isRestorableTarget(inner),
            else => false,
        };
    }

    fn checkComptimeExpr(self: *Analyzer, inner: NodeIdx) void {
        const node = self.arena.get(inner);
        if (node.* != .if_expr) {
            self.checkExpr(inner);
            return;
        }
        const taken = self.comptime_branches.get(inner) orelse {
            self.checkExpr(inner);
            return;
        };
        const i = node.if_expr;
        self.checkExpr(i.cond);
        if (!self.reachable) return;
        const branch = if (taken) i.then_body else (i.else_body orelse return);
        self.checkStmt(branch);
    }

    fn checkBinary(self: *Analyzer, op: ast.BinaryOp, left: NodeIdx, right: NodeIdx) void {
        if (op == .assign) {
            if (self.isRestorableTarget(left)) {
                // A direct binding or owned struct field is being restored,
                // not read. Evaluated target components still run.
                self.checkProjectionIndices(left);
                self.checkExpr(right);
                if (self.placeFor(left)) |place| self.markAssigned(place);
            } else {
                // Writes through references and into arrays/slices read their
                // base. They cannot restore a moved base place wholesale.
                self.checkExpr(left);
                self.checkExpr(right);
            }
            return;
        }
        if (op == .add_assign or op == .sub_assign or op == .mul_assign or op == .div_assign) {
            self.checkExpr(left);
            self.checkExpr(right);
            return;
        }
        if (op == .and_op or op == .or_op) {
            self.checkExpr(left);
            if (!self.reachable) return;
            var short_circuit = self.captureFlow();
            defer short_circuit.deinit(self.allocator);
            self.checkExpr(right);
            var evaluated_right = self.takeFlow();
            defer evaluated_right.deinit(self.allocator);

            var merged = Flow{};
            self.mergeInto(&merged, &short_circuit);
            self.mergeInto(&merged, &evaluated_right);
            self.restoreFlow(&merged);
            return;
        }
        self.checkExpr(left);
        self.checkExpr(right);
    }

    fn checkIf(self: *Analyzer, if_idx: NodeIdx) void {
        const i = self.arena.get(if_idx).if_expr;
        self.checkExpr(i.cond);
        if (!self.reachable) return;

        var entry = self.captureFlow();
        defer entry.deinit(self.allocator);

        self.checkStmt(i.then_body);
        var then_flow = self.takeFlow();
        defer then_flow.deinit(self.allocator);

        self.restoreClone(entry);
        if (i.else_body) |else_body| self.checkExpr(else_body);
        var else_flow = self.takeFlow();
        defer else_flow.deinit(self.allocator);

        var merged = Flow{};
        self.mergeInto(&merged, &then_flow);
        self.mergeInto(&merged, &else_flow);
        self.restoreFlow(&merged);
    }

    fn checkLoopControl(self: *Analyzer, control: ast.LoopControlStmt, is_break: bool) void {
        var selected: ?usize = null;
        if (control.label) |label| {
            var i = self.loops.items.len;
            while (i > 0) {
                i -= 1;
                const loop_label = self.loops.items[i].label orelse continue;
                if (std.mem.eql(u8, self.nameSlice(label), self.nameSlice(loop_label))) {
                    selected = i;
                    break;
                }
            }
        } else if (self.loops.items.len > 0) {
            selected = self.loops.items.len - 1;
        }

        if (selected) |i| {
            const flow = self.captureFlow();
            if (is_break) {
                self.loops.items[i].breaks.append(self.allocator, flow) catch @panic("OOM");
            } else {
                self.loops.items[i].continues.append(self.allocator, flow) catch @panic("OOM");
            }
        }
        self.reachable = false;
    }

    fn pushLoop(self: *Analyzer, label: ?StringRef) void {
        self.loops.append(self.allocator, .{ .label = label }) catch @panic("OOM");
    }

    fn popLoop(self: *Analyzer) LoopContext {
        return self.loops.pop() orelse unreachable;
    }

    fn checkWhile(self: *Analyzer, loop_idx: NodeIdx) void {
        const w = self.arena.get(loop_idx).while_expr;
        self.checkExpr(w.cond);
        if (!self.reachable) return;

        var entry = self.captureFlow();
        defer entry.deinit(self.allocator);
        self.pushLoop(w.label);

        self.checkStmt(w.body);
        var first_body = self.takeFlow();
        defer first_body.deinit(self.allocator);

        // Feed fallthrough and continue states into a second body walk. This
        // catches a value consumed by an earlier iteration before a later use.
        var next_iteration = Flow{};
        self.mergeCopyInto(&next_iteration, entry);
        self.mergeCopyInto(&next_iteration, first_body);
        for (self.loops.items[self.loops.items.len - 1].continues.items) |flow| {
            self.mergeCopyInto(&next_iteration, flow);
        }
        self.restoreClone(next_iteration);
        next_iteration.deinit(self.allocator);
        self.checkExpr(w.cond);
        self.checkStmt(w.body);
        var last_body = self.takeFlow();
        defer last_body.deinit(self.allocator);

        var loop = self.popLoop();
        defer loop.deinit(self.allocator);
        var after = Flow{};
        self.mergeCopyInto(&after, entry); // The body may execute zero times.
        self.mergeCopyInto(&after, last_body);
        for (loop.breaks.items) |flow| self.mergeCopyInto(&after, flow);
        for (loop.continues.items) |flow| self.mergeCopyInto(&after, flow);
        self.restoreFlow(&after);
    }

    fn checkForBody(self: *Analyzer, loop_idx: NodeIdx) void {
        const loop = self.arena.get(loop_idx);
        self.pushScope();
        defer self.popScope();
        switch (loop.*) {
            .for_range => |f| self.declare(f.var_name, loop_idx),
            .for_each => |f| self.declare(f.var_name, loop_idx),
            else => unreachable,
        }
        const body = switch (loop.*) {
            .for_range => |f| f.body,
            .for_each => |f| f.body,
            else => unreachable,
        };
        self.checkStmt(body);
    }

    fn checkFor(self: *Analyzer, loop_idx: NodeIdx) void {
        const loop = self.arena.get(loop_idx);
        switch (loop.*) {
            .for_range => |f| {
                self.checkExpr(f.start);
                self.checkExpr(f.end);
            },
            .for_each => |f| self.checkExpr(f.iterable),
            else => unreachable,
        }
        if (!self.reachable) return;

        var entry = self.captureFlow();
        defer entry.deinit(self.allocator);
        const label = switch (loop.*) {
            .for_range => |f| f.label,
            .for_each => |f| f.label,
            else => unreachable,
        };
        self.pushLoop(label);

        self.checkForBody(loop_idx);
        var first_body = self.takeFlow();
        defer first_body.deinit(self.allocator);
        var next_iteration = Flow{};
        self.mergeCopyInto(&next_iteration, entry);
        self.mergeCopyInto(&next_iteration, first_body);
        for (self.loops.items[self.loops.items.len - 1].continues.items) |flow| {
            self.mergeCopyInto(&next_iteration, flow);
        }
        self.restoreClone(next_iteration);
        next_iteration.deinit(self.allocator);
        self.checkForBody(loop_idx);
        var last_body = self.takeFlow();
        defer last_body.deinit(self.allocator);

        var loop_context = self.popLoop();
        defer loop_context.deinit(self.allocator);
        var after = Flow{};
        self.mergeCopyInto(&after, entry);
        self.mergeCopyInto(&after, last_body);
        for (loop_context.breaks.items) |flow| self.mergeCopyInto(&after, flow);
        for (loop_context.continues.items) |flow| self.mergeCopyInto(&after, flow);
        self.restoreFlow(&after);
    }

    fn checkMatch(self: *Analyzer, match_idx: NodeIdx) void {
        const m = self.arena.get(match_idx).match_expr;
        self.checkExpr(m.scrutinee);
        if (!self.reachable) return;

        const exhaustive = self.matchIsExhaustive(m.arms);
        var entry = self.captureFlow();
        defer entry.deinit(self.allocator);
        var merged = Flow{};

        for (m.arms.indices) |arm_idx| {
            self.restoreClone(entry);
            const arm = self.arena.get(arm_idx).match_arm;
            self.pushScope();
            self.declareMatchBindings(arm.pattern);
            if (arm.guard) |guard| self.checkExpr(guard);
            self.checkExpr(arm.body);
            self.popScope();

            var arm_flow = self.takeFlow();
            self.mergeInto(&merged, &arm_flow);
            arm_flow.deinit(self.allocator);
        }

        if (!exhaustive) self.mergeCopyInto(&merged, entry);
        self.restoreFlow(&merged);
    }

    fn matchPatternVariant(self: *const Analyzer, pattern_idx: NodeIdx) ?ast.EnumVariantInfo {
        const pattern = self.arena.get(pattern_idx);
        const name = switch (pattern.*) {
            .identifier => |id| self.nameSlice(id),
            .call => |c| blk: {
                const callee = self.arena.get(c.func);
                if (callee.* != .identifier) return null;
                break :blk self.nameSlice(callee.identifier);
            },
            .paren_expr => |inner| return self.matchPatternVariant(inner),
            else => return null,
        };
        return ast.findEnumVariant(self.arena, self.source, self.module_node, name);
    }

    fn isWildcardPattern(self: *const Analyzer, pattern_idx: NodeIdx) bool {
        const pattern = self.arena.get(pattern_idx);
        return switch (pattern.*) {
            .identifier => |id| std.mem.eql(u8, self.nameSlice(id), "_"),
            .paren_expr => |inner| self.isWildcardPattern(inner),
            else => false,
        };
    }

    fn declareMatchBindings(self: *Analyzer, pattern_idx: NodeIdx) void {
        const info = self.matchPatternVariant(pattern_idx) orelse return;
        const pattern = self.arena.get(pattern_idx);
        if (pattern.* != .call) return;
        const variant = self.arena.get(info.variant_node).enum_variant;
        for (pattern.call.args.indices, 0..) |arg_idx, i| {
            if (i >= variant.fields.indices.len) break;
            const arg = self.arena.get(arg_idx);
            if (arg.* == .identifier) self.declare(arg.identifier, arg_idx);
        }
    }

    fn matchIsExhaustive(self: *Analyzer, arms: NodeList) bool {
        var enum_decl: ?NodeIdx = null;
        var seen: std.AutoHashMapUnmanaged(NodeIdx, void) = .empty;
        defer seen.deinit(self.allocator);

        for (arms.indices) |arm_idx| {
            const arm = self.arena.get(arm_idx).match_arm;
            if (arm.guard != null) continue;
            if (self.isWildcardPattern(arm.pattern)) return true;
            const info = self.matchPatternVariant(arm.pattern) orelse continue;
            if (enum_decl) |selected| {
                if (selected != info.enum_decl) return false;
            } else {
                enum_decl = info.enum_decl;
            }
            seen.put(self.allocator, info.variant_node, {}) catch @panic("OOM");
        }

        const selected = enum_decl orelse return false;
        const declaration = self.arena.get(selected).enum_decl;
        for (declaration.variants.indices) |variant| {
            if (!seen.contains(variant)) return false;
        }
        return true;
    }
};
