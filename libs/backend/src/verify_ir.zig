// Slot/phi liveness checker for Tungsten IR.
//
// Statically verifies, per function:
//   - Every value slot read (as an operand) is defined before use.
//     Parameters are defined in block 0; instruction results are defined by
//     their own instruction.
//   - No slot is defined in multiple blocks without a phi merging them.
//   - Every phi incoming block is a predecessor of the phi's block.
//
// Reports are collected into an allocator-owned slice and returned to the
// caller for printing.
const std = @import("std");
const ir = @import("ir.zig");
const fmt = std.fmt;
const Allocator = std.mem.Allocator;

pub const Report = struct {
    function: []const u8,
    /// Human-readable description of the violation.
    message: []const u8,
    /// Instruction index where the violation was detected (or std.math.maxInt(u32) for
    /// block/function-level issues such as a non-predecessor phi).
    inst: u32,
    /// Byte offset of the offending operand within the instruction's operand
    /// slice (or std.math.maxInt(u32) when not applicable).
    operand: u32,
};

pub const Verifier = struct {
    gpa: Allocator,
    module: *const ir.Module,

    reports: std.ArrayList(Report),
};

pub const VerifyError = error{
    OutOfBoundsSlot,
    SlotUsedWithoutPhi,
    UndefinedSlot,
};

pub fn init(gpa: Allocator, module: *const ir.Module) Verifier {
    return .{
        .gpa = gpa,
        .module = module,
        .reports = .empty,
    };
}

pub fn deinit(self: *Verifier) void {
    for (self.reports.items) |report| {
        self.gpa.free(report.function);
        self.gpa.free(report.message);
    }
    self.reports.deinit(self.gpa);
}

/// Run the verification over every function in the module. Returns the
/// number of reports recorded.
pub fn verifyAll(self: *Verifier) !u32 {
    for (self.module.functions.items) |*func| {
        try verifyFunction(self, func);
    }
    return @intCast(self.reports.items.len);
}

fn verifyFunction(self: *Verifier, func: *const ir.Function) !void {
    const fname = self.module.strings.get(func.name);
    const param_count = func.param_count;

    // Value => the block index where it was first defined, or std.math.maxInt(u32) when
    // it has been defined in more than one block (requiring a phi).
    var defined_block = try self.gpa.alloc(u32, func.instructions.items.len + @as(usize, @intCast(param_count)));
    var i: u32 = 0;
    while (i < @as(usize, @intCast(param_count)) + func.instructions.items.len) : (i += 1) {
        defined_block[@as(usize, i)] = std.math.maxInt(u32); // std.math.maxInt(u32) = not yet defined
    }

    // Value => the TypeIdx of its defining instruction (or the instruction's
    // result type), std.math.maxInt(u32) when unknown. Parameters have no
    // recorded type in the IR, so conversions on them can only be checked
    // against their result type.
    const value_types = try self.gpa.alloc(u32, func.instructions.items.len + @as(usize, @intCast(param_count)));
    defer self.gpa.free(value_types);
    @memset(value_types, std.math.maxInt(u32));

    // Track which block each value was defined in for phi conflict detection.
    // Parameters are defined in block 0 at function entry.
    var p: u32 = 0;
    while (p < param_count) : (p += 1) {
        defined_block[@as(usize, p)] = 0;
    }

    var block: u32 = 0;
    while (block < func.blocks.items.len) : (block += 1) {
        const b = &func.blocks.items[@as(usize, block)];
        var inst_off: u32 = @backingInt(b.first_inst);
        const inst_end: u32 = inst_off + b.inst_count;
        while (inst_off < inst_end) : (inst_off += 1) {
            const inst = func.instructions.items[@as(usize, inst_off)];
            const ops = func.getOperands(inst.operands);

            // Validate all operand reads: each operand slot must be defined
            // in the current block or in a block that dominates this one.
            // For simplicity (and to avoid computing a full dominator tree),
            // we require the defining block to be either the current block or
            // an earlier block index. Phi nodes are exempted per-operand
            // below.
            var o: u32 = 0;
            while (o < ops.len) : (o += 1) {
                if (!isValueOperand(inst, o)) continue;
                const operand = ops[@as(usize, o)];
                const operand_idx: usize = @intCast(operand);
                if (operand_idx >= defined_block.len) {
                    const msg = try fmt.allocPrint(self.gpa, "use of undefined slot %{d} at %{d}.{d}", .{ operand, inst_off, o });
                    defer self.gpa.free(msg);
                    try addReport(self, fname, msg, inst_off, o);
                    continue;
                }
                const operand_block = defined_block[operand_idx];
                if (operand_block == std.math.maxInt(u32)) {
                    const msg = try fmt.allocPrint(self.gpa, "use of undefined slot %{d} at %{d}.{d}", .{ operand, inst_off, o });
                    defer self.gpa.free(msg);
                    try addReport(self, fname, msg, inst_off, o);
                } else if (operand_block != block and operand_block != std.math.maxInt(u32)) {
                    // Defined in another block; only legal if consumed by a
                    // phi whose incoming pair lists this defining block.
                    if (!isPhiConsumingDefinedBlock(func, inst_off, operand, operand_block)) {
                        const msg = try fmt.allocPrint(self.gpa, "slot %{d} defined in block %{d} used at %{d}.{d} without phi", .{ operand, operand_block, inst_off, o });
                        defer self.gpa.free(msg);
                        try addReport(self, fname, msg, inst_off, o);
                    }
                }
            }

            if (inst.opcode == .phi) {
                var pair: usize = 0;
                while (pair + 1 < ops.len) : (pair += 2) {
                    if (!isPredecessor(func, ops[pair + 1], block)) {
                        try addReport(self, fname, "phi incoming block is not a predecessor", inst_off, @intCast(pair + 1));
                    }
                }
            }

            if (inst.opcode == .table_switch) {
                try checkTableSwitch(self, func, inst_off, ops, value_types);
            }

            // Type rules for conversion opcodes (sext/zext/trunc/fptosi/
            // sitofp/fptrunc/fpext/inttoptr/ptrtoint/bitcast).
            if (isConversionOpcode(inst.opcode)) {
                if (ops.len >= 1) {
                    try checkConversionTypes(self, func, inst_off, inst, ops, value_types);
                } else {
                    try addReport(self, fname, "conversion instruction is missing its source operand", inst_off, std.math.maxInt(u32));
                }
            }

            if (inst.isTerminator() and inst_off + 1 != inst_end) {
                try addReport(self, fname, "terminator is not the last instruction in its block", inst_off, std.math.maxInt(u32));
            }

            // Mark results as defined in this block.
            if (inst.producesValue()) {
                const result_slot = @as(usize, @intCast(func.param_count + inst_off));
                const prev = defined_block[result_slot];
                if (prev == std.math.maxInt(u32)) {
                    defined_block[result_slot] = @as(u32, block);
                } else if (prev != block) {
                    // Defined in more than one block: requires a phi at some
                    // use site. We flag at definition; phi-consume checks
                    // validate each use site individually.
                    defined_block[result_slot] = std.math.maxInt(u32) - 1; // sentinel: multi-defined
                }
                value_types[result_slot] = @backingInt(inst.type_idx);
            }
        }

        // Process phi nodes at the start of successor blocks: each phi's
        // incoming blocks must be predecessors of the block the phi lives in.
        // We recompute predecessors lazily per phi below.
    }

    self.gpa.free(defined_block);
}

/// Whether an operand is an SSA slot rather than an immediate, function/global
/// index, block index, or the block half of a phi incoming pair.
fn isValueOperand(inst: ir.Instruction, operand: u32) bool {
    return switch (inst.opcode) {
        .iconst, .fconst, .br, .ret_void, .trap, .alloca, .global_addr, .func_addr => false,
        .cond_br, .table_switch => operand == 0,
        .call, .call_ptr, .extern_call => operand > 0,
        .phi => operand % 2 == 0,
        else => true,
    };
}

/// Whether `op` is one of the conversion opcodes. Conversions are unary:
/// operand 0 is the source value, and the instruction's `type_idx` is the
/// result type.
pub fn isConversionOpcode(op: ir.Opcode) bool {
    return switch (op) {
        .sext, .zext, .trunc, .fptosi, .sitofp, .fptrunc, .fpext, .inttoptr, .ptrtoint, .bitcast => true,
        else => false,
    };
}

/// Type rules for conversion instructions.
///
/// The source type comes from the operand's defining instruction (unknown for
/// raw parameters — the IR does not record parameter types — in which case
/// only the result side is checked). Reports name the opcode, the offending
/// slot, and the concrete mismatch:
///   - `sext`/`zext`: int → int, result at least as wide as the source
///     (equal widths reinterpret the signedness — a slot-level no-op).
///   - `trunc`: int → int, result no wider than the source.
///   - `fptosi`: float → int. `sitofp`: int → float.
///   - `fptrunc`: float → float, result no wider than the source.
///   - `fpext`: float → float, result at least as wide as the source.
///   - `inttoptr`: int → pointer. `ptrtoint`: pointer → int.
///   - `bitcast`: source and result of the same byte size.
fn checkConversionTypes(
    self: *Verifier,
    func: *const ir.Function,
    inst_off: u32,
    inst: ir.Instruction,
    ops: []const u32,
    value_types: []const u32,
) !void {
    const fname = self.module.strings.get(func.name);
    const dst_ty = self.module.getIrType(inst.type_idx);
    const src_backing = value_types[ops[0]];
    const src_ty: ?ir.IrType = if (src_backing != std.math.maxInt(u32))
        self.module.getIrType(@fromBackingInt(src_backing))
    else
        null;

    const dst_int = switch (dst_ty) {
        .int => true,
        else => false,
    };
    const dst_float = switch (dst_ty) {
        .float => true,
        else => false,
    };
    const dst_ptr = switch (dst_ty) {
        .pointer => true,
        else => false,
    };

    switch (inst.opcode) {
        .sext, .zext => {
            const name = @tagName(inst.opcode);
            if (!dst_int) {
                const msg = try fmt.allocPrint(self.gpa, "{s} requires an integer result type", .{name});
                defer self.gpa.free(msg);
                try addReport(self, fname, msg, inst_off, 0);
            }
            if (src_ty) |s| switch (s) {
                .int => |si| {
                    if (dst_ty == .int and dst_ty.int.bits < si.bits) {
                        const msg = try fmt.allocPrint(self.gpa, "{s} result must be at least as wide as its source ({d} -> {d} bits)", .{ name, si.bits, dst_ty.int.bits });
                        defer self.gpa.free(msg);
                        try addReport(self, fname, msg, inst_off, 0);
                    }
                },
                else => {
                    const msg = try fmt.allocPrint(self.gpa, "{s} requires an integer source, found {s}", .{ name, @tagName(s) });
                    defer self.gpa.free(msg);
                    try addReport(self, fname, msg, inst_off, 0);
                },
            };
        },
        .trunc => {
            if (!dst_int) {
                try addReport(self, fname, "trunc requires an integer result type", inst_off, 0);
            }
            if (src_ty) |s| switch (s) {
                .int => |si| {
                    if (dst_ty == .int and dst_ty.int.bits > si.bits) {
                        const msg = try fmt.allocPrint(self.gpa, "trunc result must be no wider than its source ({d} -> {d} bits)", .{ si.bits, dst_ty.int.bits });
                        defer self.gpa.free(msg);
                        try addReport(self, fname, msg, inst_off, 0);
                    }
                },
                else => {
                    const msg = try fmt.allocPrint(self.gpa, "trunc requires an integer source, found {s}", .{@tagName(s)});
                    defer self.gpa.free(msg);
                    try addReport(self, fname, msg, inst_off, 0);
                },
            };
        },
        .fptosi => {
            if (!dst_int) {
                try addReport(self, fname, "fptosi requires an integer result type", inst_off, 0);
            }
            if (src_ty) |s| {
                if (s != .float) {
                    const msg = try fmt.allocPrint(self.gpa, "fptosi requires a float source, found {s}", .{@tagName(s)});
                    defer self.gpa.free(msg);
                    try addReport(self, fname, msg, inst_off, 0);
                }
            }
        },
        .sitofp => {
            if (!dst_float) {
                try addReport(self, fname, "sitofp requires a float result type", inst_off, 0);
            }
            if (src_ty) |s| {
                if (s != .int) {
                    const msg = try fmt.allocPrint(self.gpa, "sitofp requires an integer source, found {s}", .{@tagName(s)});
                    defer self.gpa.free(msg);
                    try addReport(self, fname, msg, inst_off, 0);
                }
            }
        },
        .fptrunc, .fpext => {
            const name = @tagName(inst.opcode);
            if (!dst_float) {
                const msg = try fmt.allocPrint(self.gpa, "{s} requires a float result type", .{name});
                defer self.gpa.free(msg);
                try addReport(self, fname, msg, inst_off, 0);
            }
            if (src_ty) |s| switch (s) {
                .float => |sf| {
                    if (dst_ty == .float) {
                        const dst_bits: u16 = @backingInt(dst_ty.float);
                        const wrong = if (inst.opcode == .fptrunc)
                            dst_bits > @backingInt(sf)
                        else
                            dst_bits < @backingInt(sf);
                        // FloatType's backing value is its bit width.
                        if (wrong) {
                            const msg = try fmt.allocPrint(self.gpa, "{s} result must be {s} its source ({d} -> {d} bits)", .{ name, if (inst.opcode == .fptrunc) "no wider than" else "at least as wide as", @backingInt(sf), dst_bits });
                            defer self.gpa.free(msg);
                            try addReport(self, fname, msg, inst_off, 0);
                        }
                    }
                },
                else => {
                    const msg = try fmt.allocPrint(self.gpa, "{s} requires a float source, found {s}", .{ name, @tagName(s) });
                    defer self.gpa.free(msg);
                    try addReport(self, fname, msg, inst_off, 0);
                },
            };
        },
        .inttoptr => {
            if (!dst_ptr) {
                try addReport(self, fname, "inttoptr requires a pointer result type", inst_off, 0);
            }
            if (src_ty) |s| {
                if (s != .int) {
                    const msg = try fmt.allocPrint(self.gpa, "inttoptr requires an integer source, found {s}", .{@tagName(s)});
                    defer self.gpa.free(msg);
                    try addReport(self, fname, msg, inst_off, 0);
                }
            }
        },
        .ptrtoint => {
            if (!dst_int) {
                try addReport(self, fname, "ptrtoint requires an integer result type", inst_off, 0);
            }
            if (src_ty) |s| {
                if (s != .pointer) {
                    const msg = try fmt.allocPrint(self.gpa, "ptrtoint requires a pointer source, found {s}", .{@tagName(s)});
                    defer self.gpa.free(msg);
                    try addReport(self, fname, msg, inst_off, 0);
                }
            }
        },
        .bitcast => {
            if (src_ty) |s| {
                const src_size = ir.typeSizeBytes(s);
                const dst_size = ir.typeSizeBytes(dst_ty);
                if (src_size != dst_size) {
                    const msg = try fmt.allocPrint(self.gpa, "bitcast requires source and result of the same byte size ({d} vs {d})", .{ src_size, dst_size });
                    defer self.gpa.free(msg);
                    try addReport(self, fname, msg, inst_off, 0);
                }
            }
        },
        else => unreachable,
    }
}

fn checkTableSwitch(
    self: *Verifier,
    func: *const ir.Function,
    inst_off: u32,
    ops: []const u32,
    value_types: []const u32,
) !void {
    const fname = self.module.strings.get(func.name);
    if (ops.len < 4) {
        try addReport(self, fname, "table_switch is missing its range or target operands", inst_off, std.math.maxInt(u32));
        return;
    }

    const case_count: usize = @intCast(ops[3]);
    if (case_count == 0) {
        try addReport(self, fname, "table_switch must contain at least one target", inst_off, 3);
    }
    if (ops.len != 4 + case_count) {
        try addReport(self, fname, "table_switch case count does not match its target operands", inst_off, 3);
    }

    if (ops[0] < value_types.len) {
        const src_backing = value_types[ops[0]];
        if (src_backing != std.math.maxInt(u32)) {
            const src_ty = self.module.getIrType(@fromBackingInt(src_backing));
            if (src_ty != .int) {
                const msg = try fmt.allocPrint(self.gpa, "table_switch requires an integer scrutinee, found {s}", .{@tagName(src_ty)});
                defer self.gpa.free(msg);
                try addReport(self, fname, msg, inst_off, 0);
            }
        }
    }

    const target_count = @min(case_count, ops.len - 4);
    for (ops[4..][0..target_count], 0..) |target, i| {
        if (target >= func.blocks.items.len) {
            const msg = try fmt.allocPrint(self.gpa, "table_switch target bb{d} is out of range", .{target});
            defer self.gpa.free(msg);
            try addReport(self, fname, msg, inst_off, @intCast(i + 4));
        }
    }
}

fn isPredecessor(func: *const ir.Function, from_block: u32, to_block: u32) bool {
    if (from_block >= func.blocks.items.len) return false;
    const block = func.blocks.items[@as(usize, from_block)];
    if (block.inst_count == 0) return false;
    const last_idx = @backingInt(block.first_inst) + block.inst_count - 1;
    const terminator = func.instructions.items[@as(usize, last_idx)];
    const ops = func.getOperands(terminator.operands);
    return switch (terminator.opcode) {
        .br => ops.len == 1 and ops[0] == to_block,
        .cond_br => ops.len == 3 and (ops[1] == to_block or ops[2] == to_block),
        .table_switch => blk: {
            if (ops.len < 4 or ops.len != 4 + @as(usize, @intCast(ops[3]))) break :blk false;
            for (ops[4..]) |target| {
                if (target == to_block) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

/// True when `inst_off` is a phi instruction and one of its incoming pairs
/// lists `defining_block` as the source block for the given `slot`.
fn isPhiConsumingDefinedBlock(
    func: *const ir.Function,
    inst_off: u32,
    slot: u32,
    defining_block: u32,
) bool {
    const inst = func.instructions.items[@as(usize, inst_off)];
    if (inst.opcode != .phi) return false;
    const ops = func.getOperands(inst.operands);
    // Phi operands alternate: value, block, value, block, ...
    var i: u32 = 0;
    while (i + 1 < ops.len) : (i += 2) {
        const inc_block = ops[@as(usize, i + 1)];
        const inc_value = ops[@as(usize, i)];
        if (inc_block == defining_block and inc_value == slot) return true;
    }
    return false;
}

fn addReport(
    self: *Verifier,
    func_name: []const u8,
    message: []const u8,
    inst: u32,
    operand: u32,
) !void {
    try self.reports.append(self.gpa, .{
        .function = try self.gpa.dupe(u8, func_name),
        .message = try self.gpa.dupe(u8, message),
        .inst = inst,
        .operand = operand,
    });
}

pub const VerifyResult = struct {
    report_count: u32,
    reports: []const Report,
};

test "verify clean function reports nothing" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const func = try builder.addFunction("clean", i32_ty, 1);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const a = @as(ir.Value, @fromBackingInt(@intCast(0)));
    const one = try builder.buildIntConst(i32_ty, 1);
    const sum = try builder.buildAdd(i32_ty, a, one);
    _ = try builder.buildRet(sum);

    var verifier = init(std.testing.allocator, &module);
    defer deinit(&verifier);
    const count = try verifyAll(&verifier);
    try std.testing.expectEqual(0, count);
}

test "verify accepts an extern result used by a later instruction" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i64_ty = try builder.addIntType(true, 64);
    const func = try builder.addFunction("extern_result", i64_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const result = try builder.buildExternCall("external_len", i64_ty, &.{});
    _ = try builder.buildRet(result);

    var verifier = init(std.testing.allocator, &module);
    defer deinit(&verifier);
    try std.testing.expectEqual(0, try verifyAll(&verifier));
}

test "verify accepts trap as a block terminator" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const void_ty = try builder.addVoidType();
    const func = try builder.addFunction("stop", void_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    _ = try builder.buildTrap();

    var verifier = init(std.testing.allocator, &module);
    defer deinit(&verifier);
    try std.testing.expectEqual(0, try verifyAll(&verifier));
}

test "verify rejects instructions after a trap terminator" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const func = try builder.addFunction("bad_stop", i32_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    _ = try builder.buildTrap();
    const zero = try builder.buildIntConst(i32_ty, 0);
    _ = try builder.buildRet(zero);

    var verifier = init(std.testing.allocator, &module);
    defer deinit(&verifier);
    try std.testing.expectEqual(1, try verifyAll(&verifier));
    try std.testing.expectEqualStrings("terminator is not the last instruction in its block", verifier.reports.items[0].message);
}

test "verify catches use of undefined slot" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const func = try builder.addFunction("bad", i32_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    // ret reads slot 5, which no instruction defines (param_count=0).
    _ = try builder.buildRet(@as(ir.Value, @fromBackingInt(@intCast(5))));

    var verifier = init(std.testing.allocator, &module);
    defer deinit(&verifier);
    const count = try verifyAll(&verifier);
    try std.testing.expectEqual(1, count);
    if (verifier.reports.items.len > 0) {
        try std.testing.expectEqualStrings("bad", verifier.reports.items[0].function);
        try std.testing.expectEqual(memContains(verifier.reports.items[0].message, "undefined"), true);
    }
}

test "verify table switch edges and target bounds" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i64_ty = try builder.addIntType(true, 64);
    const func = try builder.addFunction("table", i64_ty, 1);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    const negative = try builder.appendBlock();
    const positive = try builder.appendBlock();
    const merge = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    _ = try builder.buildTableSwitch(@as(ir.Value, @fromBackingInt(@intCast(0))), -1, &.{ negative, positive });

    builder.setCurrentBlock(negative);
    const minus_one = try builder.buildIntConst(i64_ty, -1);
    _ = try builder.buildBr(merge);
    builder.setCurrentBlock(positive);
    const one = try builder.buildIntConst(i64_ty, 1);
    _ = try builder.buildBr(merge);
    builder.setCurrentBlock(merge);
    const result = try builder.buildPhi(i64_ty, &.{
        .{ .value = minus_one, .block = negative },
        .{ .value = one, .block = positive },
    });
    _ = try builder.buildRet(result);

    {
        var verifier = init(std.testing.allocator, &module);
        defer deinit(&verifier);
        try std.testing.expectEqual(0, try verifyAll(&verifier));
    }

    const function = &module.functions.items[@backingInt(func)];
    const table = function.instructions.items[0];
    function.extra_data.items[table.operands.start + 4] = 99;
    var verifier = init(std.testing.allocator, &module);
    defer deinit(&verifier);
    try std.testing.expectEqual(1, try verifyAll(&verifier));
    try std.testing.expectEqualStrings("table_switch target bb99 is out of range", verifier.reports.items[0].message);
}

test "verify phi incoming block must be a predecessor" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const func = try builder.addFunction("phi_bad", i32_ty, 1);
    builder.setCurrentFunction(func);
    const bb0 = try builder.appendBlock();
    const bb1 = try builder.appendBlock();
    const bb2 = try builder.appendBlock();
    builder.setCurrentBlock(bb0);
    const n = @as(ir.Value, @fromBackingInt(@intCast(0)));
    const one = try builder.buildIntConst(i32_ty, 1);
    const cond = try builder.buildIcmp(.icmp_sgt, i32_ty, n, one);
    _ = try builder.buildCondBr(cond, bb1, bb2);
    builder.setCurrentBlock(bb1);
    const v42 = try builder.buildIntConst(i32_ty, 42);
    // phi in bb1 with an incoming from bb2 (not a predecessor of bb1)
    const phi = try builder.buildPhi(i32_ty, &.{
        .{ .value = v42, .block = bb2 },
    });
    _ = try builder.buildRet(phi);
    builder.setCurrentBlock(bb2);
    const v7 = try builder.buildIntConst(i32_ty, 7);
    _ = try builder.buildRet(v7);

    var verifier = init(std.testing.allocator, &module);
    defer deinit(&verifier);
    const count = try verifyAll(&verifier);
    try std.testing.expectEqual(1, count);
}

fn memContains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

test "verify accepts well-typed conversions" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const i64_ty = try builder.addIntType(true, 64);
    const u64_ty = try builder.addIntType(false, 64);
    const f32_ty = try builder.addFloatType(.f32);
    const f64_ty = try builder.addFloatType(.f64);
    const ptr_ty = try builder.addPointerType(i64_ty);

    const func = try builder.addFunction("conv", i64_ty, 1);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const p = @as(ir.Value, @fromBackingInt(@intCast(0)));

    const widened = try builder.buildSext(i64_ty, try builder.buildTrunc(i32_ty, p));
    _ = try builder.buildZext(u64_ty, widened);
    const f = try builder.buildSitofp(f64_ty, widened);
    _ = try builder.buildFptosi(i64_ty, f);
    _ = try builder.buildFptrunc(f32_ty, f);
    _ = try builder.buildFpext(f64_ty, try builder.buildFptrunc(f32_ty, f));
    _ = try builder.buildIntToPtr(ptr_ty, widened);
    _ = try builder.buildPtrToInt(i64_ty, try builder.buildIntToPtr(ptr_ty, widened));
    _ = try builder.buildBitcast(u64_ty, f);
    _ = try builder.buildRet(widened);

    var verifier = init(std.testing.allocator, &module);
    defer deinit(&verifier);
    try std.testing.expectEqual(0, try verifyAll(&verifier));
}

test "verify rejects sext of a float source" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i64_ty = try builder.addIntType(true, 64);
    const f64_ty = try builder.addFloatType(.f64);

    const func = try builder.addFunction("bad_sext", i64_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const f = try builder.buildFloatConst(f64_ty, 1.5);
    _ = try builder.buildRet(try builder.buildSext(i64_ty, f));

    var verifier = init(std.testing.allocator, &module);
    defer deinit(&verifier);
    try std.testing.expectEqual(1, try verifyAll(&verifier));
    try std.testing.expect(memContains(verifier.reports.items[0].message, "sext requires an integer source"));
}

test "verify rejects sext to a narrower result" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const i16_ty = try builder.addIntType(true, 16);

    const func = try builder.addFunction("bad_sext_width", i16_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const v = try builder.buildIntConst(i32_ty, 7);
    _ = try builder.buildRet(try builder.buildSext(i16_ty, v));

    var verifier = init(std.testing.allocator, &module);
    defer deinit(&verifier);
    try std.testing.expectEqual(1, try verifyAll(&verifier));
    try std.testing.expect(memContains(verifier.reports.items[0].message, "at least as wide as its source"));
}

test "verify rejects trunc to a wider result" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const i64_ty = try builder.addIntType(true, 64);

    const func = try builder.addFunction("bad_trunc", i64_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const v = try builder.buildIntConst(i32_ty, 7);
    _ = try builder.buildRet(try builder.buildTrunc(i64_ty, v));

    var verifier = init(std.testing.allocator, &module);
    defer deinit(&verifier);
    try std.testing.expectEqual(1, try verifyAll(&verifier));
    try std.testing.expect(memContains(verifier.reports.items[0].message, "trunc result must be no wider"));
}

test "verify rejects fptosi of an integer source" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);

    const func = try builder.addFunction("bad_fptosi", i32_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const v = try builder.buildIntConst(i32_ty, 7);
    _ = try builder.buildRet(try builder.buildFptosi(i32_ty, v));

    var verifier = init(std.testing.allocator, &module);
    defer deinit(&verifier);
    try std.testing.expectEqual(1, try verifyAll(&verifier));
    try std.testing.expect(memContains(verifier.reports.items[0].message, "fptosi requires a float source"));
}

test "verify rejects sitofp to an integer result" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);

    const func = try builder.addFunction("bad_sitofp", i32_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const v = try builder.buildIntConst(i32_ty, 7);
    _ = try builder.buildRet(try builder.buildSitofp(i32_ty, v));

    var verifier = init(std.testing.allocator, &module);
    defer deinit(&verifier);
    try std.testing.expectEqual(1, try verifyAll(&verifier));
    try std.testing.expect(memContains(verifier.reports.items[0].message, "sitofp requires a float result type"));
}

test "verify rejects fpext that narrows" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const f32_ty = try builder.addFloatType(.f32);
    const f64_ty = try builder.addFloatType(.f64);

    const func = try builder.addFunction("bad_fpext", f32_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const f = try builder.buildFloatConst(f64_ty, 1.5);
    _ = try builder.buildRet(try builder.buildFpext(f32_ty, f));

    var verifier = init(std.testing.allocator, &module);
    defer deinit(&verifier);
    try std.testing.expectEqual(1, try verifyAll(&verifier));
    try std.testing.expect(memContains(verifier.reports.items[0].message, "fpext result must be at least as wide as its source"));
}

test "verify rejects ptrtoint of an integer source" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i64_ty = try builder.addIntType(true, 64);

    const func = try builder.addFunction("bad_ptrtoint", i64_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const v = try builder.buildIntConst(i64_ty, 7);
    _ = try builder.buildRet(try builder.buildPtrToInt(i64_ty, v));

    var verifier = init(std.testing.allocator, &module);
    defer deinit(&verifier);
    try std.testing.expectEqual(1, try verifyAll(&verifier));
    try std.testing.expect(memContains(verifier.reports.items[0].message, "ptrtoint requires a pointer source"));
}

test "verify rejects bitcast between different sizes" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const f64_ty = try builder.addFloatType(.f64);

    const func = try builder.addFunction("bad_bitcast", f64_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const v = try builder.buildIntConst(i32_ty, 7);
    _ = try builder.buildRet(try builder.buildBitcast(f64_ty, v));

    var verifier = init(std.testing.allocator, &module);
    defer deinit(&verifier);
    try std.testing.expectEqual(1, try verifyAll(&verifier));
    try std.testing.expect(memContains(verifier.reports.items[0].message, "bitcast requires source and result of the same byte size"));
}
