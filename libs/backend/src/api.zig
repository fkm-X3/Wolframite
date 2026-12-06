//! Tungsten Frontend API
//!
//! High-level, ergonomic API for frontend compilers written in Zig to construct
//! Tungsten IR and generate native code.
//!
//! This is the recommended interface for driving Tungsten from a frontend.
//! It wraps the low-level IR builder with a single `Context` object that owns
//! all module state and provides methods for type creation, function definition,
//! instruction building, and code emission.
//!
//! Example — building a simple `add` function:
//!
//! ```zig
//! const tungsten = @import("Tungsten");
//! const api = tungsten.api;
//!
//! fn buildAdd(ctx: *api.Context) !void {
//!     const i32 = try ctx.intType(true, 32);
//!
//!     const func = try ctx.addFunction("add", i32, 2);
//!     ctx.setCurrentFunction(func);
//!
//!     const entry = try ctx.appendBlock();
//!     ctx.setCurrentBlock(entry);
//!
//!     const a = ctx.getParam(0);
//!     const b = ctx.getParam(1);
//!     const sum = try ctx.buildAdd(i32, a, b);
//!     _ = try ctx.buildRet(sum);
//! }
//! ```

const std = @import("std");
const ir = @import("ir.zig");
const codegen = @import("codegen.zig");
const obj_elf = @import("obj_elf.zig");
const obj_pe = @import("obj_pe.zig");
const ferro = @import("ferro.zig");
const Allocator = std.mem.Allocator;

// ============================================================================
// Re-exports — handle types for use by frontends without importing ir.zig
// ============================================================================

pub const Value = ir.Value;
pub const TypeIdx = ir.TypeIdx;
pub const FunctionIdx = ir.FunctionIdx;
pub const BasicBlockIdx = ir.BasicBlockIdx;
pub const Opcode = ir.Opcode;
pub const FloatType = ir.FloatType;
pub const IrType = ir.IrType;
pub const IntType = ir.IntType;
pub const PointerType = ir.PointerType;
pub const FunctionType = ir.FunctionType;
pub const FunctionValueType = ir.FunctionValueType;
pub const EnvField = ir.EnvField;
pub const PhiIncoming = ir.PhiIncoming;
pub const GlobalIdx = ir.GlobalIdx;
pub const GlobalDataRelocation = ir.DataRelocation;
pub const ObjectSelection = codegen.EmitSelection;

/// Byte size of a fn-value record: `{ fn_ptr: u64, env_ptr: u64 }`.
pub const fn_value_size = ir.fn_value_size;

// ============================================================================
// Context
// ============================================================================

/// The top-level entry point for constructing Tungsten IR.
///
/// A `Context` owns the IR module and instruction builder. All types, functions,
/// basic blocks, and instructions are created through this object.
///
/// The context is heap-allocated via `init` and freed via `deinit`.
pub const Context = struct {
    gpa: Allocator,
    /// Target platform this context is emitting for. Determines the object
    /// format (ELF64 on Linux, PE/COFF on Windows) that `emitObject` writes.
    target: ferro.Target,
    module: ir.Module,
    builder: ir.Builder,

    // ========================================================================
    // Lifecycle
    // ========================================================================

    /// Create a new Tungsten context.
    ///
    /// Allocates the context on the heap so that internal pointers (e.g. the
    /// builder's reference to the module) remain stable.
    /// The caller must free via `deinit`.
    ///
    /// `target` determines the object format used by `emitObject`.
    pub fn init(gpa: Allocator, target: ferro.Target) !*Context {
        const ctx = try gpa.create(Context);
        ctx.* = .{
            .gpa = gpa,
            .target = target,
            .module = .empty,
            .builder = undefined,
        };
        // Propagate the target into the module: codegen reads
        // `module.target` to pick the platform calling convention (SysV
        // register/stack layout vs Win64 shadow space). Leaving it at the
        // module default (.linux_x86_64) made every Windows object marshal
        // arguments in SysV registers — extern calls read garbage.
        ctx.module.target = target;
        ctx.builder = ir.Builder.init(gpa, &ctx.module);
        return ctx;
    }

    /// Destroy the context and release all associated memory.
    pub fn deinit(self: *Context) void {
        self.module.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    // ========================================================================
    // Type System
    // ========================================================================

    /// Create a void type.
    pub fn voidType(self: *Context) !TypeIdx {
        return self.builder.addVoidType();
    }

    /// Create a boolean type.
    pub fn boolType(self: *Context) !TypeIdx {
        return self.builder.addBoolType();
    }

    /// Create an integer type with the given signedness and bit width.
    pub fn intType(self: *Context, signed: bool, bits: u16) !TypeIdx {
        return self.builder.addIntType(signed, bits);
    }

    /// Create a floating-point type (f16, f32, or f64).
    pub fn floatType(self: *Context, ft: FloatType) !TypeIdx {
        return self.builder.addFloatType(ft);
    }

    /// Create a pointer type pointing to `elem`.
    pub fn ptrType(self: *Context, elem: TypeIdx) !TypeIdx {
        return self.builder.addPointerType(elem);
    }

    /// Create a function type with the given return type and parameter types.
    pub fn funcType(self: *Context, ret: TypeIdx, param_types: []const TypeIdx) !TypeIdx {
        return self.builder.addFunctionType(ret, param_types);
    }

    /// Create a fn-value type whose visible callee signature is `signature`
    /// (a `function` type). The runtime record is `fn_value_size` bytes:
    /// `{ fn_ptr, env_ptr }` (docs/semantics.md §3.3).
    pub fn fnValueType(self: *Context, signature: TypeIdx) !TypeIdx {
        return self.builder.addFunctionValueType(signature);
    }

    /// Look up a type by its index.
    pub fn getType(self: *Context, idx: TypeIdx) IrType {
        return self.module.getIrType(idx);
    }

    /// Return the number of types registered in the module.
    pub fn getTypeCount(self: *Context) usize {
        return self.module.types.items.len;
    }

    // ========================================================================
    // Functions
    // ========================================================================

    /// Add a new function to the module.
    ///
    /// After creation call `setCurrentFunction` to begin building its body.
    pub fn addFunction(self: *Context, name: []const u8, return_type: TypeIdx, param_count: u32) !FunctionIdx {
        return self.builder.addFunction(name, return_type, param_count);
    }

    /// Set the current function for subsequent block / instruction insertion.
    pub fn setCurrentFunction(self: *Context, func: FunctionIdx) void {
        self.builder.setCurrentFunction(func);
    }

    /// Get a reference to a function by index.
    pub fn getFunction(self: *Context, idx: FunctionIdx) *ir.Function {
        return &self.module.functions.items[@backingInt(idx)];
    }

    /// Return the number of functions in the module.
    pub fn getFunctionCount(self: *Context) usize {
        return self.module.functions.items.len;
    }

    /// Get the name of a function.
    pub fn getFunctionName(self: *Context, idx: FunctionIdx) []const u8 {
        const func = self.module.functions.items[@backingInt(idx)];
        return self.module.strings.get(func.name);
    }

    /// Return the number of basic blocks in the given function.
    pub fn getBlockCountIn(self: *Context, idx: FunctionIdx) usize {
        return self.module.functions.items[@backingInt(idx)].blocks.items.len;
    }

    /// Return the number of instructions in the given function.
    pub fn getInstructionCountIn(self: *Context, idx: FunctionIdx) usize {
        return self.module.functions.items[@backingInt(idx)].instructions.items.len;
    }

    // ========================================================================
    // Globals
    // ========================================================================

    /// Add a string-literal global. The data is emitted NUL-terminated in the
    /// .data section and addressed via `buildGlobalAddr`.
    pub fn addStringGlobal(self: *Context, name: []const u8, data: []const u8) !GlobalIdx {
        return self.builder.addStringGlobal(name, data);
    }

    /// Add initialized scalar or aggregate storage. The context takes
    /// ownership of copies of both slices.
    pub fn addDataGlobal(
        self: *Context,
        name: []const u8,
        data: []const u8,
        mutable: bool,
        relocations: []const GlobalDataRelocation,
    ) !GlobalIdx {
        return self.builder.addDataGlobal(name, data, mutable, relocations);
    }

    /// Add a function-array global: an array of function pointers, in
    /// declaration order.
    pub fn addFnArrayGlobal(self: *Context, name: []const u8, funcs: []const FunctionIdx) !GlobalIdx {
        return self.builder.addFnArrayGlobal(name, funcs);
    }

    /// Return the number of globals in the module.
    pub fn getGlobalCount(self: *Context) usize {
        return self.module.globals.items.len;
    }

    // ========================================================================
    // Basic Blocks
    // ========================================================================

    /// Append a new basic block to the current function.
    ///
    /// Panics if no current function has been set via `setCurrentFunction`.
    pub fn appendBlock(self: *Context) !BasicBlockIdx {
        return self.builder.appendBlock();
    }

    /// Set the current insertion point to the end of the given basic block.
    pub fn setCurrentBlock(self: *Context, block: BasicBlockIdx) void {
        self.builder.setCurrentBlock(block);
    }

    // ========================================================================
    // Parameter Access
    // ========================================================================

    /// Get the SSA value handle for a function parameter.
    ///
    /// Parameters are numbered from 0. The Nth parameter of the current
    /// function is `getParam(N)`.
    pub fn getParam(_: *Context, index: u32) Value {
        return @fromBackingInt(@intCast(index));
    }

    // ========================================================================
    // Instruction Building — Constants
    // ========================================================================

    /// Materialize an integer constant.
    pub fn buildIntConst(self: *Context, type_idx: TypeIdx, value: i64) !Value {
        return self.builder.buildIntConst(type_idx, value);
    }

    /// Materialize a floating-point constant.
    pub fn buildFloatConst(self: *Context, type_idx: TypeIdx, value: f64) !Value {
        return self.builder.buildFloatConst(type_idx, value);
    }

    // ========================================================================
    // Instruction Building — Arithmetic
    // ========================================================================

    pub fn buildAdd(self: *Context, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildAdd(type_idx, lhs, rhs);
    }

    pub fn buildSub(self: *Context, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildSub(type_idx, lhs, rhs);
    }

    pub fn buildMul(self: *Context, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildMul(type_idx, lhs, rhs);
    }

    pub fn buildSDiv(self: *Context, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildSDiv(type_idx, lhs, rhs);
    }

    pub fn buildUDiv(self: *Context, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildUDiv(type_idx, lhs, rhs);
    }

    pub fn buildSRem(self: *Context, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildSRem(type_idx, lhs, rhs);
    }

    pub fn buildURem(self: *Context, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildURem(type_idx, lhs, rhs);
    }

    pub fn buildFAdd(self: *Context, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildFAdd(type_idx, lhs, rhs);
    }

    pub fn buildFSub(self: *Context, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildFSub(type_idx, lhs, rhs);
    }

    pub fn buildFMul(self: *Context, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildFMul(type_idx, lhs, rhs);
    }

    pub fn buildFDiv(self: *Context, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildFDiv(type_idx, lhs, rhs);
    }

    // ========================================================================
    // Instruction Building — Bitwise
    // ========================================================================

    pub fn buildAnd(self: *Context, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildAnd(type_idx, lhs, rhs);
    }

    pub fn buildOr(self: *Context, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildOr(type_idx, lhs, rhs);
    }

    pub fn buildXor(self: *Context, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildXor(type_idx, lhs, rhs);
    }

    pub fn buildShl(self: *Context, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildShl(type_idx, lhs, rhs);
    }

    pub fn buildShr(self: *Context, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildShr(type_idx, lhs, rhs);
    }

    // ========================================================================
    // Instruction Building — Comparison
    // ========================================================================

    /// Build an integer comparison.
    ///
    /// `cond` must be one of the `icmp_*` opcodes (e.g. `.icmp_eq`, `.icmp_slt`).
    pub fn buildIcmp(self: *Context, cond: Opcode, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildIcmp(cond, type_idx, lhs, rhs);
    }

    /// Build a floating-point comparison.
    ///
    /// `cond` must be one of the `fcmp_*` opcodes (e.g. `.fcmp_olt`).
    pub fn buildFCmp(self: *Context, cond: Opcode, type_idx: TypeIdx, lhs: Value, rhs: Value) !Value {
        return self.builder.buildFCmp(cond, type_idx, lhs, rhs);
    }

    // ========================================================================
    // Instruction Building — Control Flow
    // ========================================================================

    /// Build an unconditional branch to `target`.
    pub fn buildBr(self: *Context, target: BasicBlockIdx) !Value {
        return self.builder.buildBr(target);
    }

    /// Build a conditional branch: branch to `true_block` if `cond` is nonzero,
    /// otherwise to `false_block`.
    pub fn buildCondBr(self: *Context, cond: Value, true_block: BasicBlockIdx, false_block: BasicBlockIdx) !Value {
        return self.builder.buildCondBr(cond, true_block, false_block);
    }

    /// Build a contiguous integer jump table. Execution jumps to
    /// `targets[scrutinee - first_value]`; values outside the table trap.
    pub fn buildTableSwitch(self: *Context, scrutinee: Value, first_value: i64, targets: []const BasicBlockIdx) !Value {
        return self.builder.buildTableSwitch(scrutinee, first_value, targets);
    }

    /// Build a return instruction.
    pub fn buildRet(self: *Context, val: Value) !Value {
        return self.builder.buildRet(val);
    }

    /// Build a return instruction for void functions.
    pub fn buildRetVoid(self: *Context) !Value {
        return self.builder.buildRetVoid();
    }

    /// Build a trap instruction that terminates execution immediately.
    pub fn buildTrap(self: *Context) !Value {
        return self.builder.buildTrap();
    }

    // ========================================================================
    // Instruction Building — Function Calls
    // ========================================================================

    /// Build a call to `func` passing the given arguments.
    pub fn buildCall(self: *Context, func: FunctionIdx, type_idx: TypeIdx, args: []const Value) !Value {
        return self.builder.buildCall(func, type_idx, args);
    }

    /// Build an indirect call through a fn value (docs/semantics.md §6.4,
    /// R16c).
    ///
    /// `callee` must be a `fnValueType` SSA value — the address of a
    /// `{ fn_ptr, env_ptr }` record (see `buildFnValue`). At codegen,
    /// `env_ptr` becomes the callee's hidden argument 0 (the uniform
    /// env-first ABI, docs/semantics.md §6.2) and `args` are the visible
    /// arguments. `type_idx` is the call's return type.
    pub fn buildCallPtr(self: *Context, type_idx: TypeIdx, callee: Value, args: []const Value) !Value {
        return self.builder.buildCallPtr(type_idx, callee, args);
    }

    /// Materialize a fn value: the `fn_value_size`-byte `{ fn_ptr, env_ptr }`
    /// record, placed in the current frame. The produced value is the
    /// record's address. `type_idx` must be a `fnValueType` type; `fn_ptr`
    /// holds the callee's address and `env_ptr` the captured-env record's
    /// address (or null for a plain fn reference).
    pub fn buildFnValue(self: *Context, type_idx: TypeIdx, fn_ptr: Value, env_ptr: Value) !Value {
        return self.builder.buildFnValue(type_idx, fn_ptr, env_ptr);
    }

    /// Byte size of a closure env record holding the given captured field
    /// types in declaration order (docs/semantics.md §5.2, R8a). Every
    /// capture is one 8-byte slot; a `function_value` capture stores its
    /// 16-byte record inline.
    pub fn envRecordSize(self: *Context, field_types: []const TypeIdx) u32 {
        return ir.envRecordSize(&self.module, field_types);
    }

    /// Build a closure env record in the current frame (stack placement):
    /// allocate a stack block sized for the captured set and copy each
    /// capture by value at its slot offset (docs/semantics.md §5.2, R8c).
    /// Returns the record's address, ready to pair with a lifted callee in
    /// `buildFnValue`.
    ///
    /// An empty capture set produces no record and returns `Value.none` —
    /// pair the fn value with a null env instead (docs/semantics.md §5.2,
    /// R8b).
    pub fn buildEnvRecord(self: *Context, fields: []const EnvField) !Value {
        return self.builder.buildEnvRecord(fields);
    }

    /// Build a call to an external C function by name (e.g. `puts`).
    pub fn buildExternCall(self: *Context, name: []const u8, type_idx: TypeIdx, args: []const Value) !Value {
        return self.builder.buildExternCall(name, type_idx, args);
    }

    // ========================================================================
    // Instruction Building — Memory
    // ========================================================================

    /// Allocate stack space for `type_idx`. Returns a pointer value.
    pub fn buildAlloca(self: *Context, type_idx: TypeIdx) !Value {
        return self.builder.buildAlloca(type_idx);
    }

    /// Allocate `size_bytes` of stack space, aligned to 8 bytes.
    /// Returns a pointer to the start of the block.
    pub fn buildAllocaBytes(self: *Context, type_idx: TypeIdx, size_bytes: u32) !Value {
        return self.builder.buildAllocaBytes(type_idx, size_bytes);
    }

    /// Load a value of `type_idx` from `ptr`.
    pub fn buildLoad(self: *Context, type_idx: TypeIdx, ptr: Value) !Value {
        return self.builder.buildLoad(type_idx, ptr);
    }

    /// Store `val` (of `type_idx`) through `ptr`.
    pub fn buildStore(self: *Context, type_idx: TypeIdx, ptr: Value, val: Value) !Value {
        return self.builder.buildStore(type_idx, ptr, val);
    }

    /// Compute `ptr + offset` (unscaled byte offset).
    pub fn buildPtrAdd(self: *Context, type_idx: TypeIdx, ptr: Value, offset: Value) !Value {
        return self.builder.buildPtrAdd(type_idx, ptr, offset);
    }

    /// Heap-allocate `size` bytes. Returns a pointer to the allocation.
    pub fn buildMalloc(self: *Context, type_idx: TypeIdx, size: Value) !Value {
        return self.builder.buildMalloc(type_idx, size);
    }

    /// Take the address of a module-level global.
    pub fn buildGlobalAddr(self: *Context, type_idx: TypeIdx, global: GlobalIdx) !Value {
        return self.builder.buildGlobalAddr(type_idx, global);
    }

    /// Materialize the address of a module-level function as an SSA value.
    /// This is how a lifted closure body is paired with `buildFnValue`: take
    /// the callee's address, build a `{ fn_ptr, env_ptr }` record around it,
    /// then `buildCallPtr` through that record.
    pub fn buildFuncAddr(self: *Context, type_idx: TypeIdx, func: FunctionIdx) !Value {
        return self.builder.buildFuncAddr(type_idx, func);
    }

    // ========================================================================
    // Instruction Building — Conversions
    // ========================================================================

    /// Build a conversion instruction. `opcode` must be one of the conversion
    /// opcodes (`sext`, `zext`, `trunc`, `fptosi`, `sitofp`, `fptrunc`,
    /// `fpext`, `inttoptr`, `ptrtoint`, `bitcast`); `type_idx` is the result
    /// type and `value` the source operand. The source's own type supplies
    /// the source half of the conversion; verify_ir checks the per-opcode
    /// category/width rules.
    pub fn buildConvert(self: *Context, opcode: Opcode, type_idx: TypeIdx, value: Value) !Value {
        return self.builder.buildConvert(opcode, type_idx, value);
    }

    /// Sign-extend an integer to a wider integer (`type_idx`).
    pub fn buildSext(self: *Context, type_idx: TypeIdx, value: Value) !Value {
        return self.builder.buildSext(type_idx, value);
    }

    /// Zero-extend an integer to a wider integer (`type_idx`).
    pub fn buildZext(self: *Context, type_idx: TypeIdx, value: Value) !Value {
        return self.builder.buildZext(type_idx, value);
    }

    /// Truncate an integer to a narrower integer (`type_idx`).
    pub fn buildTrunc(self: *Context, type_idx: TypeIdx, value: Value) !Value {
        return self.builder.buildTrunc(type_idx, value);
    }

    /// Convert a float to a signed integer (`type_idx`), truncating toward
    /// zero.
    pub fn buildFptosi(self: *Context, type_idx: TypeIdx, value: Value) !Value {
        return self.builder.buildFptosi(type_idx, value);
    }

    /// Convert a signed integer to a float (`type_idx`).
    pub fn buildSitofp(self: *Context, type_idx: TypeIdx, value: Value) !Value {
        return self.builder.buildSitofp(type_idx, value);
    }

    /// Narrow a float (`f64` → `f32`/`f16`, `type_idx`).
    pub fn buildFptrunc(self: *Context, type_idx: TypeIdx, value: Value) !Value {
        return self.builder.buildFptrunc(type_idx, value);
    }

    /// Widen a float (`f32`/`f16` → `f64`, `type_idx`).
    pub fn buildFpext(self: *Context, type_idx: TypeIdx, value: Value) !Value {
        return self.builder.buildFpext(type_idx, value);
    }

    /// Reinterpret an integer as a pointer (`type_idx`).
    pub fn buildIntToPtr(self: *Context, type_idx: TypeIdx, value: Value) !Value {
        return self.builder.buildIntToPtr(type_idx, value);
    }

    /// Reinterpret a pointer as an integer (`type_idx`).
    pub fn buildPtrToInt(self: *Context, type_idx: TypeIdx, value: Value) !Value {
        return self.builder.buildPtrToInt(type_idx, value);
    }

    /// Reinterpret the value's bytes as `type_idx` (same byte size required).
    pub fn buildBitcast(self: *Context, type_idx: TypeIdx, value: Value) !Value {
        return self.builder.buildBitcast(type_idx, value);
    }

    // ========================================================================
    // Instruction Building — SSA
    // ========================================================================

    /// Build a phi node with the given incoming (value, block) pairs.
    pub fn buildPhi(self: *Context, type_idx: TypeIdx, incoming: []const PhiIncoming) !Value {
        return self.builder.buildPhi(type_idx, incoming);
    }

    // ========================================================================
    // Output — Textual IR
    // ========================================================================

    /// Print the module's textual IR representation to `writer`.
    pub fn print(self: *Context, writer: anytype) !void {
        try ir.printModule(&self.module, writer);
    }

    // ========================================================================
    // Output — Native Code
    // ========================================================================

    /// Emit a relocatable object file (ELF64 on Linux, PE/COFF on Windows)
    /// for `self.target`.
    ///
    /// Returns an allocated byte slice that the caller must free with
    /// `ctx.gpa.free(result)`.
    pub fn emitObject(self: *Context) ![]u8 {
        return self.emitObjectInternal(null);
    }

    /// Emit only the selected function and global definitions. References to
    /// unselected definitions are written as undefined symbols for the linker.
    pub fn emitObjectSubset(self: *Context, selection: ObjectSelection) ![]u8 {
        return self.emitObjectInternal(selection);
    }

    fn emitObjectInternal(self: *Context, selection: ?ObjectSelection) ![]u8 {
        var cg = if (selection) |selected|
            codegen.CodeGen.initSelected(self.gpa, &self.module, selected)
        else
            codegen.CodeGen.init(self.gpa, &self.module);
        defer cg.deinit();
        const input = try cg.emitObjectModule();
        var bytes: []u8 = undefined;
        switch (self.target) {
            .linux_x86_64 => {
                var w = obj_elf.Writer.init(self.gpa);
                defer w.deinit();
                bytes = try w.writeObject(input);
            },
            .windows_x86_64 => {
                var w = obj_pe.Writer.init(self.gpa);
                defer w.deinit();
                // obj_pe.ObjectInput is layout-identical to obj_elf.ObjectInput;
                // reconstruct it field-by-field so codegen output feeds both writers.
                const pe_syms_ptr: [*]const obj_pe.Symbol = @ptrCast(input.symbols.ptr);
                const pe_syms = pe_syms_ptr[0..input.symbols.len];
                const pe_relocs_ptr: [*]const obj_pe.Reloc = @ptrCast(input.relocs.ptr);
                const pe_relocs = pe_relocs_ptr[0..input.relocs.len];
                const pe_input = obj_pe.ObjectInput{
                    .text = input.text,
                    .data = input.data,
                    .bss_size = input.bss_size,
                    .symbols = pe_syms,
                    .relocs = pe_relocs,
                };
                bytes = try w.writeObject(pe_input);
            },
        }
        return bytes;
    }
};

/// Errors raised by object emission.
pub const ObjectEmissionError = error{
    /// Object emission is not yet implemented (stub).
    ObjectEmissionUnimplemented,
};

// ============================================================================
// Tests
// ============================================================================

test "context lifecycle" {
    const ctx = try Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    try std.testing.expectEqual(@as(usize, 0), ctx.getFunctionCount());
}

test "type creation" {
    const ctx = try Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    const void_ty = try ctx.voidType();
    const bool_ty = try ctx.boolType();
    const i32_ty = try ctx.intType(true, 32);
    const u8_ty = try ctx.intType(false, 8);
    const f32_ty = try ctx.floatType(.f32);
    const ptr_ty = try ctx.ptrType(i32_ty);

    try std.testing.expectEqual(@as(usize, 6), ctx.getTypeCount());

    // Verify round-trip
    try std.testing.expectEqual(IrType.void, ctx.getType(void_ty));
    try std.testing.expectEqual(IrType.bool_type, ctx.getType(bool_ty));
    try std.testing.expectEqual(IrType{ .int = .{ .signed = true, .bits = 32 } }, ctx.getType(i32_ty));
    try std.testing.expectEqual(IrType{ .int = .{ .signed = false, .bits = 8 } }, ctx.getType(u8_ty));
    try std.testing.expectEqual(IrType{ .float = .f32 }, ctx.getType(f32_ty));
    try std.testing.expectEqual(IrType{ .pointer = .{ .elem = i32_ty } }, ctx.getType(ptr_ty));
}

test "function and instruction building" {
    const ctx = try Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    const i32_ty = try ctx.intType(true, 32);
    _ = try ctx.voidType();

    // int add(int a, int b) { return a + b; }
    const func = try ctx.addFunction("add", i32_ty, 2);
    ctx.setCurrentFunction(func);

    const entry = try ctx.appendBlock();
    ctx.setCurrentBlock(entry);

    const a = ctx.getParam(0);
    const b = ctx.getParam(1);
    const sum = try ctx.buildAdd(i32_ty, a, b);
    _ = try ctx.buildRet(sum);

    try std.testing.expectEqual(@as(usize, 1), ctx.getFunctionCount());
    try std.testing.expectEqual(@as(usize, 1), ctx.getBlockCountIn(func));
    try std.testing.expectEqual(@as(usize, 2), ctx.getInstructionCountIn(func));
    try std.testing.expectEqualStrings("add", ctx.getFunctionName(func));
}

test "extern call builds a usable return value" {
    const ctx = try Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    const i64_ty = try ctx.intType(true, 64);
    const func = try ctx.addFunction("main", i64_ty, 0);
    ctx.setCurrentFunction(func);
    const entry = try ctx.appendBlock();
    ctx.setCurrentBlock(entry);

    const arg = try ctx.buildIntConst(i64_ty, 3);
    const result = try ctx.buildExternCall("external_len", i64_ty, &.{arg});
    try std.testing.expect(result != Value.none);
    try std.testing.expect(ctx.getFunction(func).instructions.items[1].producesValue());
    _ = try ctx.buildRet(result);

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try ctx.print(&w);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..w.end], "extern external_len") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..w.end], "= extern_call external_len") != null);
}

test "trap instruction building and printing" {
    const ctx = try Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    const void_ty = try ctx.voidType();
    const func = try ctx.addFunction("stop", void_ty, 0);
    ctx.setCurrentFunction(func);
    const entry = try ctx.appendBlock();
    ctx.setCurrentBlock(entry);

    try std.testing.expectEqual(Value.none, try ctx.buildTrap());
    const inst = ctx.getFunction(func).instructions.items[0];
    try std.testing.expectEqual(Opcode.trap, inst.opcode);
    try std.testing.expect(!inst.producesValue());
    try std.testing.expect(inst.isTerminator());

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try ctx.print(&w);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..w.end], "    trap\n") != null);
}

test "table switch builds and prints contiguous targets" {
    const ctx = try Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    const i64_ty = try ctx.intType(true, 64);
    const func = try ctx.addFunction("pick", i64_ty, 1);
    ctx.setCurrentFunction(func);
    const entry = try ctx.appendBlock();
    const negative = try ctx.appendBlock();
    const zero = try ctx.appendBlock();
    const positive = try ctx.appendBlock();
    ctx.setCurrentBlock(entry);
    try std.testing.expectEqual(Value.none, try ctx.buildTableSwitch(ctx.getParam(0), -1, &.{ negative, zero, positive }));

    const table = ctx.getFunction(func).instructions.items[0];
    try std.testing.expectEqual(Opcode.table_switch, table.opcode);
    try std.testing.expect(!table.producesValue());
    try std.testing.expect(table.isTerminator());
    try std.testing.expectEqual(@as(u16, 7), table.operands.len);

    for ([_]BasicBlockIdx{ negative, zero, positive }, 0..) |block, i| {
        ctx.setCurrentBlock(block);
        const value = try ctx.buildIntConst(i64_ty, @as(i64, @intCast(i)) - 1);
        _ = try ctx.buildRet(value);
    }

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try ctx.print(&w);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..w.end], "    table_switch %0, -1, [bb1, bb2, bb3]\n") != null);
    try std.testing.expectError(error.EmptyTableSwitch, ctx.buildTableSwitch(ctx.getParam(0), 0, &.{}));
}

test "fibonacci with control flow" {
    const ctx = try Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    const i32_ty = try ctx.intType(true, 32);

    // fn fib(i32 %n) -> i32
    const fib = try ctx.addFunction("fib", i32_ty, 1);
    ctx.setCurrentFunction(fib);

    const entry = try ctx.appendBlock();
    ctx.setCurrentBlock(entry);

    const n = ctx.getParam(0);
    const zero = @as(Value, @fromBackingInt(@intCast(0)));
    const cond = try ctx.buildIcmp(.icmp_sle, i32_ty, n, zero);

    const base = try ctx.appendBlock();
    const recurse = try ctx.appendBlock();
    _ = try ctx.buildCondBr(cond, base, recurse);

    ctx.setCurrentBlock(base);
    _ = try ctx.buildRet(n);

    ctx.setCurrentBlock(recurse);
    _ = try ctx.buildRet(n);

    try std.testing.expectEqual(@as(usize, 1), ctx.getFunctionCount());
    try std.testing.expectEqual(@as(usize, 3), ctx.getBlockCountIn(fib));
}

test "print textual IR" {
    const ctx = try Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    const i32_ty = try ctx.intType(true, 32);

    const func = try ctx.addFunction("main", i32_ty, 0);
    ctx.setCurrentFunction(func);

    const entry = try ctx.appendBlock();
    ctx.setCurrentBlock(entry);

    const zero = @as(Value, @fromBackingInt(@intCast(0)));
    _ = try ctx.buildRet(zero);

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try ctx.print(&w);
    const text = buf[0..w.end];

    try std.testing.expect(std.mem.indexOf(u8, text, "@main") != null);
}

test "all binary opcodes compile" {
    const ctx = try Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    const i32_ty = try ctx.intType(false, 32);

    const func = try ctx.addFunction("test_ops", i32_ty, 2);
    ctx.setCurrentFunction(func);
    const entry = try ctx.appendBlock();
    ctx.setCurrentBlock(entry);

    const a = ctx.getParam(0);
    const b = ctx.getParam(1);

    _ = try ctx.buildAdd(i32_ty, a, b);
    _ = try ctx.buildSub(i32_ty, a, b);
    _ = try ctx.buildMul(i32_ty, a, b);
    _ = try ctx.buildSDiv(i32_ty, a, b);
    _ = try ctx.buildUDiv(i32_ty, a, b);
    _ = try ctx.buildAnd(i32_ty, a, b);
    _ = try ctx.buildOr(i32_ty, a, b);
    _ = try ctx.buildXor(i32_ty, a, b);
    _ = try ctx.buildShl(i32_ty, a, b);
    _ = try ctx.buildShr(i32_ty, a, b);
    _ = try ctx.buildIcmp(.icmp_eq, i32_ty, a, b);
    _ = try ctx.buildIcmp(.icmp_ne, i32_ty, a, b);
    _ = try ctx.buildIcmp(.icmp_slt, i32_ty, a, b);
    _ = try ctx.buildIcmp(.icmp_sle, i32_ty, a, b);
    _ = try ctx.buildIcmp(.icmp_sgt, i32_ty, a, b);
    _ = try ctx.buildIcmp(.icmp_sge, i32_ty, a, b);
    _ = try ctx.buildIcmp(.icmp_ult, i32_ty, a, b);
    _ = try ctx.buildIcmp(.icmp_ule, i32_ty, a, b);
    _ = try ctx.buildIcmp(.icmp_ugt, i32_ty, a, b);
    _ = try ctx.buildIcmp(.icmp_uge, i32_ty, a, b);

    try std.testing.expectEqual(@as(usize, 20), ctx.getInstructionCountIn(func));
}

test "memory and call instructions" {
    const ctx = try Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    const i32_ty = try ctx.intType(true, 32);
    const ptr_ty = try ctx.ptrType(i32_ty);

    const callee = try ctx.addFunction("callee", i32_ty, 1);
    const caller = try ctx.addFunction("caller", i32_ty, 1);
    ctx.setCurrentFunction(caller);
    const entry = try ctx.appendBlock();
    ctx.setCurrentBlock(entry);

    const n = ctx.getParam(0);

    // alloca + store + load
    const alloca = try ctx.buildAlloca(ptr_ty);
    _ = try ctx.buildStore(i32_ty, alloca, n);
    const loaded = try ctx.buildLoad(i32_ty, alloca);

    // call
    _ = try ctx.buildCall(callee, i32_ty, &.{loaded});

    _ = try ctx.buildRet(loaded);

    try std.testing.expectEqual(@as(usize, 2), ctx.getFunctionCount());
    try std.testing.expectEqual(@as(usize, 5), ctx.getInstructionCountIn(caller));
}

test "extended opcodes" {
    const ctx = try Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    const f64_ty = try ctx.floatType(.f64);
    const ptr_ty = try ctx.ptrType(f64_ty);
    const void_ty = try ctx.voidType();
    const i32_ty = try ctx.intType(true, 32);

    const helper = try ctx.addFunction("helper", void_ty, 0);
    ctx.setCurrentFunction(helper);
    const h_entry = try ctx.appendBlock();
    ctx.setCurrentBlock(h_entry);
    _ = try ctx.buildRetVoid();

    const str_global = try ctx.addStringGlobal("greeting", "hello world");
    const fn_array_global = try ctx.addFnArrayGlobal("fn_array", &.{helper});

    const func = try ctx.addFunction("float_main", i32_ty, 3);
    ctx.setCurrentFunction(func);
    const entry = try ctx.appendBlock();
    ctx.setCurrentBlock(entry);

    const a = ctx.getParam(0);
    const b = ctx.getParam(1);
    const callee_addr = ctx.getParam(2);

    _ = try ctx.buildFAdd(f64_ty, a, b);
    _ = try ctx.buildFSub(f64_ty, a, b);
    _ = try ctx.buildFMul(f64_ty, a, b);
    _ = try ctx.buildFDiv(f64_ty, a, b);
    _ = try ctx.buildFCmp(.fcmp_olt, f64_ty, a, b);
    _ = try ctx.buildSRem(i32_ty, a, b);
    _ = try ctx.buildURem(i32_ty, a, b);
    const ptr = try ctx.buildPtrAdd(ptr_ty, a, b);
    const alloc = try ctx.buildMalloc(ptr_ty, a);
    _ = try ctx.buildGlobalAddr(ptr_ty, str_global);
    // Indirect call through a fn value (R16c): pair the callee address with
    // a null env, then call through the record.
    const sig = try ctx.funcType(i32_ty, &.{ i32_ty, i32_ty });
    const fv_ty = try ctx.fnValueType(sig);
    const null_env = try ctx.buildIntConst(i32_ty, 0);
    const fv = try ctx.buildFnValue(fv_ty, callee_addr, null_env);
    _ = try ctx.buildCallPtr(i32_ty, fv, &.{ a, b });
    _ = try ctx.buildStore(i32_ty, alloc, a);
    _ = try ctx.buildRet(ptr);

    try std.testing.expectEqual(@as(usize, 2), ctx.getGlobalCount());
    _ = fn_array_global;
}

test "emit object with globals and an indirect call" {
    const ctx = try Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    const void_ty = try ctx.voidType();
    const i64_ty = try ctx.intType(true, 64);
    const ptr_ty = try ctx.ptrType(i64_ty);

    const helper = try ctx.addFunction("helper", void_ty, 0);
    ctx.setCurrentFunction(helper);
    const h_entry = try ctx.appendBlock();
    ctx.setCurrentBlock(h_entry);
    _ = try ctx.buildRetVoid();

    const str_global = try ctx.addStringGlobal("greeting", "hi");
    _ = try ctx.addFnArrayGlobal("fn_array", &.{helper});

    const func = try ctx.addFunction("main", i64_ty, 0);
    ctx.setCurrentFunction(func);
    const entry = try ctx.appendBlock();
    ctx.setCurrentBlock(entry);

    const one = try ctx.buildIntConst(i64_ty, 1);
    const two = try ctx.buildIntConst(i64_ty, 2);
    _ = try ctx.buildSRem(i64_ty, two, one);
    const alloc = try ctx.buildGlobalAddr(ptr_ty, str_global);
    // Pair the lifted callee's address with a null env and call through it.
    const helper_addr = try ctx.buildFuncAddr(i64_ty, helper);
    const sig = try ctx.funcType(i64_ty, &.{ i64_ty, i64_ty });
    const fv_ty = try ctx.fnValueType(sig);
    const fv = try ctx.buildFnValue(fv_ty, helper_addr, try ctx.buildIntConst(i64_ty, 0));
    _ = try ctx.buildCallPtr(i64_ty, fv, &.{ one, two });
    _ = try ctx.buildRet(alloc);

    const bytes = try ctx.emitObject();
    defer ctx.gpa.free(bytes);

    // ELF64 relocatable object, x86-64, LSB.
    try std.testing.expectEqualSlices(u8, bytes[0..4], &[_]u8{ 0x7f, 'E', 'L', 'F' });
    try std.testing.expectEqual(2, bytes[4]); // ELFCLASS64
    try std.testing.expectEqual(1, bytes[5]); // ELFDATA2LSB
    try std.testing.expectEqual(@as(u16, 1), readU16(bytes, 16)); // ET_REL
    try std.testing.expectEqual(@as(u16, 62), readU16(bytes, 18)); // EM_X86_64

    // .text holds the emitted machine code: iconst, indirect call rax.
    try std.testing.expect(std.mem.indexOf(u8, bytes, &[_]u8{ 0x48, 0xb8, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 }) != null); // mov rax, 1
    try std.testing.expect(std.mem.indexOf(u8, bytes, &[_]u8{ 0xff, 0xd0 }) != null); // call rax

    // .data holds the "greeting" string; greeting and _helper appear as symbol
    // names.
    try std.testing.expect(std.mem.indexOf(u8, bytes, &[_]u8{ 'h', 'i', 0 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "greeting") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "_helper") != null);
}

test "function type creation" {
    const ctx = try Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    const i32_ty = try ctx.intType(true, 32);
    const void_ty = try ctx.voidType();

    const fty = try ctx.funcType(i32_ty, &.{ i32_ty, i32_ty });
    _ = fty;
    const fty2 = try ctx.funcType(void_ty, &.{});
    _ = fty2;

    try std.testing.expectEqual(@as(usize, 4), ctx.getTypeCount());
}

test "function value model" {
    const ctx = try Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    const i64_ty = try ctx.intType(true, 64);
    const sig = try ctx.funcType(i64_ty, &.{i64_ty});
    const fv_ty = try ctx.fnValueType(sig);

    try std.testing.expectEqual(
        IrType{ .function_value = .{ .signature = sig } },
        ctx.getType(fv_ty),
    );

    // Closure creation site: the env record holds the by-value capture, and
    // the fn value pairs the lifted callee's address with the env's address.
    const make = try ctx.addFunction("make_closure", fv_ty, 1);
    ctx.setCurrentFunction(make);
    const entry = try ctx.appendBlock();
    ctx.setCurrentBlock(entry);

    const fn_ptr = ctx.getParam(0); // callee address (opaque here)
    const env = try ctx.buildAllocaBytes(i64_ty, 8);
    const capture = try ctx.buildIntConst(i64_ty, 7);
    _ = try ctx.buildStore(i64_ty, env, capture);
    const fv = try ctx.buildFnValue(fv_ty, fn_ptr, env);
    _ = try ctx.buildRet(fv);

    // env alloca + capture store, then buildFnValue's iconst/malloc/store/
    // iconst/ptr_add/store, then ret.
    try std.testing.expectEqual(@as(usize, 10), ctx.getInstructionCountIn(make));

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try ctx.print(&w);
    const text = buf[0..w.end];

    try std.testing.expect(std.mem.indexOf(u8, text, "malloc") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ptr_add") != null);
}

test "call through fn value with env record" {
    const ctx = try Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    const i64_ty = try ctx.intType(true, 64);
    const sig = try ctx.funcType(i64_ty, &.{i64_ty});
    const fv_ty = try ctx.fnValueType(sig);

    // Env layout: one 8-byte slot per scalar capture; fn-value captures
    // store their 16-byte record inline.
    try std.testing.expectEqual(@as(u32, 8), ctx.envRecordSize(&.{i64_ty}));
    try std.testing.expectEqual(@as(u32, 32), ctx.envRecordSize(&.{ i64_ty, fv_ty, i64_ty }));

    // Creation + call site: env = buildEnvRecord({40}); fv = (func_addr,
    // env); return call_ptr fv(x). func_addr pairs the lifted callee with
    // the fn value (no parameter workaround needed).
    const lifted = try ctx.addFunction("__closure_0", i64_ty, 2);
    ctx.setCurrentFunction(lifted);
    const l_entry = try ctx.appendBlock();
    ctx.setCurrentBlock(l_entry);
    const captured = try ctx.buildLoad(i64_ty, ctx.getParam(0));
    _ = try ctx.buildRet(try ctx.buildAdd(i64_ty, captured, ctx.getParam(1)));

    const caller = try ctx.addFunction("caller", i64_ty, 1);
    ctx.setCurrentFunction(caller);
    const entry = try ctx.appendBlock();
    ctx.setCurrentBlock(entry);

    const x = ctx.getParam(0);

    const fn_addr = try ctx.buildFuncAddr(i64_ty, lifted);
    const forty = try ctx.buildIntConst(i64_ty, 40);
    const env = try ctx.buildEnvRecord(&.{.{ .type_idx = i64_ty, .value = forty }});
    const fv = try ctx.buildFnValue(fv_ty, fn_addr, env);
    const r = try ctx.buildCallPtr(i64_ty, fv, &.{x});
    _ = try ctx.buildRet(r);

    // func_addr, iconst, env record (iconst+malloc+store), then buildFnValue's
    // six instructions, then the indirect call and ret.
    try std.testing.expectEqual(@as(usize, 13), ctx.getInstructionCountIn(caller));

    // Empty capture set: no record, null env (R8b).
    try std.testing.expectEqual(Value.none, try ctx.buildEnvRecord(&.{}));

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try ctx.print(&w);
    const text = buf[0..w.end];

    try std.testing.expect(std.mem.indexOf(u8, text, "malloc") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "func_addr @fn0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "call_ptr") != null);
}

test "conversion opcodes build through the Context" {
    const ctx = try Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    const i8_ty = try ctx.intType(true, 8);
    const i64_ty = try ctx.intType(true, 64);
    const u64_ty = try ctx.intType(false, 64);
    const f32_ty = try ctx.floatType(.f32);
    const f64_ty = try ctx.floatType(.f64);
    const ptr_ty = try ctx.ptrType(i64_ty);

    // One function per opcode with well-typed conversions: each conversion
    // consumes a value of its source type and produces `type_idx`.
    const func = try ctx.addFunction("convert_all", i64_ty, 2);
    ctx.setCurrentFunction(func);
    const entry = try ctx.appendBlock();
    ctx.setCurrentBlock(entry);

    const a = ctx.getParam(0); // i32-typed by the caller's contract
    const b = ctx.getParam(1); // i64-typed by the caller's contract

    _ = try ctx.buildSext(i64_ty, a); // i32 -> i64
    _ = try ctx.buildZext(u64_ty, a); // i32 -> u64
    _ = try ctx.buildTrunc(i8_ty, b); // i64 -> i8
    const f64_val = try ctx.buildSitofp(f64_ty, a); // i32 -> f64
    _ = try ctx.buildFptosi(i64_ty, f64_val); // f64 -> i64
    const f32_val = try ctx.buildFptrunc(f32_ty, f64_val); // f64 -> f32
    _ = try ctx.buildFpext(f64_ty, f32_val); // f32 -> f64
    _ = try ctx.buildIntToPtr(ptr_ty, b); // i64 -> ptr
    const as_int = try ctx.buildPtrToInt(u64_ty, b); // ptr -> u64 (b is ptr-typed here)
    _ = as_int;
    _ = try ctx.buildBitcast(u64_ty, f64_val); // f64 -> u64 (same 8 bytes)
    _ = try ctx.buildBitcast(f64_ty, b); // i64 -> f64 (same 8 bytes)
    const zero = try ctx.buildIntConst(i64_ty, 0);
    _ = try ctx.buildRet(zero);

    // All ten conversion opcodes present, in build order.
    const expected = [_]Opcode{ .sext, .zext, .trunc, .sitofp, .fptosi, .fptrunc, .fpext, .inttoptr, .ptrtoint, .bitcast, .bitcast };
    const insts = ctx.getFunction(func).instructions.items;
    try std.testing.expectEqual(expected.len, insts.len - 2); // minus trailing iconst + ret
    for (expected, 0..) |op, i| {
        try std.testing.expectEqual(op, insts[i].opcode);
        // Conversions are unary: exactly one operand, the source value.
        try std.testing.expectEqual(@as(usize, 1), ctx.getFunction(func).getOperands(insts[i].operands).len);
    }

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try ctx.print(&w);
    const text = buf[0..w.end];
    try std.testing.expect(std.mem.indexOf(u8, text, "sext %0") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "bitcast %5") != null);
}

fn readU16(bytes: []const u8, off: usize) u16 {
    return @as(u16, bytes[off]) | (@as(u16, bytes[off + 1]) << 8);
}

fn readU64(bytes: []const u8, off: usize) u64 {
    var v: u64 = 0;
    var i: u6 = 0;
    while (i < 8) : (i += 1) {
        v |= @as(u64, bytes[off + @as(usize, i)]) << i * 8;
    }
    return v;
}
