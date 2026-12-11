const std = @import("std");
const ast = @import("../parser/ast.zig");
const diag = @import("../diagnostics.zig");
const prelude = @import("../prelude.zig");
const types_mod = @import("types.zig");
const scope_mod = @import("scope.zig");
const generics_mod = @import("generics.zig");
const definite_init = @import("definite_init.zig");
const move_check = @import("move_check.zig");

const Allocator = std.mem.Allocator;
const AstArena = ast.AstArena;
const Node = ast.Node;
const NodeIdx = ast.NodeIdx;
const NodeList = ast.NodeList;
const StringRef = ast.StringRef;
const BinaryOp = ast.BinaryOp;
const TypePool = types_mod.TypePool;
const TypeIdx = types_mod.TypeIdx;
const SemType = types_mod.SemType;
const FloatKind = types_mod.FloatKind;
const GenericInfo = generics_mod.GenericInfo;
const GenericInstance = generics_mod.GenericInstance;
const ComptimeValue = generics_mod.ComptimeValue;

/// What an inferred type placeholder stands for, for diagnostics.
const PendingKind = enum { param, closure_ret };

/// The conversion selected for an `as` expression. Pointer conversions and
/// bitcasts are distinct because they are the unsafe-only part of the matrix.
pub const CastKind = enum {
    identity,
    numeric,
    enum_tag,
    ptr_to_int,
    int_to_ptr,
    bitcast,
    invalid,
};

/// An unresolved type (R11b, "unification only"). A closure parameter or a
/// closure's inferred return type registers a per-binder `placeholder`
/// `TypeIdx`; `resolved` fills in the first time a concrete type is unified
/// against it.
const PendingType = struct {
    placeholder: TypeIdx,
    name: StringRef,
    kind: PendingKind,
    resolved: ?TypeIdx = null,
};

/// The resolved types of an operand pair after inference has been propagated
/// between them (a pending placeholder adopts its concrete sibling).
const UnifiedPair = struct {
    left: TypeIdx,
    right: TypeIdx,
};

/// A comptime value and the type it denotes (docs/semantics.md §7.5, R23a).
///
/// The value is what the comptime expression evaluated to; the type is what
/// the expression is typed as, so the lowerer knows what to emit for it.
const ComptimeBinding = struct {
    value: ComptimeValue,
    ty: TypeIdx,
};

const comptime_step_limit: u32 = 100_000;
const comptime_fn_depth_limit: u32 = 256;

/// A lexical environment used only while interpreting a comptime block.
/// Values are owned by the shared comptime arena, so a block's result remains
/// valid after this stack-allocated scope has been restored.
const ComptimeEnv = struct {
    parent: ?*ComptimeEnv,
    bindings: std.StringHashMapUnmanaged(ComptimeValue) = .empty,

    fn lookupPtr(self: *ComptimeEnv, name: []const u8) ?*ComptimeValue {
        if (self.bindings.getPtr(name)) |value| return value;
        const parent = self.parent orelse return null;
        return parent.lookupPtr(name);
    }
};

const ComptimeControl = enum { normal, break_loop, continue_loop, return_function };
const DeclCheckState = enum { checking, checked };

/// Local or region storage whose address is carried by a reference or an
/// aggregate. `depth` is the lexical block depth of that storage, not of the
/// use site. Region origins use the region expression as their storage node.
const BorrowOrigin = struct {
    storage: NodeIdx,
    depth: u32,
    kind: enum { local, region } = .local,
};

const RegionScope = struct {
    node: NodeIdx,
    depth: u32,
};

const BorrowKind = enum {
    shared,
    exclusive,

    fn name(self: BorrowKind) []const u8 {
        return if (self == .shared) "shared" else "exclusive";
    }
};

/// The root binding addressed by a borrow. Field and index projections share
/// their root conservatively. A nonzero `indirect` identifies a pointee in a
/// caller-owned reference chain whose ultimate local storage is unknown.
const BorrowPlace = struct {
    storage: NodeIdx,
    indirect: u32 = 0,
};

const Borrow = struct {
    place: BorrowPlace,
    kind: BorrowKind,
    site: NodeIdx,
    scope: u32,
};

const BorrowConflict = struct {
    site: NodeIdx,
    previous: NodeIdx,
};

/// Walking state for closure capture-set inference (R7): the captures found so
/// far (in source order of first appearance), the set of binders already
/// captured (dedup), and the names bound inside the closure, one set per lexical
/// level so an inner shadowing `let` never reads as a capture of an outer name.
const CaptureSet = struct {
    captured: std.ArrayListUnmanaged(NodeIdx) = .empty,
    seen: std.AutoHashMapUnmanaged(NodeIdx, void) = .empty,
    levels: std.ArrayListUnmanaged(std.StringHashMapUnmanaged(void)) = .empty,

    fn deinit(self: *CaptureSet, allocator: Allocator) void {
        self.captured.deinit(allocator);
        self.seen.deinit(allocator);
        for (self.levels.items) |*level| level.deinit(allocator);
        self.levels.deinit(allocator);
    }

    fn pushLevel(self: *CaptureSet, allocator: Allocator) void {
        self.levels.append(allocator, .empty) catch @panic("OOM");
    }

    fn popLevel(self: *CaptureSet, allocator: Allocator) void {
        const last = self.levels.items.len - 1;
        self.levels.items[last].deinit(allocator);
        self.levels.items.len = last;
    }

    fn bind(self: *CaptureSet, allocator: Allocator, name: []const u8) void {
        self.levels.items[self.levels.items.len - 1].put(allocator, name, {}) catch @panic("OOM");
    }

    fn isBound(self: *CaptureSet, name: []const u8) bool {
        var i = self.levels.items.len;
        while (i > 0) {
            i -= 1;
            if (self.levels.items[i].contains(name)) return true;
        }
        return false;
    }
};

/// The source and root scope in which a module's declarations are typed.
pub const ModuleContext = struct {
    source: []const u8,
    source_id: ast.SourceId,
    scope: u32,
    node: NodeIdx,
};

const BuiltinTypes = struct {
    void_ty: TypeIdx,
    bool_ty: TypeIdx,
    i8_ty: TypeIdx,
    i16_ty: TypeIdx,
    i32_ty: TypeIdx,
    i64_ty: TypeIdx,
    u8_ty: TypeIdx,
    u16_ty: TypeIdx,
    u32_ty: TypeIdx,
    u64_ty: TypeIdx,
    usize_ty: TypeIdx,
    isize_ty: TypeIdx,
    f32_ty: TypeIdx,
    f64_ty: TypeIdx,
    string_ty: TypeIdx,
    type_value_ty: TypeIdx,
};

/// Semantic state shared by every checker in a module graph. Declaration nodes
/// are globally unique in the shared AST arena, so node types, type
/// applications, and generic instances can all use the same caches.
pub const SharedState = struct {
    allocator: Allocator,
    /// Owns aggregate comptime results and their lexical binding storage.
    comptime_arena: std.heap.ArenaAllocator,
    builtins: ?BuiltinTypes = null,
    modules: std.AutoHashMapUnmanaged(ast.SourceId, ModuleContext) = .empty,
    node_types: std.ArrayListUnmanaged(TypeIdx) = .empty,
    instantiations: std.AutoHashMapUnmanaged(u64, TypeIdx) = .empty,
    generic_info: std.AutoHashMapUnmanaged(NodeIdx, GenericInfo) = .empty,
    fn_instances: std.AutoHashMapUnmanaged(u64, *GenericInstance) = .empty,
    instance_list: std.ArrayListUnmanaged(*GenericInstance) = .empty,
    instance_by_callee: std.AutoHashMapUnmanaged(NodeIdx, *GenericInstance) = .empty,
    comptime_values: std.AutoHashMapUnmanaged(NodeIdx, ComptimeBinding) = .empty,
    comptime_branches: std.AutoHashMapUnmanaged(NodeIdx, bool) = .empty,
    global_check_states: std.AutoHashMapUnmanaged(NodeIdx, DeclCheckState) = .empty,
    fn_check_states: std.AutoHashMapUnmanaged(NodeIdx, DeclCheckState) = .empty,
    /// Closure/fn-reference literals whose records must be allocated outside
    /// every region they escape. Shared so generic and foreign checkers publish
    /// the placement decision to the lowerer.
    region_escaping_fn_values: std.AutoHashMapUnmanaged(NodeIdx, void) = .empty,

    pub fn init(allocator: Allocator) SharedState {
        return .{
            .allocator = allocator,
            .comptime_arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *SharedState) void {
        self.comptime_arena.deinit();
        self.modules.deinit(self.allocator);
        self.node_types.deinit(self.allocator);
        self.instantiations.deinit(self.allocator);
        for (self.instance_list.items) |inst| {
            self.allocator.free(inst.args);
            self.allocator.free(inst.mangled);
            self.allocator.destroy(inst);
        }
        self.instance_list.deinit(self.allocator);
        self.fn_instances.deinit(self.allocator);
        self.instance_by_callee.deinit(self.allocator);
        self.comptime_values.deinit(self.allocator);
        self.comptime_branches.deinit(self.allocator);
        self.global_check_states.deinit(self.allocator);
        self.fn_check_states.deinit(self.allocator);
        self.region_escaping_fn_values.deinit(self.allocator);
        var info_it = self.generic_info.iterator();
        while (info_it.next()) |entry| {
            const info = entry.value_ptr.*;
            self.allocator.free(info.param_names);
            self.allocator.free(info.param_nodes);
            self.allocator.free(info.template_params);
        }
        self.generic_info.deinit(self.allocator);
    }

    pub fn registerModule(self: *SharedState, context: ModuleContext) void {
        self.modules.put(self.allocator, context.source_id, context) catch @panic("OOM");
    }

    fn contextForDecl(self: *const SharedState, decl_idx: NodeIdx, arena: *const AstArena) ?ModuleContext {
        const decl = arena.get(decl_idx);
        const ref: StringRef = switch (decl.*) {
            .fn_decl => |f| f.name,
            .struct_decl => |s| s.name,
            .enum_decl => |e| e.name,
            .let_stmt => |l| l.name,
            .field => |f| f.name,
            .param => |p| p.name,
            else => return null,
        };
        return self.modules.get(ref.source_id);
    }
};

pub const TypeChecker = struct {
    allocator: Allocator,
    arena: *AstArena,
    source: []const u8,
    type_pool: *TypePool,
    diagnostics: *diag.Diagnostics,
    module_node: NodeIdx,
    module_scopes: ?*const scope_mod.ScopeStack = null,

    state: *SharedState,
    owns_state: bool,
    scopes: scope_mod.ScopeStack,

    fn_ret_type: TypeIdx,
    in_function: bool,
    /// Labels of loops enclosing the statement being checked, innermost last.
    loop_labels: std.ArrayListUnmanaged(?StringRef) = .empty,
    /// First active loop-label entry for the current function or closure.
    loop_label_base: usize = 0,
    /// Whether the expression being typed sits inside a `comptime` context,
    /// where `?` has no success/error split to branch on (R29c).
    in_comptime: bool,
    /// Type checking and execution are separate: builtin calls in a block are
    /// typed first, then evaluated with this environment after local types are
    /// known. Runtime locals deliberately never enter this environment.
    comptime_block_depth: u32 = 0,
    comptime_env: ?*ComptimeEnv = null,
    comptime_eval_depth: u32 = 0,
    comptime_fn_depth: u32 = 0,
    comptime_steps: u32 = 0,
    comptime_limit_reported: bool = false,
    /// Distinguishes `&T` in type position from address-of in value position.
    in_type_ref: bool = false,
    /// Number of `unsafe` blocks enclosing the expression being typed (R50).
    /// Computed/raw-pointer dereferences, pointer-width integer conversions,
    /// and bitcasts are rejected unless this is nonzero.
    unsafe_depth: u32 = 0,

    /// Lexical depth of every local or parameter's own storage.
    storage_depths: std.AutoHashMapUnmanaged(NodeIdx, u32) = .empty,
    /// Local-storage addresses carried by each binding's current value.
    /// Entries are deliberately flow-insensitive and retain the deepest origin.
    binding_origins: std.AutoHashMapUnmanaged(NodeIdx, BorrowOrigin) = .empty,
    /// Origins computed while an expression's lexical scope was still active.
    expression_origins: std.AutoHashMapUnmanaged(NodeIdx, BorrowOrigin) = .empty,
    /// Lexically enclosing regions, innermost last. A closure body starts with
    /// an empty stack because its dynamic allocation scope is its call site.
    active_regions: std.ArrayListUnmanaged(RegionScope) = .empty,
    /// Local bindings whose values are derived from pointer arithmetic. Entries
    /// are flow-insensitive so reassignment cannot launder a computed pointer.
    computed_pointer_bindings: std.AutoHashMapUnmanaged(NodeIdx, void) = .empty,
    /// Address-of borrows that remain live in their lexical scopes.
    active_borrows: std.ArrayListUnmanaged(Borrow) = .empty,
    /// Conflict pairs already diagnosed, including pairs found at call sites.
    borrow_conflicts: std.AutoHashMapUnmanaged(BorrowConflict, void) = .empty,

    type_name_buf: [2][16]u8,
    type_name_toggle: u1 = 0,
    /// Scratch buffer for rendering a comptime expression into a diagnostic.
    constraint_buf: [256]u8 = undefined,

    /// Inference state for closures typed without annotations (R11b). Keyed by
    /// the binder: a closure parameter node, or the closure node itself for its
    /// inferred return type.
    pending: std.AutoHashMapUnmanaged(NodeIdx, PendingType),
    /// Reverse index: a placeholder `TypeIdx` -> the binder node behind it.
    pending_by_type: std.AutoHashMapUnmanaged(TypeIdx, NodeIdx),

    /// Set when a comptime constraint fails. The instance being checked stops
    /// type-checking at that point (R23b).
    constraint_failed: bool = false,

    void_ty: TypeIdx,
    bool_ty: TypeIdx,
    i8_ty: TypeIdx,
    i16_ty: TypeIdx,
    i32_ty: TypeIdx,
    i64_ty: TypeIdx,
    u8_ty: TypeIdx,
    u16_ty: TypeIdx,
    u32_ty: TypeIdx,
    u64_ty: TypeIdx,
    /// Pointer-width aliases. All currently supported targets are x86-64.
    usize_ty: TypeIdx,
    isize_ty: TypeIdx,
    f32_ty: TypeIdx,
    f64_ty: TypeIdx,
    string_ty: TypeIdx,
    /// The type of a type value (`@typeOf(x)`).
    type_value_ty: TypeIdx,

    pub fn init(
        allocator: Allocator,
        arena: *AstArena,
        source: []const u8,
        type_pool: *TypePool,
        diagnostics: *diag.Diagnostics,
        resolver_scopes: *const scope_mod.ScopeStack,
        module_node: NodeIdx,
    ) TypeChecker {
        return initInternal(allocator, arena, source, type_pool, diagnostics, resolver_scopes, 0, module_node, resolver_scopes, null);
    }

    pub fn initInGraph(
        allocator: Allocator,
        arena: *AstArena,
        source: []const u8,
        type_pool: *TypePool,
        diagnostics: *diag.Diagnostics,
        resolver_scopes: *const scope_mod.ScopeStack,
        module_scope: u32,
        module_node: NodeIdx,
    ) TypeChecker {
        return initInternal(allocator, arena, source, type_pool, diagnostics, resolver_scopes, module_scope, module_node, resolver_scopes, null);
    }

    pub fn initInGraphShared(
        allocator: Allocator,
        arena: *AstArena,
        source: []const u8,
        type_pool: *TypePool,
        diagnostics: *diag.Diagnostics,
        resolver_scopes: *const scope_mod.ScopeStack,
        module_scope: u32,
        module_node: NodeIdx,
        source_id: ast.SourceId,
        shared_state: *SharedState,
    ) TypeChecker {
        shared_state.registerModule(.{
            .source = source,
            .source_id = source_id,
            .scope = module_scope,
            .node = module_node,
        });
        return initInternal(allocator, arena, source, type_pool, diagnostics, resolver_scopes, module_scope, module_node, resolver_scopes, shared_state);
    }

    fn initInternal(
        allocator: Allocator,
        arena: *AstArena,
        source: []const u8,
        type_pool: *TypePool,
        diagnostics: *diag.Diagnostics,
        resolver_scopes: *const scope_mod.ScopeStack,
        resolver_module_scope: u32,
        module_node: NodeIdx,
        module_scopes: ?*const scope_mod.ScopeStack,
        shared_state: ?*SharedState,
    ) TypeChecker {
        const state = shared_state orelse blk: {
            const owned = allocator.create(SharedState) catch @panic("OOM");
            owned.* = SharedState.init(allocator);
            owned.registerModule(.{
                .source = source,
                .source_id = 0,
                .scope = resolver_module_scope,
                .node = module_node,
            });
            break :blk owned;
        };
        const builtins = state.builtins orelse blk: {
            const u8_ty = type_pool.add(.{ .int = .{ .signed = false, .bits = 8 } }) catch @panic("OOM");
            const created = BuiltinTypes{
                .void_ty = type_pool.add(.void) catch @panic("OOM"),
                .bool_ty = type_pool.add(.bool_type) catch @panic("OOM"),
                .i8_ty = type_pool.add(.{ .int = .{ .signed = true, .bits = 8 } }) catch @panic("OOM"),
                .i16_ty = type_pool.add(.{ .int = .{ .signed = true, .bits = 16 } }) catch @panic("OOM"),
                .i32_ty = type_pool.add(.{ .int = .{ .signed = true, .bits = 32 } }) catch @panic("OOM"),
                .i64_ty = type_pool.add(.{ .int = .{ .signed = true, .bits = 64 } }) catch @panic("OOM"),
                .u8_ty = u8_ty,
                .u16_ty = type_pool.add(.{ .int = .{ .signed = false, .bits = 16 } }) catch @panic("OOM"),
                .u32_ty = type_pool.add(.{ .int = .{ .signed = false, .bits = 32 } }) catch @panic("OOM"),
                .u64_ty = type_pool.add(.{ .int = .{ .signed = false, .bits = 64 } }) catch @panic("OOM"),
                .usize_ty = type_pool.add(.{ .int = .{ .signed = false, .bits = 64 } }) catch @panic("OOM"),
                .isize_ty = type_pool.add(.{ .int = .{ .signed = true, .bits = 64 } }) catch @panic("OOM"),
                .f32_ty = type_pool.add(.{ .float = .f32 }) catch @panic("OOM"),
                .f64_ty = type_pool.add(.{ .float = .f64 }) catch @panic("OOM"),
                .string_ty = type_pool.add(.{ .slice = u8_ty }) catch @panic("OOM"),
                .type_value_ty = type_pool.add(.type_value) catch @panic("OOM"),
            };
            state.builtins = created;
            break :blk created;
        };
        const void_ty = builtins.void_ty;
        const bool_ty = builtins.bool_ty;
        const i8_ty = builtins.i8_ty;
        const i16_ty = builtins.i16_ty;
        const i32_ty = builtins.i32_ty;
        const i64_ty = builtins.i64_ty;
        const u8_ty = builtins.u8_ty;
        const u16_ty = builtins.u16_ty;
        const u32_ty = builtins.u32_ty;
        const u64_ty = builtins.u64_ty;
        const usize_ty = builtins.usize_ty;
        const isize_ty = builtins.isize_ty;
        const f32_ty = builtins.f32_ty;
        const f64_ty = builtins.f64_ty;
        const string_ty = builtins.string_ty;
        const type_value_ty = builtins.type_value_ty;
        if (state.node_types.items.len == 0) {
            state.node_types.append(allocator, void_ty) catch @panic("OOM");
        }

        var scopes = scope_mod.ScopeStack.init(allocator);
        const module_scope = scopes.pushScope(null) catch @panic("OOM");
        if (resolver_scopes.scopeCount() > 0) {
            var it = resolver_scopes.scopes.items[resolver_module_scope].symbols.iterator();
            while (it.next()) |entry| {
                scopes.insert(entry.key_ptr.*, entry.value_ptr.*) catch @panic("OOM");
            }
        }
        _ = module_scope;

        return .{
            .allocator = allocator,
            .arena = arena,
            .source = source,
            .type_pool = type_pool,
            .diagnostics = diagnostics,
            .state = state,
            .owns_state = shared_state == null,
            .scopes = scopes,
            .module_node = module_node,
            .module_scopes = module_scopes,
            .fn_ret_type = void_ty,
            .in_function = false,
            .in_comptime = false,
            .type_name_buf = undefined,
            .type_name_toggle = 0,
            .pending = .empty,
            .pending_by_type = .empty,
            .void_ty = void_ty,
            .bool_ty = bool_ty,
            .i8_ty = i8_ty,
            .i16_ty = i16_ty,
            .i32_ty = i32_ty,
            .i64_ty = i64_ty,
            .u8_ty = u8_ty,
            .u16_ty = u16_ty,
            .u32_ty = u32_ty,
            .u64_ty = u64_ty,
            .usize_ty = usize_ty,
            .isize_ty = isize_ty,
            .f32_ty = f32_ty,
            .f64_ty = f64_ty,
            .string_ty = string_ty,
            .type_value_ty = type_value_ty,
        };
    }

    fn builtinTypeName(self: *const TypeChecker, name: []const u8) ?TypeIdx {
        if (std.mem.eql(u8, name, "void")) return self.void_ty;
        if (std.mem.eql(u8, name, "bool")) return self.bool_ty;
        if (std.mem.eql(u8, name, "i8")) return self.i8_ty;
        if (std.mem.eql(u8, name, "i16")) return self.i16_ty;
        if (std.mem.eql(u8, name, "i32")) return self.i32_ty;
        if (std.mem.eql(u8, name, "i64")) return self.i64_ty;
        if (std.mem.eql(u8, name, "u8")) return self.u8_ty;
        if (std.mem.eql(u8, name, "u16")) return self.u16_ty;
        if (std.mem.eql(u8, name, "u32")) return self.u32_ty;
        if (std.mem.eql(u8, name, "u64")) return self.u64_ty;
        if (std.mem.eql(u8, name, "usize")) return self.usize_ty;
        if (std.mem.eql(u8, name, "isize")) return self.isize_ty;
        if (std.mem.eql(u8, name, "f32")) return self.f32_ty;
        if (std.mem.eql(u8, name, "f64")) return self.f64_ty;
        if (std.mem.eql(u8, name, "String")) return self.string_ty;
        if (std.mem.eql(u8, name, "char")) return self.u8_ty;
        return null;
    }

    pub fn deinit(self: *TypeChecker) void {
        self.pending.deinit(self.allocator);
        self.pending_by_type.deinit(self.allocator);
        self.loop_labels.deinit(self.allocator);
        self.storage_depths.deinit(self.allocator);
        self.binding_origins.deinit(self.allocator);
        self.expression_origins.deinit(self.allocator);
        self.active_regions.deinit(self.allocator);
        self.computed_pointer_bindings.deinit(self.allocator);
        self.active_borrows.deinit(self.allocator);
        self.borrow_conflicts.deinit(self.allocator);
        self.scopes.deinit();
        if (self.owns_state) {
            self.state.deinit();
            self.allocator.destroy(self.state);
        }
    }

    pub fn check(self: *TypeChecker) !void {
        // Evaluating a global can instantiate a generic and grow the AST arena,
        // so keep the declaration list by value rather than a module pointer.
        const decls = self.arena.get(self.module_node).module.decls;
        // Publish every global's type before checking any function. Functions
        // may refer to globals declared later in the module, just as they may
        // call later functions.
        for (decls.indices) |decl_idx| {
            if (self.arena.get(decl_idx).* == .let_stmt) try self.checkGlobalDecl(decl_idx);
        }
        for (decls.indices) |decl_idx| {
            try self.checkDecl(decl_idx);
        }
        definite_init.check(
            self.allocator,
            self.arena,
            self.source,
            self.diagnostics,
            self.module_node,
            &self.state.comptime_branches,
        );
    }

    fn nameSlice(self: *const TypeChecker, ref: StringRef) []const u8 {
        return self.arena.sourceSlice(ref, self.source);
    }

    fn checkMoves(self: *TypeChecker, params: NodeList, body: NodeIdx) void {
        if (body == .none) return;
        move_check.checkFunction(
            self.allocator,
            self.arena,
            self.source,
            self.type_pool,
            self.diagnostics,
            self.module_node,
            self.state.node_types.items,
            &self.state.comptime_branches,
            params,
            body,
        );
    }

    fn errorAt(self: *TypeChecker, node: NodeIdx, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.allocator, fmt, args) catch |err| {
            std.debug.panic("OOM in typechecker: {s}", .{@errorName(err)});
        };
        const loc = diag.locationFromNode(self.arena, self.source, node);
        self.diagnostics.add(.@"error", .semantic, msg, loc) catch {};
    }

    fn noteAt(self: *TypeChecker, node: NodeIdx, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.allocator, fmt, args) catch |err| {
            std.debug.panic("OOM in typechecker: {s}", .{@errorName(err)});
        };
        const loc = diag.locationFromNode(self.arena, self.source, node);
        self.diagnostics.add(.note, .semantic, msg, loc) catch {};
    }

    fn setNodeType(self: *TypeChecker, node: NodeIdx, ty: TypeIdx) void {
        const idx = node.toInt();
        while (self.state.node_types.items.len <= idx) {
            self.state.node_types.append(self.allocator, self.void_ty) catch @panic("OOM");
        }
        self.state.node_types.items[idx] = ty;
    }

    fn getNodeType(self: *const TypeChecker, node: NodeIdx) TypeIdx {
        const idx = node.toInt();
        if (idx < self.state.node_types.items.len) {
            return self.state.node_types.items[idx];
        }
        return self.void_ty;
    }
    pub fn nodeType(self: *const TypeChecker, node: NodeIdx) TypeIdx {
        return self.getNodeType(node);
    }

    pub fn isRegionEscapingFnValue(self: *const TypeChecker, node: NodeIdx) bool {
        return self.state.region_escaping_fn_values.contains(node);
    }

    /// The type of a `void`-returning expression, for callers that need to
    /// compare against a call result.
    pub fn voidTypeIndex(self: *const TypeChecker) TypeIdx {
        return self.void_ty;
    }

    fn checkDecl(self: *TypeChecker, decl_idx: NodeIdx) anyerror!void {
        const decl = self.arena.get(decl_idx);
        switch (decl.*) {
            .fn_decl => {
                const f = decl.fn_decl;
                if (f.generic_params.indices.len > 0 and !f.is_extern) {
                    // A generic fn is a template: its parameters stand for
                    // `generic_param` placeholders, so the body cannot be
                    // type-checked as written. It is checked once per
                    // instance, on a clone with the type arguments bound
                    // (R21 step 2). Here only the template is resolved.
                    _ = self.genericInfoFor(decl_idx);
                    return;
                }
                try self.ensureFnDeclChecked(decl_idx);
            },
            .enum_decl => try self.checkEnumDecl(decl_idx),
            .test_decl => try self.checkTestDecl(decl_idx),
            .comptime_block, .comptime_expr, .comptime_call => _ = self.inferExprType(decl_idx),
            // These declarations are resolved or checked by their dedicated
            // module-level paths and have no body to visit here.
            .let_stmt, .struct_decl, .import_decl => {},
            .return_stmt,
            .break_stmt,
            .continue_stmt,
            .unreachable_stmt,
            .expr_stmt,
            .defer_stmt,
            .if_expr,
            .while_expr,
            .for_range,
            .for_each,
            .match_expr,
            .block,
            => self.errorAt(decl_idx, "a statement cannot be used as a module declaration", .{}),
            else => self.errorAt(decl_idx, "syntax node '{s}' cannot be used as a module declaration", .{@tagName(decl.*)}),
        }
    }

    fn checkGlobalDecl(self: *TypeChecker, decl_idx: NodeIdx) anyerror!void {
        if (self.state.global_check_states.contains(decl_idx)) return;
        self.state.global_check_states.put(self.allocator, decl_idx, .checking) catch @panic("OOM");

        const l = self.arena.get(decl_idx).let_stmt;
        const init_idx = l.init_expr orelse {
            self.errorAt(decl_idx, "module-level binding '{s}' requires an initializer", .{self.nameSlice(l.name)});
            self.setNodeType(decl_idx, self.void_ty);
            self.state.global_check_states.put(self.allocator, decl_idx, .checked) catch @panic("OOM");
            return;
        };

        var declared_ty = self.void_ty;
        if (l.ty) |ty| declared_ty = self.inferTypeRef(ty);
        const has_concrete_annotation = l.ty != null and self.isConcrete(declared_ty);
        const init_ty = if (has_concrete_annotation)
            self.inferExprTypeExpected(init_idx, declared_ty)
        else
            self.inferExprType(init_idx);
        if (has_concrete_annotation and !self.typesEqual(declared_ty, init_ty)) {
            self.reportTypeMismatch(decl_idx, declared_ty, init_ty, "type mismatch: expected '{s}' but got '{s}'");
        }

        self.setNodeType(decl_idx, init_ty);
        if (self.scopes.scopes.items[0].symbols.getPtr(self.nameSlice(l.name))) |symbol| {
            symbol.type_idx = init_ty;
        }
        if (self.constantValue(init_idx) == .none) {
            self.errorAt(init_idx, "module-level initializer must be a comptime-foldable expression", .{});
        }
        self.state.global_check_states.put(self.allocator, decl_idx, .checked) catch @panic("OOM");
    }

    fn checkTestDecl(self: *TypeChecker, test_idx: NodeIdx) anyerror!void {
        const test_decl = self.arena.get(test_idx);
        const t = test_decl.test_decl;

        const prev_ret = self.fn_ret_type;
        const prev_in_fn = self.in_function;

        self.in_function = true;
        self.fn_ret_type = self.void_ty;
        self.setNodeType(test_idx, self.void_ty);

        const test_scope = self.pushBorrowScope(self.scopes.currentScope()) catch @panic("OOM");

        if (t.body != NodeIdx.none) {
            try self.checkStmt(t.body);
            self.checkMoves(.{ .indices = &.{} }, t.body);
        }

        self.popBorrowScope();
        _ = test_scope;

        self.fn_ret_type = prev_ret;
        self.in_function = prev_in_fn;
    }

    fn checkEnumDecl(self: *TypeChecker, decl_idx: NodeIdx) !void {
        const decl = self.arena.get(decl_idx);
        const e = decl.enum_decl;
        // Type the variant payload types so match arms can bind them.
        // Generic enums (Option[T]) leave payloads unresolved.
        if (e.generic_params.indices.len == 0) {
            for (e.variants.indices) |variant_idx| {
                const variant = self.arena.get(variant_idx);
                for (variant.enum_variant.fields.indices) |field_idx| {
                    _ = self.inferExprType(field_idx);
                }
            }
        }
    }

    fn checkFnDecl(self: *TypeChecker, fn_idx: NodeIdx) anyerror!void {
        const fn_decl = self.arena.get(fn_idx);
        const f = fn_decl.fn_decl;

        const prev_ret = self.fn_ret_type;
        const prev_in_fn = self.in_function;
        const prev_loop_label_base = self.loop_label_base;

        self.in_function = true;
        self.loop_label_base = self.loop_labels.items.len;
        if (f.return_type) |ret_ty| {
            self.fn_ret_type = self.inferTypeRef(ret_ty);
        } else {
            self.fn_ret_type = self.void_ty;
        }

        self.setNodeType(fn_idx, self.fn_ret_type);

        const fn_scope = self.pushBorrowScope(self.scopes.currentScope()) catch @panic("OOM");

        for (f.generic_params.indices) |gp_idx| {
            const gp = self.arena.get(gp_idx);
            self.scopes.insert(self.nameSlice(gp.identifier), .{
                .name = gp.identifier,
                .kind = .generic_param,
                .decl_node = gp_idx,
                .type_idx = TypeIdx.none,
            }) catch @panic("OOM");
        }

        for (f.params.indices) |param_idx| {
            const param = self.arena.get(param_idx);
            const param_ty = self.inferTypeRef(param.param.ty);
            // Record the type on the binder so a closure that captures this
            // parameter can read it off the env entry (R7/R8).
            self.setNodeType(param_idx, param_ty);
            self.recordStorage(param_idx);
            self.scopes.insert(self.nameSlice(param.param.name), .{
                .name = param.param.name,
                .kind = .param,
                .decl_node = param_idx,
                .type_idx = param_ty,
            }) catch @panic("OOM");
        }

        if (f.body != NodeIdx.none) {
            try self.checkStmt(f.body);
            self.checkMoves(f.params, f.body);
        }

        self.popBorrowScope();
        _ = fn_scope;

        self.fn_ret_type = prev_ret;
        self.in_function = prev_in_fn;
        self.loop_labels.items.len = self.loop_label_base;
        self.loop_label_base = prev_loop_label_base;
    }

    /// Type a function once, in its defining module. Global initializers can
    /// evaluate a function before the ordinary declaration pass reaches it.
    fn ensureFnDeclChecked(self: *TypeChecker, fn_idx: NodeIdx) anyerror!void {
        if (self.state.fn_check_states.contains(fn_idx)) return;
        self.state.fn_check_states.put(self.allocator, fn_idx, .checking) catch @panic("OOM");
        if (self.definitionChecker(fn_idx)) |checker_value| {
            var checker = checker_value;
            defer checker.deinit();
            try checker.checkFnDecl(fn_idx);
        } else {
            try self.checkFnDecl(fn_idx);
        }
        self.state.fn_check_states.put(self.allocator, fn_idx, .checked) catch @panic("OOM");
    }

    // ========================================================================
    // Comptime generics and monomorphization (R19-R25)
    // ========================================================================

    fn definitionChecker(self: *TypeChecker, decl_idx: NodeIdx) ?TypeChecker {
        const context = self.state.contextForDecl(decl_idx, self.arena) orelse return null;
        const shared_scopes = self.module_scopes orelse return null;
        return initInternal(
            self.allocator,
            self.arena,
            context.source,
            self.type_pool,
            self.diagnostics,
            shared_scopes,
            context.scope,
            context.node,
            shared_scopes,
            self.state,
        );
    }

    fn foreignChecker(self: *TypeChecker, decl_idx: NodeIdx) ?TypeChecker {
        const context = self.state.contextForDecl(decl_idx, self.arena) orelse return null;
        if (context.node == self.module_node) return null;
        return self.definitionChecker(decl_idx);
    }

    /// The declared name of a declaration, for diagnostics and mangling.
    fn declName(self: *const TypeChecker, decl_idx: NodeIdx) []const u8 {
        const decl = self.arena.get(decl_idx);
        return switch (decl.*) {
            .fn_decl => |f| self.nameSlice(f.name),
            .struct_decl => |s| self.nameSlice(s.name),
            .enum_decl => |e| self.nameSlice(e.name),
            else => "generic",
        };
    }

    /// Whether a declaration is a generic template.
    fn isGenericDecl(self: *const TypeChecker, decl_idx: NodeIdx) bool {
        const decl = self.arena.get(decl_idx);
        return decl.* == .fn_decl and !decl.fn_decl.is_extern and decl.fn_decl.generic_params.indices.len > 0;
    }

    /// The template of a generic declaration: its generic parameters, the
    /// parameter types written with `generic_param` placeholders, and the
    /// return type template (R19d).
    ///
    /// The template is resolved once per declaration and shared by every
    /// instance; substitution turns it into concrete types (R21 step 2).
    fn genericInfoFor(self: *TypeChecker, decl_idx: NodeIdx) GenericInfo {
        if (self.state.generic_info.get(decl_idx)) |info| return info;
        if (self.foreignChecker(decl_idx)) |checker_value| {
            var checker = checker_value;
            defer checker.deinit();
            return checker.genericInfoFor(decl_idx);
        }

        const f = self.arena.get(decl_idx).fn_decl;
        const count = f.generic_params.indices.len;

        const names = self.allocator.alloc(StringRef, count) catch @panic("OOM");
        const nodes = self.allocator.alloc(NodeIdx, count) catch @panic("OOM");
        for (f.generic_params.indices, 0..) |gp_idx, i| {
            const gp = self.arena.get(gp_idx);
            names[i] = gp.identifier;
            nodes[i] = gp_idx;
        }

        const tparams = self.allocator.alloc(TypeIdx, f.params.indices.len) catch @panic("OOM");
        for (f.params.indices, 0..) |param_idx, i| {
            const param = self.arena.get(param_idx);
            tparams[i] = self.resolveTemplateType(f.generic_params, param.param.ty);
        }

        const tret: TypeIdx = if (f.return_type) |ret|
            self.resolveTemplateType(f.generic_params, ret)
        else
            self.void_ty;

        const info = GenericInfo{
            .decl = decl_idx,
            .param_names = names,
            .param_nodes = nodes,
            .template_params = tparams,
            .template_return = tret,
        };
        self.state.generic_info.put(self.allocator, decl_idx, info) catch @panic("OOM");
        return info;
    }

    /// The index of the generic parameter a type node names, if any.
    fn genericParamIndex(self: *const TypeChecker, gparams: NodeList, node: NodeIdx) ?u32 {
        const inner = self.arena.get(node);
        if (inner.* != .identifier) return null;
        const name = self.nameSlice(inner.identifier);
        for (gparams.indices, 0..) |gp_idx, i| {
            const gp = self.arena.get(gp_idx);
            if (std.mem.eql(u8, self.nameSlice(gp.identifier), name)) return @intCast(i);
        }
        return null;
    }

    /// The `generic_param` placeholder for a generic parameter used in type
    /// position (R19d).
    fn genericParamType(self: *TypeChecker, node: NodeIdx, index: u32) TypeIdx {
        const inner = self.arena.get(node).identifier;
        return self.type_pool.add(.{ .generic_param = .{ .name = inner, .index = index } }) catch @panic("OOM");
    }

    /// Resolve a type node in template mode: a name that is one of the
    /// declaration's generic parameters becomes a `generic_param` placeholder;
    /// every other type resolves as usual.
    fn resolveTemplateType(self: *TypeChecker, gparams: NodeList, node: NodeIdx) TypeIdx {
        const n = self.arena.get(node);
        switch (n.*) {
            .identifier => {
                if (self.genericParamIndex(gparams, node)) |i| {
                    return self.genericParamType(node, i);
                }
                return self.inferExprType(node);
            },
            .unary_op => |u| {
                switch (u.op) {
                    .ref, .mut_ref => {
                        const pointee = self.resolveTemplateType(gparams, u.operand);
                        return self.type_pool.add(.{ .pointer = .{
                            .elem = pointee,
                            .mutable = u.op == .mut_ref,
                        } }) catch @panic("OOM");
                    },
                    else => return self.inferExprType(node),
                }
            },
            .fn_type => |ft| {
                const params = self.allocator.alloc(TypeIdx, ft.params.indices.len) catch @panic("OOM");
                defer self.allocator.free(params);
                for (ft.params.indices, 0..) |p, i| {
                    params[i] = self.resolveTemplateType(gparams, p);
                }
                const ret = self.resolveTemplateType(gparams, ft.return_type);
                return self.functionType(params, ret);
            },
            .array_type => |at| {
                const elem = self.resolveTemplateType(gparams, at.elem);
                return self.arrayTypeFromParts(node, at.size, elem);
            },
            .generic_app => |ga| {
                if (self.resolveTemplateApp(gparams, ga.base, ga.args.indices)) |ty| return ty;
                return self.inferExprType(node);
            },
            .index_access => |ia| {
                const one = [_]NodeIdx{ia.index};
                if (self.resolveTemplateApp(gparams, ia.object, &one)) |ty| return ty;
                return self.inferExprType(node);
            },
            else => return self.inferExprType(node),
        }
    }

    /// Resolve a type application in template mode: `Pair[T, U]` inside a
    /// generic body is an applied struct whose arguments are still
    /// placeholders.
    fn resolveTemplateApp(
        self: *TypeChecker,
        gparams: NodeList,
        base: NodeIdx,
        arg_nodes: []const NodeIdx,
    ) ?TypeIdx {
        const base_node = self.arena.get(base);
        const sym = switch (base_node.*) {
            .identifier => |id| self.scopes.lookup(self.nameSlice(id), self.scopes.currentScope()) orelse return null,
            .field_access => self.moduleFieldSymbol(base) orelse return null,
            else => return null,
        };
        switch (sym.kind) {
            .struct_type, .enum_type => {},
            else => return null,
        }
        const decl = self.arena.get(sym.decl_node);
        const gp_count = switch (decl.*) {
            .struct_decl => |s| s.generic_params.indices.len,
            .enum_decl => |e| e.generic_params.indices.len,
            else => return null,
        };
        if (gp_count != arg_nodes.len) return null;

        const args = self.allocator.alloc(TypeIdx, arg_nodes.len) catch @panic("OOM");
        defer self.allocator.free(args);
        for (arg_nodes, 0..) |a, i| {
            args[i] = self.resolveTemplateType(gparams, a);
        }
        return self.appliedType(sym.decl_node, args);
    }

    /// The instance of a generic declaration for a concrete set of type
    /// arguments (R20b/R21).
    ///
    /// The instance is cached: the same `(decl, args)` always maps to the same
    /// instance (R21b), and the cache entry is published *before* the body is
    /// checked, so a recursive use resolves to the instance being built
    /// (R21a).
    fn instanceFor(self: *TypeChecker, decl_idx: NodeIdx, args: []const TypeIdx) !*GenericInstance {
        const key = self.instanceKey(decl_idx, args);
        if (self.state.fn_instances.get(key)) |inst| return inst;
        if (self.foreignChecker(decl_idx)) |checker_value| {
            var checker = checker_value;
            defer checker.deinit();
            return checker.instanceFor(decl_idx, args);
        }

        const info = self.genericInfoFor(decl_idx);

        // The clone stands in for the generic body: it is type-checked and
        // lowered as its own function (R21 step 2).
        const clone = try ast.cloneSubtree(self.arena, decl_idx);

        const owned_args = try self.allocator.alloc(TypeIdx, args.len);
        @memcpy(owned_args, args);

        // The concrete signature: the template's parameter and return types
        // with the type arguments substituted in.
        const param_types = try self.allocator.alloc(TypeIdx, info.template_params.len);
        defer self.allocator.free(param_types);
        for (info.template_params, 0..) |t, i| {
            param_types[i] = try generics_mod.substType(self.type_pool, t, owned_args);
        }
        const return_type = try generics_mod.substType(self.type_pool, info.template_return, owned_args);
        const sig = self.functionType(param_types, return_type);

        var mangler = generics_mod.Mangler.init(self.arena, self.source, self.type_pool, self.allocator);
        defer mangler.deinit();
        try mangler.mangleInstance(self.declName(decl_idx), owned_args);
        const mangled = try self.allocator.dupe(u8, mangler.out.items);

        const inst = try self.allocator.create(GenericInstance);
        errdefer self.allocator.destroy(inst);
        inst.* = .{
            .decl = decl_idx,
            .module = self.module_node,
            .args = owned_args,
            .mangled = mangled,
            .clone = clone,
            .sig = sig,
            .return_type = return_type,
        };

        // Publish the instance before checking the body so that a recursive
        // use of the same `(decl, args)` resolves to it (R21a).
        try self.state.fn_instances.put(self.allocator, key, inst);
        try self.state.instance_list.append(self.allocator, inst);

        try self.checkGenericInstance(inst);
        return inst;
    }

    /// The cache key of an instance: the declaration plus the structural hash
    /// of the type arguments, so that two sites naming the same instance land
    /// on the same key (R20a).
    fn instanceKey(self: *const TypeChecker, decl_idx: NodeIdx, args: []const TypeIdx) u64 {
        var h: u64 = 0xcbf29ce484222325;
        h = (h ^ @as(u64, @backingInt(decl_idx))) *% 0x100000001b3;
        for (args) |arg| {
            h = (h ^ generics_mod.typeHash(self.type_pool, arg)) *% 0x100000001b3;
        }
        return h;
    }

    /// Type-check the clone of a generic body with the type arguments bound
    /// (R21 step 2: substitute, then resolve and type-check the clone in a
    /// fresh scope, exactly like ordinary code).
    fn checkGenericInstance(self: *TypeChecker, inst: *GenericInstance) !void {
        const clone = self.arena.get(inst.clone).fn_decl;

        const prev_ret = self.fn_ret_type;
        const prev_in_fn = self.in_function;

        self.in_function = true;
        self.fn_ret_type = inst.return_type;
        self.setNodeType(inst.clone, inst.return_type);

        // A fresh scope whose parent is the module scope: the instance body
        // sees the module's names, but none of the caller's locals.
        _ = self.pushBorrowScope(0) catch @panic("OOM");

        // The generic parameters, bound to their concrete types.
        for (clone.generic_params.indices, 0..) |gp_idx, i| {
            const gp = self.arena.get(gp_idx);
            self.scopes.insert(self.nameSlice(gp.identifier), .{
                .name = gp.identifier,
                .kind = .generic_param,
                .decl_node = gp_idx,
                .type_idx = inst.args[i],
            }) catch @panic("OOM");
        }

        for (clone.params.indices) |param_idx| {
            const param = self.arena.get(param_idx);
            const param_ty = self.inferTypeRef(param.param.ty);
            self.setNodeType(param_idx, param_ty);
            self.recordStorage(param_idx);
            self.scopes.insert(self.nameSlice(param.param.name), .{
                .name = param.param.name,
                .kind = .param,
                .decl_node = param_idx,
                .type_idx = param_ty,
            }) catch @panic("OOM");
        }

        if (clone.body != NodeIdx.none) {
            try self.checkStmt(clone.body);
            definite_init.checkFunction(
                self.allocator,
                self.arena,
                self.source,
                self.diagnostics,
                self.module_node,
                &self.state.comptime_branches,
                clone.params,
                clone.body,
            );
            self.checkMoves(clone.params, clone.body);
        }

        // The next instance starts from a clean slate.
        self.constraint_failed = false;

        self.popBorrowScope();

        self.fn_ret_type = prev_ret;
        self.in_function = prev_in_fn;
    }

    /// A call to a generic fn: resolve the type arguments — written out at the
    /// call site, or inferred from the argument types (R24) — then instantiate
    /// the declaration for them (R21).
    fn checkGenericCall(
        self: *TypeChecker,
        node_idx: NodeIdx,
        decl_idx: NodeIdx,
        callee_node: NodeIdx,
        args: NodeList,
        piped: ?NodeIdx,
        hole: ?usize,
    ) TypeIdx {
        const info = self.genericInfoFor(decl_idx);
        const name = self.declName(decl_idx);

        // The effective argument list: the piped value takes the `_` hole, or
        // is prepended as argument 0 (R30).
        var effective: std.ArrayList(NodeIdx) = .empty;
        defer effective.deinit(self.allocator);
        if (piped) |p| {
            if (hole) |h| {
                for (args.indices, 0..) |a, i| {
                    effective.append(self.allocator, if (i == h) p else a) catch @panic("OOM");
                }
            } else {
                effective.append(self.allocator, p) catch @panic("OOM");
                for (args.indices) |a| effective.append(self.allocator, a) catch @panic("OOM");
            }
        } else {
            for (args.indices) |a| effective.append(self.allocator, a) catch @panic("OOM");
        }

        // The type arguments: written out at the call site, or inferred.
        var concrete: []TypeIdx = &.{};
        var owned_concrete = false;
        defer if (owned_concrete) self.allocator.free(concrete);

        if (self.explicitTypeArgs(callee_node)) |ta| {
            if (ta.len != info.paramCount()) {
                self.allocator.free(ta);
                self.errorAt(node_idx, "generic '{s}' expects {d} type argument(s), got {d}", .{
                    name, info.paramCount(), ta.len,
                });
                for (effective.items) |a| _ = self.inferExprType(a);
                return self.void_ty;
            }
            concrete = ta;
            owned_concrete = true;
        } else {
            const inferred = self.inferGenericArgs(node_idx, info, effective.items, name) orelse {
                for (effective.items) |a| _ = self.inferExprType(a);
                return self.void_ty;
            };
            concrete = inferred;
            owned_concrete = true;
        }

        const inst = self.instanceFor(decl_idx, concrete) catch |err| {
            self.errorAt(node_idx, "cannot instantiate generic '{s}': {s}", .{ name, @errorName(err) });
            return self.void_ty;
        };

        // Check the value arguments against the instance's concrete parameter
        // types.
        const param_types = self.type_pool.get(inst.sig).function.param_types;
        self.checkArgList(node_idx, param_types, args, piped, hole);

        self.state.instance_by_callee.put(self.allocator, callee_node, inst) catch @panic("OOM");
        return inst.return_type;
    }

    /// The type arguments written at a generic call site: `first[i32](...)`
    /// and `pair[i32, f64](...)`.
    fn explicitTypeArgs(self: *TypeChecker, callee_node: NodeIdx) ?[]TypeIdx {
        const n = self.arena.get(callee_node);
        switch (n.*) {
            .index_access => |ia| {
                const out = self.allocator.alloc(TypeIdx, 1) catch @panic("OOM");
                out[0] = self.inferExprType(ia.index);
                return out;
            },
            .generic_app => |ga| {
                const out = self.allocator.alloc(TypeIdx, ga.args.indices.len) catch @panic("OOM");
                for (ga.args.indices, 0..) |a, i| out[i] = self.inferExprType(a);
                return out;
            },
            else => return null,
        }
    }

    /// Infer the type arguments of a generic call from the argument types
    /// (R24).
    ///
    /// Each generic parameter that occurs in a parameter type is unified
    /// *from* the corresponding argument type — one-way, argument to
    /// parameter. A parameter that occurs only in the return type is not
    /// inferable and has to be written out (R24b).
    fn inferGenericArgs(
        self: *TypeChecker,
        node_idx: NodeIdx,
        info: GenericInfo,
        arg_nodes: []const NodeIdx,
        name: []const u8,
    ) ?[]TypeIdx {
        var bindings = generics_mod.Bindings.init(self.allocator, info.paramCount()) catch @panic("OOM");
        defer bindings.deinit(self.allocator);

        const arg_types = self.allocator.alloc(TypeIdx, arg_nodes.len) catch @panic("OOM");
        defer self.allocator.free(arg_types);
        for (arg_nodes, 0..) |a, i| arg_types[i] = self.inferExprType(a);

        for (info.template_params, arg_types) |t, a| {
            generics_mod.unifyTemplate(self.type_pool, t, a, &bindings);
        }

        if (bindings.conflict) {
            const pname = if (bindings.conflict_index < info.param_names.len)
                self.nameSlice(info.param_names[bindings.conflict_index])
            else
                name;
            self.errorAt(node_idx, "conflicting types for generic parameter '{s}' of '{s}'", .{ pname, name });
            return null;
        }

        const out = self.allocator.alloc(TypeIdx, info.paramCount()) catch @panic("OOM");
        errdefer self.allocator.free(out);
        for (info.param_names, 0..) |pn, i| {
            const bound = bindings.bound[i] orelse {
                self.errorAt(node_idx, "cannot infer generic parameter '{s}' of '{s}'; write it out", .{
                    self.nameSlice(pn), name,
                });
                return null;
            };
            if (!self.isConcrete(bound)) {
                self.errorAt(node_idx, "cannot infer a concrete type for generic parameter '{s}' of '{s}'", .{
                    self.nameSlice(pn), name,
                });
                return null;
            }
            out[i] = bound;
        }
        return out;
    }

    /// The generic declaration a callee node names, if any: `first[i32](...)`
    /// and `pair[i32, f64](...)` name a generic fn with explicit type
    /// arguments.
    fn genericCalleeDecl(self: *TypeChecker, callee_node: NodeIdx) ?NodeIdx {
        const n = self.arena.get(callee_node);
        const base = switch (n.*) {
            .index_access => |ia| ia.object,
            .generic_app => |ga| ga.base,
            else => return null,
        };
        const base_node = self.arena.get(base);
        const sym = switch (base_node.*) {
            .identifier => |id| self.scopes.lookup(self.nameSlice(id), self.scopes.currentScope()) orelse return null,
            .field_access => self.moduleFieldSymbol(base) orelse return null,
            else => return null,
        };
        if (sym.kind != .function) return null;
        if (!self.isGenericDecl(sym.decl_node)) return null;
        return sym.decl_node;
    }

    // ========================================================================
    // Comptime evaluation (R23)
    // ========================================================================

    /// The comptime value of a node. `.none` means the expression has no
    /// compile-time value.
    pub fn comptimeValue(self: *const TypeChecker, node_idx: NodeIdx) ComptimeValue {
        return self.getComptimeValue(node_idx);
    }

    /// Evaluate the small constant-expression subset used by static data.
    /// Unlike `comptimeValue`, this also accepts ordinary literal/operator
    /// nodes that were not wrapped in an explicit `comptime` expression.
    pub fn constantValue(self: *TypeChecker, node_idx: NodeIdx) ComptimeValue {
        if (self.state.comptime_values.get(node_idx)) |binding| return binding.value;
        const value = self.evalComptime(node_idx);
        self.state.comptime_values.put(self.allocator, node_idx, .{
            .value = value,
            .ty = self.getNodeType(node_idx),
        }) catch @panic("OOM");
        return value;
    }

    /// The branch a `comptime if` takes: true when the then-branch is taken.
    pub fn comptimeBranch(self: *const TypeChecker, node_idx: NodeIdx) ?bool {
        return self.getComptimeBranch(node_idx);
    }

    /// Type-check a comptime builtin call and evaluate it (R23a).
    ///
    /// The roster is final: `@typeOf`, `@sizeOf`, `@alignOf`, `@hasField`,
    /// `@field` and `@assert`. The result type follows the builtin, and the
    /// value is recorded so that the lowerer does not have to recompute it.
    fn inferComptimeCall(self: *TypeChecker, node_idx: NodeIdx, cc: anytype) TypeIdx {
        const name = self.nameSlice(cc.name);
        var ty: TypeIdx = self.void_ty;
        if (std.mem.eql(u8, name, "typeOf")) {
            ty = self.type_value_ty;
        } else if (std.mem.eql(u8, name, "sizeOf") or std.mem.eql(u8, name, "alignOf")) {
            ty = self.u64_ty;
        } else if (std.mem.eql(u8, name, "hasField")) {
            ty = self.bool_ty;
        } else if (std.mem.eql(u8, name, "field")) {
            ty = self.comptimeFieldType(node_idx, cc);
        }
        const value = if (self.comptime_block_depth > 0) blk: {
            // Local values are not available until the block is interpreted.
            // Still type every argument now, while its lexical scope is active.
            for (cc.args.indices) |arg| _ = self.inferExprType(arg);
            break :blk ComptimeValue{ .none = {} };
        } else self.evalComptimeCall(node_idx, cc);
        self.state.comptime_values.put(self.allocator, node_idx, .{ .value = value, .ty = ty }) catch @panic("OOM");
        return ty;
    }

    /// Evaluate a comptime builtin call (R23a).
    ///
    /// Every builtin evaluates once its arguments are concrete, which — inside
    /// an instance — they are: the type arguments are already substituted.
    fn evalComptimeCall(self: *TypeChecker, node_idx: NodeIdx, cc: anytype) ComptimeValue {
        const name = self.nameSlice(cc.name);

        if (std.mem.eql(u8, name, "typeOf")) {
            if (cc.args.indices.len != 1) {
                self.errorAt(node_idx, "@typeOf expects one argument", .{});
                return .{ .none = {} };
            }
            return .{ .type_value = self.inferExprType(cc.args.indices[0]) };
        }

        if (std.mem.eql(u8, name, "sizeOf") or std.mem.eql(u8, name, "alignOf")) {
            if (cc.args.indices.len != 1) {
                self.errorAt(node_idx, "@{s} expects one type argument", .{name});
                return .{ .none = {} };
            }
            const ty = self.comptimeTypeArg(cc.args.indices[0]) orelse {
                self.errorAt(node_idx, "@{s} expects a type argument", .{name});
                return .{ .none = {} };
            };
            const size: i64 = if (std.mem.eql(u8, name, "sizeOf"))
                self.sizeOfType(ty)
            else
                self.alignOfType(ty);
            return .{ .int = size };
        }

        if (std.mem.eql(u8, name, "hasField")) {
            if (cc.args.indices.len != 2) {
                self.errorAt(node_idx, "@hasField expects a type and a field name", .{});
                return .{ .none = {} };
            }
            const ty = self.comptimeTypeArg(cc.args.indices[0]) orelse {
                self.errorAt(node_idx, "@hasField expects a type argument", .{});
                return .{ .none = {} };
            };
            const field = self.stringLiteral(cc.args.indices[1]) orelse {
                self.errorAt(node_idx, "@hasField expects a string field name", .{});
                return .{ .none = {} };
            };
            return .{ .bool = self.structHasField(ty, field) };
        }

        if (std.mem.eql(u8, name, "field")) {
            if (cc.args.indices.len != 2) {
                self.errorAt(node_idx, "@field expects a value and a field name", .{});
                return .{ .none = {} };
            }
            const field = self.stringLiteral(cc.args.indices[1]) orelse {
                self.errorAt(node_idx, "@field expects a string field name", .{});
                return .{ .none = {} };
            };
            const object = self.evalComptime(cc.args.indices[0]);
            if (object != .struct_value) return .{ .none = {} };
            return self.comptimeStructField(object.struct_value, field) orelse .{ .none = {} };
        }

        if (std.mem.eql(u8, name, "assert")) {
            if (cc.args.indices.len == 0 or cc.args.indices.len > 2) {
                self.errorAt(node_idx, "@assert expects a condition and an optional message", .{});
                return .{ .none = {} };
            }
            const cond = self.evalComptime(cc.args.indices[0]);
            var message: []const u8 = "";
            if (cc.args.indices.len == 2) {
                message = self.stringLiteral(cc.args.indices[1]) orelse "";
            }
            switch (cond) {
                .bool => |ok| {
                    if (!ok) self.reportConstraintFailure(node_idx, cc.args.indices[0], message);
                },
                .none => self.errorAt(node_idx, "@assert needs a comptime condition", .{}),
                else => self.errorAt(node_idx, "@assert needs a bool condition", .{}),
            }
            return .{ .bool = true };
        }

        self.errorAt(node_idx, "unknown comptime builtin '@{s}'", .{name});
        return .{ .none = {} };
    }

    /// Evaluate an expression to a comptime value. Explicit comptime blocks
    /// have lexical value environments; runtime locals are never captured.
    fn evalComptime(self: *TypeChecker, node_idx: NodeIdx) ComptimeValue {
        const top_level = self.comptime_eval_depth == 0;
        if (top_level) {
            self.comptime_steps = 0;
            self.comptime_limit_reported = false;
        }
        self.comptime_eval_depth += 1;
        defer self.comptime_eval_depth -= 1;

        if (self.comptime_env == null) {
            if (self.state.comptime_values.get(node_idx)) |binding| return binding.value;
        }
        if (self.comptime_steps >= comptime_step_limit) {
            if (!self.comptime_limit_reported) {
                self.errorAt(node_idx, "comptime evaluation exceeded the {d}-step limit", .{comptime_step_limit});
                self.comptime_limit_reported = true;
            }
            return .{ .none = {} };
        }
        self.comptime_steps += 1;

        const node = self.arena.get(node_idx);
        switch (node.*) {
            .int_literal => |v| return .{ .int = v },
            .float_literal => |v| return .{ .float = v },
            .string_literal => |ref| return .{ .string = self.stringContent(ref) },
            .char_literal => |ref| return .{ .int = self.charCode(ref) },
            .bool_literal => |v| return .{ .bool = v },
            .identifier => |id| return self.evalComptimeIdentifier(node_idx, id),
            .paren_expr, .comptime_expr, .move_expr => |inner| return self.evalComptime(inner),
            .unary_op => |u| return self.evalComptimeUnary(u),
            .binary_op => |b| return self.evalComptimeBinary(b),
            .cast_expr => |c| return self.evalComptimeCast(node_idx, c),
            .call => |c| return self.evalComptimeFunctionCall(node_idx, c),
            .comptime_call => return self.evalComptimeCall(node_idx, node.comptime_call),
            .array_literal => |elements| {
                const values = self.state.comptime_arena.allocator().alloc(ComptimeValue, elements.indices.len) catch @panic("OOM");
                for (elements.indices, 0..) |element, i| values[i] = self.evalComptime(element);
                return .{ .array = values };
            },
            .struct_init => |si| return self.evalComptimeStruct(node_idx, si),
            .field_access => |fa| {
                const object = self.evalComptime(fa.object);
                const field = self.nameSlice(fa.field);
                if (std.mem.eql(u8, field, "len")) {
                    switch (object) {
                        .array => |values| return .{ .int = @intCast(values.len) },
                        .string => |bytes| return .{ .int = @intCast(bytes.len) },
                        else => {},
                    }
                }
                if (object != .struct_value) return .{ .none = {} };
                return self.comptimeStructField(object.struct_value, field) orelse .{ .none = {} };
            },
            .index_access => |ia| {
                const object = self.evalComptime(ia.object);
                const index_value = self.evalComptime(ia.index);
                if (index_value != .int) return .{ .none = {} };
                const index = index_value.int;
                switch (object) {
                    .array => |values| {
                        if (index < 0 or index >= values.len) {
                            self.errorAt(node_idx, "comptime array index {d} is out of bounds for length {d}", .{ index, values.len });
                            return .{ .none = {} };
                        }
                        return values[@intCast(index)];
                    },
                    .string => |bytes| {
                        if (index < 0 or index >= bytes.len) {
                            self.errorAt(node_idx, "comptime string index {d} is out of bounds for length {d}", .{ index, bytes.len });
                            return .{ .none = {} };
                        }
                        return .{ .int = bytes[@intCast(index)] };
                    },
                    else => return .{ .none = {} },
                }
            },
            .comptime_block => |inner| {
                var value: ComptimeValue = .{ .none = {} };
                _ = self.evalComptimeBlock(inner, &value);
                return value;
            },
            .block => {
                var value: ComptimeValue = .{ .none = {} };
                _ = self.evalComptimeBlock(node_idx, &value);
                return value;
            },
            .if_expr, .while_expr, .let_stmt, .return_stmt, .expr_stmt, .break_stmt, .continue_stmt => {
                var value: ComptimeValue = .{ .none = {} };
                _ = self.evalComptimeStmt(node_idx, &value);
                return value;
            },
            else => return .{ .none = {} },
        }
    }

    /// Interpret a direct call to an ordinary function or a monomorphized
    /// generic instance. Arguments are evaluated in the caller, while the body
    /// runs in a fresh frame rooted in the function's defining module.
    fn evalComptimeFunctionCall(self: *TypeChecker, node_idx: NodeIdx, c: anytype) ComptimeValue {
        const inst = self.state.instance_by_callee.get(c.func);
        var fn_idx: NodeIdx = .none;
        if (inst) |generic| {
            fn_idx = generic.clone;
        } else {
            const callee = self.arena.get(c.func);
            const sym: ?scope_mod.Symbol = switch (callee.*) {
                .identifier => |id| self.scopes.lookup(self.nameSlice(id), self.scopes.currentScope()),
                .field_access => self.moduleFieldSymbol(c.func),
                else => null,
            };
            const function = sym orelse return .{ .none = {} };
            if (function.kind == .prelude_fn) {
                self.errorAt(node_idx, "cannot call a runtime prelude function at comptime", .{});
                return .{ .none = {} };
            }
            if (function.kind != .function) return .{ .none = {} };
            fn_idx = function.decl_node;
        }

        const f = self.arena.get(fn_idx).fn_decl;
        if (f.is_extern or f.body == .none) {
            self.errorAt(node_idx, "extern function '{s}' cannot be called at comptime", .{self.nameSlice(f.name)});
            return .{ .none = {} };
        }
        if (self.comptime_fn_depth >= comptime_fn_depth_limit) {
            self.errorAt(node_idx, "comptime function evaluation exceeded the {d}-call depth limit", .{comptime_fn_depth_limit});
            return .{ .none = {} };
        }
        if (inst == null) self.ensureFnDeclChecked(fn_idx) catch {};

        if (c.args.indices.len != f.params.indices.len) return .{ .none = {} };
        const arg_values = self.allocator.alloc(ComptimeValue, c.args.indices.len) catch @panic("OOM");
        defer self.allocator.free(arg_values);
        for (c.args.indices, 0..) |arg, i| {
            arg_values[i] = self.evalComptime(arg);
            if (arg_values[i] == .none) return .{ .none = {} };
        }

        var checker = self.definitionChecker(fn_idx) orelse return .{ .none = {} };
        defer checker.deinit();
        var env = ComptimeEnv{ .parent = null };
        for (f.params.indices, 0..) |param_idx, i| {
            const param = self.arena.get(param_idx).param;
            env.bindings.put(
                self.state.comptime_arena.allocator(),
                checker.nameSlice(param.name),
                arg_values[i],
            ) catch @panic("OOM");
        }

        checker.comptime_env = &env;
        checker.comptime_eval_depth = self.comptime_eval_depth;
        checker.comptime_fn_depth = self.comptime_fn_depth + 1;
        checker.comptime_steps = self.comptime_steps;
        checker.comptime_limit_reported = self.comptime_limit_reported;
        checker.constraint_failed = self.constraint_failed;
        checker.in_comptime = true;

        var result: ComptimeValue = .{ .none = {} };
        const control = checker.evalComptimeStmt(f.body, &result);
        self.comptime_steps = checker.comptime_steps;
        self.comptime_limit_reported = checker.comptime_limit_reported;
        self.constraint_failed = checker.constraint_failed;

        if (control == .return_function) return result;
        if (checker.getNodeType(fn_idx) != checker.void_ty and
            !checker.comptime_limit_reported and !checker.constraint_failed)
        {
            self.errorAt(node_idx, "comptime function '{s}' completed without returning a value", .{self.nameSlice(f.name)});
        }
        return .{ .none = {} };
    }

    fn evalComptimeIdentifier(self: *TypeChecker, node_idx: NodeIdx, id: StringRef) ComptimeValue {
        const name = self.nameSlice(id);
        if (self.comptime_env) |env| {
            if (env.lookupPtr(name)) |value| return self.cloneComptimeValue(value.*);
        }
        const sym = self.scopes.lookup(name, self.scopes.currentScope()) orelse return .{ .none = {} };
        if (sym.kind != .global) return .{ .none = {} };

        if (self.state.global_check_states.get(sym.decl_node) == .checking) {
            self.errorAt(node_idx, "cyclic comptime evaluation of global '{s}'", .{name});
            return .{ .none = {} };
        }
        if (!self.state.global_check_states.contains(sym.decl_node)) {
            self.checkGlobalDecl(sym.decl_node) catch {};
        }
        const global = self.arena.get(sym.decl_node).let_stmt;
        const init_idx = global.init_expr orelse return .{ .none = {} };
        const binding = self.state.comptime_values.get(init_idx) orelse return .{ .none = {} };
        return self.cloneComptimeValue(binding.value);
    }

    fn cloneComptimeValue(self: *TypeChecker, value: ComptimeValue) ComptimeValue {
        const allocator = self.state.comptime_arena.allocator();
        return switch (value) {
            .array => |elements| blk: {
                const copy = allocator.alloc(ComptimeValue, elements.len) catch @panic("OOM");
                for (elements, 0..) |element, i| copy[i] = self.cloneComptimeValue(element);
                break :blk .{ .array = copy };
            },
            .struct_value => |value_struct| blk: {
                const copy = allocator.alloc(ComptimeValue, value_struct.values.len) catch @panic("OOM");
                for (value_struct.values, 0..) |field, i| copy[i] = self.cloneComptimeValue(field);
                break :blk .{ .struct_value = .{ .decl = value_struct.decl, .values = copy } };
            },
            else => value,
        };
    }

    fn evalComptimeStruct(self: *TypeChecker, node_idx: NodeIdx, si: anytype) ComptimeValue {
        const sem = self.type_pool.get(self.getNodeType(node_idx));
        const decl_idx: NodeIdx = switch (sem) {
            .struct_type => |decl| decl,
            .applied_struct => |applied| applied.decl,
            else => return .{ .none = {} },
        };
        const fields = self.arena.get(decl_idx).struct_decl.fields.indices;
        const values = self.state.comptime_arena.allocator().alloc(ComptimeValue, fields.len) catch @panic("OOM");
        for (fields, 0..) |field_idx, i| {
            const field = self.arena.get(field_idx).field;
            if (self.structInitFieldValue(si, self.nameSlice(field.name))) |init_expr| {
                values[i] = self.evalComptime(init_expr);
            } else {
                const field_ty = self.fieldTypeOf(self.getNodeType(node_idx), self.nameSlice(field.name)) orelse return .{ .none = {} };
                values[i] = self.zeroComptimeValue(field_ty);
            }
        }
        return .{ .struct_value = .{ .decl = decl_idx, .values = values } };
    }

    fn zeroComptimeValue(self: *TypeChecker, ty: TypeIdx) ComptimeValue {
        const allocator = self.state.comptime_arena.allocator();
        return switch (self.type_pool.get(ty)) {
            .int => .{ .int = 0 },
            .float => .{ .float = 0 },
            .bool_type => .{ .bool = false },
            .slice => .{ .string = "" },
            .array => |array| blk: {
                const values = allocator.alloc(ComptimeValue, array.size orelse 0) catch @panic("OOM");
                for (values) |*value| value.* = self.zeroComptimeValue(array.elem);
                break :blk .{ .array = values };
            },
            .struct_type, .applied_struct => blk: {
                const decl_idx = if (self.type_pool.get(ty) == .struct_type)
                    self.type_pool.get(ty).struct_type
                else
                    self.type_pool.get(ty).applied_struct.decl;
                const fields = self.arena.get(decl_idx).struct_decl.fields.indices;
                const values = allocator.alloc(ComptimeValue, fields.len) catch @panic("OOM");
                for (fields, 0..) |field_idx, i| {
                    const field_name = self.nameSlice(self.arena.get(field_idx).field.name);
                    const field_ty = self.fieldTypeOf(ty, field_name) orelse return .{ .none = {} };
                    values[i] = self.zeroComptimeValue(field_ty);
                }
                break :blk .{ .struct_value = .{ .decl = decl_idx, .values = values } };
            },
            else => .{ .none = {} },
        };
    }

    fn comptimeStructFieldIndex(self: *TypeChecker, value: generics_mod.ComptimeStructValue, field_name: []const u8) ?usize {
        const fields = self.arena.get(value.decl).struct_decl.fields.indices;
        for (fields, 0..) |field_idx, i| {
            const field = self.arena.get(field_idx).field;
            if (std.mem.eql(u8, self.nameSlice(field.name), field_name)) return i;
        }
        return null;
    }

    fn comptimeStructField(self: *TypeChecker, value: generics_mod.ComptimeStructValue, field_name: []const u8) ?ComptimeValue {
        const index = self.comptimeStructFieldIndex(value, field_name) orelse return null;
        if (index >= value.values.len) return null;
        return value.values[index];
    }

    /// Execute one block in a fresh lexical environment. `value` receives the
    /// final expression's value; loop control propagates to the enclosing loop.
    fn evalComptimeBlock(self: *TypeChecker, block_idx: NodeIdx, value: *ComptimeValue) ComptimeControl {
        const top_level = self.comptime_eval_depth == 0;
        if (top_level) {
            self.comptime_steps = 0;
            self.comptime_limit_reported = false;
        }
        self.comptime_eval_depth += 1;
        defer self.comptime_eval_depth -= 1;

        const node = self.arena.get(block_idx);
        if (node.* != .block) return self.evalComptimeStmt(block_idx, value);

        var env = ComptimeEnv{ .parent = self.comptime_env };
        const previous = self.comptime_env;
        self.comptime_env = &env;
        defer self.comptime_env = previous;

        value.* = .{ .none = {} };
        const statements = node.block.stmts.indices;
        for (statements, 0..) |stmt_idx, i| {
            const control = self.evalComptimeStmt(stmt_idx, value);
            if (control != .normal) return control;
            if (i + 1 == statements.len and self.arena.get(stmt_idx).* != .expr_stmt) {
                value.* = .{ .none = {} };
            }
        }
        return .normal;
    }

    fn evalComptimeStmt(self: *TypeChecker, stmt_idx: NodeIdx, value: *ComptimeValue) ComptimeControl {
        if (self.constraint_failed) return .normal;
        const node = self.arena.get(stmt_idx);
        switch (node.*) {
            .block => return self.evalComptimeBlock(stmt_idx, value),
            .comptime_block => |inner| return self.evalComptimeBlock(inner, value),
            .let_stmt => |l| {
                const env = self.comptime_env orelse {
                    value.* = .{ .none = {} };
                    return .normal;
                };
                const initial = if (l.init_expr) |init_expr| self.evalComptime(init_expr) else ComptimeValue{ .none = {} };
                env.bindings.put(self.state.comptime_arena.allocator(), self.nameSlice(l.name), initial) catch @panic("OOM");
                value.* = .{ .none = {} };
                return .normal;
            },
            .return_stmt => |r| {
                value.* = if (r.value) |returned| self.evalComptime(returned) else .{ .none = {} };
                return .return_function;
            },
            .expr_stmt => |expr| {
                value.* = self.evalComptime(expr.expr);
                return .normal;
            },
            .if_expr => |i| {
                const condition = self.evalComptime(i.cond);
                if (condition != .bool) {
                    self.errorAt(i.cond, "comptime if condition must be a known bool", .{});
                    value.* = .{ .none = {} };
                    return .normal;
                }
                const branch = if (condition.bool) i.then_body else (i.else_body orelse {
                    value.* = .{ .none = {} };
                    return .normal;
                });
                return self.evalComptimeStmt(branch, value);
            },
            .while_expr => |w| {
                value.* = .{ .none = {} };
                while (!self.constraint_failed) {
                    const condition = self.evalComptime(w.cond);
                    if (condition != .bool) {
                        self.errorAt(w.cond, "comptime while condition must be a known bool", .{});
                        return .normal;
                    }
                    if (!condition.bool) break;
                    var discarded: ComptimeValue = .{ .none = {} };
                    const control = self.evalComptimeStmt(w.body, &discarded);
                    if (control == .return_function) return control;
                    if (control == .break_loop) break;
                    if (self.comptime_limit_reported) break;
                }
                return .normal;
            },
            .break_stmt => {
                if (node.break_stmt.label != null) {
                    self.errorAt(stmt_idx, "labeled break is not supported during comptime evaluation", .{});
                    return .normal;
                }
                return .break_loop;
            },
            .continue_stmt => {
                if (node.continue_stmt.label != null) {
                    self.errorAt(stmt_idx, "labeled continue is not supported during comptime evaluation", .{});
                    return .normal;
                }
                return .continue_loop;
            },
            else => {
                value.* = self.evalComptime(stmt_idx);
                return .normal;
            },
        }
    }

    fn comptimeLValue(self: *TypeChecker, node_idx: NodeIdx) ?*ComptimeValue {
        const node = self.arena.get(node_idx);
        switch (node.*) {
            .identifier => |id| {
                const env = self.comptime_env orelse return null;
                return env.lookupPtr(self.nameSlice(id));
            },
            .paren_expr => |inner| return self.comptimeLValue(inner),
            .index_access => |ia| {
                const parent = self.comptimeLValue(ia.object) orelse return null;
                if (parent.* != .array) return null;
                const index_value = self.evalComptime(ia.index);
                if (index_value != .int or index_value.int < 0 or index_value.int >= parent.array.len) return null;
                return &parent.array[@intCast(index_value.int)];
            },
            .field_access => |fa| {
                const parent = self.comptimeLValue(fa.object) orelse return null;
                if (parent.* != .struct_value) return null;
                const index = self.comptimeStructFieldIndex(parent.struct_value, self.nameSlice(fa.field)) orelse return null;
                return &parent.struct_value.values[index];
            },
            else => return null,
        }
    }

    fn evalComptimeAssignment(self: *TypeChecker, b: anytype) ComptimeValue {
        const target = self.comptimeLValue(b.left) orelse {
            self.errorAt(b.left, "assignment target is not a mutable comptime value", .{});
            return .{ .none = {} };
        };
        const right = self.evalComptime(b.right);
        if (right == .none) return .{ .none = {} };
        if (b.op == .assign) {
            target.* = right;
            return right;
        }
        const op: BinaryOp = switch (b.op) {
            .add_assign => .add,
            .sub_assign => .sub,
            .mul_assign => .mul,
            .div_assign => .div,
            else => return .{ .none = {} },
        };
        switch (target.*) {
            .int => |left| {
                if (right != .int) return .{ .none = {} };
                if ((op == .div) and right.int == 0) {
                    self.errorAt(b.right, "division by zero during comptime evaluation", .{});
                    return .{ .none = {} };
                }
                target.* = comptimeIntOp(op, left, right.int);
            },
            .float => |left| {
                const right_float: f64 = switch (right) {
                    .int => |v| @floatFromInt(v),
                    .float => |v| v,
                    else => return .{ .none = {} },
                };
                target.* = comptimeFloatOp(op, left, right_float);
            },
            else => return .{ .none = {} },
        }
        return target.*;
    }

    /// The comptime value of a unary operation over a comptime operand.
    fn evalComptimeUnary(self: *TypeChecker, u: anytype) ComptimeValue {
        const operand = self.evalComptime(u.operand);
        return switch (operand) {
            .int => |v| switch (u.op) {
                .neg => ComptimeValue{ .int = -%v },
                .bit_not => ComptimeValue{ .int = ~v },
                else => ComptimeValue{ .none = {} },
            },
            .float => |v| switch (u.op) {
                .neg => ComptimeValue{ .float = -v },
                else => ComptimeValue{ .none = {} },
            },
            .bool => |v| switch (u.op) {
                .not => ComptimeValue{ .bool = !v },
                else => ComptimeValue{ .none = {} },
            },
            else => ComptimeValue{ .none = {} },
        };
    }

    /// The comptime value of a binary operation over comptime operands.
    fn evalComptimeBinary(self: *TypeChecker, b: anytype) ComptimeValue {
        switch (b.op) {
            .assign, .add_assign, .sub_assign, .mul_assign, .div_assign => return self.evalComptimeAssignment(b),
            else => {},
        }
        const left = self.evalComptime(b.left);
        if (b.op == .and_op and left == .bool and !left.bool) return .{ .bool = false };
        if (b.op == .or_op and left == .bool and left.bool) return .{ .bool = true };
        const right = self.evalComptime(b.right);
        if ((b.op == .div or b.op == .mod) and left == .int and right == .int and right.int == 0) {
            self.errorAt(b.right, "division by zero during comptime evaluation", .{});
            return .{ .none = {} };
        }

        // Type values compare by identity (def-eq).
        if (left == .type_value or right == .type_value) {
            const eq_opt = switch (left) {
                .type_value => |lv| blk: {
                    const other = switch (right) {
                        .type_value => |rv| rv,
                        else => self.comptimeTypeArg(b.right) orelse break :blk null,
                    };
                    break :blk self.typesEqual(lv, other);
                },
                else => blk: {
                    const other = self.comptimeTypeArg(b.left) orelse break :blk null;
                    break :blk self.typesEqual(other, right.type_value);
                },
            };
            if (eq_opt == null) return ComptimeValue{ .none = {} };
            const eq = eq_opt.?;
            return switch (b.op) {
                .eq => ComptimeValue{ .bool = eq },
                .ne => ComptimeValue{ .bool = !eq },
                else => ComptimeValue{ .none = {} },
            };
        }

        switch (left) {
            .int => |lv| switch (right) {
                .int => |rv| return comptimeIntOp(b.op, lv, rv),
                .float => |rv| return comptimeFloatOp(b.op, @floatFromInt(lv), rv),
                else => return ComptimeValue{ .none = {} },
            },
            .float => |lv| switch (right) {
                .int => |rv| return comptimeFloatOp(b.op, lv, @floatFromInt(rv)),
                .float => |rv| return comptimeFloatOp(b.op, lv, rv),
                else => return ComptimeValue{ .none = {} },
            },
            .bool => |lv| switch (right) {
                .bool => |rv| return switch (b.op) {
                    .eq => ComptimeValue{ .bool = lv == rv },
                    .ne => ComptimeValue{ .bool = lv != rv },
                    .and_op => ComptimeValue{ .bool = lv and rv },
                    .or_op => ComptimeValue{ .bool = lv or rv },
                    else => ComptimeValue{ .none = {} },
                },
                else => return ComptimeValue{ .none = {} },
            },
            .string => |lv| switch (right) {
                .string => |rv| {
                    const order = compareBytes(lv, rv);
                    return switch (b.op) {
                        .eq => ComptimeValue{ .bool = order == 0 },
                        .ne => ComptimeValue{ .bool = order != 0 },
                        .lt => ComptimeValue{ .bool = order < 0 },
                        .gt => ComptimeValue{ .bool = order > 0 },
                        .le => ComptimeValue{ .bool = order <= 0 },
                        .ge => ComptimeValue{ .bool = order >= 0 },
                        else => ComptimeValue{ .none = {} },
                    };
                },
                else => return ComptimeValue{ .none = {} },
            },
            else => return ComptimeValue{ .none = {} },
        }
    }

    /// The comptime value of a cast over a comptime operand (R52): the same
    /// conversion the runtime `as` performs, applied at compile time. Only the
    /// exact numeric conversions fold — int↔int with target-width wrapping and
    /// int→float; float↔float narrowing and enum tags stay runtime conversions.
    fn evalComptimeCast(self: *TypeChecker, node_idx: NodeIdx, c: anytype) ComptimeValue {
        const operand = self.evalComptime(c.operand);
        if (operand == .none) return ComptimeValue{ .none = {} };
        var target_ty = self.getNodeType(node_idx);
        if (target_ty == self.void_ty) target_ty = self.inferTypeRef(c.target);
        switch (self.castKind(self.getNodeType(c.operand), target_ty)) {
            .identity, .numeric => {},
            else => return ComptimeValue{ .none = {} },
        }
        switch (self.type_pool.get(target_ty)) {
            .int => |dst| {
                switch (operand) {
                    .int => |v| return ComptimeValue{ .int = self.wrapComptimeInt(v, dst.signed, dst.bits) },
                    .float => |v| {
                        if (v >= 9223372036854775808.0 or v < -9223372036854775808.0) return ComptimeValue{ .none = {} };
                        return ComptimeValue{ .int = self.wrapComptimeInt(@intFromFloat(v), dst.signed, dst.bits) };
                    },
                    else => return ComptimeValue{ .none = {} },
                }
            },
            .float => {
                switch (operand) {
                    .int => |v| return ComptimeValue{ .float = @floatFromInt(v) },
                    else => return ComptimeValue{ .none = {} },
                }
            },
            else => return ComptimeValue{ .none = {} },
        }
    }

    /// Reinterpret an i64 comptime value through a target integer's width and
    /// signedness: truncate to `bits`, then sign-extend when the target is
    /// signed — the comptime mirror of the runtime trunc/sext conversion.
    fn wrapComptimeInt(_: *TypeChecker, value: i64, signed: bool, bits: u16) i64 {
        const raw: u64 = @bitCast(value);
        if (bits >= 64) return @bitCast(raw);
        const shift: u6 = @intCast(64 - bits);
        const kept: u64 = raw << shift;
        if (signed) {
            const extended: i64 = @bitCast(kept);
            return extended >> shift;
        }
        return @bitCast(kept >> shift);
    }

    /// A `comptime if`: the condition is evaluated at compile time and only
    /// the branch it selects is type-checked and lowered (R23c).
    ///
    /// Specialization is the point of the construct, so the branch that is not
    /// taken is pruned: it is never checked and never emitted.
    fn inferComptimeIf(self: *TypeChecker, expr_idx: NodeIdx, if_idx: NodeIdx) TypeIdx {
        const i = self.arena.get(if_idx).if_expr;
        const cond = self.evalComptime(i.cond);
        var taken_then = false;
        switch (cond) {
            .bool => |ok| taken_then = ok,
            .none => self.errorAt(expr_idx, "a comptime condition must be known at compile time", .{}),
            else => self.errorAt(expr_idx, "a comptime condition must be a bool", .{}),
        }
        self.state.comptime_branches.put(self.allocator, if_idx, taken_then) catch @panic("OOM");

        const branch: NodeIdx = if (taken_then) i.then_body else (i.else_body orelse NodeIdx.none);
        var ty: TypeIdx = self.void_ty;
        if (branch != NodeIdx.none) ty = self.inferExprType(branch);
        self.setNodeType(if_idx, ty);
        return ty;
    }

    /// Type and interpret a value-producing comptime block. The final
    /// expression receives the surrounding expected type, just like an array
    /// or numeric literal outside a block.
    fn inferComptimeBlock(self: *TypeChecker, expr_idx: NodeIdx, block_idx: NodeIdx, expected: ?TypeIdx) TypeIdx {
        const previous = self.in_comptime;
        self.in_comptime = true;
        self.comptime_block_depth += 1;
        defer {
            self.comptime_block_depth -= 1;
            self.in_comptime = previous;
        }

        var result_ty = self.void_ty;
        const block = self.arena.get(block_idx);
        if (block.* == .block) {
            _ = self.pushBorrowScope(self.scopes.currentScope()) catch @panic("OOM");
            const statements = block.block.stmts.indices;
            for (statements, 0..) |stmt_idx, i| {
                if (i + 1 == statements.len and self.arena.get(stmt_idx).* == .expr_stmt) {
                    const value_idx = self.arena.get(stmt_idx).expr_stmt.expr;
                    result_ty = if (expected) |expected_ty|
                        self.inferExprTypeExpected(value_idx, expected_ty)
                    else
                        self.inferExprType(value_idx);
                    self.setNodeType(stmt_idx, self.void_ty);
                } else {
                    tryStd(self.checkStmt(stmt_idx));
                }
            }
            self.popBorrowScope();
        } else {
            tryStd(self.checkStmt(block_idx));
            result_ty = self.getNodeType(block_idx);
        }

        var value: ComptimeValue = .{ .none = {} };
        _ = self.evalComptimeBlock(block_idx, &value);
        if (value == .none and result_ty != self.void_ty) {
            self.errorAt(expr_idx, "comptime block result must be known at compile time", .{});
        }
        self.state.comptime_values.put(self.allocator, expr_idx, .{
            .value = value,
            .ty = result_ty,
        }) catch @panic("OOM");
        return result_ty;
    }

    /// The type a node denotes in type position: a generic parameter, a
    /// builtin type name, a struct or enum declaration, or an application of
    /// one. Null when the node does not denote a type.
    fn comptimeTypeArg(self: *TypeChecker, node_idx: NodeIdx) ?TypeIdx {
        const node = self.arena.get(node_idx);
        switch (node.*) {
            .identifier => |id| {
                const name = self.nameSlice(id);
                if (self.builtinTypeName(name)) |ty| return ty;
                const sym = self.scopes.lookup(name, self.scopes.currentScope()) orelse return null;
                switch (sym.kind) {
                    // A generic parameter stands for the type argument the
                    // instance was created with.
                    .generic_param => return sym.type_idx,
                    .struct_type, .enum_type => return self.resolveDeclType(sym.decl_node),
                    else => return null,
                }
            },
            .generic_app => {
                const ty = self.inferExprType(node_idx);
                return switch (self.type_pool.get(ty)) {
                    .struct_type, .applied_struct, .enum_type, .applied_enum => ty,
                    else => null,
                };
            },
            .index_access => |ia| {
                // A one-argument application of a generic type name.
                const base = self.arena.get(ia.object);
                if (base.* != .identifier) return null;
                const sym = self.scopes.lookup(self.nameSlice(base.identifier), self.scopes.currentScope()) orelse return null;
                if (sym.kind != .struct_type and sym.kind != .enum_type) return null;
                const ty = self.inferExprType(node_idx);
                return switch (self.type_pool.get(ty)) {
                    .struct_type, .applied_struct, .enum_type, .applied_enum => ty,
                    else => null,
                };
            },
            .fn_type, .array_type => return self.inferExprType(node_idx),
            .unary_op => |u| switch (u.op) {
                .ref, .mut_ref => {
                    const pointee = self.comptimeTypeArg(u.operand) orelse return null;
                    return self.type_pool.add(.{ .pointer = .{
                        .elem = pointee,
                        .mutable = u.op == .mut_ref,
                    } }) catch @panic("OOM");
                },
                else => return null,
            },
            else => return null,
        }
    }

    /// The text of a string literal node, without its surrounding quotes.
    fn stringLiteral(self: *const TypeChecker, node_idx: NodeIdx) ?[]const u8 {
        const node = self.arena.get(node_idx);
        if (node.* != .string_literal) return null;
        return self.stringContent(node.string_literal);
    }

    /// The source text of a string literal token, stripped of its quotes.
    ///
    /// The lexer keeps the quotes in the token's lexeme, so comptime string
    /// values (`@hasField`'s field name, `@assert`'s message) must be bare.
    fn stringContent(self: *const TypeChecker, ref: StringRef) []const u8 {
        const raw = ref.slice(self.source);
        if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') return raw[1 .. raw.len - 1];
        return raw;
    }

    /// The initializer of a named field of a struct literal.
    fn structInitFieldValue(self: *const TypeChecker, si: anytype, field_name: []const u8) ?NodeIdx {
        for (si.fields.indices) |field_idx| {
            const field = self.arena.get(field_idx).struct_init_field;
            if (std.mem.eql(u8, self.nameSlice(field.name), field_name)) return field.value;
        }
        return null;
    }

    /// Whether a type is a struct with the named field (R23a).
    fn structHasField(self: *TypeChecker, ty: TypeIdx, field_name: []const u8) bool {
        return switch (self.type_pool.get(ty)) {
            .struct_type => |decl| self.structFieldType(decl, field_name) != null,
            .applied_struct => |a| self.appliedFieldType(a.decl, a.args, field_name) != null,
            else => false,
        };
    }

    /// The type of a named field of a struct type.
    pub fn fieldTypeOf(self: *TypeChecker, ty: TypeIdx, field_name: []const u8) ?TypeIdx {
        return switch (self.type_pool.get(ty)) {
            .struct_type => |decl| self.structFieldType(decl, field_name),
            .applied_struct => |a| self.appliedFieldType(a.decl, a.args, field_name),
            else => null,
        };
    }

    /// The type of `@field(x, "name")`: the type of the named field of `x`.
    fn comptimeFieldType(self: *TypeChecker, node_idx: NodeIdx, cc: anytype) TypeIdx {
        if (cc.args.indices.len != 2) {
            self.errorAt(node_idx, "@field expects a value and a field name", .{});
            return self.void_ty;
        }
        const obj_ty = self.inferExprType(cc.args.indices[0]);
        const field = self.stringLiteral(cc.args.indices[1]) orelse {
            self.errorAt(node_idx, "@field expects a string field name", .{});
            return self.void_ty;
        };
        return self.fieldTypeOf(obj_ty, field) orelse {
            self.errorAt(node_idx, "'{s}' has no field '{s}'", .{ self.typeName(obj_ty), field });
            return self.void_ty;
        };
    }

    /// The byte size of a type (docs/semantics.md §3).
    fn sizeOfType(self: *const TypeChecker, ty: TypeIdx) i64 {
        return switch (self.type_pool.get(ty)) {
            .void => 0,
            .bool_type => 1,
            .int => |i| @divExact(i.bits, 8),
            .float => |f| switch (f) {
                .f16 => 2,
                .f32 => 4,
                .f64 => 8,
            },
            .pointer => 8,
            .function => 16,
            .struct_type => |decl| 8 * @as(i64, @intCast(structFieldCount(self.arena, decl))),
            .applied_struct => |a| 8 * @as(i64, @intCast(structFieldCount(self.arena, a.decl))),
            .enum_type => |decl| 8 * @as(i64, @intCast(enumPayloadSlots(self.arena, decl) + 1)),
            .applied_enum => |a| 8 * @as(i64, @intCast(enumPayloadSlots(self.arena, a.decl) + 1)),
            .array => |a| @as(i64, @intCast(a.size orelse 0)) * self.sizeOfType(a.elem),
            .slice => 16,
            .generic_param => 8,
            .type_value => 8,
            .applied_fn => 16,
            .inferred => 8,
        };
    }

    /// The natural alignment of a type (docs/semantics.md §3).
    fn alignOfType(self: *const TypeChecker, ty: TypeIdx) i64 {
        return switch (self.type_pool.get(ty)) {
            .bool_type => 1,
            .int => |i| if (i.bits <= 8) 1 else if (i.bits <= 16) 2 else if (i.bits <= 32) 4 else 8,
            .float => |f| switch (f) {
                .f16 => 2,
                .f32 => 4,
                .f64 => 8,
            },
            .type_value => 8,
            .applied_fn => 8,
            .inferred => 8,
            .void, .pointer, .function, .struct_type, .applied_struct, .enum_type, .applied_enum, .array, .slice, .generic_param => 8,
        };
    }

    /// Character literals denote exactly one byte, either directly or through
    /// one of the escapes shared with string literals.
    fn isValidCharLiteral(self: *const TypeChecker, ref: StringRef) bool {
        const raw = ref.slice(self.source);
        if (raw.len < 2) return false;
        const body = raw[1 .. raw.len - 1];
        if (body.len == 1) return body[0] != '\\';
        if (body.len != 2 or body[0] != '\\') return false;
        return switch (body[1]) {
            'n', 'r', 't', '0', '\\', '"', '\'' => true,
            else => false,
        };
    }

    /// The byte value of a character literal.
    fn charCode(self: *const TypeChecker, ref: StringRef) i64 {
        const raw = ref.slice(self.source);
        if (raw.len < 2) return 0;
        const body = raw[1 .. raw.len - 1];
        if (body.len == 0) return 0;
        if (body[0] != '\\') return body[0];
        if (body.len < 2) return 0;
        return switch (body[1]) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            '0' => 0,
            '\\' => '\\',
            '"' => '"',
            '\'' => '\'',
            else => body[1],
        };
    }

    /// Report a failed comptime constraint (R23b).
    ///
    /// A constraint that mentions a bound generic parameter is reported as a
    /// generic constraint failure naming the parameter and the type argument
    /// it was given; anything else uses the assertion's own message.
    fn reportConstraintFailure(self: *TypeChecker, node_idx: NodeIdx, cond: NodeIdx, message: []const u8) void {
        if (self.genericParamMention(cond)) |param_node| {
            const name = self.nameSlice(self.arena.get(param_node).identifier);
            const sym = self.scopes.lookup(name, self.scopes.currentScope());
            const arg_ty = if (sym) |s| s.type_idx else TypeIdx.none;
            const rendered = self.renderComptimeExpr(cond);
            self.errorAt(node_idx, "generic constraint not satisfied: {s} = {s} does not satisfy {s}", .{
                name, self.typeName(arg_ty), rendered,
            });
            self.constraint_failed = true;
            return;
        }
        if (message.len > 0) {
            self.errorAt(node_idx, "{s}", .{message});
        } else {
            self.errorAt(node_idx, "comptime assertion failed", .{});
        }
        self.constraint_failed = true;
    }

    /// The generic parameter an expression mentions, if any: an identifier
    /// that resolves to a generic parameter of the enclosing instance.
    fn genericParamMention(self: *TypeChecker, node_idx: NodeIdx) ?NodeIdx {
        const node = self.arena.get(node_idx);
        switch (node.*) {
            .identifier => |id| {
                const name = self.nameSlice(id);
                const sym = self.scopes.lookup(name, self.scopes.currentScope()) orelse return null;
                if (sym.kind != .generic_param) return null;
                return node_idx;
            },
            .binary_op => |b| {
                if (self.genericParamMention(b.left)) |n| return n;
                return self.genericParamMention(b.right);
            },
            .unary_op => |u| return self.genericParamMention(u.operand),
            .paren_expr => |p| return self.genericParamMention(p),
            .comptime_expr => |inner| return self.genericParamMention(inner),
            .comptime_call => |cc| {
                for (cc.args.indices) |arg| {
                    if (self.genericParamMention(arg)) |n| return n;
                }
                return null;
            },
            .field_access => |fa| return self.genericParamMention(fa.object),
            .index_access => |ia| {
                if (self.genericParamMention(ia.object)) |n| return n;
                return self.genericParamMention(ia.index);
            },
            .array_literal => |elements| {
                for (elements.indices) |element| {
                    if (self.genericParamMention(element)) |n| return n;
                }
                return null;
            },
            .array_type => |at| return self.genericParamMention(at.elem),
            .generic_app => |ga| {
                if (self.genericParamMention(ga.base)) |n| return n;
                for (ga.args.indices) |arg| {
                    if (self.genericParamMention(arg)) |n| return n;
                }
                return null;
            },
            .call => |c| {
                if (self.genericParamMention(c.func)) |n| return n;
                for (c.args.indices) |arg| {
                    if (self.genericParamMention(arg)) |n| return n;
                }
                return null;
            },
            .struct_init => |si| {
                for (si.fields.indices) |field_idx| {
                    const value = self.arena.get(field_idx).struct_init_field.value;
                    if (self.genericParamMention(value)) |n| return n;
                }
                return null;
            },
            .if_expr => |i| {
                if (self.genericParamMention(i.cond)) |n| return n;
                if (self.genericParamMention(i.then_body)) |n| return n;
                if (i.else_body) |else_body| {
                    if (self.genericParamMention(else_body)) |n| return n;
                }
                return null;
            },
            .pipeline => |p| {
                if (self.genericParamMention(p.lhs)) |n| return n;
                return self.genericParamMention(p.rhs);
            },
            .try_propagate, .move_expr, .deref, .unsafe_block => |inner| return self.genericParamMention(inner),
            .block => |b| {
                for (b.stmts.indices) |stmt| {
                    if (self.genericParamMention(stmt)) |n| return n;
                }
                return null;
            },
            else => return null,
        }
    }

    /// Render a comptime expression as source text, for a diagnostic: the
    /// constraint that failed is shown the way it was written.
    fn renderComptimeExpr(self: *TypeChecker, node_idx: NodeIdx) []const u8 {
        var len: usize = 0;
        self.renderComptimeExprInto(node_idx, &self.constraint_buf, &len);
        return self.constraint_buf[0..len];
    }

    fn renderComptimeExprInto(self: *TypeChecker, node_idx: NodeIdx, buf: []u8, len: *usize) void {
        const node = self.arena.get(node_idx);
        switch (node.*) {
            .identifier => |id| self.appendTo(buf, len, self.nameSlice(id)),
            .string_literal => |ref| self.appendTo(buf, len, self.nameSlice(ref)),
            .char_literal => |ref| self.appendTo(buf, len, self.nameSlice(ref)),
            .int_literal => |v| {
                var tmp: [24]u8 = undefined;
                self.appendTo(buf, len, std.fmt.bufPrint(&tmp, "{d}", .{v}) catch "0");
            },
            .float_literal => |v| {
                var tmp: [24]u8 = undefined;
                self.appendTo(buf, len, std.fmt.bufPrint(&tmp, "{d}", .{v}) catch "0");
            },
            .bool_literal => |v| self.appendTo(buf, len, if (v) "true" else "false"),
            .comptime_call => |cc| {
                self.appendTo(buf, len, "@");
                self.appendTo(buf, len, self.nameSlice(cc.name));
                self.appendTo(buf, len, "(");
                for (cc.args.indices, 0..) |arg, i| {
                    if (i > 0) self.appendTo(buf, len, ", ");
                    self.renderComptimeExprInto(arg, buf, len);
                }
                self.appendTo(buf, len, ")");
            },
            .paren_expr => |p| {
                self.appendTo(buf, len, "(");
                self.renderComptimeExprInto(p, buf, len);
                self.appendTo(buf, len, ")");
            },
            .binary_op => |b| {
                self.renderComptimeExprInto(b.left, buf, len);
                self.appendTo(buf, len, " ");
                self.appendTo(buf, len, binaryOpName(b.op));
                self.appendTo(buf, len, " ");
                self.renderComptimeExprInto(b.right, buf, len);
            },
            .unary_op => |u| {
                self.appendTo(buf, len, unaryOpName(u.op));
                self.renderComptimeExprInto(u.operand, buf, len);
            },
            .deref => |operand| {
                self.renderComptimeExprInto(operand, buf, len);
                self.appendTo(buf, len, ".*");
            },
            .comptime_expr => |inner| {
                self.appendTo(buf, len, "comptime ");
                self.renderComptimeExprInto(inner, buf, len);
            },
            .field_access => |fa| {
                self.renderComptimeExprInto(fa.object, buf, len);
                self.appendTo(buf, len, ".");
                self.appendTo(buf, len, self.nameSlice(fa.field));
            },
            .index_access => |ia| {
                self.renderComptimeExprInto(ia.object, buf, len);
                self.appendTo(buf, len, "[");
                self.renderComptimeExprInto(ia.index, buf, len);
                self.appendTo(buf, len, "]");
            },
            .generic_app => |ga| {
                self.renderComptimeExprInto(ga.base, buf, len);
                self.appendTo(buf, len, "[");
                for (ga.args.indices, 0..) |arg, i| {
                    if (i > 0) self.appendTo(buf, len, ", ");
                    self.renderComptimeExprInto(arg, buf, len);
                }
                self.appendTo(buf, len, "]");
            },
            .call => |c| {
                self.renderComptimeExprInto(c.func, buf, len);
                self.appendTo(buf, len, "(");
                for (c.args.indices, 0..) |arg, i| {
                    if (i > 0) self.appendTo(buf, len, ", ");
                    self.renderComptimeExprInto(arg, buf, len);
                }
                self.appendTo(buf, len, ")");
            },
            .if_expr => |i| {
                self.appendTo(buf, len, "if ");
                self.renderComptimeExprInto(i.cond, buf, len);
                self.appendTo(buf, len, " { ... }");
                if (i.else_body != null) self.appendTo(buf, len, " else { ... }");
            },
            .pipeline => |p| {
                self.renderComptimeExprInto(p.lhs, buf, len);
                self.appendTo(buf, len, " |> ");
                self.renderComptimeExprInto(p.rhs, buf, len);
            },
            .try_propagate => |inner| {
                self.renderComptimeExprInto(inner, buf, len);
                self.appendTo(buf, len, "?");
            },
            .move_expr => |inner| {
                self.appendTo(buf, len, "move ");
                self.renderComptimeExprInto(inner, buf, len);
            },
            .cast_expr => |c| {
                self.renderComptimeExprInto(c.operand, buf, len);
                self.appendTo(buf, len, " as ");
                self.renderComptimeExprInto(c.target, buf, len);
            },
            .fn_type => |ft| {
                self.appendTo(buf, len, "fn(");
                for (ft.params.indices, 0..) |arg, i| {
                    if (i > 0) self.appendTo(buf, len, ", ");
                    self.renderComptimeExprInto(arg, buf, len);
                }
                self.appendTo(buf, len, ") -> ");
                self.renderComptimeExprInto(ft.return_type, buf, len);
            },
            .block => {
                self.appendTo(buf, len, "{ ... }");
            },
            .struct_init => |si| {
                self.renderComptimeExprInto(si.ty, buf, len);
                self.appendTo(buf, len, "{ ... }");
            },
            else => self.appendTo(buf, len, "..."),
        }
    }

    /// Append text to a fixed buffer, dropping what does not fit.
    fn appendTo(_: *TypeChecker, buf: []u8, len: *usize, text: []const u8) void {
        const room = buf.len - len.*;
        const n = @min(room, text.len);
        @memcpy(buf[len.*..][0..n], text[0..n]);
        len.* += n;
    }

    fn hasEnclosingLoopLabel(self: *const TypeChecker, name: []const u8) bool {
        var i = self.loop_labels.items.len;
        while (i > self.loop_label_base) {
            i -= 1;
            const label = self.loop_labels.items[i] orelse continue;
            if (std.mem.eql(u8, name, self.nameSlice(label))) return true;
        }
        return false;
    }

    fn checkLoopBody(self: *TypeChecker, loop_idx: NodeIdx, body: NodeIdx, label: ?StringRef) anyerror!void {
        if (label) |new_label| {
            const name = self.nameSlice(new_label);
            if (self.hasEnclosingLoopLabel(name)) {
                self.errorAt(loop_idx, "duplicate loop label '{s}' in enclosing loop scope", .{name});
            }
        }
        self.loop_labels.append(self.allocator, label) catch @panic("OOM");
        defer self.loop_labels.items.len -= 1;
        try self.checkStmt(body);
    }

    fn checkStmt(self: *TypeChecker, stmt_idx: NodeIdx) anyerror!void {
        // A failed comptime constraint stops the check of the instance it was
        // found in (R23b).
        if (self.constraint_failed) return;
        const stmt = self.arena.get(stmt_idx);
        switch (stmt.*) {
            .block => |b| {
                _ = self.pushBorrowScope(self.scopes.currentScope()) catch @panic("OOM");
                for (b.stmts.indices) |inner| {
                    try self.checkStmt(inner);
                }
                self.popBorrowScope();
            },
            .let_stmt => |l| {
                var declared_ty: TypeIdx = self.void_ty;
                if (l.ty) |ty| {
                    declared_ty = self.inferTypeRef(ty);
                }
                self.setNodeType(stmt_idx, declared_ty);

                const has_concrete_annotation = l.ty != null and self.isConcrete(declared_ty);
                if (l.init_expr) |init_val| {
                    // Thread the annotation down so an unannotated closure whose
                    // parameter types only the annotation fixes still infers
                    // (R11b). Doing this instead of a plain `inferExprType`
                    // keeps a closure init from erroring before it sees the
                    // expected signature.
                    const init_ty = if (has_concrete_annotation)
                        self.inferExprTypeExpected(init_val, declared_ty)
                    else
                        self.inferExprType(init_val);
                    if (has_concrete_annotation) {
                        if (!self.typesEqual(declared_ty, init_ty)) {
                            self.reportTypeMismatch(stmt_idx, declared_ty, init_ty, "type mismatch: expected '{s}' but got '{s}'");
                        }
                    }
                    self.setNodeType(stmt_idx, init_ty);
                }

                self.recordStorage(stmt_idx);
                if (l.init_expr) |init_val| {
                    if (self.isComputedPointer(init_val)) {
                        self.computed_pointer_bindings.put(self.allocator, stmt_idx, {}) catch @panic("OOM");
                    }
                    if (self.localOrigin(init_val)) |origin| {
                        self.rememberBindingOrigin(stmt_idx, origin);
                    }
                }
                self.scopes.insert(self.nameSlice(l.name), .{
                    .name = l.name,
                    .kind = .local,
                    .decl_node = stmt_idx,
                    .type_idx = self.getNodeType(stmt_idx),
                }) catch @panic("OOM");
            },
            .return_stmt => |r| {
                if (r.value) |val| {
                    // `expected` is the already-fixed return type, or the
                    // placeholder itself while an unannotated closure's return
                    // type is still open.
                    const expected = self.pendingResolved(self.fn_ret_type);
                    const val_ty = if (self.isConcrete(expected))
                        self.inferExprTypeExpected(val, expected)
                    else
                        self.inferExprType(val);
                    // The first concrete `return x` in an unannotated closure
                    // fixes that closure's return type (R11c).
                    if (self.isInferred(self.fn_ret_type) and self.isConcrete(val_ty)) {
                        self.resolvePlaceholder(self.fn_ret_type, val_ty);
                    }
                    const fixed = self.pendingResolved(self.fn_ret_type);
                    if (!self.typesEqual(val_ty, fixed)) {
                        self.reportTypeMismatch(stmt_idx, fixed, val_ty, "return type mismatch: expected '{s}' but got '{s}'");
                    }
                    self.checkEscapeReturn(val);
                }
                self.setNodeType(stmt_idx, self.void_ty);
            },
            .break_stmt, .continue_stmt => |control| {
                const keyword = if (stmt.* == .break_stmt) "break" else "continue";
                if (control.label) |label| {
                    const name = self.nameSlice(label);
                    if (!self.hasEnclosingLoopLabel(name)) {
                        self.errorAt(stmt_idx, "'{s}' label '{s}' does not refer to an enclosing loop", .{ keyword, name });
                    }
                } else if (self.loop_labels.items.len == self.loop_label_base) {
                    self.errorAt(stmt_idx, "'{s}' used outside a loop", .{keyword});
                }
                self.setNodeType(stmt_idx, self.void_ty);
            },
            .unreachable_stmt => {
                self.setNodeType(stmt_idx, self.void_ty);
            },
            .expr_stmt => |e| {
                _ = self.inferExprType(e.expr);
                self.setNodeType(stmt_idx, self.void_ty);
            },
            .defer_stmt => |d| {
                _ = self.inferExprType(d.expr);
                self.setNodeType(stmt_idx, self.void_ty);
            },
            .if_expr => |i| {
                const cond_ty = self.inferExprType(i.cond);
                if (!self.typesEqual(cond_ty, self.bool_ty)) {
                    self.errorAt(stmt_idx, "if condition must be bool, got '{s}'", .{self.typeName(cond_ty)});
                }
                try self.checkStmt(i.then_body);
                if (i.else_body) |else_b| {
                    try self.checkStmt(else_b);
                }
                self.setNodeType(stmt_idx, self.void_ty);
            },
            .while_expr => |w| {
                const cond_ty = self.inferExprType(w.cond);
                if (!self.typesEqual(cond_ty, self.bool_ty)) {
                    self.errorAt(stmt_idx, "while condition must be bool, got '{s}'", .{self.typeName(cond_ty)});
                }
                try self.checkLoopBody(stmt_idx, w.body, w.label);
                self.setNodeType(stmt_idx, self.void_ty);
            },
            .for_range => |fr| {
                const start_ty = self.inferExprType(fr.start);
                const end_ty = if (self.type_pool.get(start_ty) == .int)
                    self.inferExprTypeExpected(fr.end, start_ty)
                else
                    self.inferExprType(fr.end);
                self.checkRangeBound(stmt_idx, start_ty);
                self.checkRangeBound(stmt_idx, end_ty);
                if (self.type_pool.get(start_ty) == .int and self.type_pool.get(end_ty) == .int and
                    !self.typesEqual(start_ty, end_ty))
                {
                    self.errorAt(stmt_idx, "range loop bounds must have the same integer type, got '{s}' and '{s}'", .{
                        self.typeName(start_ty), self.typeName(end_ty),
                    });
                }
                _ = self.pushBorrowScope(self.scopes.currentScope()) catch @panic("OOM");
                self.recordStorage(stmt_idx);
                self.scopes.insert(self.nameSlice(fr.var_name), .{
                    .name = fr.var_name,
                    .kind = .local,
                    .decl_node = stmt_idx,
                    .type_idx = if (self.type_pool.get(start_ty) == .int) start_ty else self.i32_ty,
                }) catch @panic("OOM");
                try self.checkLoopBody(stmt_idx, fr.body, fr.label);
                self.popBorrowScope();
                self.setNodeType(stmt_idx, self.void_ty);
            },
            .for_each => |fe| {
                const iter_ty = self.inferExprType(fe.iterable);
                const var_ty = self.forEachElemType(stmt_idx, iter_ty);
                _ = self.pushBorrowScope(self.scopes.currentScope()) catch @panic("OOM");
                self.recordStorage(stmt_idx);
                self.scopes.insert(self.nameSlice(fe.var_name), .{
                    .name = fe.var_name,
                    .kind = .local,
                    .decl_node = stmt_idx,
                    .type_idx = var_ty,
                }) catch @panic("OOM");
                try self.checkLoopBody(stmt_idx, fe.body, fe.label);
                self.popBorrowScope();
                self.setNodeType(stmt_idx, self.void_ty);
            },
            .match_expr => |m| {
                try self.checkMatchStmt(stmt_idx, m);
            },
            .fn_decl => {
                try self.ensureFnDeclChecked(stmt_idx);
            },
            else => {
                _ = self.inferExprType(stmt_idx);
            },
        }
    }

    fn inferExprType(self: *TypeChecker, expr_idx: NodeIdx) TypeIdx {
        // A comptime expression keeps both its value and its type: evaluating
        // it twice would repeat the diagnostics it produced.
        if (self.state.comptime_values.get(expr_idx)) |b| return b.ty;
        const prev = self.getNodeType(expr_idx);
        if (prev != self.void_ty) return prev;

        const expr = self.arena.get(expr_idx);
        const ty = self.inferExprTypeInner(expr_idx, expr);
        self.setNodeType(expr_idx, ty);
        _ = self.localOrigin(expr_idx);
        return ty;
    }

    fn inferGenericApp(self: *TypeChecker, expr_idx: NodeIdx, ga: anytype) TypeIdx {
        const base = self.inferExprType(ga.base);
        // Type arguments of the application (`Pair[i32, f64]` -> i32, f64).
        const arg_count = ga.args.indices.len;
        const args = self.allocator.alloc(TypeIdx, arg_count) catch @panic("OOM");
        defer self.allocator.free(args);
        for (ga.args.indices, 0..) |arg_idx, i| {
            args[i] = self.inferExprType(arg_idx);
        }
        return self.applyTypeArgs(expr_idx, base, args);
    }

    /// Apply type arguments to a generic struct or enum declaration
    /// (R19c/R25).
    fn applyTypeArgs(self: *TypeChecker, expr_idx: NodeIdx, base: TypeIdx, args: []const TypeIdx) TypeIdx {
        switch (self.type_pool.get(base)) {
            .struct_type => |decl_node| return self.applyToDecl(expr_idx, decl_node, args),
            .enum_type => |decl_node| return self.applyToDecl(expr_idx, decl_node, args),
            else => return base,
        }
    }

    /// Apply type arguments to a generic struct or enum declaration, checking
    /// the arity (R19c: all arguments have to be supplied).
    fn applyToDecl(self: *TypeChecker, expr_idx: NodeIdx, decl_node: NodeIdx, args: []const TypeIdx) TypeIdx {
        const decl = self.arena.get(decl_node);
        switch (decl.*) {
            .struct_decl => |s| {
                const gp_count = s.generic_params.indices.len;
                if (gp_count != args.len) {
                    self.errorAt(expr_idx, "struct expects {d} generic argument(s), got {d}", .{ gp_count, args.len });
                    return self.void_ty;
                }
                return self.appliedType(decl_node, args);
            },
            .enum_decl => |e| {
                const gp_count = e.generic_params.indices.len;
                if (gp_count != args.len) {
                    self.errorAt(expr_idx, "enum expects {d} generic argument(s), got {d}", .{ gp_count, args.len });
                    return self.void_ty;
                }
                return self.appliedType(decl_node, args);
            },
            else => return self.void_ty,
        }
    }

    /// The type of a generic application `Name[Args]` (R20b): the applied
    /// struct/enum type, memoized in the application cache so that
    /// `Option[i32]` used a hundred times is one `TypeIdx`.
    fn appliedType(self: *TypeChecker, decl_node: NodeIdx, args: []const TypeIdx) TypeIdx {
        const key = self.appKey(decl_node, args);
        if (self.state.instantiations.get(key)) |cached| return cached;
        const owned = self.allocator.alloc(TypeIdx, args.len) catch @panic("OOM");
        @memcpy(owned, args);
        const decl = self.arena.get(decl_node);
        const sem: SemType = switch (decl.*) {
            .enum_decl => .{ .applied_enum = .{ .decl = decl_node, .args = owned } },
            else => .{ .applied_struct = .{ .decl = decl_node, .args = owned } },
        };
        const applied = self.type_pool.add(sem) catch @panic("OOM");
        self.state.instantiations.put(self.allocator, key, applied) catch @panic("OOM");
        return applied;
    }

    /// The cache key of a type application: the declaration plus the
    /// structural hash of the type arguments, so that two sites naming the
    /// same instance land on the same key (R20a).
    fn appKey(self: *const TypeChecker, decl_node: NodeIdx, args: []const TypeIdx) u64 {
        var h: u64 = 0xcbf29ce484222325;
        h = (h ^ @as(u64, @backingInt(decl_node))) *% 0x100000001b3;
        for (args) |arg| {
            h = (h ^ generics_mod.typeHash(self.type_pool, arg)) *% 0x100000001b3;
        }
        return h;
    }

    /// A one-argument application of a generic type name: `Option[i32]`.
    ///
    /// The parser gives a one-argument application the same shape as an
    /// index, so this returns null when the base is not a generic type name
    /// and an ordinary index keeps its meaning.
    fn tryTypeApplication(self: *TypeChecker, expr_idx: NodeIdx, base: NodeIdx, arg: NodeIdx) ?TypeIdx {
        const base_node = self.arena.get(base);
        const sym = switch (base_node.*) {
            .identifier => |id| self.scopes.lookup(self.nameSlice(id), self.scopes.currentScope()) orelse return null,
            .field_access => self.moduleFieldSymbol(base) orelse return null,
            else => return null,
        };
        switch (sym.kind) {
            .struct_type, .enum_type => {},
            else => return null,
        }
        const decl = self.arena.get(sym.decl_node);
        const gp_count = switch (decl.*) {
            .struct_decl => |s| s.generic_params.indices.len,
            .enum_decl => |e| e.generic_params.indices.len,
            else => return null,
        };
        if (gp_count != 1) return null;

        const args = self.allocator.alloc(TypeIdx, 1) catch @panic("OOM");
        defer self.allocator.free(args);
        args[0] = self.inferExprType(arg);
        return self.applyToDecl(expr_idx, sym.decl_node, args);
    }

    fn inferExprTypeInner(self: *TypeChecker, expr_idx: NodeIdx, expr: *const Node) TypeIdx {
        switch (expr.*) {
            .int_literal => return self.i32_ty,
            .float_literal => return self.f64_ty,
            .string_literal => return self.string_ty,
            .char_literal => |ref| {
                if (!self.isValidCharLiteral(ref)) {
                    self.errorAt(expr_idx, "character literal must contain exactly one byte", .{});
                }
                return self.u8_ty;
            },
            .bool_literal => return self.bool_ty,
            .null_literal => return self.void_ty,
            .identifier => |id| {
                const name = self.nameSlice(id);
                if (self.builtinTypeName(name)) |ty| return ty;
                if (ast.findEnumVariant(self.arena, self.source, self.module_node, name)) |vi| {
                    return self.resolveDeclType(vi.enum_decl);
                }
                if (self.scopes.lookup(name, self.scopes.currentScope())) |sym| {
                    // Forward global references are checked on demand. An
                    // active check marks a cycle; returning its provisional
                    // type here lets the evaluator report that cycle instead
                    // of recursively inferring the same initializer forever.
                    if (sym.kind == .global and sym.type_idx == TypeIdx.none) {
                        if (self.state.global_check_states.get(sym.decl_node) == .checking) {
                            return self.getNodeType(sym.decl_node);
                        }
                        self.checkGlobalDecl(sym.decl_node) catch {};
                        const checked = self.scopes.lookup(name, self.scopes.currentScope()) orelse return self.void_ty;
                        if (checked.type_idx != TypeIdx.none) return checked.type_idx;
                    }
                    // A read of a closure parameter whose type is still being
                    // inferred joins that parameter's unification set (R11b).
                    if (sym.kind == .param) {
                        if (self.pending.get(sym.decl_node)) |p| {
                            return p.resolved orelse p.placeholder;
                        }
                    }
                    if (sym.type_idx != TypeIdx.none) {
                        return sym.type_idx;
                    }
                    return self.resolveDeclType(sym.decl_node);
                }
                return self.void_ty;
            },
            .binary_op => |b| return self.inferBinaryType(expr_idx, b, null),
            .unary_op => |u| {
                const operand_ty = self.inferExprType(u.operand);
                if (u.op == .ref or u.op == .mut_ref) {
                    if (!self.in_type_ref) self.checkAddressOf(expr_idx, u.op, u.operand);
                    return self.type_pool.add(.{ .pointer = .{
                        .elem = operand_ty,
                        .mutable = u.op == .mut_ref,
                    } }) catch @panic("OOM");
                }
                self.checkUnaryOperandType(expr_idx, u.op, operand_ty);
                return operand_ty;
            },
            .deref => |operand| {
                const operand_ty = self.inferExprType(operand);
                if (self.unsafe_depth == 0 and self.isComputedPointer(operand)) {
                    self.errorAt(expr_idx, "dereferencing a computed pointer requires an 'unsafe' block", .{});
                }
                return switch (self.type_pool.get(operand_ty)) {
                    .pointer => |ptr| ptr.elem,
                    else => blk: {
                        self.errorAt(expr_idx, "cannot dereference non-reference type '{s}'", .{self.typeName(operand_ty)});
                        break :blk self.void_ty;
                    },
                };
            },
            .call => |c| {
                return self.inferCallType(expr_idx, c);
            },
            .field_access => |fa| {
                if (self.moduleSymbolForField(expr_idx) != null) {
                    const sym = self.moduleFieldSymbol(expr_idx) orelse return self.void_ty;
                    switch (sym.kind) {
                        .struct_type, .enum_type => return self.resolveDeclType(sym.decl_node),
                        else => {
                            self.errorAt(expr_idx, "module member access requires a type or a direct function call", .{});
                            return self.void_ty;
                        },
                    }
                }
                const obj_ty = self.inferExprType(fa.object);
                const obj_sem_type = self.type_pool.get(obj_ty);
                if (self.isBuiltinLenField(fa)) return self.i32_ty;
                switch (obj_sem_type) {
                    .struct_type => |decl_node| {
                        if (self.structFieldType(decl_node, self.nameSlice(fa.field))) |ft| {
                            return ft;
                        }
                        const s = self.arena.get(decl_node).struct_decl;
                        self.errorAt(expr_idx, "struct '{s}' has no field '{s}'", .{
                            self.nameSlice(s.name), self.nameSlice(fa.field),
                        });
                        return self.void_ty;
                    },
                    .applied_struct => |a| {
                        if (self.appliedFieldType(a.decl, a.args, self.nameSlice(fa.field))) |ft| {
                            return ft;
                        }
                        const s = self.arena.get(a.decl).struct_decl;
                        self.errorAt(expr_idx, "struct '{s}' has no field '{s}'", .{
                            self.nameSlice(s.name), self.nameSlice(fa.field),
                        });
                        return self.void_ty;
                    },
                    .pointer => |ptr| {
                        const elem_type = self.type_pool.get(ptr.elem);
                        switch (elem_type) {
                            .struct_type => |decl_node| {
                                if (self.structFieldType(decl_node, self.nameSlice(fa.field))) |ft| {
                                    return ft;
                                }
                                self.errorAt(expr_idx, "struct has no field '{s}'", .{self.nameSlice(fa.field)});
                                return self.void_ty;
                            },
                            .applied_struct => |a| {
                                if (self.appliedFieldType(a.decl, a.args, self.nameSlice(fa.field))) |ft| {
                                    return ft;
                                }
                                self.errorAt(expr_idx, "struct has no field '{s}'", .{self.nameSlice(fa.field)});
                                return self.void_ty;
                            },
                            else => {},
                        }
                        self.errorAt(expr_idx, "cannot access field on non-struct type", .{});
                        return self.void_ty;
                    },
                    else => {
                        self.errorAt(expr_idx, "cannot access field on type '{s}'", .{self.typeName(obj_ty)});
                        return self.void_ty;
                    },
                }
            },
            .index_access => |ia| {
                // A range in brackets produces a view rather than one element.
                if (self.arena.get(ia.index).* == .range_expr) {
                    return self.inferSliceType(expr_idx, ia);
                }
                // A one-argument application of a generic type name
                // (`Option[i32]`) is not an index: it denotes the type
                // itself (R19c).
                if (self.tryTypeApplication(expr_idx, ia.object, ia.index)) |ty| return ty;
                const obj_ty = self.inferExprType(ia.object);
                _ = self.inferExprType(ia.index);
                self.checkArrayIndex(expr_idx, obj_ty, ia.index);
                return self.inferElementType(expr_idx, obj_ty);
            },
            .array_literal => |elements| return self.inferArrayLiteral(expr_idx, elements, null),
            .array_type => |at| {
                const elem = self.inferTypeRef(at.elem);
                return self.arrayTypeFromParts(expr_idx, at.size, elem);
            },
            .generic_app => |ga| {
                return self.inferGenericApp(expr_idx, ga);
            },
            .paren_expr => |p| {
                return self.inferExprType(p);
            },
            .fn_type => |ft| {
                const params = self.allocator.alloc(TypeIdx, ft.params.indices.len) catch @panic("OOM");
                defer self.allocator.free(params);
                for (ft.params.indices, 0..) |param_ty, i| {
                    params[i] = self.inferTypeRef(param_ty);
                }
                return self.functionType(params, self.inferTypeRef(ft.return_type));
            },
            .fn_ref => |id| {
                const name = self.nameSlice(id);
                const sym = self.scopes.lookup(name, self.scopes.currentScope());
                if (sym == null or sym.?.kind != .function) {
                    self.errorAt(expr_idx, "'{s}' is not a function", .{name});
                    return self.void_ty;
                }
                return self.fnSignatureType(sym.?.decl_node);
            },
            .struct_init => |si| {
                return self.inferStructInit(expr_idx, si);
            },
            .range_expr => |r| {
                if (r.start != .none) _ = self.inferExprType(r.start);
                if (r.end != .none) _ = self.inferExprType(r.end);
                return self.i32_ty;
            },
            .closure => |cl| {
                return self.inferClosureType(expr_idx, cl, null);
            },
            .comptime_block => |inner| {
                return self.inferComptimeBlock(expr_idx, inner, null);
            },
            .comptime_expr => |inner| {
                const prev_comptime = self.in_comptime;
                self.in_comptime = true;
                const inner_node = self.arena.get(inner);
                if (inner_node.* == .if_expr) {
                    // A `comptime if` picks its branch at compile time, so the
                    // branch that is not taken is never checked (R23c).
                    const ty = self.inferComptimeIf(expr_idx, inner);
                    self.in_comptime = prev_comptime;
                    return ty;
                }
                const ty = self.inferExprType(inner);
                self.in_comptime = prev_comptime;
                const value = self.evalComptime(inner);
                if (value != .none) {
                    self.state.comptime_values.put(self.allocator, expr_idx, .{ .value = value, .ty = ty }) catch @panic("OOM");
                } else if (self.comptime_block_depth == 0) {
                    self.errorAt(expr_idx, "comptime expression must be known at compile time", .{});
                }
                return ty;
            },
            .comptime_call => |cc| {
                return self.inferComptimeCall(expr_idx, cc);
            },
            .unsafe_block => |inner| {
                // The block is an ordinary scope; only the unsafe-only
                // operations it permits are special (R50).
                self.unsafe_depth += 1;
                const ty = self.inferExprType(inner);
                self.unsafe_depth -= 1;
                return ty;
            },
            .pipeline => |p| {
                return self.inferPipeline(expr_idx, p);
            },
            .try_propagate => |inner| return self.inferPropagate(expr_idx, inner),
            .move_expr => |inner| return self.inferExprType(inner),
            .cast_expr => |c| return self.inferCast(expr_idx, c),
            .region_expr => |r| {
                if (r.allocator) |alloc_ty| {
                    _ = self.inferExprType(alloc_ty);
                    self.errorAt(expr_idx, "custom region allocators are not supported; omit the allocator annotation", .{});
                }
                self.active_regions.append(self.allocator, .{
                    .node = expr_idx,
                    .depth = self.scopes.depth(self.scopes.currentScope()) + 1,
                }) catch @panic("OOM");
                defer self.active_regions.items.len -= 1;
                tryStd(self.checkStmt(r.body));
                return self.void_ty;
            },
            .block => |b| {
                tryStd(self.checkStmt(expr_idx));
                if (b.stmts.indices.len > 0) {
                    const last = self.arena.get(b.stmts.indices[b.stmts.indices.len - 1]);
                    if (last.* == .expr_stmt) {
                        return self.inferExprType(last.expr_stmt.expr);
                    }
                    return self.getNodeType(b.stmts.indices[b.stmts.indices.len - 1]);
                }
                return self.void_ty;
            },
            .if_expr => |i| {
                const cond_ty = self.inferExprType(i.cond);
                if (!self.typesEqual(cond_ty, self.bool_ty)) {
                    self.errorAt(expr_idx, "if condition must be bool", .{});
                }
                const then_ty = self.inferExprType(i.then_body);
                var else_ty: TypeIdx = self.void_ty;
                if (i.else_body) |else_b| {
                    else_ty = self.inferExprType(else_b);
                }
                if (!self.typesEqual(then_ty, else_ty)) {
                    if (i.else_body != null) {
                        self.errorAt(expr_idx, "if branches have different types", .{});
                    }
                }
                return then_ty;
            },
            .match_expr => |m| {
                const scrut_ty = self.inferExprType(m.scrutinee);
                var result_ty: TypeIdx = self.void_ty;
                const scrut_sem = self.type_pool.get(scrut_ty);
                if (scrut_sem == .enum_type) {
                    const enum_node = scrut_sem.enum_type;
                    for (m.arms.indices) |arm_idx| {
                        result_ty = tryStdTy(self.checkEnumArm(arm_idx, enum_node, &.{}));
                    }
                } else if (scrut_sem == .applied_enum) {
                    const enum_node = scrut_sem.applied_enum.decl;
                    const args = scrut_sem.applied_enum.args;
                    for (m.arms.indices) |arm_idx| {
                        result_ty = tryStdTy(self.checkEnumArm(arm_idx, enum_node, args));
                    }
                } else {
                    for (m.arms.indices) |arm_idx| {
                        const arm = self.arena.get(arm_idx);
                        _ = self.inferExprType(arm.match_arm.pattern);
                        self.checkMatchGuard(arm_idx);
                        result_ty = self.inferExprType(arm.match_arm.body);
                    }
                }
                return result_ty;
            },
            .while_expr, .for_range, .for_each => {
                self.errorAt(expr_idx, "loops in expression position are not supported", .{});
                return self.void_ty;
            },
            .let_stmt,
            .return_stmt,
            .break_stmt,
            .continue_stmt,
            .unreachable_stmt,
            .expr_stmt,
            .defer_stmt,
            => {
                self.errorAt(expr_idx, "a statement cannot be used as a value", .{});
                return self.void_ty;
            },
            .fn_decl, .test_decl, .struct_decl, .enum_decl, .import_decl, .module => {
                self.errorAt(expr_idx, "a declaration cannot be used as a value", .{});
                return self.void_ty;
            },
            .param, .field, .enum_variant, .match_arm, .struct_init_field => {
                self.errorAt(expr_idx, "syntax node '{s}' cannot be used as a value", .{@tagName(expr.*)});
                return self.void_ty;
            },
        }
    }

    /// Type a binary expression, optionally with the type expected from its
    /// surrounding context. Integer literals adopt that type directly; typed
    /// operands are never implicitly converted to it.
    fn inferBinaryType(self: *TypeChecker, expr_idx: NodeIdx, b: anytype, expected: ?TypeIdx) TypeIdx {
        if (b.op == .assign or b.op == .add_assign or b.op == .sub_assign or
            b.op == .mul_assign or b.op == .div_assign)
        {
            const left_raw = self.inferExprType(b.left);
            // The left side supplies the right side's expected type. Keep the
            // dedicated null diagnostic in one place rather than reporting it
            // once here and once in expected-type inference.
            const right_raw = if (self.isConcrete(left_raw) and self.arena.get(b.right).* != .null_literal)
                self.inferExprTypeExpected(b.right, left_raw)
            else
                self.inferExprType(b.right);
            const unified = self.unifyOperands(left_raw, right_raw);
            const left_ty = unified.left;
            const right_ty = unified.right;

            self.checkAssignmentTarget(b.left);
            self.checkEscapeAssignment(b.left, b.right);
            self.markComputedPointerAssignment(b.left, b.right);
            const null_rejected = self.rejectNullForReference(b.right, left_ty);
            if (!null_rejected and !self.typesEqual(left_ty, right_ty)) {
                self.reportTypeMismatch(expr_idx, left_ty, right_ty, "assignment type mismatch: '{s}' and '{s}'");
            }
            return left_ty;
        }

        // Propagate an unresolved closure-parameter placeholder between the
        // operands before comparing them (R11b, "unification only").
        const unified = self.inferBinaryOperands(b, expected);
        const left_ty = unified.left;
        const right_ty = unified.right;

        if (b.op == .eq or b.op == .ne or b.op == .lt or b.op == .gt or
            b.op == .le or b.op == .ge)
        {
            if (!self.typesEqual(left_ty, right_ty)) {
                self.reportTypeMismatch(expr_idx, left_ty, right_ty, "comparison of incompatible types: '{s}' and '{s}'");
            }
            return self.bool_ty;
        }

        if (b.op == .and_op or b.op == .or_op) {
            if (!self.typesEqual(left_ty, self.bool_ty)) {
                self.errorAt(expr_idx, "logical op requires bool operands", .{});
            }
            return self.bool_ty;
        }

        const left_sem = self.type_pool.get(left_ty);
        const right_sem = self.type_pool.get(right_ty);
        if (self.isStringType(left_ty) or self.isStringType(right_ty)) {
            if (!self.typesEqual(left_ty, right_ty)) {
                self.reportTypeMismatch(expr_idx, left_ty, right_ty, "binary op type mismatch: '{s}' and '{s}'");
                return left_ty;
            }
            if (b.op == .add) return left_ty;
            self.errorAt(expr_idx, "operator '{s}' is not defined for String operands; use '+' for concatenation or a comparison", .{binaryOpName(b.op)});
            return left_ty;
        }
        if (left_sem == .pointer or right_sem == .pointer) {
            if (b.op != .add and b.op != .sub) {
                self.errorAt(expr_idx, "operator '{s}' is not defined for pointer operands", .{binaryOpName(b.op)});
            } else if (left_sem != .pointer or right_sem != .int) {
                self.errorAt(expr_idx, "pointer arithmetic requires a pointer on the left and an integer offset, got '{s}' and '{s}'", .{
                    self.typeName(left_ty), self.typeName(right_ty),
                });
            }
            return left_ty;
        }

        if (!self.typesEqual(left_ty, right_ty)) {
            self.reportTypeMismatch(expr_idx, left_ty, right_ty, "binary op type mismatch: '{s}' and '{s}'");
        }

        if (b.op == .range) return self.i32_ty;
        return left_ty;
    }

    /// Infer both operands. A surrounding numeric type flows through numeric
    /// operators; otherwise a literal-only operand adopts its typed sibling's
    /// numeric type in either source order.
    fn inferBinaryOperands(self: *TypeChecker, b: anytype, expected: ?TypeIdx) UnifiedPair {
        if (expected) |expected_ty| {
            if (binaryPropagatesExpected(b.op) and self.isNumericType(expected_ty)) {
                const left = self.inferExprTypeExpected(b.left, expected_ty);
                const right = self.inferExprTypeExpected(b.right, expected_ty);
                return self.unifyOperands(left, right);
            }
        }

        const left_literal = self.isNumericLiteralExpression(b.left);
        const right_literal = self.isNumericLiteralExpression(b.right);
        if (left_literal != right_literal) {
            if (left_literal) {
                const right = self.inferExprType(b.right);
                const left = self.inferLiteralSibling(b.left, right);
                return self.unifyOperands(left, right);
            }
            const left = self.inferExprType(b.left);
            const right = self.inferLiteralSibling(b.right, left);
            return self.unifyOperands(left, right);
        }

        const left = self.inferExprType(b.left);
        const right = self.inferExprType(b.right);
        return self.unifyOperands(left, right);
    }

    fn inferLiteralSibling(self: *TypeChecker, literal: NodeIdx, sibling_ty: TypeIdx) TypeIdx {
        if (self.isNumericType(sibling_ty)) {
            return self.inferExprTypeExpected(literal, sibling_ty);
        }
        return self.inferExprType(literal);
    }

    fn isNumericType(self: *const TypeChecker, ty: TypeIdx) bool {
        return switch (self.type_pool.get(ty)) {
            .int, .float => true,
            else => false,
        };
    }

    fn checkUnaryOperandType(self: *TypeChecker, expr_idx: NodeIdx, op: ast.UnaryOp, operand_ty: TypeIdx) void {
        const sem = self.type_pool.get(operand_ty);
        switch (op) {
            .neg => switch (sem) {
                .int, .float, .inferred, .generic_param, .void => {},
                else => self.errorAt(expr_idx, "operator '-' requires a numeric operand, got '{s}'", .{self.typeName(operand_ty)}),
            },
            .not => switch (sem) {
                .bool_type, .inferred, .generic_param, .void => {},
                else => self.errorAt(expr_idx, "operator '!' requires a bool operand, got '{s}'", .{self.typeName(operand_ty)}),
            },
            .bit_not => switch (sem) {
                .int, .inferred, .generic_param, .void => {},
                else => self.errorAt(expr_idx, "operator '~' requires an integer operand, got '{s}'", .{self.typeName(operand_ty)}),
            },
            .ref, .mut_ref => {},
        }
    }

    /// `String` is the source-level alias for a byte slice. There is no
    /// separate string semantic type or descriptor layout.
    pub fn isStringType(self: *const TypeChecker, ty: TypeIdx) bool {
        const sem = self.type_pool.get(ty);
        if (sem != .slice) return false;
        const elem = self.type_pool.get(sem.slice);
        return elem == .int and !elem.int.signed and elem.int.bits == 8;
    }

    /// Whether this expression consists only of numeric literals and operators
    /// whose result can adopt an expected numeric type. Casts deliberately stop
    /// the walk: their result type is already explicit.
    fn isNumericLiteralExpression(self: *const TypeChecker, expr_idx: NodeIdx) bool {
        return switch (self.arena.get(expr_idx).*) {
            .int_literal, .float_literal => true,
            .paren_expr => |inner| self.isNumericLiteralExpression(inner),
            .unary_op => |u| (u.op == .neg or u.op == .bit_not) and self.isNumericLiteralExpression(u.operand),
            .binary_op => |b| binaryPropagatesExpected(b.op) and
                self.isNumericLiteralExpression(b.left) and
                self.isNumericLiteralExpression(b.right),
            else => false,
        };
    }

    fn reportTypeMismatch(
        self: *TypeChecker,
        expr_idx: NodeIdx,
        left_ty: TypeIdx,
        right_ty: TypeIdx,
        comptime fallback_fmt: []const u8,
    ) void {
        const left_sem = self.type_pool.get(left_ty);
        const right_sem = self.type_pool.get(right_ty);
        if (left_sem == .int and right_sem == .int) {
            if (left_sem.int.bits != right_sem.int.bits) {
                self.errorAt(expr_idx, "integer widths differ, use `as` to convert explicitly ('{s}' and '{s}')", .{
                    self.typeName(left_ty), self.typeName(right_ty),
                });
            } else {
                self.errorAt(expr_idx, "integer signedness differs, use `as` to convert explicitly ('{s}' and '{s}')", .{
                    self.typeName(left_ty), self.typeName(right_ty),
                });
            }
            return;
        }
        self.errorAt(expr_idx, fallback_fmt, .{ self.typeName(left_ty), self.typeName(right_ty) });
    }

    fn inferTypeRef(self: *TypeChecker, expr_idx: NodeIdx) TypeIdx {
        const prev = self.in_type_ref;
        self.in_type_ref = true;
        defer self.in_type_ref = prev;
        return self.inferExprType(expr_idx);
    }

    fn arrayTypeFromParts(self: *TypeChecker, expr_idx: NodeIdx, size_node: NodeIdx, elem: TypeIdx) TypeIdx {
        if (size_node == .none) {
            return self.type_pool.add(.{ .slice = elem }) catch @panic("OOM");
        }
        var size: u64 = 0;
        _ = self.inferExprType(size_node);
        switch (self.evalComptime(size_node)) {
            .int => |value| {
                if (value < 0) {
                    self.errorAt(expr_idx, "array length must be non-negative", .{});
                } else {
                    size = @intCast(value);
                }
            },
            else => self.errorAt(expr_idx, "array length must be a comptime integer", .{}),
        }
        return self.type_pool.add(.{ .array = .{ .elem = elem, .size = size } }) catch @panic("OOM");
    }

    fn inferArrayLiteral(self: *TypeChecker, expr_idx: NodeIdx, elements: NodeList, expected: ?TypeIdx) TypeIdx {
        if (expected) |expected_ty| {
            const expected_sem = self.type_pool.get(expected_ty);
            if (expected_sem == .array) {
                const expected_array = expected_sem.array;
                const expected_len = expected_array.size orelse 0;
                if (elements.indices.len != expected_len) {
                    self.errorAt(expr_idx, "array length mismatch: expected {d} element(s), got {d}", .{
                        expected_len, elements.indices.len,
                    });
                }
                for (elements.indices, 0..) |element, i| {
                    const got = self.inferArrayElementExpected(element, expected_array.elem);
                    if (!self.typesEqual(expected_array.elem, got)) {
                        self.errorAt(element, "array element {d} expects '{s}' but got '{s}'", .{
                            i, self.typeName(expected_array.elem), self.typeName(got),
                        });
                    }
                }
                return expected_ty;
            }
        }

        if (elements.indices.len == 0) {
            self.errorAt(expr_idx, "cannot infer the element type of an empty array literal; add a type annotation", .{});
            return self.void_ty;
        }

        const elem_ty = self.inferExprType(elements.indices[0]);
        for (elements.indices[1..], 1..) |element, i| {
            const got = self.inferExprTypeExpected(element, elem_ty);
            if (!self.typesEqual(elem_ty, got)) {
                self.errorAt(element, "array element {d} has type '{s}'; expected '{s}'", .{
                    i, self.typeName(got), self.typeName(elem_ty),
                });
            }
        }
        return self.type_pool.add(.{ .array = .{
            .elem = elem_ty,
            .size = elements.indices.len,
        } }) catch @panic("OOM");
    }

    fn inferArrayElementExpected(self: *TypeChecker, element: NodeIdx, expected: TypeIdx) TypeIdx {
        const node = self.arena.get(element);
        const expected_sem = self.type_pool.get(expected);
        const literal_matches = (node.* == .int_literal and expected_sem == .int) or
            (node.* == .float_literal and expected_sem == .float);
        if (literal_matches) {
            self.setNodeType(element, expected);
            return expected;
        }
        return self.inferExprTypeExpected(element, expected);
    }

    /// The `function` type for a signature. `params` is copied into a slice
    /// owned by the type pool.
    fn functionType(self: *TypeChecker, params: []const TypeIdx, return_type: TypeIdx) TypeIdx {
        const owned = self.allocator.alloc(TypeIdx, params.len) catch @panic("OOM");
        @memcpy(owned, params);
        return self.type_pool.add(.{ .function = .{
            .param_types = owned,
            .return_type = return_type,
        } }) catch @panic("OOM");
    }

    /// The `function` type of a declared `fn`, built from its parameters and
    /// return annotation. The reference itself carries no capture environment.
    fn fnSignatureType(self: *TypeChecker, fn_idx: NodeIdx) TypeIdx {
        if (self.foreignChecker(fn_idx)) |checker_value| {
            var checker = checker_value;
            defer checker.deinit();
            return checker.fnSignatureType(fn_idx);
        }
        const f = self.arena.get(fn_idx).fn_decl;
        const params = self.allocator.alloc(TypeIdx, f.params.indices.len) catch @panic("OOM");
        defer self.allocator.free(params);
        for (f.params.indices, 0..) |param_idx, i| {
            const param = self.arena.get(param_idx);
            params[i] = self.inferTypeRef(param.param.ty);
        }
        const return_type: TypeIdx = if (f.return_type) |ret| self.inferTypeRef(ret) else self.void_ty;
        return self.functionType(params, return_type);
    }

    // ========================================================================
    // Casts (`expr as T`, docs/semantics.md R52)
    // ========================================================================

    /// Type `operand as Target`: the result is the target type, checked against
    /// the legal conversion matrix. An unresolved operand (a closure
    /// placeholder) is accepted permissively, mirroring R11b comparisons.
    fn inferCast(self: *TypeChecker, expr_idx: NodeIdx, c: anytype) TypeIdx {
        const operand_ty = self.inferExprType(c.operand);
        const target_ty = self.inferTypeRef(c.target);
        const operand_sem = self.type_pool.get(operand_ty);
        // An unresolved operand or target stays permissive (R11b): the cast
        // produces the target type and unification resolves the rest.
        if (operand_sem == .inferred or self.type_pool.get(target_ty) == .inferred) return target_ty;

        switch (self.castKind(operand_ty, target_ty)) {
            .invalid => self.errorAt(expr_idx, "invalid cast from '{s}' to '{s}': expected a numeric/enum conversion or an unsafe pointer, pointer-width integer, or same-size scalar bitcast", .{
                self.typeName(operand_ty), self.typeName(target_ty),
            }),
            .ptr_to_int, .int_to_ptr, .bitcast => if (self.unsafe_depth == 0) {
                self.errorAt(expr_idx, "cast from '{s}' to '{s}' requires an 'unsafe' block", .{
                    self.typeName(operand_ty), self.typeName(target_ty),
                });
            },
            else => {},
        }
        return target_ty;
    }

    /// Classify the legal cast matrix (R52/R52a). Equal-width f32/f64 and
    /// integer conversions are bitcasts rather than numeric conversions;
    /// differing widths retain ordinary `sitofp`/`fptosi` behavior.
    pub fn castKind(self: *const TypeChecker, operand_ty: TypeIdx, target_ty: TypeIdx) CastKind {
        if (self.typesEqual(operand_ty, target_ty)) return .identity;
        const operand_sem = self.type_pool.get(operand_ty);
        const target_sem = self.type_pool.get(target_ty);

        if (operand_sem == .pointer and (target_ty == self.usize_ty or target_ty == self.isize_ty)) {
            return .ptr_to_int;
        }
        if ((operand_ty == self.usize_ty or operand_ty == self.isize_ty) and target_sem == .pointer) {
            return .int_to_ptr;
        }
        if (operand_sem == .pointer and target_sem == .pointer) return .bitcast;

        const operand_is_num = operand_sem == .int or operand_sem == .float;
        const target_is_num = target_sem == .int or target_sem == .float;
        if (operand_is_num and target_is_num) {
            if (operand_sem == .float and operand_sem.float != .f16 and target_sem == .int and
                floatBits(operand_sem.float) == target_sem.int.bits) return .bitcast;
            if (operand_sem == .int and target_sem == .float and target_sem.float != .f16 and
                operand_sem.int.bits == floatBits(target_sem.float)) return .bitcast;
            return .numeric;
        }

        // An enum value converts to its tag: a plain integer type reads the
        // variant index the aggregate carries in its first slot.
        const operand_is_enum = operand_sem == .enum_type or operand_sem == .applied_enum;
        if (operand_is_enum and target_sem == .int) return .enum_tag;
        return .invalid;
    }

    // ========================================================================
    // Inference and unification (R11b)
    // ========================================================================

    /// A fresh unresolved placeholder. Each call makes a distinct `TypeIdx`, so
    /// it can stand for exactly one binder in the inference maps.
    fn freshInferred(self: *TypeChecker) TypeIdx {
        return self.type_pool.add(.inferred) catch @panic("OOM");
    }

    /// Register a binder whose type is not yet known: a closure parameter node,
    /// or a closure node for its inferred return type.
    fn registerPending(self: *TypeChecker, binder: NodeIdx, name: StringRef, kind: PendingKind) TypeIdx {
        const placeholder = self.freshInferred();
        self.pending.put(self.allocator, binder, .{
            .placeholder = placeholder,
            .name = name,
            .kind = kind,
        }) catch @panic("OOM");
        self.pending_by_type.put(self.allocator, placeholder, binder) catch @panic("OOM");
        return placeholder;
    }

    /// Give a placeholder a concrete type the first time one is unified against
    /// it, and rewrite every cached node type that still names it so later reads
    /// see the concrete type (R11b, "unification only"). Resolution is
    /// first-wins: a later unify against an already-resolved binder is ignored.
    fn resolvePlaceholder(self: *TypeChecker, placeholder: TypeIdx, concrete: TypeIdx) void {
        if (!self.isInferred(placeholder) or !self.isConcrete(concrete)) return;
        if (self.pending_by_type.get(placeholder)) |binder| {
            if (self.pending.getPtr(binder)) |p| {
                if (p.resolved != null) return;
                p.resolved = concrete;
            }
        }
        for (self.state.node_types.items) |*nt| {
            if (nt.* == placeholder) nt.* = concrete;
        }
    }

    fn isInferred(self: *const TypeChecker, ty: TypeIdx) bool {
        return self.type_pool.get(ty) == .inferred;
    }

    /// The concrete type a binder's placeholder resolved to, or `ty` itself when
    /// it is not an unresolved placeholder. Lets a reader that still holds the
    /// placeholder compare against the fixed type.
    fn pendingResolved(self: *const TypeChecker, ty: TypeIdx) TypeIdx {
        if (!self.isInferred(ty)) return ty;
        const binder = self.pending_by_type.get(ty) orelse return ty;
        const p = self.pending.get(binder) orelse return ty;
        return p.resolved orelse ty;
    }

    /// Whether a type is known well enough to unify or thread. `.inferred` is
    /// the only not-yet-known type; every other `SemType` is concrete.
    fn isConcrete(self: *const TypeChecker, ty: TypeIdx) bool {
        return !self.isInferred(ty);
    }

    /// Propagate an unresolved placeholder between two operands: if one side is
    /// pending and the other concrete, the placeholder adopts the concrete type
    /// (R11b, "unification only"). A pair of unresolved placeholders stays
    /// unresolved, which is what makes an untypable closure body an error.
    fn unifyOperands(self: *TypeChecker, left_ty: TypeIdx, right_ty: TypeIdx) UnifiedPair {
        if (self.isInferred(left_ty) and self.isConcrete(right_ty)) {
            self.resolvePlaceholder(left_ty, right_ty);
            return .{ .left = right_ty, .right = right_ty };
        }
        if (self.isInferred(right_ty) and self.isConcrete(left_ty)) {
            self.resolvePlaceholder(right_ty, left_ty);
            return .{ .left = left_ty, .right = left_ty };
        }
        return .{ .left = left_ty, .right = right_ty };
    }

    fn isBuiltinLenField(self: *TypeChecker, fa: anytype) bool {
        if (!std.mem.eql(u8, self.nameSlice(fa.field), "len")) return false;
        var sem = self.type_pool.get(self.getNodeType(fa.object));
        if (sem == .pointer) sem = self.type_pool.get(sem.pointer.elem);
        return sem == .slice;
    }

    /// The module-level binding at the root of a direct lvalue, if any.
    /// References introduce caller-owned storage and therefore stop the walk.
    fn globalForLvalue(self: *TypeChecker, expr_idx: NodeIdx) ?NodeIdx {
        const node = self.arena.get(expr_idx);
        return switch (node.*) {
            .identifier => |id| blk: {
                const sym = self.scopes.lookup(self.nameSlice(id), self.scopes.currentScope()) orelse break :blk null;
                break :blk if (sym.kind == .global) sym.decl_node else null;
            },
            .field_access => |fa| if (self.type_pool.get(self.getNodeType(fa.object)) == .pointer)
                null
            else
                self.globalForLvalue(fa.object),
            .index_access => |ia| if (self.type_pool.get(self.getNodeType(ia.object)) == .pointer)
                null
            else
                self.globalForLvalue(ia.object),
            .paren_expr => |inner| self.globalForLvalue(inner),
            else => null,
        };
    }

    /// Reject writes to immutable globals, slice expressions, read-only
    /// builtin fields, and writes through shared references.
    fn checkAssignmentTarget(self: *TypeChecker, target: NodeIdx) void {
        if (self.globalForLvalue(target)) |decl_idx| {
            const global = self.arena.get(decl_idx).let_stmt;
            if (!global.mutable) {
                self.errorAt(target, "cannot assign to immutable global '{s}'", .{self.nameSlice(global.name)});
                return;
            }
        }
        const node = self.arena.get(target);
        if (node.* == .index_access and self.arena.get(node.index_access.index).* == .range_expr) {
            self.errorAt(target, "cannot assign to a slice expression", .{});
            return;
        }
        if (node.* == .field_access and self.isBuiltinLenField(node.field_access)) {
            self.errorAt(target, "cannot assign to read-only '.len'", .{});
            return;
        }
        if (node.* != .deref) return;
        const reference_ty = self.inferExprType(node.deref);
        const sem = self.type_pool.get(reference_ty);
        if (sem == .pointer and !sem.pointer.mutable) {
            self.errorAt(target, "cannot write through a shared reference; use '&mut' to mutate the pointee", .{});
        }
    }

    fn pushBorrowScope(self: *TypeChecker, parent: ?u32) !u32 {
        return self.scopes.pushScope(parent);
    }

    fn popBorrowScope(self: *TypeChecker) void {
        const scope = self.scopes.currentScope();
        var kept: usize = 0;
        for (self.active_borrows.items) |borrow| {
            if (borrow.scope == scope) continue;
            self.active_borrows.items[kept] = borrow;
            kept += 1;
        }
        self.active_borrows.items.len = kept;
        self.scopes.popScope();
    }

    fn sameBorrowPlace(a: BorrowPlace, b: BorrowPlace) bool {
        return a.storage == b.storage and a.indirect == b.indirect;
    }

    fn createBorrow(self: *TypeChecker, place: BorrowPlace, kind: BorrowKind, site: NodeIdx) void {
        const borrow = Borrow{
            .place = place,
            .kind = kind,
            .site = site,
            .scope = self.scopes.currentScope(),
        };
        var i = self.active_borrows.items.len;
        while (i > 0) {
            i -= 1;
            const previous = self.active_borrows.items[i];
            if (!sameBorrowPlace(place, previous.place)) continue;
            if (kind == .shared and previous.kind == .shared) continue;
            self.reportBorrowConflict(borrow, previous);
            break;
        }
        self.active_borrows.append(self.allocator, borrow) catch @panic("OOM");
    }

    fn reportBorrowConflict(self: *TypeChecker, borrow: Borrow, previous: Borrow) void {
        const conflict = BorrowConflict{ .site = borrow.site, .previous = previous.site };
        const gop = self.borrow_conflicts.getOrPut(self.allocator, conflict) catch @panic("OOM");
        if (gop.found_existing) return;

        const name = self.storageName(borrow.place.storage);
        if (diag.locationFromNode(self.arena, self.source, previous.site)) |previous_loc| {
            self.errorAt(borrow.site, "cannot use {s} borrow of '{s}': {s} borrow at {d}:{d} is still live until its scope exits", .{
                borrow.kind.name(), name, previous.kind.name(), previous_loc.line, previous_loc.column,
            });
        } else {
            self.errorAt(borrow.site, "cannot use {s} borrow of '{s}': a {s} borrow is still live until its scope exits", .{
                borrow.kind.name(), name, previous.kind.name(),
            });
        }

        if (diag.locationFromNode(self.arena, self.source, borrow.site)) |borrow_loc| {
            self.noteAt(previous.site, "conflicting {s} borrow of '{s}' is here; the {s} borrow at {d}:{d} overlaps it", .{
                previous.kind.name(), name, borrow.kind.name(), borrow_loc.line, borrow_loc.column,
            });
        } else {
            self.noteAt(previous.site, "conflicting {s} borrow of '{s}' is here and overlaps the later borrow", .{
                previous.kind.name(), name,
            });
        }
    }

    /// Compare all reference-typed arguments pairwise. Address-of expressions
    /// are already scope-live borrows; this also catches passing an existing
    /// reference value twice without creating a second borrow AST node.
    fn checkCallBorrowConflicts(self: *TypeChecker, args: []const NodeIdx) void {
        var checked: std.ArrayListUnmanaged(Borrow) = .empty;
        defer checked.deinit(self.allocator);

        for (args) |arg| {
            const sem = self.type_pool.get(self.getNodeType(arg));
            if (sem != .pointer) continue;
            const place = self.referenceTarget(arg) orelse continue;
            const borrow = Borrow{
                .place = place,
                .kind = if (sem.pointer.mutable) .exclusive else .shared,
                .site = arg,
                .scope = self.scopes.currentScope(),
            };
            for (checked.items) |previous| {
                if (!sameBorrowPlace(place, previous.place)) continue;
                if (borrow.kind == .shared and previous.kind == .shared) continue;
                self.reportBorrowConflict(borrow, previous);
                break;
            }
            checked.append(self.allocator, borrow) catch @panic("OOM");
        }
    }

    /// The storage addressed by an lvalue, keyed by its root binding.
    fn borrowPlaceForLvalue(self: *TypeChecker, expr_idx: NodeIdx) ?BorrowPlace {
        const node = self.arena.get(expr_idx);
        return switch (node.*) {
            .identifier => |id| blk: {
                const sym = self.scopes.lookup(self.nameSlice(id), self.scopes.currentScope()) orelse
                    break :blk null;
                if (sym.kind != .local and sym.kind != .param and sym.kind != .global) break :blk null;
                break :blk BorrowPlace{ .storage = sym.decl_node };
            },
            .field_access => |fa| if (self.type_pool.get(self.getNodeType(fa.object)) == .pointer)
                self.referenceTarget(fa.object)
            else
                self.borrowPlaceForLvalue(fa.object),
            .index_access => |ia| if (self.type_pool.get(self.getNodeType(ia.object)) == .pointer)
                self.referenceTarget(ia.object)
            else
                self.borrowPlaceForLvalue(ia.object),
            .deref => |operand| self.referenceTarget(operand),
            .paren_expr => |inner| self.borrowPlaceForLvalue(inner),
            else => null,
        };
    }

    /// The storage pointed to by a reference value. Known local origins are
    /// canonicalized to the original binding; otherwise the reference binding
    /// and dereference depth form a conservative caller-owned identity.
    fn referenceTarget(self: *TypeChecker, expr_idx: NodeIdx) ?BorrowPlace {
        if (self.localOrigin(expr_idx)) |origin| {
            return .{ .storage = origin.storage };
        }
        const node = self.arena.get(expr_idx);
        return switch (node.*) {
            .identifier => |id| blk: {
                const sym = self.scopes.lookup(self.nameSlice(id), self.scopes.currentScope()) orelse
                    break :blk null;
                if (sym.kind != .local and sym.kind != .param) break :blk null;
                break :blk BorrowPlace{ .storage = sym.decl_node, .indirect = 1 };
            },
            .unary_op => |u| switch (u.op) {
                .ref, .mut_ref => self.borrowPlaceForLvalue(u.operand),
                else => null,
            },
            .deref => |operand| blk: {
                const base = self.referenceTarget(operand) orelse break :blk null;
                break :blk BorrowPlace{ .storage = base.storage, .indirect = base.indirect + 1 };
            },
            .paren_expr, .move_expr, .comptime_expr, .try_propagate => |inner| self.referenceTarget(inner),
            else => null,
        };
    }

    fn recordStorage(self: *TypeChecker, decl_idx: NodeIdx) void {
        const depth = self.scopes.depth(self.scopes.currentScope());
        self.storage_depths.put(self.allocator, decl_idx, depth) catch @panic("OOM");
    }

    fn storageName(self: *const TypeChecker, storage: NodeIdx) []const u8 {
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

    fn originForStorage(self: *TypeChecker, storage: NodeIdx) BorrowOrigin {
        const depth = self.storage_depths.get(storage) orelse
            self.scopes.depth(self.scopes.currentScope());
        return .{ .storage = storage, .depth = depth };
    }

    fn currentRegionOrigin(self: *TypeChecker) ?BorrowOrigin {
        if (self.active_regions.items.len == 0) return null;
        const region = self.active_regions.items[self.active_regions.items.len - 1];
        return .{ .storage = region.node, .depth = region.depth, .kind = .region };
    }

    fn deepestOrigin(a: ?BorrowOrigin, b: ?BorrowOrigin) ?BorrowOrigin {
        const left = a orelse return b;
        const right = b orelse return a;
        return if (right.depth > left.depth) right else left;
    }

    fn regionName(self: *const TypeChecker, origin: BorrowOrigin) []const u8 {
        return self.nameSlice(self.arena.get(origin.storage).region_expr.name);
    }

    /// Mark every closure/fn-reference literal that can produce this escaping
    /// fn value. Their captures are copied directly into storage outside all
    /// regions active at the literal site. A captured local address or other
    /// region-owned value still makes the escape invalid.
    fn markRegionEscapingFnValue(self: *TypeChecker, expr_idx: NodeIdx) bool {
        const sem = self.type_pool.get(self.getNodeType(expr_idx));
        if (sem != .function and sem != .applied_fn) return false;

        const node = self.arena.get(expr_idx);
        switch (node.*) {
            .closure => |cl| {
                for (cl.env.indices) |capture| {
                    const origin = self.binding_origins.get(capture) orelse continue;
                    if (origin.kind == .local) return false;
                    const capture_node = self.arena.get(capture);
                    if (capture_node.* != .let_stmt) return false;
                    const init_expr = capture_node.let_stmt.init_expr orelse return false;
                    if (!self.markRegionEscapingFnValue(init_expr)) return false;
                }
                self.state.region_escaping_fn_values.put(self.allocator, expr_idx, {}) catch @panic("OOM");
                return true;
            },
            .fn_ref => {
                self.state.region_escaping_fn_values.put(self.allocator, expr_idx, {}) catch @panic("OOM");
                return true;
            },
            .identifier => |id| {
                const sym = self.scopes.lookup(self.nameSlice(id), self.scopes.currentScope()) orelse return false;
                if (sym.kind != .local) return false;
                const decl = self.arena.get(sym.decl_node);
                if (decl.* != .let_stmt) return false;
                const init_expr = decl.let_stmt.init_expr orelse return false;
                return self.markRegionEscapingFnValue(init_expr);
            },
            .paren_expr, .move_expr => |inner| return self.markRegionEscapingFnValue(inner),
            .if_expr => |i| {
                const then_ok = self.markRegionEscapingFnValue(i.then_body);
                const else_ok = if (i.else_body) |else_body|
                    self.markRegionEscapingFnValue(else_body)
                else
                    false;
                return then_ok and else_ok;
            },
            .match_expr => |m| {
                var all_ok = true;
                for (m.arms.indices) |arm_idx| {
                    if (!self.markRegionEscapingFnValue(self.arena.get(arm_idx).match_arm.body)) all_ok = false;
                }
                return all_ok;
            },
            .block => |b| {
                if (b.stmts.indices.len == 0) return false;
                const last = self.arena.get(b.stmts.indices[b.stmts.indices.len - 1]);
                if (last.* != .expr_stmt) return false;
                return self.markRegionEscapingFnValue(last.expr_stmt.expr);
            },
            else => return false,
        }
    }

    fn rememberBindingOrigin(self: *TypeChecker, binding: NodeIdx, origin: BorrowOrigin) void {
        if (self.binding_origins.getPtr(binding)) |current| {
            if (origin.depth > current.depth) current.* = origin;
            return;
        }
        self.binding_origins.put(self.allocator, binding, origin) catch @panic("OOM");
    }

    /// Whether an expression denotes storage whose address can be taken.
    /// A reference operand need not itself be an lvalue: `&factory().*` and
    /// `&ptr.field` name the pointee's storage, not the reference temporary.
    fn isLvalue(self: *TypeChecker, expr_idx: NodeIdx) bool {
        const node = self.arena.get(expr_idx);
        return switch (node.*) {
            .identifier => |id| blk: {
                const sym = self.scopes.lookup(self.nameSlice(id), self.scopes.currentScope()) orelse
                    break :blk false;
                break :blk sym.kind == .local or sym.kind == .param or sym.kind == .global;
            },
            .field_access => |fa| !self.isBuiltinLenField(fa) and
                (self.type_pool.get(self.getNodeType(fa.object)) == .pointer or self.isLvalue(fa.object)),
            .index_access => |ia| self.arena.get(ia.index).* != .range_expr and
                (self.type_pool.get(self.getNodeType(ia.object)) == .pointer or self.isLvalue(ia.object)),
            .deref => |operand| self.type_pool.get(self.getNodeType(operand)) == .pointer,
            .paren_expr => |inner| self.isLvalue(inner),
            else => false,
        };
    }

    fn throughSharedReference(self: *TypeChecker, expr_idx: NodeIdx) bool {
        const node = self.arena.get(expr_idx);
        return switch (node.*) {
            .deref => |operand| blk: {
                const sem = self.type_pool.get(self.getNodeType(operand));
                break :blk sem == .pointer and !sem.pointer.mutable;
            },
            .field_access => |fa| blk: {
                const sem = self.type_pool.get(self.getNodeType(fa.object));
                if (sem == .pointer and !sem.pointer.mutable) break :blk true;
                break :blk self.throughSharedReference(fa.object);
            },
            .index_access => |ia| blk: {
                const sem = self.type_pool.get(self.getNodeType(ia.object));
                if (sem == .pointer and !sem.pointer.mutable) break :blk true;
                break :blk self.throughSharedReference(ia.object);
            },
            .paren_expr => |inner| self.throughSharedReference(inner),
            else => false,
        };
    }

    fn checkAddressOf(self: *TypeChecker, expr_idx: NodeIdx, op: ast.UnaryOp, operand: NodeIdx) void {
        const valid_lvalue = self.isLvalue(operand);
        if (!valid_lvalue) {
            self.errorAt(expr_idx, "cannot take the address of an rvalue; address-of requires an lvalue", .{});
        }
        const through_shared = op == .mut_ref and self.throughSharedReference(operand);
        if (through_shared) {
            self.errorAt(expr_idx, "cannot take an exclusive reference through a shared reference", .{});
        }
        if (op == .mut_ref) {
            if (self.globalForLvalue(operand)) |decl_idx| {
                const global = self.arena.get(decl_idx).let_stmt;
                if (!global.mutable) {
                    self.errorAt(expr_idx, "cannot take an exclusive reference to immutable global '{s}'", .{self.nameSlice(global.name)});
                    return;
                }
            }
        }
        if (!valid_lvalue or through_shared) return;
        if (self.borrowPlaceForLvalue(operand)) |place| {
            self.createBorrow(place, if (op == .mut_ref) .exclusive else .shared, expr_idx);
        }
    }

    fn checkEscapeReturn(self: *TypeChecker, value: NodeIdx) void {
        const origin = self.localOrigin(value) orelse return;
        if (origin.kind == .region) {
            // A closure with only lifetime-safe captures can be constructed in
            // storage outside every active region. All other region-derived
            // values would dangle as soon as the return path resets the arena.
            if (self.markRegionEscapingFnValue(value)) return;
            self.errorAt(value, "value referencing region '{s}' cannot outlive the region through return", .{
                self.regionName(origin),
            });
            return;
        }
        self.errorAt(value, "reference to local '{s}' escapes its block through return", .{
            self.storageName(origin.storage),
        });
    }

    fn checkEscapePropagation(self: *TypeChecker, site: NodeIdx, operand: NodeIdx, error_payload_ty: TypeIdx) void {
        if (!self.typeCanCarryReference(error_payload_ty)) return;
        const origin = self.localOrigin(operand) orelse return;
        if (origin.kind == .region) {
            self.errorAt(site, "value referencing region '{s}' cannot outlive the region through error propagation", .{
                self.regionName(origin),
            });
        } else {
            self.errorAt(site, "reference to local '{s}' escapes its block through error propagation", .{
                self.storageName(origin.storage),
            });
        }
    }

    fn checkEscapeAssignment(self: *TypeChecker, target: NodeIdx, value: NodeIdx) void {
        const origin = self.localOrigin(value) orelse return;
        const destination = self.addressOrigin(target) orelse {
            if (origin.kind == .region) {
                self.errorAt(value, "value referencing region '{s}' escapes its region through assignment to longer-lived storage", .{
                    self.regionName(origin),
                });
            } else {
                self.errorAt(value, "reference to local '{s}' escapes its block through assignment to longer-lived storage", .{
                    self.storageName(origin.storage),
                });
            }
            return;
        };
        if (origin.depth > destination.depth) {
            if (origin.kind == .region) {
                // A lifetime-safe closure can instead construct both of its
                // records outside every active region. The destination then
                // carries no region origin of its own.
                if (self.markRegionEscapingFnValue(value)) return;
                self.errorAt(value, "value referencing region '{s}' escapes its region through assignment to longer-lived storage", .{
                    self.regionName(origin),
                });
            } else {
                self.errorAt(value, "reference to local '{s}' escapes its block through assignment to longer-lived storage", .{
                    self.storageName(origin.storage),
                });
            }
            return;
        }
        self.rememberBindingOrigin(destination.storage, origin);
    }

    /// The local storage an lvalue addresses. For a dereference or a field/index
    /// through a reference, this is the pointee's origin rather than the storage
    /// of the reference value itself.
    fn addressOrigin(self: *TypeChecker, expr_idx: NodeIdx) ?BorrowOrigin {
        const node = self.arena.get(expr_idx);
        return switch (node.*) {
            .identifier => |id| blk: {
                const sym = self.scopes.lookup(self.nameSlice(id), self.scopes.currentScope()) orelse
                    break :blk null;
                if (sym.kind != .local and sym.kind != .param) break :blk null;
                break :blk self.originForStorage(sym.decl_node);
            },
            .field_access => |fa| if (self.type_pool.get(self.getNodeType(fa.object)) == .pointer)
                self.localOrigin(fa.object)
            else
                self.addressOrigin(fa.object),
            .index_access => |ia| if (self.type_pool.get(self.getNodeType(ia.object)) == .pointer)
                self.localOrigin(ia.object)
            else
                self.addressOrigin(ia.object),
            .deref => |operand| self.localOrigin(operand),
            .paren_expr => |inner| self.addressOrigin(inner),
            else => null,
        };
    }

    /// Find one local-storage address carried by a value. Keeping the deepest
    /// origin per binding makes the analysis conservative without a lifetime
    /// annotation or a flow-sensitive borrow checker.
    fn localOrigin(self: *TypeChecker, expr_idx: NodeIdx) ?BorrowOrigin {
        if (self.expression_origins.get(expr_idx)) |origin| return origin;
        if (!self.typeCanCarryReference(self.getNodeType(expr_idx))) return null;
        const node = self.arena.get(expr_idx);
        const result = switch (node.*) {
            .identifier => |id| blk: {
                const sym = self.scopes.lookup(self.nameSlice(id), self.scopes.currentScope()) orelse
                    break :blk null;
                break :blk self.binding_origins.get(sym.decl_node);
            },
            .unary_op => |u| switch (u.op) {
                .ref, .mut_ref => self.addressOrigin(u.operand),
                else => null,
            },
            .deref => |operand| blk: {
                const address = self.localOrigin(operand) orelse break :blk null;
                break :blk self.binding_origins.get(address.storage);
            },
            .field_access => |fa| blk: {
                if (self.type_pool.get(self.getNodeType(fa.object)) != .pointer) {
                    break :blk self.localOrigin(fa.object);
                }
                const base = self.localOrigin(fa.object) orelse break :blk null;
                break :blk self.binding_origins.get(base.storage);
            },
            .index_access => |ia| blk: {
                const object_sem = self.type_pool.get(self.getNodeType(ia.object));
                if (self.arena.get(ia.index).* == .range_expr) {
                    // A view of array storage carries the array's origin. A
                    // subslice keeps the origin already carried by its slice.
                    if (object_sem == .array) break :blk self.addressOrigin(ia.object);
                    if (object_sem == .pointer and self.type_pool.get(object_sem.pointer.elem) == .array) {
                        break :blk self.localOrigin(ia.object);
                    }
                }
                if (object_sem != .pointer) break :blk self.localOrigin(ia.object);
                const base = self.localOrigin(ia.object) orelse break :blk null;
                break :blk self.binding_origins.get(base.storage);
            },
            .paren_expr, .move_expr, .comptime_expr, .try_propagate, .unsafe_block => |inner| self.localOrigin(inner),
            .binary_op => |b| blk: {
                // Concatenation allocates a fresh descriptor and byte range in
                // the currently active arena, even when both inputs are static.
                if (b.op == .add and self.isStringType(self.getNodeType(expr_idx))) {
                    break :blk self.currentRegionOrigin();
                }
                break :blk deepestOrigin(self.localOrigin(b.right), self.localOrigin(b.left));
            },
            .call => |c| blk: {
                var argument_origin: ?BorrowOrigin = null;
                for (c.args.indices) |arg| {
                    argument_origin = deepestOrigin(argument_origin, self.localOrigin(arg));
                }
                // Variant construction itself uses ordinary value storage. Any
                // region origin in a payload was already propagated above.
                const callee = self.arena.get(c.func);
                if (callee.* == .identifier and
                    ast.findEnumVariant(self.arena, self.source, self.module_node, self.nameSlice(callee.identifier)) != null)
                {
                    break :blk argument_origin;
                }
                // A plain reference result may simply be caller-owned storage.
                // Aggregate/fn results are conservative: any callee can allocate
                // into its caller's dynamically active region.
                if (self.type_pool.get(self.getNodeType(expr_idx)) == .pointer) break :blk argument_origin;
                break :blk deepestOrigin(argument_origin, self.currentRegionOrigin());
            },
            .cast_expr => |c| blk: {
                if (self.localOrigin(c.operand)) |origin| break :blk origin;
                const kind = self.castKind(self.getNodeType(c.operand), self.getNodeType(expr_idx));
                if (kind == .int_to_ptr) break :blk self.currentRegionOrigin();
                break :blk null;
            },
            .fn_ref => self.currentRegionOrigin(),
            .struct_init => |si| blk: {
                var field_origin: ?BorrowOrigin = null;
                for (si.fields.indices) |field_idx| {
                    const value = self.arena.get(field_idx).struct_init_field.value;
                    field_origin = deepestOrigin(field_origin, self.localOrigin(value));
                }
                break :blk field_origin;
            },
            .array_literal => |elements| blk: {
                var element_origin: ?BorrowOrigin = null;
                for (elements.indices) |element| {
                    element_origin = deepestOrigin(element_origin, self.localOrigin(element));
                }
                break :blk element_origin;
            },
            .if_expr => |i| deepestOrigin(
                self.localOrigin(i.then_body),
                if (i.else_body) |else_body| self.localOrigin(else_body) else null,
            ),
            .match_expr => |m| blk: {
                var arm_origin: ?BorrowOrigin = null;
                for (m.arms.indices) |arm_idx| {
                    const body = self.arena.get(arm_idx).match_arm.body;
                    arm_origin = deepestOrigin(arm_origin, self.localOrigin(body));
                }
                break :blk arm_origin;
            },
            .pipeline => |p| deepestOrigin(self.localOrigin(p.rhs), self.localOrigin(p.lhs)),
            .closure => |cl| blk: {
                var capture_origin: ?BorrowOrigin = null;
                for (cl.env.indices) |capture| {
                    capture_origin = deepestOrigin(capture_origin, self.binding_origins.get(capture));
                }
                // Both the fn-value record and a nonempty env record allocate
                // in the active region unless this literal is later proven to
                // need the escaping placement.
                break :blk deepestOrigin(capture_origin, self.currentRegionOrigin());
            },
            .block => |b| blk: {
                if (b.stmts.indices.len == 0) break :blk null;
                const last = self.arena.get(b.stmts.indices[b.stmts.indices.len - 1]);
                if (last.* != .expr_stmt) break :blk null;
                break :blk self.localOrigin(last.expr_stmt.expr);
            },
            else => null,
        };
        if (result) |origin| {
            self.expression_origins.put(self.allocator, expr_idx, origin) catch @panic("OOM");
        }
        return result;
    }

    /// Whether an expression carries a pointer produced by arithmetic or an
    /// unsafe integer/pointer bitcast. Local aliases are tracked
    /// flow-insensitively; function boundaries retain the ordinary reference
    /// type used by parameter and return checking.
    fn isComputedPointer(self: *TypeChecker, expr_idx: NodeIdx) bool {
        const node = self.arena.get(expr_idx);
        return switch (node.*) {
            .identifier => |id| blk: {
                const sym = self.scopes.lookup(self.nameSlice(id), self.scopes.currentScope()) orelse break :blk false;
                break :blk self.computed_pointer_bindings.contains(sym.decl_node);
            },
            .binary_op => |b| (b.op == .add or b.op == .sub) and
                self.type_pool.get(self.getNodeType(expr_idx)) == .pointer,
            .cast_expr => |c| switch (self.castKind(self.getNodeType(c.operand), self.getNodeType(expr_idx))) {
                .int_to_ptr, .bitcast => self.type_pool.get(self.getNodeType(expr_idx)) == .pointer,
                else => false,
            },
            .paren_expr, .move_expr, .comptime_expr, .try_propagate, .unsafe_block => |inner| self.isComputedPointer(inner),
            .if_expr => |i| self.isComputedPointer(i.then_body) or
                (if (i.else_body) |else_body| self.isComputedPointer(else_body) else false),
            .match_expr => |m| blk: {
                for (m.arms.indices) |arm_idx| {
                    if (self.isComputedPointer(self.arena.get(arm_idx).match_arm.body)) break :blk true;
                }
                break :blk false;
            },
            .block => |b| blk: {
                if (b.stmts.indices.len == 0) break :blk false;
                const last = self.arena.get(b.stmts.indices[b.stmts.indices.len - 1]);
                if (last.* != .expr_stmt) break :blk false;
                break :blk self.isComputedPointer(last.expr_stmt.expr);
            },
            else => false,
        };
    }

    fn markComputedPointerAssignment(self: *TypeChecker, target: NodeIdx, value: NodeIdx) void {
        if (!self.isComputedPointer(value)) return;
        const node = self.arena.get(target);
        switch (node.*) {
            .identifier => |id| {
                const sym = self.scopes.lookup(self.nameSlice(id), self.scopes.currentScope()) orelse return;
                self.computed_pointer_bindings.put(self.allocator, sym.decl_node, {}) catch @panic("OOM");
            },
            .paren_expr => |inner| self.markComputedPointerAssignment(inner, value),
            else => {},
        }
    }

    fn typeCanCarryReference(self: *const TypeChecker, ty: TypeIdx) bool {
        return switch (self.type_pool.get(ty)) {
            .pointer,
            .struct_type,
            .applied_struct,
            .enum_type,
            .applied_enum,
            .array,
            .slice,
            .function,
            .applied_fn,
            => true,
            else => false,
        };
    }

    /// Plain references are non-null. The `null` literal keeps its existing
    /// unit meaning in contexts that do not expect a reference.
    fn rejectNullForReference(self: *TypeChecker, expr_idx: NodeIdx, expected: TypeIdx) bool {
        const node = self.arena.get(expr_idx);
        if (node.* != .null_literal or self.type_pool.get(expected) != .pointer) return false;
        self.errorAt(expr_idx, "'null' cannot be used as a non-null reference", .{});
        self.setNodeType(expr_idx, expected);
        return true;
    }

    /// Infer `expr_idx` with an expected type, threading it into closure params,
    /// fixed-length array literals, and numeric literal expressions (R53).
    /// Other expressions use plain inference plus placeholder resolution.
    fn inferExprTypeExpected(self: *TypeChecker, expr_idx: NodeIdx, expected: TypeIdx) TypeIdx {
        if (self.rejectNullForReference(expr_idx, expected)) return expected;
        const prev = self.getNodeType(expr_idx);
        if (prev != self.void_ty) return prev;

        const expr = self.arena.get(expr_idx);
        const expected_sem = self.type_pool.get(expected);
        if (expr.* == .int_literal and expected_sem == .int) {
            self.setNodeType(expr_idx, expected);
            return expected;
        }
        if (expr.* == .float_literal and expected_sem == .float) {
            self.setNodeType(expr_idx, expected);
            return expected;
        }
        if (expr.* == .comptime_block) {
            const ty = self.inferComptimeBlock(expr_idx, expr.comptime_block, expected);
            self.setNodeType(expr_idx, ty);
            return ty;
        }
        if (expr.* == .closure) {
            const ty = self.inferClosureType(expr_idx, expr.closure, expected);
            self.setNodeType(expr_idx, ty);
            return ty;
        }
        if (expr.* == .array_literal and expected_sem == .array) {
            const ty = self.inferArrayLiteral(expr_idx, expr.array_literal, expected);
            self.setNodeType(expr_idx, ty);
            return ty;
        }
        switch (expr.*) {
            .paren_expr => |inner| {
                const ty = self.inferExprTypeExpected(inner, expected);
                self.setNodeType(expr_idx, ty);
                _ = self.localOrigin(expr_idx);
                return ty;
            },
            .unary_op => |u| {
                if ((u.op == .neg or u.op == .bit_not) and self.isNumericType(expected)) {
                    const ty = self.inferExprTypeExpected(u.operand, expected);
                    self.checkUnaryOperandType(expr_idx, u.op, ty);
                    self.setNodeType(expr_idx, ty);
                    return ty;
                }
            },
            .binary_op => |b| {
                const ty = self.inferBinaryType(expr_idx, b, expected);
                self.setNodeType(expr_idx, ty);
                _ = self.localOrigin(expr_idx);
                return ty;
            },
            else => {},
        }
        const ty = self.inferExprType(expr_idx);
        if (self.isInferred(ty) and self.isConcrete(expected)) {
            self.resolvePlaceholder(ty, expected);
            return expected;
        }
        // An expected instance refines the bare declaration: a variant
        // constructor has the declaration's type, but in a context that
        // expects `Option[i32]` the value is that instance.
        if (self.refines(expected, ty)) return expected;
        return ty;
    }

    /// Whether `expected` is an instance of the generic declaration that `ty`
    /// names.
    fn refines(self: *const TypeChecker, expected: TypeIdx, ty: TypeIdx) bool {
        const e = self.type_pool.get(expected);
        const t = self.type_pool.get(ty);
        return switch (e) {
            .applied_enum => |a| switch (t) {
                .enum_type => |d| d == a.decl,
                else => false,
            },
            .applied_struct => |a| switch (t) {
                .struct_type => |d| d == a.decl,
                else => false,
            },
            else => false,
        };
    }

    /// Type a struct literal and check each provided field against its declared
    /// type. Generic struct fields (generic params not yet substituted) are left
    /// unchecked (R25).
    fn inferStructInit(self: *TypeChecker, expr_idx: NodeIdx, si: anytype) TypeIdx {
        const ty = self.inferExprType(si.ty);
        const sem = self.type_pool.get(ty);
        if (sem == .applied_struct) {
            const decl_node = sem.applied_struct.decl;
            const args = sem.applied_struct.args;
            // The instance's field types, with the type arguments substituted
            // in (R25).
            for (si.fields.indices) |field_idx| {
                const f = self.arena.get(field_idx).struct_init_field;
                if (self.appliedFieldType(decl_node, args, self.nameSlice(f.name))) |et| {
                    const got = self.inferExprTypeExpected(f.value, et);
                    if (!self.typesEqual(et, got)) {
                        self.errorAt(expr_idx, "field '{s}' expects '{s}' but got '{s}'", .{
                            self.nameSlice(f.name), self.typeName(et), self.typeName(got),
                        });
                    }
                } else {
                    _ = self.inferExprType(f.value);
                }
            }
            return ty;
        }
        if (sem != .struct_type) {
            for (si.fields.indices) |field_idx| {
                _ = self.inferExprType(self.arena.get(field_idx).struct_init_field.value);
            }
            return ty;
        }
        const decl_node = sem.struct_type;
        const gparams = self.arena.get(decl_node).struct_decl.generic_params;
        const is_generic = gparams.indices.len > 0;
        // The field types as templates: a field typed by one of the struct's
        // generic parameters stays a placeholder until the instance's type
        // arguments are known.
        const templates = self.allocator.alloc(TypeIdx, si.fields.indices.len) catch @panic("OOM");
        defer self.allocator.free(templates);
        for (si.fields.indices, 0..) |field_idx, i| {
            const f = self.arena.get(field_idx).struct_init_field;
            templates[i] = self.structFieldType(decl_node, self.nameSlice(f.name)) orelse self.void_ty;
        }
        for (si.fields.indices) |field_idx| {
            const f = self.arena.get(field_idx).struct_init_field;
            const field_name = self.nameSlice(f.name);
            const expected = self.structFieldType(decl_node, field_name);
            if (expected) |et| {
                if (!is_generic and et != self.void_ty) {
                    const got = self.inferExprTypeExpected(f.value, et);
                    if (!self.typesEqual(et, got)) {
                        self.errorAt(expr_idx, "field '{s}' expects '{s}' but got '{s}'", .{
                            field_name, self.typeName(et), self.typeName(got),
                        });
                    }
                } else {
                    _ = self.inferExprType(f.value);
                }
            } else {
                _ = self.inferExprType(f.value);
                self.errorAt(expr_idx, "struct has no field '{s}'", .{field_name});
            }
        }
        // A generic struct's type arguments are recoverable from the field
        // values, so the initializer may leave them out (R25).
        if (is_generic) {
            const values = self.allocator.alloc(TypeIdx, si.fields.indices.len) catch @panic("OOM");
            defer self.allocator.free(values);
            for (si.fields.indices, 0..) |field_idx, i| {
                values[i] = self.inferExprType(self.arena.get(field_idx).struct_init_field.value);
            }
            if (self.inferTypeArgs(expr_idx, decl_node, gparams, templates, values)) |type_args| {
                defer self.allocator.free(type_args);
                return self.appliedType(decl_node, type_args);
            }
        }
        return ty;
    }

    /// Type a closure literal: infer its captured set (R7), its parameter types
    /// (R11b), and its return type (R11c). `expected`, when present, is the
    /// context's `function` type and fixes unannotated params and the return
    /// (R11a).
    fn inferClosureType(self: *TypeChecker, expr_idx: NodeIdx, cl: anytype, expected: ?TypeIdx) TypeIdx {
        var expected_params: []const TypeIdx = &.{};
        var expected_ret: ?TypeIdx = null;
        if (expected) |e| {
            if (self.type_pool.get(e) == .function) {
                const ef = self.type_pool.get(e).function;
                expected_params = ef.param_types;
                expected_ret = ef.return_type;
            }
        }
        if (expected_params.len != 0 and expected_params.len != cl.params.indices.len) {
            self.errorAt(expr_idx, "closure has {d} parameter(s) but is expected to have {d}", .{
                cl.params.indices.len, expected_params.len,
            });
        }

        // Capture set, in source order of first appearance (R7b). Collected
        // before the closure's own params are scoped so a free name resolves to
        // its enclosing binding, not to the closure parameter of the same name.
        const env = self.collectCaptures(cl);

        const param_types = self.allocator.alloc(TypeIdx, cl.params.indices.len) catch @panic("OOM");
        defer self.allocator.free(param_types);
        for (cl.params.indices, 0..) |param_idx, i| {
            const pnode = self.arena.get(param_idx).param;
            const ty: TypeIdx = if (pnode.ty != NodeIdx.none)
                self.inferTypeRef(pnode.ty)
            else if (i < expected_params.len and expected_params[i] != self.void_ty)
                expected_params[i]
            else
                self.registerPending(param_idx, pnode.name, .param);
            param_types[i] = ty;
            self.setNodeType(param_idx, ty);
        }

        var ret_ty: TypeIdx = self.void_ty;
        var ret_placeholder: ?TypeIdx = null;
        if (expected_ret) |r| {
            ret_ty = r;
        } else {
            const ph = self.registerPending(expr_idx, .{ .start = 0, .end = 0 }, .closure_ret);
            ret_placeholder = ph;
            ret_ty = ph;
        }

        const prev_ret = self.fn_ret_type;
        const prev_in_fn = self.in_function;
        const prev_loop_label_base = self.loop_label_base;
        const enclosing_region_count = self.active_regions.items.len;
        self.fn_ret_type = ret_ty;
        self.in_function = true;
        self.loop_label_base = self.loop_labels.items.len;
        self.active_regions.items.len = 0;

        _ = self.pushBorrowScope(self.scopes.currentScope()) catch @panic("OOM");
        for (cl.params.indices, 0..) |param_idx, i| {
            const pname = self.arena.get(param_idx).param.name;
            self.recordStorage(param_idx);
            self.scopes.insert(self.nameSlice(pname), .{
                .name = pname,
                .kind = .param,
                .decl_node = param_idx,
                .type_idx = param_types[i],
            }) catch @panic("OOM");
        }

        const body_is_block = self.arena.get(cl.body).* == .block;
        const body_ty = self.inferExprType(cl.body);
        if (!body_is_block) self.checkEscapeReturn(cl.body);

        self.popBorrowScope();
        self.active_regions.items.len = enclosing_region_count;
        self.fn_ret_type = prev_ret;
        self.in_function = prev_in_fn;
        self.loop_labels.items.len = self.loop_label_base;
        self.loop_label_base = prev_loop_label_base;

        if (ret_placeholder) |ph| {
            // An expression body's type is the closure's return type; a block
            // body's explicit `return`s already fixed it, and a body with no
            // return is `void`. Resolution is first-wins, so a fixed return is
            // never overwritten — which is what lets `?` fix the return type to
            // the propagated enum (R29a) even though the whole `?` expression
            // has the success payload's type.
            if (self.isConcrete(body_ty)) self.resolvePlaceholder(ph, body_ty);
            ret_ty = if (self.pending.get(expr_idx)) |p| (p.resolved orelse ph) else body_ty;
            if (!body_is_block and self.isConcrete(body_ty) and !self.typesEqual(ret_ty, body_ty)) {
                self.errorAt(expr_idx, "closure body has type '{s}' but is expected to return '{s}'", .{
                    self.typeName(body_ty), self.typeName(ret_ty),
                });
            }
        } else if (!body_is_block and !self.typesEqual(ret_ty, body_ty) and
            !self.tailPropagatesTo(ret_ty, cl.body))
        {
            // The return type here was fixed before the body was typed (a
            // `let` annotation or a contextual fn type). A tail `?` on that
            // very enum is exempt from the body/return equality: its error
            // path already returns the enum and its success payload is the
            // implicit return value, re-wrapped into the enum when lowered
            // (R27a/R28) — the closure does not drop the propagated enum.
            self.errorAt(expr_idx, "closure body has type '{s}' but is expected to return '{s}'", .{
                self.typeName(body_ty), self.typeName(ret_ty),
            });
        }

        // A parameter with no annotation and no expected type is only okay if
        // the body fixed it (R11b).
        for (cl.params.indices, 0..) |param_idx, i| {
            if (self.pending.get(param_idx)) |p| {
                if (p.resolved) |r| {
                    param_types[i] = r;
                } else {
                    self.errorAt(param_idx, "cannot infer parameter type of closure parameter '{s}'", .{
                        self.nameSlice(p.name),
                    });
                    param_types[i] = self.void_ty;
                }
            }
        }

        self.arena.set(expr_idx, .{ .closure = .{ .params = cl.params, .body = cl.body, .env = env } });
        return self.functionType(param_types, ret_ty);
    }

    /// Whether `body` is a tail `x?` propagating the same enum declaration
    /// `ret_ty` returns. The propagate expression has the success payload's
    /// type while the closure returns the enum itself, so when the return
    /// type was already fixed before the body was typed the usual body/return
    /// equality does not apply: the error path of `?` returns the enum and
    /// the success payload is re-wrapped into it when lowered (R27a/R28).
    fn tailPropagatesTo(self: *TypeChecker, ret_ty: TypeIdx, body: NodeIdx) bool {
        const node = self.arena.get(body);
        if (node.* != .try_propagate) return false;
        const sem = self.type_pool.get(self.getNodeType(node.try_propagate));
        const enum_node = switch (sem) {
            .enum_type => |n| n,
            .applied_enum => |a| a.decl,
            else => return false,
        };
        return self.isEnumDecl(ret_ty, enum_node);
    }

    /// Walk a closure body and return the env `NodeList` of captured binding
    /// declaration nodes (R7). Module-level functions, type names, variants, and
    /// the closure's own bindings are not captured.
    fn collectCaptures(self: *TypeChecker, cl: anytype) NodeList {
        var cs = CaptureSet{};
        defer cs.deinit(self.allocator);
        cs.pushLevel(self.allocator);
        for (cl.params.indices) |param_idx| {
            cs.bind(self.allocator, self.nameSlice(self.arena.get(param_idx).param.name));
        }
        self.walkCaptures(cl.body, &cs);
        return self.arena.allocNodeList(cs.captured.items) catch @panic("OOM");
    }

    fn addCapture(self: *TypeChecker, cs: *CaptureSet, sym: scope_mod.Symbol) void {
        const gop = cs.seen.getOrPut(self.allocator, sym.decl_node) catch @panic("OOM");
        if (gop.found_existing) return;
        cs.captured.append(self.allocator, sym.decl_node) catch @panic("OOM");
    }

    fn captureIdentifier(self: *TypeChecker, node_idx: NodeIdx, cs: *CaptureSet) void {
        const name = self.nameSlice(self.arena.get(node_idx).identifier);
        if (std.mem.eql(u8, name, "_")) return;
        if (cs.isBound(name)) return;
        if (self.builtinTypeName(name) != null) return;
        if (ast.findEnumVariant(self.arena, self.source, self.module_node, name) != null) return;
        const sym = self.scopes.lookup(name, self.scopes.currentScope()) orelse return;
        switch (sym.kind) {
            // A free value binding, or a generic param captured like a value
            // (R7d). Static entities (functions, types, modules, prelude) are
            // not captured (R7c).
            .local, .param, .generic_param => self.addCapture(cs, sym),
            else => {},
        }
    }

    fn walkMatchArm(self: *TypeChecker, arm_idx: NodeIdx, cs: *CaptureSet) void {
        const arm = self.arena.get(arm_idx).match_arm;
        cs.pushLevel(self.allocator);
        const pattern = self.arena.get(arm.pattern);
        if (pattern.* == .call) {
            // Payload identifiers are bindings for the arm body; the callee is a
            // variant name and is never captured.
            for (pattern.call.args.indices) |arg_idx| {
                const arg = self.arena.get(arg_idx);
                if (arg.* == .identifier) {
                    cs.bind(self.allocator, self.nameSlice(arg.identifier));
                } else {
                    self.walkCaptures(arg_idx, cs);
                }
            }
        } else {
            self.walkCaptures(arm.pattern, cs);
        }
        if (arm.guard) |g| self.walkCaptures(g, cs);
        self.walkCaptures(arm.body, cs);
        cs.popLevel(self.allocator);
    }

    fn walkCaptures(self: *TypeChecker, node_idx: NodeIdx, cs: *CaptureSet) void {
        const node = self.arena.get(node_idx);
        switch (node.*) {
            .identifier => self.captureIdentifier(node_idx, cs),
            .binary_op => |b| {
                self.walkCaptures(b.left, cs);
                self.walkCaptures(b.right, cs);
            },
            .unary_op => |u| self.walkCaptures(u.operand, cs),
            .call => |c| {
                self.walkCaptures(c.func, cs);
                for (c.args.indices) |a| self.walkCaptures(a, cs);
            },
            .field_access => |fa| self.walkCaptures(fa.object, cs),
            .index_access => |ia| {
                self.walkCaptures(ia.object, cs);
                self.walkCaptures(ia.index, cs);
            },
            .array_literal => |elements| {
                for (elements.indices) |element| self.walkCaptures(element, cs);
            },
            .array_type => |at| {
                if (at.size != .none) self.walkCaptures(at.size, cs);
                self.walkCaptures(at.elem, cs);
            },
            .generic_app => |ga| {
                self.walkCaptures(ga.base, cs);
                for (ga.args.indices) |a| self.walkCaptures(a, cs);
            },
            .paren_expr => |p| self.walkCaptures(p, cs),
            .struct_init => |si| {
                self.walkCaptures(si.ty, cs);
                for (si.fields.indices) |f| {
                    self.walkCaptures(self.arena.get(f).struct_init_field.value, cs);
                }
            },
            .range_expr => |r| {
                if (r.start != .none) self.walkCaptures(r.start, cs);
                if (r.end != .none) self.walkCaptures(r.end, cs);
            },
            .fn_type => |ft| {
                for (ft.params.indices) |p| self.walkCaptures(p, cs);
                self.walkCaptures(ft.return_type, cs);
            },
            .closure => |cl| {
                cs.pushLevel(self.allocator);
                for (cl.params.indices) |param_idx| {
                    cs.bind(self.allocator, self.nameSlice(self.arena.get(param_idx).param.name));
                }
                self.walkCaptures(cl.body, cs);
                cs.popLevel(self.allocator);
            },
            .comptime_block, .comptime_expr => |inner| self.walkCaptures(inner, cs),
            .unsafe_block => |inner| self.walkCaptures(inner, cs),
            .comptime_call => |cc| {
                for (cc.args.indices) |a| self.walkCaptures(a, cs);
            },
            .pipeline => |p| {
                self.walkCaptures(p.lhs, cs);
                self.walkCaptures(p.rhs, cs);
            },
            .try_propagate, .move_expr, .deref => |inner| self.walkCaptures(inner, cs),
            .cast_expr => |c| {
                self.walkCaptures(c.operand, cs);
                self.walkCaptures(c.target, cs);
            },
            .region_expr => |r| {
                if (r.allocator) |a| self.walkCaptures(a, cs);
                self.walkCaptures(r.body, cs);
            },
            .block => |b| {
                cs.pushLevel(self.allocator);
                for (b.stmts.indices) |s| self.walkCaptures(s, cs);
                cs.popLevel(self.allocator);
            },
            .if_expr => |i| {
                self.walkCaptures(i.cond, cs);
                self.walkCaptures(i.then_body, cs);
                if (i.else_body) |e| self.walkCaptures(e, cs);
            },
            .while_expr => |w| {
                self.walkCaptures(w.cond, cs);
                self.walkCaptures(w.body, cs);
            },
            .for_range => |fr| {
                self.walkCaptures(fr.start, cs);
                self.walkCaptures(fr.end, cs);
                cs.pushLevel(self.allocator);
                cs.bind(self.allocator, self.nameSlice(fr.var_name));
                self.walkCaptures(fr.body, cs);
                cs.popLevel(self.allocator);
            },
            .for_each => |fe| {
                self.walkCaptures(fe.iterable, cs);
                cs.pushLevel(self.allocator);
                cs.bind(self.allocator, self.nameSlice(fe.var_name));
                self.walkCaptures(fe.body, cs);
                cs.popLevel(self.allocator);
            },
            .match_expr => |m| {
                self.walkCaptures(m.scrutinee, cs);
                for (m.arms.indices) |arm_idx| self.walkMatchArm(arm_idx, cs);
            },
            .let_stmt => |l| {
                if (l.ty) |t| self.walkCaptures(t, cs);
                if (l.init_expr) |e| self.walkCaptures(e, cs);
                cs.bind(self.allocator, self.nameSlice(l.name));
            },
            .return_stmt => |r| {
                if (r.value) |v| self.walkCaptures(v, cs);
            },
            .expr_stmt => |e| self.walkCaptures(e.expr, cs),
            .defer_stmt => |d| self.walkCaptures(d.expr, cs),
            else => {},
        }
    }

    // ========================================================================
    // Calls
    // ========================================================================

    /// Type of a call expression: a direct call to a named `fn`, a prelude call,
    /// an enum variant constructor (`Some(x)`), or a call through a fn value
    /// (`f(x)` where `f` holds a `fn(...)`). There is no method dispatch —
    /// `recv.f(...)` is a field read typed by `inferExprType`, then a fn-value
    /// call.
    fn moduleSymbolForField(self: *TypeChecker, expr_idx: NodeIdx) ?scope_mod.Symbol {
        const fa = self.arena.get(expr_idx).field_access;
        const object = self.arena.get(fa.object);
        if (object.* != .identifier) return null;
        const name = self.nameSlice(object.identifier);
        const sym = self.scopes.lookup(name, self.scopes.currentScope()) orelse return null;
        return if (sym.kind == .module) sym else null;
    }

    fn moduleFieldSymbol(self: *TypeChecker, expr_idx: NodeIdx) ?scope_mod.Symbol {
        const module_sym = self.moduleSymbolForField(expr_idx) orelse return null;
        const shared_scopes = self.module_scopes orelse return null;
        const target_scope = module_sym.module_scope orelse return null;
        const fa = self.arena.get(expr_idx).field_access;
        return shared_scopes.scopes.items[target_scope].symbols.get(self.nameSlice(fa.field));
    }

    fn inferCallType(self: *TypeChecker, expr_idx: NodeIdx, c: anytype) TypeIdx {
        const callee = self.arena.get(c.func);
        if (callee.* == .field_access and self.moduleSymbolForField(c.func) != null) {
            const sym = self.moduleFieldSymbol(c.func) orelse {
                for (c.args.indices) |arg| _ = self.inferExprType(arg);
                return self.void_ty;
            };
            if (sym.kind != .function) {
                self.errorAt(expr_idx, "module member '{s}' is not a function", .{self.nameSlice(callee.field_access.field)});
                for (c.args.indices) |arg| _ = self.inferExprType(arg);
                return self.void_ty;
            }
            if (self.isGenericDecl(sym.decl_node)) {
                return self.checkGenericCall(expr_idx, sym.decl_node, c.func, c.args, null, null);
            }
            return self.checkDirectCall(expr_idx, sym, c.args);
        }
        if (callee.* == .identifier) {
            const name = self.nameSlice(callee.identifier);
            if (ast.findEnumVariant(self.arena, self.source, self.module_node, name)) |vi| {
                return self.checkEnumVariantCall(expr_idx, vi, c.args);
            }
            if (self.scopes.lookup(name, self.scopes.currentScope())) |sym| {
                switch (sym.kind) {
                    .prelude_fn => return self.checkPreludeCall(expr_idx, sym, c.args, null, null),
                    .function => {
                        if (self.isGenericDecl(sym.decl_node)) {
                            return self.checkGenericCall(expr_idx, sym.decl_node, c.func, c.args, null, null);
                        }
                        return self.checkDirectCall(expr_idx, sym, c.args);
                    },
                    else => return self.checkFnValueCall(expr_idx, c),
                }
            }
            // An undefined callee: the resolver already reported it, so type
            // the arguments and produce no value rather than a second error.
            for (c.args.indices) |arg| _ = self.inferExprType(arg);
            return self.void_ty;
        }
        // A generic application in callee position: `first[i32](...)`.
        if (self.genericCalleeDecl(c.func)) |decl_idx| {
            return self.checkGenericCall(expr_idx, decl_idx, c.func, c.args, null, null);
        }
        return self.checkFnValueCall(expr_idx, c);
    }

    /// Type a call to a declared `fn` by name (R14a, no env at the call site).
    fn checkDirectCall(self: *TypeChecker, node_idx: NodeIdx, sym: scope_mod.Symbol, args: NodeList) TypeIdx {
        const sig = self.fnSignatureType(sym.decl_node);
        const f = self.type_pool.get(sig).function;
        self.checkArgList(node_idx, f.param_types, args, null, null);
        return f.return_type;
    }

    /// Type a call through a fn value (`f(x)` where `f` is a local, a field, or
    /// any expression of `function` type). This is the call-through-ptr form
    /// (R14b): the callee's visible signature drives arity and argument typing.
    fn checkFnValueCall(self: *TypeChecker, expr_idx: NodeIdx, c: anytype) TypeIdx {
        const callee_ty = self.inferExprType(c.func);
        const sem = self.type_pool.get(callee_ty);
        if (sem == .function) {
            self.checkArgList(expr_idx, sem.function.param_types, c.args, null, null);
            return sem.function.return_type;
        }
        if (sem == .applied_fn) {
            const sig = self.type_pool.get(sem.applied_fn.sig).function;
            self.checkArgList(expr_idx, sig.param_types, c.args, null, null);
            return sig.return_type;
        }
        for (c.args.indices) |arg| _ = self.inferExprType(arg);
        self.errorAt(expr_idx, "cannot call a value of type '{s}'", .{self.typeName(callee_ty)});
        return self.void_ty;
    }

    /// Check an argument list against a parameter-type list, optionally with a
    /// piped value replacing a `_` hole (R30a) or prepended as argument 0
    /// (R30b). Each argument is inferred with its expected type so a closure
    /// argument infers its parameters (R11a).
    fn checkArgList(
        self: *TypeChecker,
        node_idx: NodeIdx,
        param_types: []const TypeIdx,
        args: NodeList,
        piped: ?NodeIdx,
        hole: ?usize,
    ) void {
        const effective_count = args.indices.len + (if (piped != null and hole == null) @as(usize, 1) else 0);
        if (param_types.len != effective_count) {
            self.errorAt(node_idx, "call has {d} arguments but the function takes {d}", .{
                effective_count, param_types.len,
            });
        }

        var effective: std.ArrayList(NodeIdx) = .empty;
        defer effective.deinit(self.allocator);
        if (piped != null and hole == null) {
            effective.append(self.allocator, piped.?) catch @panic("OOM");
        }
        for (args.indices, 0..) |arg, ai| {
            if (hole != null and ai == hole.?) {
                effective.append(self.allocator, piped.?) catch @panic("OOM");
                continue;
            }
            effective.append(self.allocator, arg) catch @panic("OOM");
        }
        for (effective.items, 0..) |arg, pi| {
            self.checkOneArg(node_idx, param_types, pi, arg);
        }
        self.checkCallBorrowConflicts(effective.items);
    }

    /// Check one argument against parameter `pi` (if a parameter exists),
    /// threading the expected type into a closure argument (R11a/R11b).
    fn checkOneArg(self: *TypeChecker, node_idx: NodeIdx, param_types: []const TypeIdx, pi: usize, arg: NodeIdx) void {
        if (self.isHole(arg)) {
            self.errorAt(node_idx, "'_' hole outside a pipeline", .{});
            return;
        }
        if (pi >= param_types.len) {
            _ = self.inferExprType(arg);
            return;
        }
        const et = param_types[pi];
        if (et != self.void_ty) {
            const got = self.inferExprTypeExpected(arg, et);
            if (!self.typesEqual(et, got)) {
                self.errorAt(node_idx, "argument {d} expects '{s}' but got '{s}'", .{
                    pi + 1, self.typeName(et), self.typeName(got),
                });
            }
        } else {
            _ = self.inferExprType(arg);
        }
    }

    /// Type a prelude call. An IO entry is checked against its roster
    /// signature; a composition entry is generic, so its result type is
    /// derived from the operands (R31). `piped`/`hole` carry pipeline
    /// desugaring (R30) for `x |> print(...)` and `x |> id`.
    fn checkPreludeCall(
        self: *TypeChecker,
        node_idx: NodeIdx,
        sym: scope_mod.Symbol,
        args: NodeList,
        piped: ?NodeIdx,
        hole: ?usize,
    ) TypeIdx {
        if (sym.prelude.index >= prelude.roster.len) {
            self.errorAt(node_idx, "prelude function '{s}' is not in the roster", .{
                sym.displayName(self.source),
            });
            return self.void_ty;
        }
        const entry = prelude.roster[sym.prelude.index];
        return switch (entry.kind) {
            .io => self.checkIoPreludeCall(node_idx, entry, args, piped, hole),
            .composition => self.checkCompositionCall(node_idx, entry, args, piped, hole),
        };
    }

    /// Type a prelude call against its roster signature. A prelude entry has no
    /// AST declaration, so arity and argument types are read off the roster row.
    /// `piped`/`hole` carry pipeline desugaring (R30) for `x |> print(...)`.
    fn checkIoPreludeCall(
        self: *TypeChecker,
        node_idx: NodeIdx,
        entry: prelude.PreludeFn,
        args: NodeList,
        piped: ?NodeIdx,
        hole: ?usize,
    ) TypeIdx {
        const name = entry.name;

        const effective = args.indices.len + (if (piped != null and hole == null) @as(usize, 1) else 0);
        if (entry.params.len != effective) {
            self.errorAt(node_idx, "'{s}' takes {d} argument(s), got {d}", .{
                name, entry.params.len, effective,
            });
            for (args.indices) |arg| _ = self.inferExprType(arg);
            if (piped) |p| _ = self.inferExprType(p);
            return self.typeForParam(entry.return_type);
        }

        var pi: usize = 0;
        if (piped != null and hole == null) {
            self.checkPreludeArg(node_idx, name, entry, pi, piped.?);
            pi += 1;
        }
        var ai: usize = 0;
        while (ai < args.indices.len) : (ai += 1) {
            if (hole) |h| {
                if (ai == h) {
                    self.checkPreludeArg(node_idx, name, entry, pi, piped.?);
                    pi += 1;
                    continue;
                }
            }
            self.checkPreludeArg(node_idx, name, entry, pi, args.indices[ai]);
            pi += 1;
        }

        return self.typeForParam(entry.return_type);
    }

    fn checkPreludeArg(self: *TypeChecker, node_idx: NodeIdx, name: []const u8, entry: prelude.PreludeFn, pi: usize, arg: NodeIdx) void {
        if (self.isHole(arg)) {
            self.errorAt(node_idx, "'_' hole outside a pipeline", .{});
            return;
        }
        const want = entry.params[pi];
        if (want == .void) {
            self.errorAt(node_idx, "'{s}' takes no arguments", .{name});
            return;
        }
        const want_ty = self.typeForParam(want);
        const got_ty = self.inferExprTypeExpected(arg, want_ty);
        if (!self.typesEqual(want_ty, got_ty)) {
            self.errorAt(node_idx, "'{s}' expects '{s}', got '{s}'", .{
                name, self.typeName(want_ty), self.typeName(got_ty),
            });
        }
    }

    fn typeForParam(self: *const TypeChecker, param: prelude.ParamType) TypeIdx {
        return switch (param) {
            .string => self.string_ty,
            .bool => self.bool_ty,
            .i64 => self.i64_ty,
            .u64 => self.u64_ty,
            .i32 => self.i32_ty,
            .f64 => self.f64_ty,
            .void => self.void_ty,
        };
    }

    // ========================================================================
    // Composition prelude (R31)
    // ========================================================================

    /// Type a composition prelude call (R31).
    ///
    /// The five composition entries are generic: their result type is derived
    /// from the operand types rather than read off the roster, and their
    /// bodies are source expansions the lowerer materializes.
    ///
    /// | call | expansion |
    /// |---|---|
    /// | `id(x)` | `x` |
    /// | `pipe(x, f)` | `f(x)` |
    /// | `compose(f, g)(x)` | `f(g(x))` |
    /// | `curry(f)(a)(b)` | `f(a, b)` |
    /// | `uncurry(h)(a, b)` | `h(a)(b)` |
    fn checkCompositionCall(
        self: *TypeChecker,
        node_idx: NodeIdx,
        entry: prelude.PreludeFn,
        args: NodeList,
        piped: ?NodeIdx,
        hole: ?usize,
    ) TypeIdx {
        const shape = entry.shape orelse return self.void_ty;
        const name = entry.name;

        // The effective argument list: the piped value replaces the `_` hole
        // (R30a) or is prepended as argument 0 (R30b).
        const total = args.indices.len + (if (piped != null and hole == null) @as(usize, 1) else 0);
        var buf: [8]NodeIdx = undefined;
        if (total > buf.len) {
            // Every composition entry is at most 2-ary; reject before filling
            // the buffer so an oversized call cannot overflow it.
            self.errorAt(node_idx, "'{s}' takes at most 2 arguments, got {d}", .{ name, total });
            for (args.indices) |arg| _ = self.inferExprType(arg);
            if (piped) |p| _ = self.inferExprType(p);
            return self.void_ty;
        }
        var n: usize = 0;
        if (piped) |p| {
            if (hole) |h| {
                for (args.indices, 0..) |arg, i| {
                    buf[n] = if (i == h) p else arg;
                    n += 1;
                }
            } else {
                buf[n] = p;
                n += 1;
                for (args.indices) |arg| {
                    buf[n] = arg;
                    n += 1;
                }
            }
        } else {
            for (args.indices) |arg| {
                buf[n] = arg;
                n += 1;
            }
        }
        const effective = buf[0..n];

        const arity: usize = switch (shape) {
            .id => 1,
            .pipe => 2,
            .compose => 2,
            .curry => 1,
            .uncurry => 1,
        };
        if (n != arity) {
            self.errorAt(node_idx, "'{s}' takes {d} argument(s), got {d}", .{ name, arity, n });
            for (effective) |arg| _ = self.inferExprType(arg);
            return self.void_ty;
        }

        return switch (shape) {
            .id => self.inferExprType(effective[0]),
            .pipe => self.checkPipeComposition(node_idx, name, effective[0], effective[1]),
            .compose => self.checkComposeComposition(node_idx, name, effective[0], effective[1]),
            .curry => self.checkCurryComposition(node_idx, name, effective[0]),
            .uncurry => self.checkUncurryComposition(node_idx, name, effective[0]),
        };
    }

    /// `pipe(x, f)` ≡ `f(x)` (R31a): `f` takes one argument and `x` has that
    /// argument's type. The result is `f`'s return type.
    fn checkPipeComposition(self: *TypeChecker, node_idx: NodeIdx, name: []const u8, x: NodeIdx, f: NodeIdx) TypeIdx {
        const f_ty = self.inferExprType(f);
        const f_sem = self.type_pool.get(f_ty);
        if (f_sem != .function) {
            self.errorAt(node_idx, "'{s}' expects a function, got '{s}'", .{ name, self.typeName(f_ty) });
            _ = self.inferExprType(x);
            return self.void_ty;
        }
        if (f_sem.function.param_types.len != 1) {
            self.errorAt(node_idx, "'{s}' expects a function of one argument", .{name});
            _ = self.inferExprType(x);
            return self.void_ty;
        }
        const want = f_sem.function.param_types[0];
        const got = self.inferExprType(x);
        if (!self.typesEqual(want, got)) {
            self.errorAt(node_idx, "argument 1 expects '{s}' but got '{s}'", .{
                self.typeName(want), self.typeName(got),
            });
        }
        return f_sem.function.return_type;
    }

    /// `compose(f, g)` ≡ `|x| f(g(x))` (R31a): right-to-left and exactly
    /// 2-ary. `g` takes one argument and `f` takes `g`'s result. The result
    /// type is `fn(A) -> C`.
    fn checkComposeComposition(self: *TypeChecker, node_idx: NodeIdx, name: []const u8, f: NodeIdx, g: NodeIdx) TypeIdx {
        const f_ty = self.inferExprType(f);
        const f_sem = self.type_pool.get(f_ty);
        const g_ty = self.inferExprType(g);
        const g_sem = self.type_pool.get(g_ty);
        if (f_sem != .function or g_sem != .function) {
            self.errorAt(node_idx, "'{s}' expects two functions", .{name});
            return self.void_ty;
        }
        if (f_sem.function.param_types.len != 1 or g_sem.function.param_types.len != 1) {
            self.errorAt(node_idx, "'{s}' expects functions of one argument", .{name});
            return self.void_ty;
        }
        const a = g_sem.function.param_types[0];
        const b = g_sem.function.return_type;
        const c = f_sem.function.return_type;
        const want = f_sem.function.param_types[0];
        if (!self.typesEqual(want, b)) {
            self.errorAt(node_idx, "argument 1 expects '{s}' but got '{s}'", .{
                self.typeName(want), self.typeName(b),
            });
        }
        return self.functionType(&.{a}, c);
    }

    /// `curry(f)` ≡ `|a| |b| f(a, b)` (R31a): front-to-left and exactly
    /// 2-ary. `f` takes two arguments. The result type is
    /// `fn(A) -> fn(B) -> R`.
    fn checkCurryComposition(self: *TypeChecker, node_idx: NodeIdx, name: []const u8, f: NodeIdx) TypeIdx {
        const f_ty = self.inferExprType(f);
        const f_sem = self.type_pool.get(f_ty);
        if (f_sem != .function) {
            self.errorAt(node_idx, "'{s}' expects a function, got '{s}'", .{ name, self.typeName(f_ty) });
            return self.void_ty;
        }
        if (f_sem.function.param_types.len != 2) {
            self.errorAt(node_idx, "'{s}' expects a function of two arguments", .{name});
            return self.void_ty;
        }
        const a = f_sem.function.param_types[0];
        const b = f_sem.function.param_types[1];
        const r = f_sem.function.return_type;
        return self.functionType(&.{a}, self.functionType(&.{b}, r));
    }

    /// `uncurry(h)` ≡ `|a, b| h(a)(b)` (R31a): exactly 2-ary. `h` takes one
    /// argument and returns a function. The result type is `fn(A, B) -> R`.
    fn checkUncurryComposition(self: *TypeChecker, node_idx: NodeIdx, name: []const u8, h: NodeIdx) TypeIdx {
        const h_ty = self.inferExprType(h);
        const h_sem = self.type_pool.get(h_ty);
        if (h_sem != .function) {
            self.errorAt(node_idx, "'{s}' expects a function, got '{s}'", .{ name, self.typeName(h_ty) });
            return self.void_ty;
        }
        if (h_sem.function.param_types.len != 1) {
            self.errorAt(node_idx, "'{s}' expects a function of one argument", .{name});
            return self.void_ty;
        }
        const inner_ty = h_sem.function.return_type;
        const inner_sem = self.type_pool.get(inner_ty);
        if (inner_sem != .function) {
            self.errorAt(node_idx, "'{s}' expects a function returning a function, got '{s}'", .{
                name, self.typeName(inner_ty),
            });
            return self.void_ty;
        }
        const a = h_sem.function.param_types[0];
        const b = inner_sem.function.param_types[0];
        const r = inner_sem.function.return_type;
        return self.functionType(&.{ a, b }, r);
    }

    // ========================================================================
    // Pipelines
    // ========================================================================

    fn isHole(self: *TypeChecker, node_idx: NodeIdx) bool {
        const n = self.arena.get(node_idx);
        return n.* == .identifier and std.mem.eql(u8, self.nameSlice(n.identifier), "_");
    }

    /// Type `lhs |> rhs` (R30). The pipeline's type is the callee's return type;
    /// the piped value replaces the single `_` hole, or is prepended as
    /// argument 0, or is the sole argument of a bare fn value.
    fn inferPipeline(self: *TypeChecker, expr_idx: NodeIdx, p: anytype) TypeIdx {
        const rhs = self.arena.get(p.rhs);
        if (rhs.* == .call) {
            const c = rhs.call;
            var hole: ?usize = null;
            var holes: usize = 0;
            for (c.args.indices, 0..) |arg, i| {
                if (self.isHole(arg)) {
                    hole = i;
                    holes += 1;
                }
            }
            if (holes > 1) {
                self.errorAt(expr_idx, "a piped call may have at most one '_' hole", .{});
            }
            return self.checkPipedCall(expr_idx, c, p.lhs, hole);
        }
        // A prelude name in the pipeline's head is a call, not a value:
        // `x |> id` is `id(x)` (R30c). A prelude entry has no fn value to
        // take a reference to, so it stays a plain identifier.
        if (rhs.* == .identifier) {
            const name = self.nameSlice(rhs.identifier);
            if (self.scopes.lookup(name, self.scopes.currentScope())) |sym| {
                if (sym.kind == .prelude_fn) {
                    return self.checkPreludeCall(expr_idx, sym, .{ .indices = &.{} }, p.lhs, null);
                }
                if (sym.kind == .function and self.arena.get(sym.decl_node).fn_decl.is_extern) {
                    const sig = self.fnSignatureType(sym.decl_node);
                    const f = self.type_pool.get(sig).function;
                    self.checkArgList(expr_idx, f.param_types, .{ .indices = &.{} }, p.lhs, null);
                    return f.return_type;
                }
            }
        }
        return self.checkPipedValue(expr_idx, p.rhs, p.lhs);
    }

    fn checkPipedCall(self: *TypeChecker, node_idx: NodeIdx, c: anytype, piped: NodeIdx, hole: ?usize) TypeIdx {
        const callee = self.arena.get(c.func);
        if (callee.* == .field_access and self.moduleSymbolForField(c.func) != null) {
            const sym = self.moduleFieldSymbol(c.func) orelse return self.void_ty;
            if (sym.kind != .function) {
                self.errorAt(node_idx, "module member '{s}' is not a function", .{self.nameSlice(callee.field_access.field)});
                return self.void_ty;
            }
            if (self.isGenericDecl(sym.decl_node)) {
                return self.checkGenericCall(node_idx, sym.decl_node, c.func, c.args, piped, hole);
            }
            const sig = self.fnSignatureType(sym.decl_node);
            const f = self.type_pool.get(sig).function;
            self.checkArgList(node_idx, f.param_types, c.args, piped, hole);
            return f.return_type;
        }
        if (callee.* == .identifier) {
            const name = self.nameSlice(callee.identifier);
            if (ast.findEnumVariant(self.arena, self.source, self.module_node, name)) |vi| {
                const variant = self.arena.get(vi.variant_node);
                const fields = variant.enum_variant.fields;
                const ptypes = self.allocator.alloc(TypeIdx, fields.indices.len) catch @panic("OOM");
                defer self.allocator.free(ptypes);
                for (fields.indices, 0..) |f, i| ptypes[i] = self.inferExprType(f);
                self.checkArgList(node_idx, ptypes, c.args, piped, hole);
                return self.type_pool.add(.{ .enum_type = vi.enum_decl }) catch self.void_ty;
            }
            if (self.scopes.lookup(name, self.scopes.currentScope())) |sym| {
                switch (sym.kind) {
                    .prelude_fn => return self.checkPreludeCall(node_idx, sym, c.args, piped, hole),
                    .function => {
                        if (self.isGenericDecl(sym.decl_node)) {
                            return self.checkGenericCall(node_idx, sym.decl_node, c.func, c.args, piped, hole);
                        }
                        const sig = self.fnSignatureType(sym.decl_node);
                        const f = self.type_pool.get(sig).function;
                        self.checkArgList(node_idx, f.param_types, c.args, piped, hole);
                        return f.return_type;
                    },
                    else => {},
                }
            }
        }

        // A generic application in callee position: `first[i32](...)`.
        if (self.genericCalleeDecl(c.func)) |decl_idx| {
            return self.checkGenericCall(node_idx, decl_idx, c.func, c.args, piped, hole);
        }

        const callee_ty = self.inferExprType(c.func);
        const sem = self.type_pool.get(callee_ty);
        if (sem == .function) {
            self.checkArgList(node_idx, sem.function.param_types, c.args, piped, hole);
            return sem.function.return_type;
        }
        if (sem == .applied_fn) {
            const sig = self.type_pool.get(sem.applied_fn.sig).function;
            self.checkArgList(node_idx, sig.param_types, c.args, piped, hole);
            return sig.return_type;
        }
        _ = self.inferExprType(piped);
        for (c.args.indices) |a| _ = self.inferExprType(a);
        self.errorAt(node_idx, "cannot pipe into a value of type '{s}'", .{self.typeName(callee_ty)});
        return self.void_ty;
    }

    /// `lhs |> rhs` where `rhs` is a bare fn value: `lhs` is its single
    /// argument (R30c).
    fn checkPipedValue(self: *TypeChecker, node_idx: NodeIdx, rhs: NodeIdx, piped: NodeIdx) TypeIdx {
        const rhs_ty = self.inferExprType(rhs);
        const sem = self.type_pool.get(rhs_ty);
        if (sem == .function) {
            const f = sem.function;
            if (f.param_types.len >= 1 and f.param_types[0] != self.void_ty) {
                const got = self.inferExprTypeExpected(piped, f.param_types[0]);
                if (!self.typesEqual(f.param_types[0], got)) {
                    self.errorAt(node_idx, "piped value expects '{s}' but got '{s}'", .{
                        self.typeName(f.param_types[0]), self.typeName(got),
                    });
                }
            } else {
                _ = self.inferExprType(piped);
            }
            return f.return_type;
        }
        if (sem == .applied_fn) {
            const f = self.type_pool.get(sem.applied_fn.sig).function;
            if (f.param_types.len >= 1 and f.param_types[0] != self.void_ty) {
                const got = self.inferExprTypeExpected(piped, f.param_types[0]);
                if (!self.typesEqual(f.param_types[0], got)) {
                    self.errorAt(node_idx, "piped value expects '{s}' but got '{s}'", .{
                        self.typeName(f.param_types[0]), self.typeName(got),
                    });
                }
            } else {
                _ = self.inferExprType(piped);
            }
            return f.return_type;
        }
        _ = self.inferExprType(piped);
        self.errorAt(node_idx, "cannot pipe into a value of type '{s}'", .{self.typeName(rhs_ty)});
        return self.void_ty;
    }

    // ========================================================================
    // Error propagation `?` (R26-R29)
    // ========================================================================

    /// The variant decomposition of an enum `?` can propagate on (R26).
    pub const PropagateShape = struct {
        /// Declaration index of the single-payload success variant.
        success_index: u32,
        /// Type of the success variant's payload: the type of `x?`.
        success_payload_ty: TypeIdx,
        /// Declaration index of the error variant.
        error_index: u32,
        /// Payload field count on the error variant (0 or 1).
        error_field_count: u32,
        /// Type of the error payload (`void` when the error variant is bare).
        error_payload_ty: TypeIdx,
    };

    /// The success/error split of an enum `?` can propagate on, or null when the
    /// enum does not have the required shape (R26): exactly two variants, one
    /// with exactly one payload field (the success variant, `Ok(T)` / `Some(T)`)
    /// and the other with 0 or 1 fields (the error variant, `Err(E)` / `None`).
    /// Declaration order breaks the tie for a `Result`-shaped enum: the first
    /// one-field variant is the success variant. There is no hard-coded
    /// `Result`/`Option`; the shape alone decides.
    pub fn propagateShape(self: *TypeChecker, enum_node: NodeIdx) ?PropagateShape {
        return self.propagateShapeFor(enum_node, &.{});
    }

    /// The same split, with an instance's type arguments substituted into the
    /// payload types (R27b): the success payload of `Result[i32, string]` is
    /// `i32`, not the declaration's `T`.
    pub fn propagateShapeFor(self: *TypeChecker, enum_node: NodeIdx, args: []const TypeIdx) ?PropagateShape {
        const decl = self.arena.get(enum_node);
        if (decl.* != .enum_decl) return null;
        const variants = decl.enum_decl.variants.indices;
        if (variants.len != 2) return null;

        var success: ?usize = null;
        var err: ?usize = null;
        for (variants, 0..) |variant_idx, i| {
            const fields = self.arena.get(variant_idx).enum_variant.fields;
            if (fields.indices.len == 1 and success == null) {
                success = i;
            } else if (fields.indices.len <= 1 and err == null) {
                err = i;
            } else {
                return null;
            }
        }
        const success_i = success orelse return null;
        const error_i = err orelse return null;

        const gparams = decl.enum_decl.generic_params;
        const success_variant = self.arena.get(variants[success_i]).enum_variant;
        const error_variant = self.arena.get(variants[error_i]).enum_variant;
        const error_count = error_variant.fields.indices.len;

        return .{
            .success_index = @intCast(success_i),
            .success_payload_ty = self.enumPayloadType(gparams, args, success_variant.fields.indices[0]),
            .error_index = @intCast(error_i),
            .error_field_count = @intCast(error_count),
            .error_payload_ty = if (error_count == 1)
                self.enumPayloadType(gparams, args, error_variant.fields.indices[0])
            else
                self.void_ty,
        };
    }

    /// The type of an enum variant's payload field: the declared field type
    /// with the instance's type arguments substituted in (R27b). A field typed
    /// by one of the declaration's generic parameters (`Ok(T)`) becomes a
    /// `generic_param` placeholder that the substitution replaces.
    fn enumPayloadType(
        self: *TypeChecker,
        gparams: NodeList,
        args: []const TypeIdx,
        field_idx: NodeIdx,
    ) TypeIdx {
        const ty = self.resolveTemplateType(gparams, field_idx);
        if (args.len == 0) return ty;
        return generics_mod.substType(self.type_pool, ty, args) catch @panic("OOM");
    }

    /// Whether `ty` is an instance of the enum declared at `enum_node`.
    fn isEnumDecl(self: *const TypeChecker, ty: TypeIdx, enum_node: NodeIdx) bool {
        return switch (self.type_pool.get(ty)) {
            .enum_type => |node| node == enum_node,
            .applied_enum => |a| a.decl == enum_node,
            else => false,
        };
    }

    /// Type `x?` (R26-R29). The operand must be a two-variant enum with a
    /// single-payload success variant and a 0-or-1-field error variant; the
    /// expression has the success payload's type. The enclosing fn/closure must
    /// either return an instance of the same enum declaration or return void;
    /// the latter discards the error and takes an early unit return (R27a/R27e).
    /// The instance's type arguments are substituted into the payload (R27b),
    /// so `Result[i32, string]?` has the type `i32`.
    fn inferPropagate(self: *TypeChecker, expr_idx: NodeIdx, operand: NodeIdx) TypeIdx {
        if (self.in_comptime) {
            self.errorAt(expr_idx, "'?' cannot propagate at comptime", .{});
            return self.inferExprType(operand);
        }

        const operand_ty = self.inferExprType(operand);
        // A closure parameter whose type is still inferred cannot be inspected.
        // Leaving the placeholder in place lets the binder raise its own
        // "cannot infer parameter type" diagnostic instead of a cascade here.
        if (self.isInferred(operand_ty)) return operand_ty;

        const sem = self.type_pool.get(operand_ty);
        if (sem != .enum_type and sem != .applied_enum) {
            self.errorAt(expr_idx, "'?' needs a Result or Option value, got '{s}'", .{self.typeName(operand_ty)});
            return self.void_ty;
        }
        const enum_node = if (sem == .enum_type) sem.enum_type else sem.applied_enum.decl;
        const args: []const TypeIdx = if (sem == .enum_type) &.{} else sem.applied_enum.args;
        const shape = self.propagateShapeFor(enum_node, args) orelse {
            self.errorAt(expr_idx, "'?' needs a one-payload success variant and an error variant", .{});
            return self.void_ty;
        };
        self.checkEscapePropagation(expr_idx, operand, shape.error_payload_ty);

        if (!self.in_function) {
            self.errorAt(expr_idx, "'?' requires an enclosing function or closure", .{});
            return shape.success_payload_ty;
        }

        // R27a: a non-void enclosing fn/closure must return an instance of the
        // same enum declaration so its error branch can `return` that enum.
        // R29a: in a closure whose return type is still being inferred, `?`
        // fixes it to the operand's enum (first-wins, so an earlier `return`
        // already settled it). A fixed void return instead propagates by
        // leaving early without a value and discarding the error.
        const enclosing = self.pendingResolved(self.fn_ret_type);
        if (self.isInferred(enclosing)) {
            self.resolvePlaceholder(self.fn_ret_type, operand_ty);
        } else if (enclosing != self.void_ty and !self.isEnumDecl(enclosing, enum_node)) {
            self.errorAt(expr_idx, "'?' requires the enclosing function to return the same Result/Option type or void", .{});
        }
        return shape.success_payload_ty;
    }

    // ========================================================================
    // Enums and match
    // ========================================================================

    /// Type an enum variant constructor `Some(x)` and return the enum type.
    /// Payload arguments are checked against the declared field types. A
    /// generic enum's type arguments are inferred from the payload arguments
    /// (R24), so `Some(7)` has the type `Option[i32]`; a parameter the payload
    /// does not mention stays uninferred and the constructor keeps the bare
    /// declaration's type.
    fn checkEnumVariantCall(self: *TypeChecker, node_idx: NodeIdx, vi: ast.EnumVariantInfo, args: NodeList) TypeIdx {
        const variant = self.arena.get(vi.variant_node);
        const fields = variant.enum_variant.fields;
        if (args.indices.len != fields.indices.len) {
            self.errorAt(node_idx, "variant '{s}' takes {d} arguments, got {d}", .{
                self.nameSlice(variant.enum_variant.name), fields.indices.len, args.indices.len,
            });
        }
        const gparams = self.arena.get(vi.enum_decl).enum_decl.generic_params;

        // The payload types as templates: a payload typed by one of the
        // enum's generic parameters stays a placeholder until the instance's
        // type arguments are known.
        const templates = self.allocator.alloc(TypeIdx, fields.indices.len) catch @panic("OOM");
        defer self.allocator.free(templates);
        for (fields.indices, 0..) |field_idx, i| {
            templates[i] = self.resolveTemplateType(gparams, field_idx);
        }

        for (args.indices, 0..) |arg, i| {
            if (i < fields.indices.len) {
                const field_ty = templates[i];
                // A payload that mentions a generic parameter cannot be
                // checked against an argument yet: its type is only known
                // once the instance's type arguments are.
                if (field_ty != self.void_ty and !self.mentionsGenericParam(field_ty)) {
                    const got = self.inferExprTypeExpected(arg, field_ty);
                    if (!self.typesEqual(field_ty, got)) {
                        self.errorAt(node_idx, "variant field {d} expects '{s}' but got '{s}'", .{
                            i + 1, self.typeName(field_ty), self.typeName(got),
                        });
                    }
                } else {
                    _ = self.inferExprType(arg);
                }
            } else {
                _ = self.inferExprType(arg);
            }
        }

        self.checkCallBorrowConflicts(args.indices);
        if (gparams.indices.len == 0) {
            return self.type_pool.add(.{ .enum_type = vi.enum_decl }) catch self.void_ty;
        }
        const values = self.allocator.alloc(TypeIdx, args.indices.len) catch @panic("OOM");
        defer self.allocator.free(values);
        for (args.indices, 0..) |arg_idx, i| {
            values[i] = self.inferExprType(arg_idx);
        }
        if (self.inferTypeArgs(node_idx, vi.enum_decl, gparams, templates, values)) |type_args| {
            defer self.allocator.free(type_args);
            return self.appliedType(vi.enum_decl, type_args);
        }
        return self.type_pool.add(.{ .enum_type = vi.enum_decl }) catch self.void_ty;
    }

    /// Infer a generic declaration's type arguments from the types of the
    /// values that mention them (R24/R25).
    ///
    /// Each template is the declared type of a field or payload with the
    /// declaration's generic parameters left as placeholders; each value type
    /// is the type of the expression that fills it. A parameter that no value
    /// mentions cannot be inferred, so the caller keeps the declaration's
    /// bare type.
    fn inferTypeArgs(
        self: *TypeChecker,
        node_idx: NodeIdx,
        decl_node: NodeIdx,
        gparams: NodeList,
        templates: []const TypeIdx,
        value_types: []const TypeIdx,
    ) ?[]TypeIdx {
        const decl = self.arena.get(decl_node);
        const decl_name = switch (decl.*) {
            .struct_decl => |s| self.nameSlice(s.name),
            .enum_decl => |e| self.nameSlice(e.name),
            else => "",
        };

        var bindings = generics_mod.Bindings.init(self.allocator, gparams.indices.len) catch @panic("OOM");
        defer bindings.deinit(self.allocator);

        for (templates, value_types) |t, v| {
            generics_mod.unifyTemplate(self.type_pool, t, v, &bindings);
        }
        if (bindings.conflict) {
            const pname = if (bindings.conflict_index < gparams.indices.len)
                self.nameSlice(self.arena.get(gparams.indices[bindings.conflict_index]).identifier)
            else
                decl_name;
            self.errorAt(node_idx, "conflicting types for generic parameter '{s}' of '{s}'", .{
                pname, decl_name,
            });
            return null;
        }

        const out = self.allocator.alloc(TypeIdx, gparams.indices.len) catch @panic("OOM");
        for (gparams.indices, 0..) |_, i| {
            const bound = bindings.bound[i] orelse {
                self.allocator.free(out);
                return null;
            };
            if (!self.isConcrete(bound)) {
                self.allocator.free(out);
                return null;
            }
            out[i] = bound;
        }
        return out;
    }

    /// Whether a type mentions a generic parameter, so that its concrete
    /// value is not known yet.
    fn mentionsGenericParam(self: *const TypeChecker, ty: TypeIdx) bool {
        return switch (self.type_pool.get(ty)) {
            .generic_param => true,
            .pointer => |ptr| self.mentionsGenericParam(ptr.elem),
            .function => |f| blk: {
                for (f.param_types) |p| {
                    if (self.mentionsGenericParam(p)) break :blk true;
                }
                break :blk self.mentionsGenericParam(f.return_type);
            },
            .applied_struct => |a| blk: {
                for (a.args) |x| {
                    if (self.mentionsGenericParam(x)) break :blk true;
                }
                break :blk false;
            },
            .applied_enum => |a| blk: {
                for (a.args) |x| {
                    if (self.mentionsGenericParam(x)) break :blk true;
                }
                break :blk false;
            },
            else => false,
        };
    }

    fn checkMatchGuard(self: *TypeChecker, arm_idx: NodeIdx) void {
        const arm = self.arena.get(arm_idx);
        const guard = arm.match_arm.guard orelse return;
        const guard_ty = self.inferExprType(guard);
        if (!self.typesEqual(guard_ty, self.bool_ty)) {
            self.errorAt(guard, "match guard must be bool, got '{s}'", .{self.typeName(guard_ty)});
        }
    }

    fn checkMatchStmt(self: *TypeChecker, stmt_idx: NodeIdx, m: anytype) anyerror!void {
        const scrut_ty = self.inferExprType(m.scrutinee);
        const scrut_sem = self.type_pool.get(scrut_ty);
        if (scrut_sem == .enum_type) {
            const enum_node = scrut_sem.enum_type;
            for (m.arms.indices) |arm_idx| {
                _ = try self.checkEnumArm(arm_idx, enum_node, &.{});
            }
        } else if (scrut_sem == .applied_enum) {
            const enum_node = scrut_sem.applied_enum.decl;
            const args = scrut_sem.applied_enum.args;
            for (m.arms.indices) |arm_idx| {
                _ = try self.checkEnumArm(arm_idx, enum_node, args);
            }
        } else {
            for (m.arms.indices) |arm_idx| {
                const arm = self.arena.get(arm_idx);
                _ = self.inferExprType(arm.match_arm.pattern);
                self.checkMatchGuard(arm_idx);
                _ = self.inferExprType(arm.match_arm.body);
            }
        }
        self.setNodeType(stmt_idx, self.void_ty);
    }

    /// Check one enum match arm: verify the pattern names a variant of
    /// `enum_node`, bind its payload identifiers in an arm-local scope, and
    /// type the body. Returns the body's type (for expression-position
    /// matches). `args` are the scrutinee's type arguments, substituted into
    /// the payload types (R25/R27b).
    fn checkEnumArm(
        self: *TypeChecker,
        arm_idx: NodeIdx,
        enum_node: NodeIdx,
        args: []const TypeIdx,
    ) anyerror!TypeIdx {
        const arm = self.arena.get(arm_idx);
        const pattern = self.arena.get(arm.match_arm.pattern);
        // The `_` wildcard matches every variant and binds no payload.
        if (self.isWildcardPattern(pattern)) {
            _ = try self.pushBorrowScope(self.scopes.currentScope());
            defer self.popBorrowScope();
            _ = self.inferExprType(arm.match_arm.pattern);
            self.checkMatchGuard(arm_idx);
            return self.inferExprType(arm.match_arm.body);
        }
        const variant = self.enumVariantFor(enum_node, pattern) orelse {
            self.errorAt(arm_idx, "match arm pattern must be a variant of this enum", .{});
            _ = self.inferExprType(arm.match_arm.pattern);
            return self.inferExprType(arm.match_arm.body);
        };

        _ = try self.pushBorrowScope(self.scopes.currentScope());
        const variant_node = self.arena.get(variant.variant_node);
        const gparams = self.arena.get(enum_node).enum_decl.generic_params;
        if (pattern.* == .call) {
            for (pattern.call.args.indices, 0..) |arg_idx, i| {
                if (i >= variant_node.enum_variant.fields.indices.len) break;
                const arg = self.arena.get(arg_idx);
                if (arg.* != .identifier) continue;
                const field_ty = self.enumPayloadType(gparams, args, variant_node.enum_variant.fields.indices[i]);
                self.recordStorage(arg_idx);
                self.scopes.insert(self.nameSlice(arg.identifier), .{
                    .name = arg.identifier,
                    .kind = .local,
                    .decl_node = arg_idx,
                    .type_idx = field_ty,
                }) catch @panic("OOM");
            }
        }
        _ = self.inferExprType(arm.match_arm.pattern);
        self.checkMatchGuard(arm_idx);
        const body_ty = self.inferExprType(arm.match_arm.body);
        self.popBorrowScope();
        return body_ty;
    }

    /// Whether a match pattern is the `_` wildcard.
    fn isWildcardPattern(self: *const TypeChecker, pattern: *const Node) bool {
        return pattern.* == .identifier and std.mem.eql(u8, self.nameSlice(pattern.identifier), "_");
    }

    /// Match a pattern node against the variants of `enum_node`.
    fn enumVariantFor(self: *TypeChecker, enum_node: NodeIdx, pattern: *const Node) ?ast.EnumVariantInfo {
        const name: []const u8 = switch (pattern.*) {
            .identifier => |id| self.nameSlice(id),
            .call => |c| blk: {
                const callee = self.arena.get(c.func);
                if (callee.* != .identifier) return null;
                break :blk self.nameSlice(callee.identifier);
            },
            else => return null,
        };
        const vi = ast.findEnumVariant(self.arena, self.source, self.module_node, name) orelse return null;
        if (vi.enum_decl != enum_node) return null;
        return vi;
    }

    // ========================================================================
    // Indexing and iteration
    // ========================================================================

    fn inferSliceType(self: *TypeChecker, node_idx: NodeIdx, ia: anytype) TypeIdx {
        const obj_ty = self.inferExprType(ia.object);
        _ = self.inferExprType(ia.index);
        var sem = self.type_pool.get(obj_ty);
        const through_pointer = sem == .pointer;
        if (through_pointer) sem = self.type_pool.get(sem.pointer.elem);

        const elem_ty = switch (sem) {
            .array => |a| blk: {
                // A slice borrows array storage. Requiring an lvalue prevents a
                // view of a temporary array from bypassing the R44 escape rule.
                if (!through_pointer and !self.isLvalue(ia.object)) {
                    self.errorAt(node_idx, "slicing an array requires an lvalue with storage", .{});
                }
                break :blk a.elem;
            },
            .slice => |elem| elem,
            else => {
                self.errorAt(node_idx, "cannot slice a value of type '{s}'", .{self.typeName(obj_ty)});
                return self.void_ty;
            },
        };

        const range = self.arena.get(ia.index).range_expr;
        if (range.start != .none) self.checkSliceBound(node_idx, range.start);
        if (range.end != .none) self.checkSliceBound(node_idx, range.end);
        return self.type_pool.add(.{ .slice = elem_ty }) catch @panic("OOM");
    }

    fn checkSliceBound(self: *TypeChecker, node_idx: NodeIdx, bound: NodeIdx) void {
        const bound_ty = self.getNodeType(bound);
        if (self.type_pool.get(bound_ty) != .int) {
            self.errorAt(node_idx, "slice bounds must be integers, got '{s}'", .{self.typeName(bound_ty)});
        }
    }

    fn checkArrayIndex(self: *TypeChecker, node_idx: NodeIdx, obj_ty: TypeIdx, index: NodeIdx) void {
        var sem = self.type_pool.get(obj_ty);
        if (sem == .pointer) sem = self.type_pool.get(sem.pointer.elem);
        const kind: []const u8 = switch (sem) {
            .array => "array",
            .slice => "slice",
            else => return,
        };

        const index_ty = self.getNodeType(index);
        if (self.type_pool.get(index_ty) != .int) {
            self.errorAt(node_idx, "{s} index must be an integer, got '{s}'", .{ kind, self.typeName(index_ty) });
            return;
        }
        if (sem != .array) return;
        const len = sem.array.size orelse return;
        switch (self.evalComptime(index)) {
            .int => |value| {
                if (value < 0 or @as(u64, @intCast(value)) >= len) {
                    self.errorAt(node_idx, "array index {d} is out of bounds for length {d}", .{ value, len });
                }
            },
            else => {},
        }
    }

    fn checkRangeBound(self: *TypeChecker, node_idx: NodeIdx, bound_ty: TypeIdx) void {
        switch (self.type_pool.get(bound_ty)) {
            .int, .inferred, .generic_param, .void => {},
            else => self.errorAt(node_idx, "range loop bounds must be integers, got '{s}'", .{self.typeName(bound_ty)}),
        }
    }

    /// Element type produced by `obj[index]`.
    fn inferElementType(self: *TypeChecker, node_idx: NodeIdx, obj_ty: TypeIdx) TypeIdx {
        var sem = self.type_pool.get(obj_ty);
        if (sem == .pointer) sem = self.type_pool.get(sem.pointer.elem);
        return switch (sem) {
            .array => |a| a.elem,
            .slice => |e| e,
            // A type name used as a generic application (`Option[i32]`) is
            // not real indexing: the application denotes the type itself.
            // Unresolved identifiers (e.g. `Slice[T]` inside a generic fn)
            // fall back to i32.
            .struct_type, .applied_struct, .enum_type, .applied_enum, .applied_fn => obj_ty,
            .void, .inferred => self.i32_ty,
            else => blk: {
                self.errorAt(node_idx, "cannot index a value of type '{s}'", .{self.typeName(obj_ty)});
                break :blk self.void_ty;
            },
        };
    }

    /// Element type of a `for ... in` iterable, or void if not iterable.
    fn forEachElemType(self: *TypeChecker, node_idx: NodeIdx, iter_ty: TypeIdx) TypeIdx {
        var sem = self.type_pool.get(iter_ty);
        if (sem == .pointer) sem = self.type_pool.get(sem.pointer.elem);
        return switch (sem) {
            .array => |a| a.elem,
            .slice => |e| e,
            else => blk: {
                self.errorAt(node_idx, "'for ... in' requires a String, array or slice", .{});
                break :blk self.void_ty;
            },
        };
    }

    fn structFieldType(self: *TypeChecker, decl_node: NodeIdx, field_name: []const u8) ?TypeIdx {
        if (self.foreignChecker(decl_node)) |checker_value| {
            var checker = checker_value;
            defer checker.deinit();
            return checker.structFieldType(decl_node, field_name);
        }
        const s = self.arena.get(decl_node).struct_decl;
        for (s.fields.indices) |field_idx| {
            const field = self.arena.get(field_idx);
            if (std.mem.eql(u8, self.nameSlice(field.field.name), field_name)) {
                return self.declFieldType(s.generic_params, field.field.ty);
            }
        }
        return null;
    }

    /// The type of a field of an applied struct: the declared field type with
    /// the instance's type arguments substituted in (R25).
    fn appliedFieldType(
        self: *TypeChecker,
        decl_node: NodeIdx,
        args: []const TypeIdx,
        field_name: []const u8,
    ) ?TypeIdx {
        const t = self.structFieldType(decl_node, field_name) orelse return null;
        return generics_mod.substType(self.type_pool, t, args) catch @panic("OOM");
    }

    /// The semantic type of a declared field. A field typed directly by one of
    /// the declaration's generic parameters (`first: A`) becomes a
    /// `generic_param` placeholder that an application substitutes; every other
    /// type is resolved in place.
    fn declFieldType(self: *TypeChecker, generic_params: NodeList, ty: ast.TypeRepr) TypeIdx {
        switch (ty) {
            .plain => |n| {
                if (self.genericParamIndex(generic_params, n)) |i| {
                    return self.genericParamType(n, i);
                }
            },
            .reference, .mut_reference => |n| {
                if (self.genericParamIndex(generic_params, n)) |i| {
                    const inner = self.genericParamType(n, i);
                    return self.type_pool.add(.{ .pointer = .{
                        .elem = inner,
                        .mutable = ty == .mut_reference,
                    } }) catch @panic("OOM");
                }
            },
        }
        return self.inferTypeRefNode(ty);
    }

    fn inferTypeRefNode(self: *TypeChecker, ty: ast.TypeRepr) TypeIdx {
        return switch (ty) {
            .plain => |n| self.inferTypeRef(n),
            .reference, .mut_reference => |n| blk: {
                const pointee = self.inferTypeRef(n);
                break :blk self.type_pool.add(.{ .pointer = .{
                    .elem = pointee,
                    .mutable = ty == .mut_reference,
                } }) catch @panic("OOM");
            },
        };
    }

    fn resolveDeclType(self: *TypeChecker, decl_node: NodeIdx) TypeIdx {
        const decl = self.arena.get(decl_node);
        switch (decl.*) {
            .fn_decl => {
                if (decl.fn_decl.return_type) |ret| {
                    return self.inferTypeRef(ret);
                }
                return self.void_ty;
            },
            .struct_decl => {
                return self.type_pool.add(.{ .struct_type = decl_node }) catch @panic("OOM");
            },
            .enum_decl => {
                return self.type_pool.add(.{ .enum_type = decl_node }) catch @panic("OOM");
            },
            .field => {
                return self.inferTypeRefNode(decl.field.ty);
            },
            .param => {
                return self.inferTypeRef(decl.param.ty);
            },
            .let_stmt => {
                if (decl.let_stmt.ty) |ty| {
                    return self.inferTypeRef(ty);
                }
                if (decl.let_stmt.init_expr) |init_val| {
                    return self.inferExprType(init_val);
                }
                return self.void_ty;
            },
            else => return self.void_ty,
        }
    }

    fn typesEqual(self: *const TypeChecker, a: TypeIdx, b: TypeIdx) bool {
        if (a == b) return true;
        const ta = self.type_pool.get(a);
        const tb = self.type_pool.get(b);
        return self.semTypesEqual(ta, tb);
    }

    fn semTypesEqual(self: *const TypeChecker, a: SemType, b: SemType) bool {
        // A generic declaration and an application of it denote the same type
        // until the application's type arguments are substituted by
        // instantiation, which does not happen at this stage.
        if (a == .applied_enum and b == .enum_type) return a.applied_enum.decl == b.enum_type;
        if (a == .enum_type and b == .applied_enum) return a.enum_type == b.applied_enum.decl;
        if (a == .applied_struct and b == .struct_type) return a.applied_struct.decl == b.struct_type;
        if (a == .struct_type and b == .applied_struct) return a.struct_type == b.applied_struct.decl;
        if (@as(std.meta.Tag(SemType), a) != @as(std.meta.Tag(SemType), b)) return false;
        switch (a) {
            .void, .bool_type, .inferred => return true,
            .int => |ai| return ai.signed == b.int.signed and ai.bits == b.int.bits,
            .float => |af| return af == b.float,
            .pointer => |ap| return ap.mutable == b.pointer.mutable and self.typesEqual(ap.elem, b.pointer.elem),
            .function => |af| {
                const bf = b.function;
                if (!self.typesEqual(af.return_type, bf.return_type)) return false;
                if (af.param_types.len != bf.param_types.len) return false;
                for (af.param_types, bf.param_types) |pa, pb| {
                    if (!self.typesEqual(pa, pb)) return false;
                }
                return true;
            },
            .struct_type => |an| return an == b.struct_type,
            .applied_struct => |aa| return aa.decl == b.applied_struct.decl and self.typeListsEqual(aa.args, b.applied_struct.args),
            .enum_type => |an| return an == b.enum_type,
            .applied_enum => |aa| return aa.decl == b.applied_enum.decl and self.typeListsEqual(aa.args, b.applied_enum.args),
            .applied_fn => |aa| return aa.decl == b.applied_fn.decl and self.typeListsEqual(aa.args, b.applied_fn.args) and self.typesEqual(aa.sig, b.applied_fn.sig),
            .array => |aa| {
                const ba = b.array;
                return self.typesEqual(aa.elem, ba.elem) and aa.size == ba.size;
            },
            .slice => |ae| return self.typesEqual(ae, b.slice),
            .generic_param => |ag| return ag.index == b.generic_param.index,
            .type_value => return true,
        }
    }

    fn typeListsEqual(self: *const TypeChecker, a: []const TypeIdx, b: []const TypeIdx) bool {
        if (a.len != b.len) return false;
        for (a, b) |pa, pb| {
            if (!self.typesEqual(pa, pb)) return false;
        }
        return true;
    }

    fn typeName(self: *TypeChecker, idx: TypeIdx) []const u8 {
        if (idx == self.string_ty) return "String";
        if (idx == self.usize_ty) return "usize";
        if (idx == self.isize_ty) return "isize";
        const t = self.type_pool.get(idx);
        return switch (t) {
            .int => |i| blk: {
                const buf = &self.type_name_buf[self.type_name_toggle];
                self.type_name_toggle ^= 1;
                break :blk std.fmt.bufPrint(buf, "{s}{d}", .{ if (i.signed) "i" else "u", i.bits }) catch "int";
            },
            .void => "void",
            .bool_type => "bool",
            .float => |f| @tagName(f),
            .pointer => |ptr| if (ptr.mutable) "&mut reference" else "shared reference",
            .function => "function",
            .struct_type => |decl| self.declName(decl),
            .applied_struct => |a| self.declName(a.decl),
            .enum_type => |decl| self.declName(decl),
            .applied_enum => |a| self.declName(a.decl),
            .applied_fn => "function",
            .array => "array",
            .slice => "slice",
            .generic_param => "generic",
            .type_value => "type",
            .inferred => "inferred",
        };
    }

    pub fn getNodeTypes(self: *const TypeChecker) []const TypeIdx {
        return self.state.node_types.items;
    }

    /// The monomorphized instances, in creation order. Codegen emits one
    /// function per instance (R21 step 4).
    pub fn instances(self: *const TypeChecker) []const *GenericInstance {
        return self.state.instance_list.items;
    }

    /// The instance a call site resolves to, keyed by the callee node.
    pub fn instanceForCallee(self: *const TypeChecker, callee_node: NodeIdx) ?*GenericInstance {
        return self.state.instance_by_callee.get(callee_node);
    }

    /// The comptime value of a node. `.none` means the expression has no
    /// compile-time value.
    pub fn getComptimeValue(self: *const TypeChecker, node_idx: NodeIdx) ComptimeValue {
        const binding = self.state.comptime_values.get(node_idx) orelse return .{ .none = {} };
        return binding.value;
    }

    /// The branch a `comptime if` takes: true when the then-branch is taken.
    pub fn getComptimeBranch(self: *const TypeChecker, node_idx: NodeIdx) ?bool {
        return self.state.comptime_branches.get(node_idx);
    }
};

fn floatBits(kind: FloatKind) u16 {
    return switch (kind) {
        .f16 => 16,
        .f32 => 32,
        .f64 => 64,
    };
}

fn tryStd(what: anyerror!void) void {
    what catch @panic("OOM");
}

fn tryStdTy(what: anyerror!TypeIdx) TypeIdx {
    return what catch @panic("OOM");
}

/// The number of fields of a struct declaration.
fn structFieldCount(arena: *const AstArena, decl_idx: NodeIdx) u64 {
    const decl = arena.get(decl_idx);
    return switch (decl.*) {
        .struct_decl => |s| s.fields.indices.len,
        else => 0,
    };
}

/// The number of payload slots of an enum: the widest variant decides
/// (docs/semantics.md §3.2).
fn enumPayloadSlots(arena: *const AstArena, decl_idx: NodeIdx) u64 {
    const decl = arena.get(decl_idx);
    const e = decl.enum_decl;
    var widest: u64 = 0;
    for (e.variants.indices) |variant_idx| {
        const variant = arena.get(variant_idx).enum_variant;
        widest = @max(widest, variant.fields.indices.len);
    }
    return widest;
}

/// Numeric operators whose operands and result share one expected type.
fn binaryPropagatesExpected(op: BinaryOp) bool {
    return switch (op) {
        .add,
        .sub,
        .mul,
        .div,
        .mod,
        .bit_and,
        .bit_or,
        .bit_xor,
        .shift_left,
        .shift_right,
        => true,
        else => false,
    };
}

/// The source spelling of a binary operator, for a diagnostic that shows a
/// comptime expression the way it was written.
fn binaryOpName(op: BinaryOp) []const u8 {
    return switch (op) {
        .add => "+",
        .sub => "-",
        .mul => "*",
        .div => "/",
        .mod => "%",
        .bit_and => "&",
        .bit_or => "|",
        .bit_xor => "^",
        .shift_left => "<<",
        .shift_right => ">>",
        .eq => "==",
        .ne => "!=",
        .lt => "<",
        .gt => ">",
        .le => "<=",
        .ge => ">=",
        .and_op => "&&",
        .or_op => "||",
        .assign => "=",
        .add_assign => "+=",
        .sub_assign => "-=",
        .mul_assign => "*=",
        .div_assign => "/=",
        .range => "..",
    };
}

/// The source spelling of a unary operator, for a diagnostic that shows a
/// comptime expression the way it was written.
fn unaryOpName(op: ast.UnaryOp) []const u8 {
    return switch (op) {
        .neg => "-",
        .not => "!",
        .bit_not => "~",
        .ref => "&",
        .mut_ref => "&mut ",
    };
}

/// Lexicographic byte order, shared by comptime string comparisons and the
/// runtime-backed ordering operators.
fn compareBytes(left: []const u8, right: []const u8) i8 {
    const common_len = @min(left.len, right.len);
    for (left[0..common_len], right[0..common_len]) |a, b| {
        if (a < b) return -1;
        if (a > b) return 1;
    }
    if (left.len < right.len) return -1;
    if (left.len > right.len) return 1;
    return 0;
}

/// The comptime value of an integer operation.
fn comptimeIntOp(op: BinaryOp, l: i64, r: i64) ComptimeValue {
    return switch (op) {
        .add => ComptimeValue{ .int = l +% r },
        .sub => ComptimeValue{ .int = l -% r },
        .mul => ComptimeValue{ .int = l *% r },
        .div => if (r == 0) ComptimeValue{ .none = {} } else ComptimeValue{ .int = @divTrunc(l, r) },
        .mod => if (r == 0) ComptimeValue{ .none = {} } else ComptimeValue{ .int = @rem(l, r) },
        .eq => ComptimeValue{ .bool = l == r },
        .ne => ComptimeValue{ .bool = l != r },
        .lt => ComptimeValue{ .bool = l < r },
        .gt => ComptimeValue{ .bool = l > r },
        .le => ComptimeValue{ .bool = l <= r },
        .ge => ComptimeValue{ .bool = l >= r },
        .bit_and => ComptimeValue{ .int = l & r },
        .bit_or => ComptimeValue{ .int = l | r },
        .bit_xor => ComptimeValue{ .int = l ^ r },
        .shift_left => ComptimeValue{ .int = l << @as(u6, @truncate(@as(u64, @bitCast(r)))) },
        .shift_right => ComptimeValue{ .int = l >> @as(u6, @truncate(@as(u64, @bitCast(r)))) },
        .and_op => ComptimeValue{ .bool = l != 0 and r != 0 },
        .or_op => ComptimeValue{ .bool = l != 0 or r != 0 },
        else => ComptimeValue{ .none = {} },
    };
}

/// The comptime value of a floating-point operation.
fn comptimeFloatOp(op: BinaryOp, l: f64, r: f64) ComptimeValue {
    return switch (op) {
        .add => ComptimeValue{ .float = l + r },
        .sub => ComptimeValue{ .float = l - r },
        .mul => ComptimeValue{ .float = l * r },
        .div => ComptimeValue{ .float = l / r },
        .eq => ComptimeValue{ .bool = l == r },
        .ne => ComptimeValue{ .bool = l != r },
        .lt => ComptimeValue{ .bool = l < r },
        .gt => ComptimeValue{ .bool = l > r },
        .le => ComptimeValue{ .bool = l <= r },
        .ge => ComptimeValue{ .bool = l >= r },
        else => ComptimeValue{ .none = {} },
    };
}

const CheckRun = struct {
    arena: AstArena,
    type_pool: TypePool,
    diagnostics: diag.Diagnostics,
};

fn runCheck(allocator: Allocator, source: []const u8) !CheckRun {
    var arena = AstArena.init(allocator);
    var lex = @import("../lexer/lexer.zig").Lexer.init(allocator, source);
    defer lex.deinit();
    const tokens = try lex.tokenize();
    var diags = diag.Diagnostics.init(allocator);
    diags.owns_messages = true;
    var parser = @import("../parser/parser.zig").Parser.init(allocator, tokens, source, &arena, &diags);
    const module_node = parser.parseModule();
    var type_pool = types_mod.TypePool.init(allocator);
    {
        var resolver = @import("resolve.zig").Resolver.init(allocator, &arena, source, &type_pool, &diags, module_node);
        defer resolver.deinit();
        try resolver.resolve();
        var checker = TypeChecker.init(allocator, &arena, source, &type_pool, &diags, &resolver.scopes, module_node);
        defer checker.deinit();
        try checker.check();
    }
    return .{ .arena = arena, .type_pool = type_pool, .diagnostics = diags };
}

fn deinitCheck(res: *CheckRun) void {
    res.arena.deinit();
    res.type_pool.deinit();
    res.diagnostics.deinit();
}

/// Whether any diagnostic message contains `needle`. Used to pin the wording of
/// the prelude's own diagnostics without depending on unrelated ones.
fn hasMessage(diagnostics: *const diag.Diagnostics, needle: []const u8) bool {
    for (diagnostics.items.items) |item| {
        if (std.mem.indexOf(u8, item.message, needle) != null) return true;
    }
    return false;
}

/// The index of the AST node holding the `print(...)` call in `source`, if any.
fn findPrintCall(arena: *const AstArena, source: []const u8) ?NodeIdx {
    for (arena.nodes.items, 0..) |node, i| {
        if (node != .call) continue;
        const callee = arena.get(node.call.func);
        if (callee.* != .identifier) continue;
        if (std.mem.eql(u8, callee.identifier.slice(source), "print")) return @fromBackingInt(@intCast(i));
    }
    return null;
}

test "typecheck: empty module" {
    var res = try runCheck(std.testing.allocator, "");
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: extern calls use their declared signature and return type" {
    var res = try runCheck(std.testing.allocator,
        \\extern fn external_len(value: String) -> i64
        \\fn main() -> i64 {
        \\    let direct = external_len("abc")
        \\    return ("abcd" |> external_len) + direct
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: extern calls reject argument type and arity mismatches" {
    var wrong_type = try runCheck(std.testing.allocator,
        \\extern fn external_len(value: String) -> i64
        \\fn main() -> i64 { return external_len(1) }
    );
    defer deinitCheck(&wrong_type);
    try std.testing.expect(wrong_type.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&wrong_type.diagnostics, "argument 1 expects 'String' but got 'i32'"));

    var wrong_arity = try runCheck(std.testing.allocator,
        \\extern fn external_len(value: String) -> i64
        \\fn main() -> i64 { return external_len() }
    );
    defer deinitCheck(&wrong_arity);
    try std.testing.expect(wrong_arity.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&wrong_arity.diagnostics, "call has 0 arguments but the function takes 1"));
}

test "typecheck: module globals are visible to functions declared earlier and later" {
    var res = try runCheck(std.testing.allocator,
        \\fn bump(amount: i32) -> i32 {
        \\    counter = counter + amount
        \\    return counter
        \\}
        \\let threshold = 7
        \\let table = [3, 5, 8]
        \\mut counter: i32 = 0
        \\fn main() -> i32 {
        \\    if table[2] != threshold { return 1 }
        \\    return bump(2)
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: immutable globals reject direct and exclusive-address writes" {
    var direct = try runCheck(std.testing.allocator,
        \\let locked = 1
        \\fn main() -> i32 {
        \\    locked = 2
        \\    return locked
        \\}
    );
    defer {
        direct.arena.deinit();
        direct.type_pool.deinit();
        direct.diagnostics.deinit();
    }
    try std.testing.expect(hasMessage(&direct.diagnostics, "cannot assign to immutable global 'locked'"));

    var through_reference = try runCheck(std.testing.allocator,
        \\let locked = 1
        \\fn write(p: &mut i32) { p.* = 2 }
        \\fn main() -> i32 {
        \\    write(&mut locked)
        \\    return locked
        \\}
    );
    defer {
        through_reference.arena.deinit();
        through_reference.type_pool.deinit();
        through_reference.diagnostics.deinit();
    }
    try std.testing.expect(hasMessage(&through_reference.diagnostics, "exclusive reference to immutable global 'locked'"));
}

test "typecheck: module initializers evaluate ordinary function calls" {
    var res = try runCheck(std.testing.allocator,
        \\fn value() -> i32 { return 42 }
        \\let answer = value()
        \\fn main() -> i32 { return answer }
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: module initializers reject extern calls" {
    var res = try runCheck(std.testing.allocator,
        \\extern fn value() -> i32
        \\let runtime = value()
        \\fn main() -> i32 { return runtime }
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "extern function 'value' cannot be called at comptime"));
}

test "typecheck: comptime recursive functions compute array sizes and match patterns" {
    var res = try runCheck(std.testing.allocator,
        \\fn factorial(n: i32) -> i32 {
        \\    if n <= 1 { return 1 }
        \\    return n * factorial(n - 1)
        \\}
        \\let count = comptime factorial(4)
        \\let values: [comptime factorial(3)]i32 = [1, 2, 3, 4, 5, 6]
        \\fn main() -> i32 {
        \\    let selected = match 24 {
        \\        comptime factorial(4) => values[5],
        \\        _ => 0,
        \\    }
        \\    return selected + count
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: comptime evaluates monomorphized recursive generic calls" {
    var res = try runCheck(std.testing.allocator,
        \\fn sum_to[T](n: T) -> T {
        \\    if n == 0 { return 0 }
        \\    return n + sum_to(n - 1)
        \\}
        \\let count = comptime sum_to(4)
        \\let values: [count]i32 = [2, 3, 4, 5, 6, 7, 8, 9, 10, 11]
        \\comptime {
        \\    @assert(sum_to(4) == 10, "generic recursion failed")
        \\}
        \\fn main() -> i32 { return values[9] }
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: comptime function recursion has a depth diagnostic" {
    var res = try runCheck(std.testing.allocator,
        \\fn recurse(n: i32) -> i32 { return recurse(n + 1) }
        \\let invalid = comptime recurse(0)
        \\fn main() -> i32 { return 0 }
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "comptime function evaluation exceeded the 256-call depth limit"));
}

test "typecheck: comptime blocks compute globals array sizes and match patterns" {
    var res = try runCheck(std.testing.allocator,
        \\let sized: [count]i32 = lookup
        \\let count = comptime {
        \\    let base = 2
        \\    base + 2
        \\}
        \\let lookup = comptime {
        \\    mut values: [count]i32 = [0, 0, 0, 0]
        \\    mut i: i32 = 0
        \\    while i < count {
        \\        values[i] = i * i
        \\        i += 1
        \\    }
        \\    values
        \\}
        \\comptime {
        \\    @assert(lookup[3] == 9, "computed table mismatch")
        \\}
        \\fn main() -> i32 {
        \\    let value = match 4 {
        \\        count => 40,
        \\        comptime { 1 + 2 } => 30,
        \\        _ => 0,
        \\    }
        \\    return value + sized[3]
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: comptime assert failure is a source diagnostic" {
    var res = try runCheck(std.testing.allocator,
        \\comptime {
        \\    let answer = 42
        \\    @assert(answer == 0, "answer must be zero")
        \\}
        \\fn main() -> i32 { return 0 }
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "answer must be zero"));
}

test "typecheck: comptime expressions reject runtime values" {
    var expression = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let runtime = 42
        \\    return comptime runtime
        \\}
    );
    defer deinitCheck(&expression);
    try std.testing.expect(hasMessage(&expression.diagnostics, "comptime expression must be known at compile time"));

    var block = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let runtime = 42
        \\    return comptime { runtime }
        \\}
    );
    defer deinitCheck(&block);
    try std.testing.expect(hasMessage(&block.diagnostics, "comptime block result must be known at compile time"));
}

test "typecheck: cyclic comptime globals are diagnosed" {
    var res = try runCheck(std.testing.allocator,
        \\let first = second
        \\let second = first
        \\fn main() -> i32 { return 0 }
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "cyclic comptime evaluation"));
}

test "typecheck: comptime evaluation reports arithmetic and execution failures" {
    var division = try runCheck(std.testing.allocator,
        \\let invalid = comptime { 1 / 0 }
        \\fn main() -> i32 { return 0 }
    );
    defer deinitCheck(&division);
    try std.testing.expect(hasMessage(&division.diagnostics, "division by zero during comptime evaluation"));

    var endless = try runCheck(std.testing.allocator,
        \\let invalid = comptime {
        \\    mut i: i32 = 0
        \\    while true { i += 1 }
        \\    i
        \\}
        \\fn main() -> i32 { return 0 }
    );
    defer deinitCheck(&endless);
    try std.testing.expect(hasMessage(&endless.diagnostics, "comptime evaluation exceeded the 100000-step limit"));
}

test "typecheck: comptime if prunes dead branches in every semantic pass" {
    var res = try runCheck(std.testing.allocator,
        \\struct Box { value: i32 }
        \\fn main() -> i32 {
        \\    let source = Box{ .value = 1 }
        \\    let selected = comptime if true { 42 } else { "dead expression" }
        \\    comptime if false {
        \\        let wrong: i32 = "dead statement"
        \\        let uninitialized: i32
        \\        let moved = move source
        \\        return source.value + wrong + uninitialized
        \\    }
        \\    return selected
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: comptime if specializes each generic instance" {
    var res = try runCheck(std.testing.allocator,
        \\struct Sized { len: i32 }
        \\struct Plain { value: i32 }
        \\fn select_field[T](value: T) -> i32 {
        \\    comptime if @hasField(T, "len") {
        \\        return value.len
        \\    } else {
        \\        return value.value
        \\    }
        \\}
        \\fn main() -> i32 {
        \\    let sized = Sized{ .len = 4 }
        \\    let plain = Plain{ .value = 5 }
        \\    return select_field(sized) + select_field(plain)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: comptime if validates its condition and selected branch" {
    var condition = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    comptime if 1 { return 0 } else { return 1 }
        \\}
    );
    defer deinitCheck(&condition);
    try std.testing.expect(hasMessage(&condition.diagnostics, "a comptime condition must be a bool"));

    var selected = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    comptime if true {
        \\        let uninitialized: i32
        \\        return uninitialized
        \\    } else {
        \\        return 0
        \\    }
        \\}
    );
    defer deinitCheck(&selected);
    try std.testing.expect(hasMessage(&selected.diagnostics, "use of uninitialized binding 'uninitialized'"));
}

test "typecheck: module globals require an initializer" {
    var res = try runCheck(std.testing.allocator,
        \\let empty: i32
        \\fn main() -> i32 { return 0 }
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(hasMessage(&res.diagnostics, "requires an initializer"));
}

test "typecheck: integer literal" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    return 42
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: float literal" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> f64 {
        \\    return 3.14
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: string literal" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> String {
        \\    return "hello"
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: String is a byte slice and char is a byte" {
    var res = try runCheck(std.testing.allocator,
        \\fn first(text: String) -> char {
        \\    return text[0]
        \\}
        \\fn identity(bytes: []u8) -> String {
        \\    return bytes
        \\}
        \\fn main() -> u8 {
        \\    let text: String = "abc"
        \\    let bytes: []u8 = identity(text)
        \\    let explicit: char = 'x'
        \\    return first(bytes) + explicit
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: string concatenation comparison and prelude helpers" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> bool {
        \\    let combined: String = "ab" + "cd"
        \\    let also_combined = string_concat("a", "b")
        \\    return combined == "abcd" && combined != also_combined && "a" < "b" && "b" > "a" && "a" <= "a" && "b" >= "a" && string_len(combined) == 4 && string_compare("a", "b") < 0 && string_eq(also_combined, "ab")
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: integer conversion helpers return Strings" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> String {
        \\    let signed: String = itoa(-42)
        \\    let unsigned: String = utoa(42)
        \\    return signed + unsigned
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());

    var wrong_type = try runCheck(std.testing.allocator,
        \\fn main() -> String {
        \\    return itoa("42")
        \\}
    );
    defer deinitCheck(&wrong_type);
    try std.testing.expect(wrong_type.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&wrong_type.diagnostics, "'itoa' expects 'i64', got 'String'"));
}

test "typecheck: character literals contain exactly one byte" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    let too_many = 'ab'
        \\    let unknown_escape = '\x'
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expectEqual(@as(usize, 2), res.diagnostics.count(.@"error"));
    try std.testing.expect(hasMessage(&res.diagnostics, "character literal must contain exactly one byte"));
}

test "typecheck: bool literal" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> bool {
        \\    return true
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: if expression" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    if true {
        \\        return 1
        \\    } else {
        \\        return 2
        \\    }
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: while loop" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    mut s: i32 = 0
        \\    while s < 10 {
        \\        s = s + 1
        \\    }
        \\    return s
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: break and continue require an enclosing loop" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    break
        \\    continue
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "'break' used outside a loop"));
    try std.testing.expect(hasMessage(&res.diagnostics, "'continue' used outside a loop"));
}

test "typecheck: loop control does not cross a closure boundary" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    while true {
        \\        let f = || { break }
        \\    }
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "'break' used outside a loop"));
}

test "typecheck: break and continue accept nested loops" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    mut i: i32 = 0
        \\    while i < 3 {
        \\        for j in 0..3 {
        \\            if j == 1 { continue }
        \\            if i == 2 { break }
        \\        }
        \\        i = i + 1
        \\    }
        \\    return i
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: labeled loop control accepts enclosing labels and sibling reuse" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    outer: while true {
        \\        inner: for i in 0..3 {
        \\            if i == 1 { continue inner }
        \\            break outer
        \\        }
        \\    }
        \\    outer: for i in 0..3 {
        \\        break outer
        \\    }
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: targeted loop control rejects unknown labels" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    break missing
        \\    continue missing
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "'break' label 'missing' does not refer to an enclosing loop"));
    try std.testing.expect(hasMessage(&res.diagnostics, "'continue' label 'missing' does not refer to an enclosing loop"));
}

test "typecheck: nested loops reject duplicate labels" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    outer: while true {
        \\        outer: for i in 0..3 {
        \\            break outer
        \\        }
        \\    }
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "duplicate loop label 'outer' in enclosing loop scope"));
}

test "typecheck: labeled loop control does not cross a closure boundary" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    outer: while true {
        \\        let f = || { break outer }
        \\    }
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "'break' label 'outer' does not refer to an enclosing loop"));
}

test "typecheck: for range loop" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    mut s: i32 = 0
        \\    for i in 0..10 {
        \\        s = s + i
        \\    }
        \\    return s
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: match expression" {
    var res = try runCheck(std.testing.allocator,
        \\fn check(x: i32) -> i32 {
        \\    match x {
        \\        1 => 10,
        \\        2 => 20,
        \\    }
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: function call" {
    var res = try runCheck(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 {
        \\    return a + b
        \\}
        \\fn main() -> i32 {
        \\    return add(1, 2)
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: let with type annotation" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let x: i32 = 42
        \\    return x
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: let with inferred type" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let z = 42
        \\    return z
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
}

// ---------------------------------------------------------------------------
// Definite initialization (R46)
// ---------------------------------------------------------------------------

test "typecheck: array types literals copies and checked indices" {
    var res = try runCheck(std.testing.allocator,
        \\fn sum(values: [3]i32) -> i32 {
        \\    return values[0] + values[1] + values[2]
        \\}
        \\fn make() -> [2]i32 {
        \\    return [4, 5]
        \\}
        \\fn main() -> i32 {
        \\    mut values: [3]i32 = [1, 2, 3]
        \\    values[1] = 4
        \\    let copy = values
        \\    let pair = make()
        \\    let wide: [2]i64 = [8, 9]
        \\    mut index = 0
        \\    return sum(copy) + pair[1] + values[index]
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: array literal length and element types are checked" {
    var short = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    let values: [3]i32 = [1, 2]
        \\}
    );
    defer deinitCheck(&short);
    try std.testing.expect(hasMessage(&short.diagnostics, "array length mismatch: expected 3 element(s), got 2"));

    var mixed = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    let values = [1, true, 3]
        \\}
    );
    defer deinitCheck(&mixed);
    try std.testing.expect(hasMessage(&mixed.diagnostics, "array element 1 has type 'bool'; expected 'i32'"));

    var ascribed = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    let values: [2]i32 = [1, false]
        \\}
    );
    defer deinitCheck(&ascribed);
    try std.testing.expect(hasMessage(&ascribed.diagnostics, "array element 1 expects 'i32' but got 'bool'"));
}

test "typecheck: constant array indices are bounds checked" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let values = [10, 20, 30]
        \\    return values[3]
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "array index 3 is out of bounds for length 3"));

    var negative = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let values = [10, 20, 30]
        \\    return values[-1]
        \\}
    );
    defer deinitCheck(&negative);
    try std.testing.expect(hasMessage(&negative.diagnostics, "array index -1 is out of bounds for length 3"));
}

test "typecheck: empty arrays require an ascription" {
    var valid = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    let values: [0]i32 = []
        \\}
    );
    defer deinitCheck(&valid);
    try std.testing.expect(!valid.diagnostics.hasErrors());

    var invalid = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    let values = []
        \\}
    );
    defer deinitCheck(&invalid);
    try std.testing.expect(hasMessage(&invalid.diagnostics, "cannot infer the element type of an empty array literal"));
}

test "typecheck: slice views len indexing mutation iteration and generics" {
    var res = try runCheck(std.testing.allocator,
        \\fn first[T](values: []T) -> T {
        \\    return values[0]
        \\}
        \\fn middle(values: []i32) -> []i32 {
        \\    return values[1..3]
        \\}
        \\fn main() -> i32 {
        \\    mut values = [2, 4, 6, 8]
        \\    let all: []i32 = values[..]
        \\    let view = middle(all)
        \\    view[0] = 10
        \\    mut total = 0
        \\    for value in view {
        \\        total += value
        \\    }
        \\    let text = "abc"
        \\    return first(view) + total + all.len + text.len + text[1] as i32
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: slice indices and range bounds must be integers" {
    var index = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let values = [1, 2, 3]
        \\    let slice = values[..]
        \\    return slice[true]
        \\}
    );
    defer deinitCheck(&index);
    try std.testing.expect(hasMessage(&index.diagnostics, "slice index must be an integer, got 'bool'"));

    var bound = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    let values = [1, 2, 3]
        \\    let slice = values[0..false]
        \\}
    );
    defer deinitCheck(&bound);
    try std.testing.expect(hasMessage(&bound.diagnostics, "slice bounds must be integers, got 'bool'"));
}

test "typecheck: slice views require array storage and reject temporary arrays" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    let slice = [1, 2, 3][..]
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "slicing an array requires an lvalue with storage"));
}

test "typecheck: builtin len is read-only and not an addressable lvalue" {
    var assignment = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    let values = [1, 2, 3]
        \\    let slice = values[..]
        \\    slice.len = 4
        \\}
    );
    defer deinitCheck(&assignment);
    try std.testing.expect(hasMessage(&assignment.diagnostics, "cannot assign to read-only '.len'"));

    var address = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    let values = [1, 2, 3]
        \\    let slice = values[..]
        \\    let len = &slice.len
        \\}
    );
    defer deinitCheck(&address);
    try std.testing.expect(hasMessage(&address.diagnostics, "address-of requires an lvalue"));
}

test "typecheck: a slice of local array storage cannot escape" {
    var direct = try runCheck(std.testing.allocator,
        \\fn dangling() -> []i32 {
        \\    let values = [1, 2, 3]
        \\    return values[..]
        \\}
    );
    defer deinitCheck(&direct);
    try std.testing.expect(hasMessage(&direct.diagnostics, "reference to local 'values' escapes its block through return"));

    var binding = try runCheck(std.testing.allocator,
        \\fn dangling() -> []i32 {
        \\    let values = [1, 2, 3]
        \\    let slice = values[0..2]
        \\    return slice
        \\}
    );
    defer deinitCheck(&binding);
    try std.testing.expect(hasMessage(&binding.diagnostics, "reference to local 'values' escapes its block through return"));
}

test "typecheck: definite initialization rejects a straight-line read" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let x: i32
        \\    return x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expectEqual(@as(usize, 1), res.diagnostics.count(.@"error"));
    try std.testing.expect(hasMessage(&res.diagnostics, "use of uninitialized binding 'x'"));
}

test "typecheck: definite initialization rejects an assignment covered by only one branch" {
    var res = try runCheck(std.testing.allocator,
        \\fn choose(flag: bool) -> i32 {
        \\    let x: i32
        \\    if flag { x = 1 }
        \\    return x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expectEqual(@as(usize, 1), res.diagnostics.count(.@"error"));
    try std.testing.expect(hasMessage(&res.diagnostics, "use of possibly uninitialized binding 'x'"));
}

test "typecheck: definite initialization accepts assignments in both if branches" {
    var res = try runCheck(std.testing.allocator,
        \\fn choose(flag: bool) -> i32 {
        \\    let x: i32
        \\    if flag { x = 1 } else { x = 2 }
        \\    return x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: definite initialization ignores a branch that cannot fall through" {
    var res = try runCheck(std.testing.allocator,
        \\fn choose(flag: bool) -> i32 {
        \\    let x: i32
        \\    if flag { x = 1 } else { return 0 }
        \\    return x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: definite initialization rejects closure captures before assignment" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let x: i32
        \\    let read = || x
        \\    x = 1
        \\    return read()
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "cannot capture uninitialized binding 'x' in a closure"));
}

test "typecheck: definite initialization rejects closure captures that are only maybe assigned" {
    var res = try runCheck(std.testing.allocator,
        \\fn main(flag: bool) -> i32 {
        \\    let x: i32
        \\    if flag { x = 1 }
        \\    let read = || x
        \\    return read()
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "cannot capture possibly uninitialized binding 'x' in a closure"));
}

test "typecheck: definite initialization does not treat loop bodies as mandatory" {
    var res = try runCheck(std.testing.allocator,
        \\fn main(flag: bool) -> i32 {
        \\    let x: i32
        \\    while flag { x = 1 }
        \\    return x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expectEqual(@as(usize, 1), res.diagnostics.count(.@"error"));
    try std.testing.expect(hasMessage(&res.diagnostics, "use of uninitialized binding 'x'"));
}

test "typecheck: definite initialization accepts assignments in every enum arm" {
    var res = try runCheck(std.testing.allocator,
        \\enum Choice { First Second }
        \\fn choose(choice: Choice) -> i32 {
        \\    let x: i32
        \\    match choice {
        \\        First => { x = 1 },
        \\        Second => { x = 2 },
        \\    }
        \\    return x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: definite initialization excludes the panicking unmatched path" {
    var res = try runCheck(std.testing.allocator,
        \\enum Choice { First Second }
        \\fn choose(choice: Choice) -> i32 {
        \\    let x: i32
        \\    match choice {
        \\        First => { x = 1 },
        \\    }
        \\    return x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: definite initialization treats short-circuit right operands as optional" {
    var res = try runCheck(std.testing.allocator,
        \\fn main(flag: bool) -> bool {
        \\    let x: bool
        \\    flag && (x = true)
        \\    return x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "use of possibly uninitialized binding 'x'"));
}

test "typecheck: definite initialization checks generic bodies before instantiation" {
    var res = try runCheck(std.testing.allocator,
        \\fn bad[T](value: T) -> T {
        \\    let result: T
        \\    return result
        \\}
        \\fn main() -> i32 {
        \\    return bad(1)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "use of uninitialized binding 'result'"));
}

test "typecheck: delayed declarations require a type annotation" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    let x
        \\    x = 1
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "uninitialized binding 'x' requires a type annotation"));
}

test "typecheck: an initializing assignment cannot read its own uninitialized value" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let x: i32
        \\    x = x + 1
        \\    return x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expectEqual(@as(usize, 1), res.diagnostics.count(.@"error"));
    try std.testing.expect(hasMessage(&res.diagnostics, "use of uninitialized binding 'x'"));
}

test "typecheck: struct field access" {
    var res = try runCheck(std.testing.allocator,
        \\struct Vec2 {
        \\    x: f64
        \\    y: f64
        \\}
        \\fn main() -> f64 {
        \\    let v: Vec2 = Vec2{ .x = 1.0, .y = 2.0 }
        \\    return v.x
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: comparison returns bool" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> bool {
        \\    return 1 < 2
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: print resolves through the prelude" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    print("hello")
        \\    return 42
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: print takes a String and nothing else" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    print(42)
        \\    return 0
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "'print' expects 'String', got 'i32'"));
}

test "typecheck: print is arity checked" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    print("a", "b")
        \\    return 0
        \\}
    );
    defer {
        res.arena.deinit();
        res.type_pool.deinit();
        res.diagnostics.deinit();
    }
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "'print' takes 1 argument(s), got 2"));
}

test "typecheck: a prelude call is void" {
    const source =
        \\fn main() -> i32 {
        \\    print("hello")
        \\    return 42
        \\}
    ;
    const allocator = std.testing.allocator;
    var arena = AstArena.init(allocator);
    defer arena.deinit();
    var lex = @import("../lexer/lexer.zig").Lexer.init(allocator, source);
    defer lex.deinit();
    const tokens = try lex.tokenize();
    var diags = diag.Diagnostics.init(allocator);
    diags.owns_messages = true;
    defer diags.deinit();
    var parser = @import("../parser/parser.zig").Parser.init(allocator, tokens, source, &arena, &diags);
    const module_node = parser.parseModule();
    var type_pool = types_mod.TypePool.init(allocator);
    defer type_pool.deinit();

    var resolver = @import("resolve.zig").Resolver.init(allocator, &arena, source, &type_pool, &diags, module_node);
    defer resolver.deinit();
    try resolver.resolve();
    var checker = TypeChecker.init(allocator, &arena, source, &type_pool, &diags, &resolver.scopes, module_node);
    defer checker.deinit();
    try checker.check();

    const call = findPrintCall(&arena, source).?;
    // `print` produces no value a program can bind, so an i32 must not come
    // back from it.
    try std.testing.expect(checker.nodeType(call) == checker.voidTypeIndex());
    try std.testing.expect(!diags.hasErrors());
}

test "typecheck: generic application is accepted in type position" {
    var res = try runCheck(std.testing.allocator,
        \\struct Pair[A, B] {
        \\    first: A
        \\    second: B
        \\}
        \\struct Holder {
        \\    pair: Pair[i32, f64]
        \\}
        \\fn main() -> Pair[i32, f64] {
        \\    let p: Pair[i32, f64] = Pair[i32, f64]{ .first = 1, .second = 2.0 }
        \\    let h: Holder = Holder{ .pair = p }
        \\    return p
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

// ---------------------------------------------------------------------------
// References and dereference (R43)
// ---------------------------------------------------------------------------

test "typecheck: mutable and shared references support scalar dereference" {
    var res = try runCheck(std.testing.allocator,
        \\fn swap(a: &mut i32, b: &mut i32) {
        \\    let tmp = a.*
        \\    a.* = b.*
        \\    b.* = tmp
        \\}
        \\fn read(p: &i32) -> i32 {
        \\    return p.*
        \\}
        \\fn main() -> i32 {
        \\    mut x = 3
        \\    mut y = 7
        \\    {
        \\        swap(&mut x, &mut y)
        \\    }
        \\    return read(&x) * 10 + read(&y)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: dereference rejects a non-reference operand" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let x = 1
        \\    return x.*
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "cannot dereference non-reference type 'i32'"));
}

test "typecheck: dereference assignment requires an exclusive reference" {
    var res = try runCheck(std.testing.allocator,
        \\fn write(p: &i32) {
        \\    p.* = 2
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "cannot write through a shared reference"));
}

test "typecheck: shared references cannot satisfy exclusive parameters" {
    var res = try runCheck(std.testing.allocator,
        \\fn write(p: &mut i32) {
        \\    p.* = 2
        \\}
        \\fn main() {
        \\    let x = 1
        \\    write(&x)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "argument 1 expects '&mut reference' but got 'shared reference'"));
}

test "typecheck: null is rejected for plain references" {
    var res = try runCheck(std.testing.allocator,
        \\fn read(p: &i32) -> i32 {
        \\    return p.*
        \\}
        \\fn main() {
        \\    let p: &mut i32 = null
        \\    let x = read(null)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "'null' cannot be used as a non-null reference"));
}

test "typecheck: address-of accepts fields indices and dereferences" {
    var res = try runCheck(std.testing.allocator,
        \\struct Box { value: i32 }
        \\fn write(p: &mut i32) { p.* = 2 }
        \\fn f(p: &mut i32, text: String) -> i32 {
        \\    mut b = Box{ .value = 1 }
        \\    let field_value = {
        \\        let field = &b.value
        \\        field.*
        \\    }
        \\    let same_value = {
        \\        let same = &p.*
        \\        same.*
        \\    }
        \\    let char_value = {
        \\        let ch = &text[0]
        \\        ch.*
        \\    }
        \\    write(&mut b.value)
        \\    write(&mut p.*)
        \\    return field_value + same_value + char_value as i32
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: pointer-to-pointer chains and annotated reference locals" {
    var res = try runCheck(std.testing.allocator,
        \\fn set(pp: &mut &mut i32, value: i32) { pp.*.* = value }
        \\fn main() -> i32 {
        \\    mut x = 1
        \\    mut p: &mut i32 = &mut x
        \\    set(&mut p, 9)
        \\    return p.*
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: pointer arithmetic comparisons parameters and returns" {
    var res = try runCheck(std.testing.allocator,
        \\fn advance(p: &i32, distance: i32) -> &i32 { return p + distance }
        \\fn retreat(p: &i32, distance: i32) -> &i32 { return p - distance }
        \\fn main() -> bool {
        \\    let values = [10, 20, 30, 40]
        \\    let start = &values[0]
        \\    let third = advance(start, 2)
        \\    let second = retreat(third, 1)
        \\    return start == start && start != second && second < third && third > start && start <= second && third >= second
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: pointer arithmetic rejects invalid operands and operators" {
    var res = try runCheck(std.testing.allocator,
        \\fn invalid(p: &i32, offset: i32) {
        \\    let reversed = 1 + p
        \\    let sum = p + p
        \\    let difference = p - p
        \\    let bad_offset = p + true
        \\    let product = p * offset
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "pointer arithmetic requires a pointer on the left and an integer offset"));
    try std.testing.expect(hasMessage(&res.diagnostics, "operator '*' is not defined for pointer operands"));
}

test "typecheck: computed pointer dereference requires unsafe through local aliases" {
    var res = try runCheck(std.testing.allocator,
        \\fn direct(p: &i32) -> i32 { return (p + 1).* }
        \\fn alias(p: &i32) -> i32 {
        \\    let q = p - 1
        \\    return q.*
        \\}
        \\fn reassigned(p: &i32, other: &i32) -> i32 {
        \\    mut q = other
        \\    q = p + 1
        \\    q = other
        \\    return q.*
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "dereferencing a computed pointer requires an 'unsafe' block"));
}

test "typecheck: unsafe blocks permit computed-pointer dereference" {
    var res = try runCheck(std.testing.allocator,
        \\fn readAt(p: &i32, offset: i32) -> i32 {
        \\    return unsafe { (p + offset).* }
        \\}
        \\fn writeAt(p: &mut i32, offset: i32, value: i32) {
        \\    unsafe {
        \\        (p + offset).* = value
        \\    }
        \\}
        \\fn aliased(p: &i32, offset: i32) -> i32 {
        \\    unsafe {
        \\        let q = p + offset
        \\        return q.*
        \\    }
        \\}
        \\fn nested(p: &i32) -> i32 {
        \\    return unsafe { unsafe { (p + 1).* } }
        \\}
        \\fn main() -> i32 {
        \\    let values = [10, 20, 30]
        \\    let start = &values[0]
        \\    let total = readAt(start, 0) + aliased(start, 2) + nested(start)
        \\    mut target = [0, 0]
        \\    writeAt(&mut target[0], 1, 25)
        \\    return total + target[1]
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: unsafe blocks yield their trailing value" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let values = [10, 20, 30]
        \\    let p = &values[0]
        \\    let v = unsafe {
        \\        let q = p + 1
        \\        q.*
        \\    }
        \\    return v
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: unsafe permission does not survive the block" {
    var res = try runCheck(std.testing.allocator,
        \\fn launder(p: &i32) -> i32 {
        \\    let q = unsafe { p + 1 }
        \\    return q.*
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "dereferencing a computed pointer requires an 'unsafe' block"));
}

test "typecheck: unsafe blocks keep the always-on safety checks" {
    var res = try runCheck(std.testing.allocator,
        \\fn escape() -> &i32 {
        \\    let values = [1, 2]
        \\    unsafe {
        \\        let p = &values[0]
        \\        return p
        \\    }
        \\}
        \\fn conflicts() {
        \\    mut x = 1
        \\    unsafe {
        \\        let a = &mut x
        \\        let b = &mut x
        \\    }
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "reference to local 'values' escapes its block through return"));
    try std.testing.expect(hasMessage(&res.diagnostics, "exclusive borrow"));
}

test "typecheck: pointer arithmetic preserves local storage escape checks" {
    var res = try runCheck(std.testing.allocator,
        \\fn bad() -> &i32 {
        \\    let values = [1, 2]
        \\    let p = &values[0]
        \\    return p + 1
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "reference to local 'values' escapes its block through return"));
}

test "typecheck: address-of rejects rvalues" {
    var res = try runCheck(std.testing.allocator,
        \\fn make() -> i32 { return 1 }
        \\fn main() {
        \\    let a = &1
        \\    let b = &make()
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "cannot take the address of an rvalue"));
}

test "typecheck: local and parameter addresses cannot be returned" {
    var res = try runCheck(std.testing.allocator,
        \\fn direct() -> &i32 {
        \\    let x = 1
        \\    return &x
        \\}
        \\fn indirect() -> &i32 {
        \\    let x = 1
        \\    let p = &x
        \\    return p
        \\}
        \\fn parameter(x: i32) -> &i32 {
        \\    return &x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "reference to local 'x' escapes its block through return"));
}

test "typecheck: caller-owned references may be returned but local call results may not" {
    var valid = try runCheck(std.testing.allocator,
        \\fn identity(p: &i32) -> &i32 { return p }
        \\fn readdress(p: &i32) -> &i32 { return &p.* }
        \\fn main() -> i32 {
        \\    let x = 4
        \\    let p = identity(&x)
        \\    let q = readdress(p)
        \\    return q.*
        \\}
    );
    defer deinitCheck(&valid);
    try std.testing.expect(!valid.diagnostics.hasErrors());

    var invalid = try runCheck(std.testing.allocator,
        \\fn identity(p: &i32) -> &i32 { return p }
        \\fn bad() -> &i32 {
        \\    let x = 4
        \\    return identity(&x)
        \\}
    );
    defer deinitCheck(&invalid);
    try std.testing.expect(invalid.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&invalid.diagnostics, "reference to local 'x' escapes its block through return"));
}

test "typecheck: closure environments do not extend local address lifetimes" {
    var valid = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let x = 4
        \\    let p = &x
        \\    let f = || p.*
        \\    return f()
        \\}
    );
    defer deinitCheck(&valid);
    try std.testing.expect(!valid.diagnostics.hasErrors());

    var invalid = try runCheck(std.testing.allocator,
        \\fn bad() -> fn() -> i32 {
        \\    let x = 4
        \\    let p = &x
        \\    return || p.*
        \\}
    );
    defer deinitCheck(&invalid);
    try std.testing.expect(invalid.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&invalid.diagnostics, "reference to local 'x' escapes its block through return"));
}

test "typecheck: escaping closure records use outer storage when captures are lifetime-safe" {
    var res = try runCheck(std.testing.allocator,
        \\fn make_adder(base: i32) -> fn(i32) -> i32 {
        \\    region work {
        \\        let captured = base
        \\        let add = |x| x + captured
        \\        return add
        \\    }
        \\    return |x| x
        \\}
        \\fn make_assigned(base: i32) -> fn(i32) -> i32 {
        \\    mut add: fn(i32) -> i32 = |x| x
        \\    region work {
        \\        let captured = base
        \\        add = |x| x + captured
        \\    }
        \\    return add
        \\}
        \\fn main() -> i32 {
        \\    region caller {
        \\        let add = make_adder(40)
        \\        assert(add(2) == 42)
        \\        let assigned = make_assigned(41)
        \\        assert(assigned(1) == 42)
        \\    }
        \\    return 0
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: region-owned values cannot escape through return or outer assignment" {
    var res = try runCheck(std.testing.allocator,
        \\fn direct() -> String {
        \\    region direct_region {
        \\        return "value=" + itoa(1)
        \\    }
        \\    return "fallback"
        \\}
        \\fn assignment() -> i32 {
        \\    mut text = "outside"
        \\    region assignment_region {
        \\        text = "inside" + itoa(2)
        \\    }
        \\    return text.len as i32
        \\}
        \\fn capturing() -> fn() -> String {
        \\    region closure_region {
        \\        let text = "owned" + itoa(3)
        \\        return || text
        \\    }
        \\    return || "fallback"
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "value referencing region 'direct_region' cannot outlive the region through return"));
    try std.testing.expect(hasMessage(&res.diagnostics, "value referencing region 'assignment_region' escapes its region through assignment"));
    try std.testing.expect(hasMessage(&res.diagnostics, "value referencing region 'closure_region' cannot outlive the region through return"));
}

test "typecheck: propagation cannot return a region-owned error payload" {
    var res = try runCheck(std.testing.allocator,
        \\fn bad() -> Result[i32, String] {
        \\    region errors {
        \\        let failure: Result[i32, String] = Err("bad" + itoa(1))
        \\        let value = failure?
        \\        return Ok(value)
        \\    }
        \\    return Ok(0)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "value referencing region 'errors' cannot outlive the region through error propagation"));
}

test "typecheck: nested region values remain valid only within their owning extent" {
    var valid = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    region outer {
        \\        let text = "outer" + itoa(1)
        \\        region inner {
        \\            assert(text.len == 6)
        \\            let inner_text = "inner" + itoa(2)
        \\            assert(inner_text.len == 6)
        \\        }
        \\        assert(text.len == 6)
        \\    }
        \\    return 0
        \\}
    );
    defer deinitCheck(&valid);
    try std.testing.expect(!valid.diagnostics.hasErrors());

    var invalid = try runCheck(std.testing.allocator,
        \\fn bad() -> String {
        \\    region outer {
        \\        region inner {
        \\            return "inner" + itoa(2)
        \\        }
        \\    }
        \\    return "fallback"
        \\}
        \\fn branch_assignment(cond: bool) -> i32 {
        \\    mut text = "outside"
        \\    region outer {
        \\        let outer_text = "outer" + itoa(1)
        \\        region inner {
        \\            text = if cond { outer_text } else { "inner" + itoa(2) }
        \\        }
        \\    }
        \\    return text.len as i32
        \\}
    );
    defer deinitCheck(&invalid);
    try std.testing.expect(invalid.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&invalid.diagnostics, "value referencing region 'inner' cannot outlive the region through return"));
    try std.testing.expect(hasMessage(&invalid.diagnostics, "value referencing region 'inner' escapes its region through assignment"));
}

test "typecheck: branch-local address origins survive scope pop" {
    var res = try runCheck(std.testing.allocator,
        \\fn bad(cond: bool, p: &i32) -> &i32 {
        \\    let x = 4
        \\    return if cond {
        \\        let q = &x
        \\        q
        \\    } else {
        \\        p
        \\    }
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "reference to local 'x' escapes its block through return"));
}

test "typecheck: local addresses cannot escape into longer-lived storage" {
    var res = try runCheck(std.testing.allocator,
        \\struct Holder { p: &i32 }
        \\fn aggregate() -> Holder {
        \\    let x = 1
        \\    return Holder{ .p = &x }
        \\}
        \\fn assignment() -> i32 {
        \\    mut x = 1
        \\    mut h = Holder{ .p = &x }
        \\    {
        \\        let y = 2
        \\        h.p = &y
        \\    }
        \\    return 0
        \\}
        \\fn output(out: &mut &i32) {
        \\    let x = 1
        \\    out.* = &x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "escapes its block through return"));
    try std.testing.expect(hasMessage(&res.diagnostics, "reference to local 'y' escapes its block through assignment to longer-lived storage"));
    try std.testing.expect(hasMessage(&res.diagnostics, "reference to local 'x' escapes its block through assignment to longer-lived storage"));
}

test "typecheck: a reference to outer storage is valid in a shorter nested block" {
    var res = try runCheck(std.testing.allocator,
        \\fn read(p: &i32) -> i32 { return p.* }
        \\fn main() -> i32 {
        \\    let x = 4
        \\    {
        \\        let p = &x
        \\        let value = read(p)
        \\    }
        \\    return x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: exclusive address-of cannot pass through a shared reference" {
    var res = try runCheck(std.testing.allocator,
        \\fn f(p: &i32) {
        \\    let q = &mut p.*
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "cannot take an exclusive reference through a shared reference"));
}

// ---------------------------------------------------------------------------
// Borrow scopes and call-site aliasing (R45)
// ---------------------------------------------------------------------------

test "typecheck: shared borrows coexist and scoped borrows end at scope exit" {
    var res = try runCheck(std.testing.allocator,
        \\fn read(p: &i32) -> i32 { return p.* }
        \\fn write(p: &mut i32) { p.* = 4 }
        \\fn swap(a: &mut i32, b: &mut i32) {
        \\    let tmp = a.*
        \\    a.* = b.*
        \\    b.* = tmp
        \\}
        \\fn main() -> i32 {
        \\    mut x = 1
        \\    mut y = 2
        \\    {
        \\        let a = &x
        \\        let b = &x
        \\        if a.* != b.* { return 1 }
        \\    }
        \\    {
        \\        let p = &mut x
        \\        p.* = 3
        \\    }
        \\    {
        \\        write(&mut x)
        \\    }
        \\    {
        \\        read(&x)
        \\        read(&x)
        \\    }
        \\    swap(&mut x, &mut y)
        \\    return 0
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: conflicting exclusive borrows diagnose both locations" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    mut x = 1
        \\    let first = &mut x
        \\    let second = &mut x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expectEqual(@as(usize, 1), res.diagnostics.count(.@"error"));
    try std.testing.expectEqual(@as(usize, 1), res.diagnostics.count(.note));
    try std.testing.expect(hasMessage(&res.diagnostics, "cannot use exclusive borrow of 'x'"));
    try std.testing.expect(hasMessage(&res.diagnostics, "conflicting exclusive borrow of 'x'"));

    var error_at_second = false;
    var note_at_first = false;
    for (res.diagnostics.items.items) |item| {
        const loc = item.location orelse continue;
        if (item.severity == .@"error" and loc.line == 4) error_at_second = true;
        if (item.severity == .note and loc.line == 3) note_at_first = true;
    }
    try std.testing.expect(error_at_second);
    try std.testing.expect(note_at_first);
}

test "typecheck: shared and exclusive borrows conflict in either order" {
    var res = try runCheck(std.testing.allocator,
        \\fn sharedThenExclusive() {
        \\    mut x = 1
        \\    let shared = &x
        \\    let exclusive = &mut x
        \\}
        \\fn exclusiveThenShared() {
        \\    mut x = 1
        \\    let exclusive = &mut x
        \\    let shared = &x
        \\}
        \\fn throughParameter(p: &mut i32) {
        \\    let shared = &p.*
        \\    let exclusive = &mut p.*
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expectEqual(@as(usize, 3), res.diagnostics.count(.@"error"));
    try std.testing.expect(hasMessage(&res.diagnostics, "cannot use exclusive borrow of 'x': shared borrow"));
    try std.testing.expect(hasMessage(&res.diagnostics, "cannot use shared borrow of 'x': exclusive borrow"));
    try std.testing.expect(hasMessage(&res.diagnostics, "cannot use exclusive borrow of 'p': shared borrow"));
}

test "typecheck: call arguments reject overlapping exclusive and shared borrows" {
    var valid = try runCheck(std.testing.allocator,
        \\fn bothShared(a: &i32, b: &i32) { }
        \\fn bothExclusive(a: &mut i32, b: &mut i32) { }
        \\fn main() {
        \\    mut x = 1
        \\    mut y = 2
        \\    {
        \\        bothShared(&x, &x)
        \\    }
        \\    {
        \\        bothExclusive(&mut x, &mut y)
        \\    }
        \\}
    );
    defer deinitCheck(&valid);
    try std.testing.expect(!valid.diagnostics.hasErrors());

    var invalid = try runCheck(std.testing.allocator,
        \\fn bothExclusive(a: &mut i32, b: &mut i32) { }
        \\fn mixed(a: &mut i32, b: &i32) { }
        \\fn directExclusive() {
        \\    mut x = 1
        \\    bothExclusive(&mut x, &mut x)
        \\}
        \\fn directMixed() {
        \\    mut x = 1
        \\    mixed(&mut x, &x)
        \\}
        \\fn existingReference() {
        \\    mut x = 1
        \\    let p = &mut x
        \\    bothExclusive(p, p)
        \\}
        \\fn throughParameter(p: &mut i32) {
        \\    mixed(&mut p.*, &p.*)
        \\}
    );
    defer deinitCheck(&invalid);
    try std.testing.expectEqual(@as(usize, 4), invalid.diagnostics.count(.@"error"));
    try std.testing.expect(hasMessage(&invalid.diagnostics, "cannot use exclusive borrow of 'x'"));
    try std.testing.expect(hasMessage(&invalid.diagnostics, "cannot use shared borrow of 'x'"));
    try std.testing.expect(hasMessage(&invalid.diagnostics, "cannot use shared borrow of 'p'"));
}

test "typecheck: borrow identity uses the root binding for projected lvalues" {
    var valid = try runCheck(std.testing.allocator,
        \\struct Pair { a: i32, b: i32 }
        \\fn both(a: &mut i32, b: &mut i32) { }
        \\fn main() {
        \\    mut left = Pair{ .a = 1, .b = 2 }
        \\    mut right = Pair{ .a = 3, .b = 4 }
        \\    both(&mut left.a, &mut right.b)
        \\}
    );
    defer deinitCheck(&valid);
    try std.testing.expect(!valid.diagnostics.hasErrors());

    var invalid = try runCheck(std.testing.allocator,
        \\struct Pair { a: i32, b: i32 }
        \\fn both(a: &mut i32, b: &mut i32) { }
        \\fn main() {
        \\    mut pair = Pair{ .a = 1, .b = 2 }
        \\    both(&mut pair.a, &mut pair.b)
        \\}
    );
    defer deinitCheck(&invalid);
    try std.testing.expectEqual(@as(usize, 1), invalid.diagnostics.count(.@"error"));
    try std.testing.expect(hasMessage(&invalid.diagnostics, "cannot use exclusive borrow of 'pair'"));
}

// ---------------------------------------------------------------------------
// Function values and closures (R4, R5, R7, R9, R11, R30)
// ---------------------------------------------------------------------------

/// The `n`th closure node in `arena` in arena (post-parse) order, if any. Nodes
/// are appended after their children, so a nested closure precedes the closure
/// that contains it. Node 0 is the arena's reserved sentinel and is skipped.
fn nthClosure(arena: *const AstArena, n: usize) ?NodeIdx {
    var seen: usize = 0;
    var i: usize = 1;
    while (i < arena.nodes.items.len) : (i += 1) {
        if (arena.nodes.items[i] != .closure) continue;
        if (seen == n) return @fromBackingInt(@intCast(i));
        seen += 1;
    }
    return null;
}

/// The name of a capture entry: the binding introduced by a `let` statement or
/// a `param`.
fn captureName(arena: *const AstArena, source: []const u8, node_idx: NodeIdx) []const u8 {
    const node = arena.get(node_idx);
    return switch (node.*) {
        .let_stmt => |l| l.name.slice(source),
        .param => |p| p.name.slice(source),
        else => "<unknown>",
    };
}

test "typecheck: fn value call through a local" {
    var res = try runCheck(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 {
        \\    return a + b
        \\}
        \\fn main() -> i32 {
        \\    let f = add
        \\    return f(1, 2)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: fn value passed to a fn parameter" {
    var res = try runCheck(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 {
        \\    return a + b
        \\}
        \\fn apply(f: fn(i32, i32) -> i32, x: i32, y: i32) -> i32 {
        \\    return f(x, y)
        \\}
        \\fn main() -> i32 {
        \\    let f = add
        \\    return apply(f, 1, 2)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: fn value stored in a struct field and called" {
    var res = try runCheck(std.testing.allocator,
        \\struct Handler {
        \\    f: fn(i32) -> i32
        \\}
        \\fn inc(x: i32) -> i32 {
        \\    return x + 1
        \\}
        \\fn main() -> i32 {
        \\    let h = Handler{ .f = inc }
        \\    return h.f(2)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: closure with an annotated parameter" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let f = |x: i32| x + 1
        \\    return f(2)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: closure infers its parameter from the body" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let f = |x| x + 1
        \\    return f(2)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: closure infers from a let annotation" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let f: fn(i32) -> i32 = |x| x + 1
        \\    return f(2)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: closure infers from a parameter type at the call site" {
    var res = try runCheck(std.testing.allocator,
        \\fn apply(f: fn(i32) -> i32, x: i32) -> i32 {
        \\    return f(x)
        \\}
        \\fn main() -> i32 {
        \\    return apply(|v| v + 1, 2)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: block-bodied closure infers its return type" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let f = |x: i32| {
        \\        let y = x + 1
        \\        return y
        \\    }
        \\    return f(1)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: closure with no expected or inferred parameter type is an error" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    let f = |x| 42
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "cannot infer parameter type of closure parameter 'x'"));
}

test "typecheck: closure captures in source order with dedup" {
    const source =
        \\fn main() -> i32 {
        \\    let a = 1
        \\    let outer = |x: i32| {
        \\        let inner = |y: i32| x + y + a + a
        \\        return inner(3)
        \\    }
        \\    return outer(2)
        \\}
    ;
    var res = try runCheck(std.testing.allocator, source);
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());

    // The parser appends a closure node after its body, so the inner closure
    // comes first in arena order.
    const inner = nthClosure(&res.arena, 0).?;
    const outer = nthClosure(&res.arena, 1).?;

    const outer_env = res.arena.get(outer).closure.env;
    try std.testing.expectEqual(@as(usize, 1), outer_env.indices.len);
    try std.testing.expectEqualStrings("a", captureName(&res.arena, source, outer_env.indices[0]));

    // `x` is free for the inner closure; `a` used twice appears once.
    const inner_env = res.arena.get(inner).closure.env;
    try std.testing.expectEqual(@as(usize, 2), inner_env.indices.len);
    try std.testing.expectEqualStrings("x", captureName(&res.arena, source, inner_env.indices[0]));
    try std.testing.expectEqualStrings("a", captureName(&res.arena, source, inner_env.indices[1]));
}

test "typecheck: closure does not capture module fns or type names" {
    const source =
        \\struct S {
        \\    v: i32
        \\}
        \\fn helper(x: i32) -> i32 {
        \\    return x
        \\}
        \\fn main() -> i32 {
        \\    let f = |x: i32| {
        \\        let s = S{ .v = helper(x) }
        \\        return s.v
        \\    }
        \\    return f(1)
        \\}
    ;
    var res = try runCheck(std.testing.allocator, source);
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());

    const f = nthClosure(&res.arena, 0).?;
    try std.testing.expectEqual(@as(usize, 0), res.arena.get(f).closure.env.indices.len);
}

test "typecheck: closure captures an enclosing fn parameter" {
    const source =
        \\fn make(x: i32) -> i32 {
        \\    let f = |y: i32| x + y
        \\    return f(1)
        \\}
        \\fn main() -> i32 {
        \\    return make(2)
        \\}
    ;
    var res = try runCheck(std.testing.allocator, source);
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());

    const f = nthClosure(&res.arena, 0).?;
    const env = res.arena.get(f).closure.env;
    try std.testing.expectEqual(@as(usize, 1), env.indices.len);
    try std.testing.expectEqualStrings("x", captureName(&res.arena, source, env.indices[0]));
}

test "typecheck: pipeline with a hole and a bare fn value" {
    var res = try runCheck(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 {
        \\    return a + b
        \\}
        \\fn inc(x: i32) -> i32 {
        \\    return x + 1
        \\}
        \\fn main() -> i32 {
        \\    let a = 1
        \\    let b = 2
        \\    let c = a |> add(_, b)
        \\    let d = c |> inc
        \\    let e = a |> add(b)
        \\    return d + e
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: pipeline into a closure" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let x = 1
        \\    let y = x |> |v| v + 1
        \\    return y
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: a hole outside a pipeline is an error" {
    var res = try runCheck(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 {
        \\    return a + b
        \\}
        \\fn main() -> i32 {
        \\    return add(_, 1)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "'_' hole outside a pipeline"));
}

// ---------------------------------------------------------------------------
// Error propagation `?` (R26-R29)
// ---------------------------------------------------------------------------

test "typecheck: `?` on a concrete Result-shaped enum yields the success payload" {
    var res = try runCheck(std.testing.allocator,
        \\struct Config {
        \\    port: i32
        \\}
        \\enum LoadResult {
        \\    Ok(Config)
        \\    Err(i32)
        \\}
        \\fn load() -> LoadResult {
        \\    return Ok(Config{ .port = 8080 })
        \\}
        \\fn main() -> LoadResult {
        \\    let c = load()?
        \\    let p: i32 = c.port
        \\    return Ok(Config{ .port = p })
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: prelude Result and Option construct and propagate without declarations" {
    var res = try runCheck(std.testing.allocator,
        \\fn fetch() -> Result[i32, String] {
        \\    return Ok(1)
        \\}
        \\fn find() -> Option[i32] {
        \\    return Some(1)
        \\}
        \\fn from_result() -> Result[i32, String] {
        \\    let x = fetch()?
        \\    return Ok(x)
        \\}
        \\fn from_option() -> Option[i32] {
        \\    let y = find()?
        \\    return Some(y)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: `?` requires the enclosing fn to return the same enum" {
    var res = try runCheck(std.testing.allocator,
        \\fn f(r: Result[i32, String]) -> Option[i32] {
        \\    let x = r?
        \\    return Some(1)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "'?' requires the enclosing function to return the same Result/Option type"));
}

test "typecheck: `?` in void fns and closures uses an early unit return" {
    var res = try runCheck(std.testing.allocator,
        \\fn consume(r: Result[i32, String]) {
        \\    let x = r?
        \\}
        \\fn main() -> i32 {
        \\    let f: fn(Result[i32, String]) -> void = |r| {
        \\        let x = r?
        \\    }
        \\    consume(Ok(1))
        \\    f(Err("stop"))
        \\    return 0
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: `?` outside a function or closure is rejected" {
    var res = try runCheck(std.testing.allocator,
        \\let value = Ok(1)?
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "'?' requires an enclosing function or closure"));
}

test "typecheck: `?` on a non-enum value is rejected" {
    var res = try runCheck(std.testing.allocator,
        \\fn f() -> i32 {
        \\    let x = 1?
        \\    return x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "'?' needs a Result or Option value, got 'i32'"));
}

test "typecheck: `?` rejects a three-variant enum" {
    var res = try runCheck(std.testing.allocator,
        \\enum Three {
        \\    A(i32)
        \\    B
        \\    C
        \\}
        \\fn f(x: Three) -> Three {
        \\    let y = x?
        \\    return x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "'?' needs a one-payload success variant and an error variant"));
}

test "typecheck: `?` rejects a two-variant enum with no payload variant" {
    var res = try runCheck(std.testing.allocator,
        \\enum Neither {
        \\    A
        \\    B
        \\}
        \\fn f(x: Neither) -> Neither {
        \\    let y = x?
        \\    return x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "one-payload success variant"));
}

test "typecheck: `?` rejects a multi-field error variant" {
    var res = try runCheck(std.testing.allocator,
        \\enum Wide {
        \\    Ok(i32)
        \\    Err(i32, i32)
        \\}
        \\fn f(x: Wide) -> Wide {
        \\    let y = x?
        \\    return x
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "one-payload success variant"));
}

test "typecheck: `?` at comptime is rejected" {
    var res = try runCheck(std.testing.allocator,
        \\fn f(r: Result[i32, String]) -> Result[i32, String] {
        \\    comptime {
        \\        let x = r?
        \\    }
        \\    return Ok(1)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "'?' cannot propagate at comptime"));
}

test "typecheck: chained `?` on a self-referential enum" {
    var res = try runCheck(std.testing.allocator,
        \\enum Nest {
        \\    Ok(Nest)
        \\    Err(i32)
        \\}
        \\fn f(n: Nest) -> Nest {
        \\    let a = n?
        \\    let b = a?
        \\    return b
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: `?` in a closure fixes its inferred return to the enum" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let f = |r: Result[i32, String]| {
        \\        let x = r?
        \\        return Ok(1)
        \\    }
        \\    return 1
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: an expression-bodied closure cannot drop the propagated enum" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let f = |r: Result[i32, String]| r?
        \\    return 1
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "closure body has type"));
}

test "typecheck: a tail `?` in an expression-bodied closure with a fixed return type" {
    var res = try runCheck(std.testing.allocator,
        \\enum Res {
        \\    Ok(i32)
        \\    Err(String)
        \\}
        \\fn main() -> i32 {
        \\    let f: fn(Res) -> Res = |r| r?
        \\    return 1
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: a tail `?` with an annotated parameter under a fixed return type" {
    var res = try runCheck(std.testing.allocator,
        \\enum Res {
        \\    Ok(i32)
        \\    Err(String)
        \\}
        \\fn main() -> i32 {
        \\    let f: fn(Res) -> Res = |r: Res| r?
        \\    return 1
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: a contextual closure accepts a tail `?`" {
    var res = try runCheck(std.testing.allocator,
        \\enum Res {
        \\    Ok(i32)
        \\    Err(String)
        \\}
        \\fn apply(g: fn(Res) -> Res) -> i32 {
        \\    return 1
        \\}
        \\fn main() -> i32 {
        \\    let a = apply(|r: Res| r?)
        \\    return a
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: a tail `?` against a different return enum still errors" {
    var res = try runCheck(std.testing.allocator,
        \\enum Res {
        \\    Ok(i32)
        \\    Err(String)
        \\}
        \\enum Other {
        \\    Ok(i32)
        \\    Err(String)
        \\}
        \\fn main() -> i32 {
        \\    let f: fn(Res) -> Other = |r| r?
        \\    return 1
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "closure body has type"));
}

test "typecheck: a full two-arm enum match still type-checks" {
    var res = try runCheck(std.testing.allocator,
        \\enum Load {
        \\    Ok(i32)
        \\    Err(i32)
        \\}
        \\fn f(r: Load) -> Load {
        \\    return match r {
        \\        Ok(v) => Ok(v),
        \\        Err(e) => Err(e),
        \\    }
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: `?` in a match arm body" {
    var res = try runCheck(std.testing.allocator,
        \\enum Load {
        \\    Ok(i32)
        \\    Err(i32)
        \\}
        \\fn f(r: Load, o: Load) -> Load {
        \\    return match r {
        \\        Ok(v) => Ok(v),
        \\        Err(_) => Ok(o?),
        \\    }
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: prelude id/pipe/compose types" {
    var res = try runCheck(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 { return a + b }
        \\fn inc(x: i32) -> i32 { return x + 1 }
        \\fn double(x: i32) -> i32 { return x * 2 }
        \\fn main() -> i32 {
        \\    let a: i32 = id(5)
        \\    let b: i32 = pipe(3, inc)
        \\    let c: fn(i32) -> i32 = compose(double, inc)
        \\    let d: fn(i32) -> fn(i32) -> i32 = curry(add)
        \\    let e: fn(i32, i32) -> i32 = uncurry(d)
        \\    return a + b + c(1) + e(1, 2)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: prelude curry/uncurry arity errors" {
    var res = try runCheck(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 { return a + b }
        \\fn main() -> i32 {
        \\    let x = curry(add, 1)
        \\    return 0
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "'curry' takes 1 argument(s)"));

    var res2 = try runCheck(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 { return a + b }
        \\fn main() -> i32 {
        \\    let x = uncurry(add, 1)
        \\    return 0
        \\}
    );
    defer deinitCheck(&res2);
    try std.testing.expect(res2.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res2.diagnostics, "'uncurry' takes 1 argument(s)"));
}

test "typecheck: prelude composition expects function of two arguments" {
    var res = try runCheck(std.testing.allocator,
        \\fn inc(x: i32) -> i32 { return x + 1 }
        \\fn main() -> i32 {
        \\    let x = curry(inc)
        \\    return 0
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "'curry' expects a function of two arguments"));
}

test "typecheck: an oversized composition call is rejected without overflowing" {
    var res = try runCheck(std.testing.allocator,
        \\fn add(a: i32, b: i32) -> i32 { return a + b }
        \\fn main() -> i32 {
        \\    let x = curry(add, 1, 2, 3, 4, 5, 6, 7, 8)
        \\    return 0
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "'curry' takes at most 2 arguments"));
}

test "typecheck: pipe with prelude identifier" {
    var res = try runCheck(std.testing.allocator,
        \\fn inc(x: i32) -> i32 { return x + 1 }
        \\fn main() -> i32 {
        \\    let x = 3 |> inc
        \\    let y = 3 |> id
        \\    return x + y
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

// --- de-OOP regression tests: removed OOP syntax must fail with diagnostics
// referencing the function model, not methods/interfaces/Self. ---

test "typecheck: calling a struct field like a method is rejected" {
    // Dot is field access only now; `b.value()` must not lower to a method call.
    var res = try runCheck(std.testing.allocator,
        \\struct Box { value: i32 }
        \\fn main() -> i32 {
        \\    let b = Box{ .value = 7 }
        \\    b.value()
        \\    return 0
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "cannot call a value of type 'i32'"));
}

test "typecheck: calling a bare value like a function is rejected" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let x = 5
        \\    x()
        \\    return 0
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "cannot call a value of type 'i32'"));
}

test "typecheck: Self is not a usable type" {
    var res = try runCheck(std.testing.allocator,
        \\fn f(self: Self) { }
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "undefined identifier 'Self'"));
}

test "typecheck: the legal cast matrix is accepted" {
    var res = try runCheck(std.testing.allocator,
        \\enum Color { Red, Green, Blue }
        \\
        \\fn tag(c: Color) -> u64 {
        \\    return c as u64
        \\}
        \\
        \\fn main() -> i32 {
        \\    let narrow = 1000 as i32
        \\    let widen: u64 = 7 as u32 as u64
        \\    let to_float = narrow as f64
        \\    let to_int: i32 = 3.75 as i32
        \\    let narrow_float: f32 = 2.5 as f32
        \\    let widen_float = narrow_float as f64
        \\    let resign: u32 = narrow as u32
        \\    let same = narrow as i32
        \\    let tag_value = tag(Green)
        \\    if tag_value != 2 as u64 { return 1 }
        \\    if to_float != 1000.0 { return 2 }
        \\    if to_int != 3 { return 3 }
        \\    return same
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: integer literals adopt expected types throughout expressions" {
    var res = try runCheck(std.testing.allocator,
        \\let global: u64 = 9
        \\struct Box { value: u16 }
        \\fn bump(value: u64) -> u64 {
        \\    mut copy = value
        \\    copy += 1
        \\    copy = copy + 2
        \\    return copy
        \\}
        \\fn negative() -> i16 { return -3 }
        \\fn main() -> i32 {
        \\    let direct: u64 = 42
        \\    let expression: u64 = 1 + 2
        \\    let nested: i16 = (-4)
        \\    let box = Box{ .value = 7 }
        \\    if bump(40) != 43 { return 1 }
        \\    if 3 + direct != 45 { return 2 }
        \\    if direct + (1 + 2) != 45 { return 3 }
        \\    if expression != 3 { return 4 }
        \\    if nested + negative() != -7 { return 5 }
        \\    if box.value != 7 { return 6 }
        \\    if global != 9 { return 7 }
        \\    return 0
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: mixed integer widths require as and report a location" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    let small: i32 = 1
        \\    let large: i64 = 2
        \\    let sum = small + large
        \\    let less = small < large
        \\}
    );
    defer deinitCheck(&res);

    var width_errors: usize = 0;
    var found_sum = false;
    var found_comparison = false;
    for (res.diagnostics.items.items) |item| {
        if (std.mem.indexOf(u8, item.message, "integer widths differ, use `as`") == null) continue;
        width_errors += 1;
        const loc = item.location orelse return error.MissingDiagnosticLocation;
        if (loc.line == 4) found_sum = true;
        if (loc.line == 5) found_comparison = true;
    }
    try std.testing.expectEqual(@as(usize, 2), width_errors);
    try std.testing.expect(found_sum);
    try std.testing.expect(found_comparison);
}

test "typecheck: explicit casts resolve integer width mismatches" {
    var res = try runCheck(std.testing.allocator,
        \\fn widen(small: i32, large: i64) -> i64 {
        \\    return small as i64 + large
        \\}
        \\fn narrow(large: i64) -> i32 { return large as i32 }
        \\fn main() -> i32 {
        \\    let small: i32 = 3
        \\    let large: i64 = 4
        \\    if widen(small, large) != 7 { return 1 }
        \\    if narrow(large) != 4 { return 2 }
        \\    return small + 5
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: equal-width integers still require matching signedness" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    let signed: i32 = 1
        \\    let unsigned: u32 = 2
        \\    let sum = signed + unsigned
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "integer signedness differs, use `as`"));
}

test "typecheck: implicit integer narrowing is rejected in returns and assignments" {
    var res = try runCheck(std.testing.allocator,
        \\fn badReturn(value: i64) -> i32 { return value }
        \\fn main() {
        \\    mut small: i32 = 0
        \\    let large: i64 = 1
        \\    small = large
        \\    small += large
        \\}
    );
    defer deinitCheck(&res);

    var width_errors: usize = 0;
    for (res.diagnostics.items.items) |item| {
        if (std.mem.indexOf(u8, item.message, "integer widths differ, use `as`") != null) {
            width_errors += 1;
            try std.testing.expect(item.location != null);
        }
    }
    try std.testing.expectEqual(@as(usize, 3), width_errors);
}

test "typecheck: struct casts are rejected" {
    var res = try runCheck(std.testing.allocator,
        \\struct Vec2 { x: i32, y: i32 }
        \\
        \\fn main() -> i32 {
        \\    let v = Vec2 { x: 1, y: 2 }
        \\    let n = v as i32
        \\    return n
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "invalid cast from 'Vec2' to 'i32'"));
}

test "typecheck: string and integer casts are rejected in both directions" {
    var to_int = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let s = "hello"
        \\    return s as i32
        \\}
    );
    defer deinitCheck(&to_int);
    try std.testing.expect(hasMessage(&to_int.diagnostics, "invalid cast from 'String' to 'i32'"));

    var to_string = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    let n = 42 as String
        \\}
    );
    defer deinitCheck(&to_string);
    try std.testing.expect(hasMessage(&to_string.diagnostics, "invalid cast from 'i32' to 'String'"));
}

test "typecheck: int-to-enum and bool casts are rejected" {
    var to_enum = try runCheck(std.testing.allocator,
        \\enum Color { Red, Green, Blue }
        \\
        \\fn main() {
        \\    let c = 1 as Color
        \\}
    );
    defer deinitCheck(&to_enum);
    try std.testing.expect(hasMessage(&to_enum.diagnostics, "invalid cast from 'i32' to 'Color'"));

    var from_bool = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let flag = true
        \\    return flag as i32
        \\}
    );
    defer deinitCheck(&from_bool);
    try std.testing.expect(hasMessage(&from_bool.diagnostics, "invalid cast from 'bool' to 'i32'"));
}

test "typecheck: a cast result is an rvalue" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() {
        \\    let p = &(5 as i64)
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(res.diagnostics.hasErrors());
    try std.testing.expect(hasMessage(&res.diagnostics, "cannot take the address of an rvalue"));
}

test "typecheck: a numeric cast folds inside a global initializer" {
    var res = try runCheck(std.testing.allocator,
        \\let limit: u8 = 1000 as u8
        \\let scale: f64 = 3 as f64
        \\
        \\fn main() -> i32 {
        \\    if limit != 232 as u8 { return 1 }
        \\    if scale != 3.0 { return 2 }
        \\    return 0
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: pointer-width aliases and unsafe interop casts are accepted" {
    var res = try runCheck(std.testing.allocator,
        \\fn read(address: usize) -> i32 {
        \\    return unsafe { (address as &i32).* }
        \\}
        \\fn main() -> i32 {
        \\    let values: [2]usize = [4, 9]
        \\    let index: usize = 1
        \\    if values[index] != 9 { return 1 }
        \\    let signed: isize = -2
        \\    if signed + 3 != 1 { return 2 }
        \\    let bits = unsafe { 1.0 as u64 }
        \\    let restored_float = unsafe { bits as f64 }
        \\    if restored_float != 1.0 { return 3 }
        \\    let address = unsafe { (&values[0]) as usize }
        \\    let restored = unsafe { address as &usize }
        \\    if restored != &values[0] { return 4 }
        \\    let bytes = unsafe { restored as &u8 }
        \\    let signed_address = unsafe { (&values[0]) as isize }
        \\    let signed_restored = unsafe { signed_address as &usize }
        \\    if signed_restored != restored { return 5 }
        \\    let size: usize = @sizeOf(i64)
        \\    if size != 8 { return 6 }
        \\    return unsafe { bytes.* } as i32
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: pointer interop and bitcasts require unsafe" {
    var res = try runCheck(std.testing.allocator,
        \\fn ptrToInt(p: &i32) -> usize { return p as usize }
        \\fn intToPtr(address: usize) -> &i32 { return address as &i32 }
        \\fn hash(value: f64) -> u64 { return value as u64 }
        \\fn unhash(bits: u64) -> f64 { return bits as f64 }
        \\fn bytes(p: &i32) -> &u8 { return p as &u8 }
    );
    defer deinitCheck(&res);
    try std.testing.expectEqual(@as(usize, 5), res.diagnostics.count(.@"error"));
    try std.testing.expect(hasMessage(&res.diagnostics, "requires an 'unsafe' block"));
}

test "typecheck: pointer interop accepts only pointer-width aliases" {
    var res = try runCheck(std.testing.allocator,
        \\fn bad(p: &i32, address: u64) {
        \\    let wide = unsafe { p as u64 }
        \\    let restored = unsafe { address as &i32 }
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expectEqual(@as(usize, 2), res.diagnostics.count(.@"error"));
    try std.testing.expect(hasMessage(&res.diagnostics, "invalid cast from 'shared reference' to 'u64'"));
    try std.testing.expect(hasMessage(&res.diagnostics, "invalid cast from 'u64' to 'shared reference'"));
}

test "typecheck: a pointer rebuilt from an integer stays raw outside unsafe" {
    var res = try runCheck(std.testing.allocator,
        \\fn read(address: usize) -> i32 {
        \\    let p = unsafe { address as &i32 }
        \\    return p.*
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "dereferencing a computed pointer requires an 'unsafe' block"));
}

test "typecheck: use after move reports the use and original move locations" {
    var res = try runCheck(std.testing.allocator,
        \\struct Box { value: i32 }
        \\fn main() -> i32 {
        \\    let source = Box{ .value = 42 }
        \\    let destination = move source
        \\    return source.value
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "use of moved value 'source'"));
    try std.testing.expect(hasMessage(&res.diagnostics, "'source' was moved here"));

    var found_use = false;
    var found_move_note = false;
    for (res.diagnostics.items.items) |item| {
        if (item.severity == .@"error" and std.mem.indexOf(u8, item.message, "use of moved value 'source'") != null) {
            found_use = true;
            try std.testing.expectEqual(@as(u32, 5), item.location.?.line);
        }
        if (item.severity == .note and std.mem.indexOf(u8, item.message, "'source' was moved here") != null) {
            found_move_note = true;
            try std.testing.expectEqual(@as(u32, 4), item.location.?.line);
        }
    }
    try std.testing.expect(found_use);
    try std.testing.expect(found_move_note);
}

test "typecheck: moving copy types and shared references leaves them usable" {
    var res = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    let number = 40
        \\    let shared = &number
        \\    let shared_copy = move shared
        \\    let number_copy = move number
        \\    return shared.* + shared_copy.* + number + number_copy - 160
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: exclusive references move and reject their old binding" {
    var legal = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    mut number = 0
        \\    let original = &mut number
        \\    let transferred = move original
        \\    transferred.* = 42
        \\    return transferred.*
        \\}
    );
    defer deinitCheck(&legal);
    try std.testing.expect(!legal.diagnostics.hasErrors());

    var invalid = try runCheck(std.testing.allocator,
        \\fn main() -> i32 {
        \\    mut number = 0
        \\    let original = &mut number
        \\    let transferred = move original
        \\    original.* = 42
        \\    return transferred.*
        \\}
    );
    defer deinitCheck(&invalid);
    try std.testing.expect(hasMessage(&invalid.diagnostics, "use of moved value 'original'"));
}

test "typecheck: struct fields move out and back without moving siblings" {
    var res = try runCheck(std.testing.allocator,
        \\struct Inner { value: i32 }
        \\struct Outer { inner: Inner, other: i32 }
        \\fn main() -> i32 {
        \\    let outer = Outer{ .inner = Inner{ .value = 40 }, .other = 2 }
        \\    let inner = move outer.inner
        \\    let sibling = outer.other
        \\    outer.inner = move inner
        \\    return sibling + outer.inner.value - 42
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: a partially moved aggregate cannot be used as a whole" {
    var res = try runCheck(std.testing.allocator,
        \\struct Inner { value: i32 }
        \\struct Outer { inner: Inner, other: i32 }
        \\fn take(value: Outer) -> i32 { return value.other }
        \\fn main() -> i32 {
        \\    let outer = Outer{ .inner = Inner{ .value = 40 }, .other = 2 }
        \\    let inner = move outer.inner
        \\    return take(outer) + inner.value
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "use of partially moved value 'outer'"));
}

test "typecheck: assigning a moved binding restores it" {
    var res = try runCheck(std.testing.allocator,
        \\struct Box { value: i32 }
        \\fn main() -> i32 {
        \\    mut source = Box{ .value = 1 }
        \\    let destination = move source
        \\    source = Box{ .value = destination.value + 41 }
        \\    return source.value
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(!res.diagnostics.hasErrors());
}

test "typecheck: a conditional move is rejected on the joined path" {
    var res = try runCheck(std.testing.allocator,
        \\struct Box { value: i32 }
        \\fn main(flag: bool) -> i32 {
        \\    let source = Box{ .value = 42 }
        \\    if flag {
        \\        let destination = move source
        \\    }
        \\    return source.value
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "use of possibly moved value 'source'"));
}

test "typecheck: loop-carried moves are checked" {
    var res = try runCheck(std.testing.allocator,
        \\struct Box { value: i32 }
        \\fn main() -> i32 {
        \\    let source = Box{ .value = 42 }
        \\    mut again = true
        \\    while again {
        \\        let destination = move source
        \\        again = false
        \\    }
        \\    return source.value
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "possibly moved value 'source'"));
}

test "typecheck: generic instances enforce moves with concrete types" {
    var res = try runCheck(std.testing.allocator,
        \\struct Box { value: i32 }
        \\fn bad[T](value: T) -> T {
        \\    let moved = move value
        \\    return value
        \\}
        \\fn main() -> i32 {
        \\    let result = bad(Box{ .value = 42 })
        \\    return result.value
        \\}
    );
    defer deinitCheck(&res);
    try std.testing.expect(hasMessage(&res.diagnostics, "use of moved value 'value'"));
}
