const std = @import("std");
const ir = @import("ir.zig");
const Allocator = std.mem.Allocator;

/// A register/slot machine that executes Tungsten IR directly, mirroring
/// `codegen.zig`'s frame layout. Each value lives in one 8-byte slot at a
/// fixed offset from a frame base. This isolates codegen bugs from linker/
/// object-emission bugs without emitting native code.
pub const Simulator = struct {
    gpa: Allocator,
    module: *const ir.Module,

    // The simulated frame: every value slot is an i64 (8 bytes). Slot index
    // N corresponds to offset -8*(N+1) from the frame base (like codegen's
    // `[rbp + off]`), stored flat for simplicity. Params occupy slots
    // 0..param_count; instruction results occupy param_count+. Memory pointers
    // hold byte addresses (`slot_index * 8`) so ptr_add has native byte units.
    slots: std.ArrayList(i64),
    /// Whether each slot has been defined (to detect use of uninitialized
    /// slots).
    defined: std.ArrayList(bool),

    /// Program counter: index of the current instruction within the current
    /// function's flat instruction list.
    pc: usize,
    /// Currently executing function index.
    current_func: usize,
    /// Currently executing block index within the current function.
    current_block: usize,
    /// The block we entered the current block from (for phi resolution).
    prev_block: usize,
    /// Block entry PC for each block (start instruction index).
    block_pcs: []usize,
    /// Number of instructions per block.
    block_counts: []u32,
    /// Per-slot result type (TypeIdx backing value), for conversions that need
    /// the source width. Slots the simulator cannot type (parameters) hold
    /// `std.math.maxInt(u32)`.
    value_types: []u32,

    /// Return value of the last executed function (i64 bits).
    retval: i64,
    /// Number of IR instructions executed, including control flow and traps.
    instructions_executed: u64,
    /// Whether the current function has executed `ret`/`ret_void`.
    halted: bool,
    /// Trace output writer (optional).
    trace: ?*std.Io.Writer,

    /// Stack of return frames for calls.
    call_stack: std.ArrayList(CallFrame),

    // ============================================================================
    // Lifecycle
    // ============================================================================

    pub fn init(
        gpa: Allocator,
        module: *const ir.Module,
        func_idx: usize,
    ) !Simulator {
        var sim = Simulator{
            .gpa = gpa,
            .module = module,
            .slots = .empty,
            .defined = .empty,
            .pc = 0,
            .current_func = func_idx,
            .current_block = 0,
            .prev_block = 0,
            .block_pcs = undefined,
            .block_counts = undefined,
            .value_types = undefined,
            .retval = 0,
            .instructions_executed = 0,
            .halted = false,
            .trace = null,
            .call_stack = .empty,
        };
        sim.buildBlockMap(func_idx);
        sim.buildValueTypeMap(func_idx);
        return sim;
    }

    pub fn deinit(self: *Simulator) void {
        self.slots.deinit(self.gpa);
        self.defined.deinit(self.gpa);
        self.call_stack.deinit(self.gpa);
        self.gpa.free(self.block_pcs);
        self.gpa.free(self.block_counts);
        self.gpa.free(self.value_types);
    }

    pub fn setTrace(self: *Simulator, w: *std.Io.Writer) void {
        self.trace = w;
    }

    // ============================================================================
    // Block map
    // ============================================================================

    /// Build a flat block map (entry PC + count per block) for the current
    /// function so branches can jump by block index.
    fn buildBlockMap(self: *Simulator, func_idx: usize) void {
        const func = &self.module.functions.items[func_idx];
        const nblocks = func.blocks.items.len;
        self.block_pcs = self.gpa.alloc(usize, nblocks) catch unreachable;
        self.block_counts = self.gpa.alloc(u32, nblocks) catch unreachable;
        var pc: usize = 0;
        for (func.blocks.items, 0..) |block, i| {
            self.block_pcs[i] = pc;
            self.block_counts[i] = block.inst_count;
            pc += @intCast(block.inst_count);
        }
    }

    /// Build the slot → type map for the current function: instruction
    /// results record their instruction's `type_idx`; parameters are unknown
    /// (`maxInt`), since the IR does not carry per-parameter types.
    fn buildValueTypeMap(self: *Simulator, func_idx: usize) void {
        const func = &self.module.functions.items[func_idx];
        const total = func.instructions.items.len + @as(usize, @intCast(func.param_count));
        self.value_types = self.gpa.alloc(u32, total) catch unreachable;
        @memset(self.value_types, std.math.maxInt(u32));
        for (func.instructions.items, 0..) |inst, i| {
            if (inst.producesValue()) {
                self.value_types[func.param_count + i] = @backingInt(inst.type_idx);
            }
        }
    }

    /// The type of the value in `slot`, or null when unknown (parameter).
    fn typeOfSlot(self: *Simulator, slot: u32) ?ir.TypeIdx {
        if (slot >= self.value_types.len) return null;
        const backing = self.value_types[slot];
        if (backing == std.math.maxInt(u32)) return null;
        return @fromBackingInt(backing);
    }

    // ============================================================================
    // Slot access
    // ============================================================================

    /// Ensure `slots`/`defined` are large enough for `slot_index`.
    fn ensureSlot(self: *Simulator, slot_index: u32) !void {
        const idx = @as(usize, @intCast(slot_index));
        while (self.slots.items.len <= idx) {
            try self.slots.append(self.gpa, 0);
            try self.defined.append(self.gpa, false);
        }
    }

    /// Read a value slot. `slot_index` is a Value (0..param_count are params,
    /// param_count+ are instruction results).
    fn readSlot(self: *Simulator, slot_index: u32) !i64 {
        try self.ensureSlot(slot_index);
        const idx = @as(usize, @intCast(slot_index));
        if (!self.defined.items[idx]) {
            return error.UninitializedSlot;
        }
        return self.slots.items[idx];
    }

    fn writeSlot(self: *Simulator, slot_index: u32, value: i64) !void {
        try self.ensureSlot(slot_index);
        const idx = @as(usize, @intCast(slot_index));
        self.slots.items[idx] = value;
        self.defined.items[idx] = true;
    }

    fn readSlotOrZero(self: *Simulator, slot_index: u32) !i64 {
        return self.readSlot(slot_index) catch |err| switch (err) {
            error.UninitializedSlot => 0,
            else => return err,
        };
    }

    /// Read a little-endian integer from the simulator's byte-addressed view
    /// of its eight-byte storage slots. Unaligned accesses may span two slots.
    fn readMemory(self: *Simulator, address: i64, type_idx: ir.TypeIdx) !i64 {
        const byte_address: u64 = @bitCast(address);
        const int_type = switch (self.module.getIrType(type_idx)) {
            .int => |it| it,
            else => {
                const base_index: u32 = @intCast(byte_address / 8);
                return self.readSlot(base_index);
            },
        };
        const width = int_type.bits / 8;
        var raw: u64 = 0;
        for (0..width) |byte_index| {
            const current = byte_address + byte_index;
            const slot_index: u32 = @intCast(current / 8);
            const source_shift: u6 = @intCast((current % 8) * 8);
            const word: u64 = @bitCast(try self.readSlot(slot_index));
            const byte: u8 = @truncate(word >> source_shift);
            const result_shift: u6 = @intCast(byte_index * 8);
            raw |= @as(u64, byte) << result_shift;
        }
        if (int_type.bits == 64) return @bitCast(raw);

        const mask = (@as(u64, 1) << @as(u6, @intCast(int_type.bits))) - 1;
        raw &= mask;
        if (int_type.signed and raw & (@as(u64, 1) << @as(u6, @intCast(int_type.bits - 1))) != 0) {
            raw |= ~mask;
        }
        return @bitCast(raw);
    }

    /// Write the low bytes of an integer into simulator memory, preserving
    /// neighboring bytes when an access covers only part of a storage slot.
    fn writeMemory(self: *Simulator, address: i64, type_idx: ir.TypeIdx, value: i64) !void {
        const byte_address: u64 = @bitCast(address);
        const int_type = switch (self.module.getIrType(type_idx)) {
            .int => |it| it,
            else => {
                const base_index: u32 = @intCast(byte_address / 8);
                return self.writeSlot(base_index, value);
            },
        };
        const width = int_type.bits / 8;
        const source: u64 = @bitCast(value);
        for (0..width) |byte_index| {
            const current = byte_address + byte_index;
            const slot_index: u32 = @intCast(current / 8);
            const shift: u6 = @intCast((current % 8) * 8);
            const old_word: u64 = @bitCast(try self.readSlotOrZero(slot_index));
            const byte: u8 = @truncate(source >> @as(u6, @intCast(byte_index * 8)));
            const byte_mask = @as(u64, 0xff) << shift;
            const new_word = (old_word & ~byte_mask) | (@as(u64, byte) << shift);
            try self.writeSlot(slot_index, @bitCast(new_word));
        }
    }

    // ============================================================================
    // Execution
    // ============================================================================

    /// Execute the current function from the current PC until it returns
    /// (`ret`/`ret_void`) or traps. Calls to other functions are handled
    /// recursively via `doCall`. Returns when the current function executes
    /// `ret`.
    pub fn run(self: *Simulator) !void {
        while (true) {
            const func = &self.module.functions.items[self.current_func];
            if (self.pc >= func.instructions.items.len) {
                return error.InvalidBranchTarget;
            }
            const inst = func.instructions.items[self.pc];
            const result_slot = @as(u32, @intCast(func.param_count + self.pc));
            self.instructions_executed += 1;
            const action = try self.executeInstruction(func, inst, result_slot);
            if (self.halted) {
                if (self.call_stack.items.len == 0) break; // top-level return
                // Callee executed `ret`: pop the frame and resume the caller.
                const frame_idx = self.call_stack.items.len - 1;
                const frame = self.call_stack.items[frame_idx];
                self.call_stack.items = self.call_stack.items[0..frame_idx];
                self.current_func = frame.func;
                self.current_block = frame.block;
                self.prev_block = frame.prev_block;
                self.pc = frame.pc;
                self.halted = false;
                if (frame.retval_slot != std.math.maxInt(usize)) {
                    try self.writeSlot(@intCast(frame.retval_slot), self.retval);
                }
                continue;
            }
            if (action == .advance) self.pc += 1;
        }
    }

    /// Execute a single instruction. Returns whether the PC should advance by
    /// one (`.advance`) or was already set by a branch (`.set`).
    fn executeInstruction(
        self: *Simulator,
        func: *const ir.Function,
        inst: ir.Instruction,
        result_slot: u32,
    ) !PcAction {
        const ops = func.getOperands(inst.operands);
        switch (inst.opcode) {
            .iconst => {
                const bits: u64 = (@as(u64, ops[1]) << 32) | ops[0];
                try self.writeSlot(result_slot, @bitCast(bits));
                self.traceInst("iconst", result_slot, @as(i64, @bitCast(bits)));
            },
            .fconst => {
                const bits: u64 = (@as(u64, ops[1]) << 32) | ops[0];
                try self.writeSlot(result_slot, @bitCast(bits));
                self.traceInst("fconst", result_slot, @as(i64, @bitCast(bits)));
            },
            .add => {
                const a = try self.readSlot(ops[0]);
                const b = try self.readSlot(ops[1]);
                try self.writeSlot(result_slot, a + b);
                self.traceInst("add", result_slot, a + b);
            },
            .sub => {
                const a = try self.readSlot(ops[0]);
                const b = try self.readSlot(ops[1]);
                try self.writeSlot(result_slot, a - b);
                self.traceInst("sub", result_slot, a - b);
            },
            .mul => {
                const a = try self.readSlot(ops[0]);
                const b = try self.readSlot(ops[1]);
                try self.writeSlot(result_slot, a * b);
                self.traceInst("mul", result_slot, a * b);
            },
            .sdiv => {
                const a = try self.readSlot(ops[0]);
                const b = try self.readSlot(ops[1]);
                if (b == 0) return error.DivideByZero;
                try self.writeSlot(result_slot, @divTrunc(a, b));
                self.traceInst("sdiv", result_slot, @divTrunc(a, b));
            },
            .udiv => {
                const a = try self.readSlot(ops[0]);
                const b = try self.readSlot(ops[1]);
                if (b == 0) return error.DivideByZero;
                const au: u64 = @bitCast(a);
                const bu: u64 = @bitCast(b);
                try self.writeSlot(result_slot, @bitCast(au / bu));
                self.traceInst("udiv", result_slot, @bitCast(au / bu));
            },
            .srem => {
                const a = try self.readSlot(ops[0]);
                const b = try self.readSlot(ops[1]);
                if (b == 0) return error.DivideByZero;
                try self.writeSlot(result_slot, @rem(a, b));
                self.traceInst("srem", result_slot, @rem(a, b));
            },
            .urem => {
                const a = try self.readSlot(ops[0]);
                const b = try self.readSlot(ops[1]);
                if (b == 0) return error.DivideByZero;
                const au: u64 = @bitCast(a);
                const bu: u64 = @bitCast(b);
                try self.writeSlot(result_slot, @bitCast(au % bu));
                self.traceInst("urem", result_slot, @bitCast(au % bu));
            },
            .and_op => {
                const a = try self.readSlot(ops[0]);
                const b = try self.readSlot(ops[1]);
                try self.writeSlot(result_slot, a & b);
                self.traceInst("and", result_slot, a & b);
            },
            .or_op => {
                const a = try self.readSlot(ops[0]);
                const b = try self.readSlot(ops[1]);
                try self.writeSlot(result_slot, a | b);
                self.traceInst("or", result_slot, a | b);
            },
            .xor_op => {
                const a = try self.readSlot(ops[0]);
                const b = try self.readSlot(ops[1]);
                try self.writeSlot(result_slot, a ^ b);
                self.traceInst("xor", result_slot, a ^ b);
            },
            .shl => {
                const a = try self.readSlot(ops[0]);
                const b = try self.readSlot(ops[1]);
                const count: u6 = @intCast(b);
                try self.writeSlot(result_slot, a << count);
                self.traceInst("shl", result_slot, a << count);
            },
            .shr => {
                const a = try self.readSlot(ops[0]);
                const b = try self.readSlot(ops[1]);
                const signed = switch (self.module.getIrType(inst.type_idx)) {
                    .int => |it| it.signed,
                    else => false,
                };
                const count: u6 = @intCast(b);
                const signed_res: i64 = a >> count;
                const au: u64 = @bitCast(a);
                const bu: u6 = @intCast(b);
                const unsigned_res: i64 = @bitCast(au >> bu);
                const res: i64 = if (signed) signed_res else unsigned_res;
                try self.writeSlot(result_slot, res);
                self.traceInst("shr", result_slot, res);
            },
            .fadd, .fsub, .fmul, .fdiv => |op| {
                const a = @as(f64, @bitCast(try self.readSlot(ops[0])));
                const b = @as(f64, @bitCast(try self.readSlot(ops[1])));
                const res: f64 = switch (op) {
                    .fadd => a + b,
                    .fsub => a - b,
                    .fmul => a * b,
                    .fdiv => a / b,
                    else => unreachable,
                };
                try self.writeSlot(result_slot, @bitCast(res));
                self.traceInst(@tagName(op), result_slot, @bitCast(res));
            },
            .icmp_eq, .icmp_ne, .icmp_slt, .icmp_sle, .icmp_sgt, .icmp_sge, .icmp_ult, .icmp_ule, .icmp_ugt, .icmp_uge => |cond| {
                const a = try self.readSlot(ops[0]);
                const b = try self.readSlot(ops[1]);
                const au: u64 = @bitCast(a);
                const bu: u64 = @bitCast(b);
                const res: bool = switch (cond) {
                    .icmp_eq => a == b,
                    .icmp_ne => a != b,
                    .icmp_slt => a < b,
                    .icmp_sle => a <= b,
                    .icmp_sgt => a > b,
                    .icmp_sge => a >= b,
                    .icmp_ult => au < bu,
                    .icmp_ule => au <= bu,
                    .icmp_ugt => au > bu,
                    .icmp_uge => au >= bu,
                    else => unreachable,
                };
                try self.writeSlot(result_slot, if (res) 1 else 0);
                self.traceInst(@tagName(cond), result_slot, if (res) 1 else 0);
            },
            .fcmp_oeq, .fcmp_one, .fcmp_olt, .fcmp_ole, .fcmp_ogt, .fcmp_oge => |cond| {
                const a = @as(f64, @bitCast(try self.readSlot(ops[0])));
                const b = @as(f64, @bitCast(try self.readSlot(ops[1])));
                const res: bool = switch (cond) {
                    .fcmp_oeq => a == b,
                    .fcmp_one => a != b,
                    .fcmp_olt => a < b,
                    .fcmp_ole => a <= b,
                    .fcmp_ogt => a > b,
                    .fcmp_oge => a >= b,
                    else => unreachable,
                };
                try self.writeSlot(result_slot, if (res) 1 else 0);
                self.traceInst(@tagName(cond), result_slot, if (res) 1 else 0);
            },
            .br => {
                const target = @as(usize, @intCast(ops[0]));
                try self.jumpToBlock(target);
                return .set;
            },
            .cond_br => {
                const cond = try self.readSlot(ops[0]);
                const true_block = @as(usize, @intCast(ops[1]));
                const false_block = @as(usize, @intCast(ops[2]));
                if (cond != 0) {
                    try self.jumpToBlock(true_block);
                } else {
                    try self.jumpToBlock(false_block);
                }
                return .set;
            },
            .table_switch => {
                const raw: u64 = @bitCast(try self.readSlot(ops[0]));
                const first_bits = (@as(u64, ops[2]) << 32) | ops[1];
                const index = raw -% first_bits;
                if (index >= ops[3]) {
                    self.traceInst("table_switch trap", ops[0], @bitCast(raw));
                    return error.Trap;
                }
                const target = ops[4 + @as(usize, @intCast(index))];
                self.traceInst("table_switch", ops[0], @bitCast(index));
                try self.jumpToBlock(@intCast(target));
                return .set;
            },
            .ret => {
                const val = try self.readSlot(ops[0]);
                self.retval = val;
                self.halted = true;
                self.traceInst("ret", ops[0], val);
            },
            .ret_void => {
                self.halted = true;
                self.traceInst("ret_void", 0, 0);
            },
            .trap => {
                self.traceInst("trap", 0, 0);
                return error.Trap;
            },
            .call => {
                const callee = @as(usize, @intCast(ops[0]));
                try self.enterFrame(callee, ops[1..], result_slot);
                return .set;
            },
            .call_ptr => {
                // ops[0] is a fn_value slot: { fn_ptr at +0, env_ptr at +8 }.
                // In this simulator `func_addr` writes the callee function index
                // into its slot, and `buildFnValue` stores both words, so the
                // fn_ptr word holds the callee index.
                const fv_slot = ops[0];
                const fn_ptr = try self.readSlot(fv_slot);
                const callee = @as(usize, @intCast(fn_ptr));
                try self.enterFrame(callee, ops[1..], result_slot);
                _ = try self.readSlot(fv_slot + 1); // env_ptr (opaque in sim)
                return .set;
            },
            .extern_call => {
                const ext_idx = @as(usize, @intCast(ops[0]));
                const ext_name = self.module.strings.get(self.module.externs.items[ext_idx].name);
                _ = ext_name;
                return error.ExternalCallUnimplemented;
            },
            .alloca => {
                const size: u32 = if (ops.len == 0) 8 else ops[0];
                const slots_needed = (size + 7) / 8;
                const base_index = @as(u32, @intCast(self.slots.items.len));
                try self.ensureSlot(base_index + slots_needed - 1);
                const byte_address = base_index * 8;
                try self.writeSlot(result_slot, @intCast(byte_address));
                self.traceInst("alloca", result_slot, @intCast(byte_address));
            },
            .load => {
                const ptr = try self.readSlot(ops[0]);
                const loaded = try self.readMemory(ptr, inst.type_idx);
                try self.writeSlot(result_slot, loaded);
                self.traceInst("load", result_slot, loaded);
            },
            .store => {
                const ptr = try self.readSlot(ops[0]);
                const val = try self.readSlot(ops[1]);
                try self.writeMemory(ptr, inst.type_idx, val);
                self.traceInst("store", ops[1], val);
            },
            .ptr_add => {
                const a = try self.readSlot(ops[0]);
                const b = try self.readSlot(ops[1]);
                try self.writeSlot(result_slot, a + b);
                self.traceInst("ptr_add", result_slot, a + b);
            },
            .malloc => {
                const size_i64 = try self.readSlot(ops[0]);
                const size: u32 = @intCast(size_i64);
                const slots_needed = (size + 7) / 8;
                const base_index = @as(u32, @intCast(self.slots.items.len));
                try self.ensureSlot(base_index + slots_needed - 1);
                const byte_address = base_index * 8;
                try self.writeSlot(result_slot, @intCast(byte_address));
                self.traceInst("malloc", result_slot, @intCast(byte_address));
            },
            .global_addr => {
                const gidx = @as(usize, @intCast(ops[0]));
                const gidx_i64: i64 = @intCast(gidx);
                try self.writeSlot(result_slot, 1000 + gidx_i64);
                self.traceInst("global_addr", result_slot, 1000 + gidx_i64);
            },
            .func_addr => {
                const fidx = @as(usize, @intCast(ops[0]));
                try self.writeSlot(result_slot, @intCast(fidx));
                self.traceInst("func_addr", result_slot, @intCast(fidx));
            },
            .sext, .zext, .trunc, .fptosi, .sitofp, .fptrunc, .fpext, .inttoptr, .ptrtoint, .bitcast => |op| {
                const res = try self.evalConversion(op, ops[0], inst.type_idx);
                try self.writeSlot(result_slot, res);
                self.traceInst(@tagName(op), result_slot, res);
            },
            .phi => {
                var found: ?i64 = null;
                var i: usize = 0;
                while (i + 1 < ops.len) : (i += 2) {
                    const inc_block = @as(usize, @intCast(ops[i + 1]));
                    if (inc_block == self.prev_block) {
                        found = try self.readSlot(ops[i]);
                        break;
                    }
                }
                const val = found orelse try self.readSlot(ops[0]);
                try self.writeSlot(result_slot, val);
                self.traceInst("phi", result_slot, val);
            },
        }
        return .advance;
    }

    fn jumpToBlock(self: *Simulator, target: usize) !void {
        const func = &self.module.functions.items[self.current_func];
        if (target >= func.blocks.items.len) return error.InvalidBranchTarget;
        self.prev_block = self.current_block;
        self.current_block = target;
        self.pc = self.block_pcs[target];
    }

    /// Invoke a function (direct call). Pushes a return frame, copies arguments
    /// into parameter slots, and recurses into the callee. When the callee
    /// executes `ret`, its `run()` returns; we pop the frame, restore the caller
    /// state, store the return value, and the caller's `run()` loop continues.
    fn enterFrame(
        self: *Simulator,
        callee: usize,
        args: []const u32,
        result_slot: u32,
    ) !void {
        const callee_func = &self.module.functions.items[callee];
        const resume_pc = self.pc + 1;
        try self.call_stack.append(self.gpa, .{
            .func = self.current_func,
            .block = self.current_block,
            .prev_block = self.prev_block,
            .pc = resume_pc,
            .retval_slot = @intCast(result_slot),
        });
        // Switch to callee frame.
        self.current_func = callee;
        self.current_block = 0;
        self.pc = 0;
        self.halted = false;
        // Copy args into param slots.
        for (args, 0..) |arg, i| {
            if (i >= callee_func.param_count) break;
            const v = try self.readSlot(arg);
            try self.writeSlot(@intCast(i), v);
        }
    }

    // ============================================================================
    // Conversion semantics
    // ============================================================================

    /// Evaluate a conversion instruction on the source slot's raw 64-bit
    /// contents, mirroring `codegen.zig`'s machine-code semantics: slots hold
    /// values extended to 64 bits (narrow ints sign/zero-extended per their
    /// type), so extensions take the low source bits and re-extend, and
    /// slot-level reinterpretations (`inttoptr`, `ptrtoint`, `bitcast`) copy
    /// the raw bits.
    ///
    /// Parameters have no recorded type in the IR; conversions on them treat
    /// the source as a full 64-bit value (identity for sext, since sim callers
    /// seed slots with already-extended values).
    fn evalConversion(self: *Simulator, op: ir.Opcode, src_slot: u32, dst_type_idx: ir.TypeIdx) !i64 {
        const raw = try self.readSlot(src_slot);
        const raw_u: u64 = @bitCast(raw);
        const dst_ty = self.module.getIrType(dst_type_idx);
        const src_ty: ?ir.IrType = if (self.typeOfSlot(src_slot)) |t| self.module.getIrType(t) else null;

        switch (op) {
            .sext => {
                const bits: u16 = if (src_ty) |s| switch (s) {
                    .int => |it| it.bits,
                    else => 64,
                } else 64;
                return signExtendBits(raw_u, bits);
            },
            .zext => {
                const bits: u16 = if (src_ty) |s| switch (s) {
                    .int => |it| it.bits,
                    else => 64,
                } else 64;
                if (bits >= 64) return raw;
                const shift: u6 = @intCast(bits);
                const mask: u64 = (@as(u64, 1) << shift) - 1;
                return @bitCast(raw_u & mask);
            },
            .trunc => {
                // Truncate to the destination width, then re-extend to 64
                // bits in the destination's signedness, so subsequent
                // full-width ops on the slot behave like the machine code.
                const dst_int = switch (dst_ty) {
                    .int => |it| it,
                    else => return raw,
                };
                if (dst_int.bits >= 64) return raw;
                const shift: u6 = @intCast(dst_int.bits);
                const mask: u64 = (@as(u64, 1) << shift) - 1;
                const low = raw_u & mask;
                if (dst_int.signed) {
                    return signExtendBits(low, dst_int.bits);
                }
                return @bitCast(low);
            },
            .fptosi => {
                const f: f64 = @bitCast(raw);
                // Emulate x86 cvttsd2si: NaN and out-of-range inputs yield
                // the "integer indefinite" value 0x8000000000000000.
                const indefinite: u64 = @as(u64, 1) << 63;
                if (std.math.isNan(f)) return @bitCast(indefinite);
                if (f >= 9223372036854775808.0 or f < -9223372036854775808.0) {
                    return @bitCast(indefinite);
                }
                const t: i64 = @intFromFloat(f); // truncates toward zero
                return t;
            },
            .sitofp => {
                const f: f64 = @floatFromInt(raw);
                return @bitCast(f);
            },
            .fptrunc => {
                const f: f64 = @bitCast(raw);
                const dst_bits: u16 = switch (dst_ty) {
                    .float => |ft| @backingInt(ft),
                    else => 64,
                };
                return switch (dst_bits) {
                    16 => @bitCast(@as(f64, @as(f16, @floatCast(f)))),
                    32 => @bitCast(@as(f64, @as(f32, @floatCast(f)))),
                    else => raw,
                };
            },
            .fpext => {
                const f: f64 = @bitCast(raw);
                const src_bits: u16 = if (src_ty) |s| switch (s) {
                    .float => |ft| @backingInt(ft),
                    else => 64,
                } else 64;
                return switch (src_bits) {
                    16 => @bitCast(@as(f64, @as(f16, @floatCast(f)))),
                    32 => @bitCast(@as(f64, @as(f32, @floatCast(f)))),
                    else => raw,
                };
            },
            // Slot-level reinterpretations: copy the 8-byte slot as-is.
            .inttoptr, .ptrtoint, .bitcast => return raw,
            else => return error.UnsupportedOpcode,
        }
    }

    // ============================================================================
    // Convenience
    // ============================================================================

    /// Convenience: run `func_idx` with no arguments and return the result.
    pub fn runFunction(
        gpa: Allocator,
        module: *const ir.Module,
        func_idx: usize,
    ) !RunResult {
        var sim = try init(gpa, module, func_idx);
        defer sim.deinit();
        _ = sim.run() catch |e| return RunResult{ .retval = 0, .halted = false, .err = e };
        return RunResult{ .retval = sim.retval, .halted = true, .err = null };
    }

    fn traceInst(self: *Simulator, name: []const u8, slot: u32, value: i64) void {
        if (self.trace) |w| {
            _ = w.print("{s} %{d} = {d}\n", .{ name, slot, value }) catch {};
        }
    }
};

pub const CallFrame = struct {
    func: usize,
    block: usize,
    prev_block: usize,
    pc: usize,
    /// Slot index where the caller wants the return value stored (or usize
    /// max if the call result is discarded).
    retval_slot: usize,
};

pub const SimError = error{
    OutOfBoundsSlot,
    UninitializedSlot,
    StackOverflow,
    DivideByZero,
    UnsupportedOpcode,
    MissingBlock,
    InvalidBranchTarget,
    Trap,
    ExternalCallUnimplemented,
    MallocUnimplemented,
};

/// Result of running a function: the return value (i64 bits).
pub const RunResult = struct {
    retval: i64,
    halted: bool,
    err: ?SimError,
};

pub const PcAction = enum { advance, set };

/// Take the low `bits` bits of `raw_u` and sign-extend them to 64 bits.
fn signExtendBits(raw_u: u64, bits: u16) i64 {
    if (bits == 0 or bits >= 64) return @bitCast(raw_u);
    const shift: u6 = @intCast(64 - bits);
    const mask = (@as(u64, 1) << @as(u6, @intCast(bits))) - 1;
    const low = raw_u & mask;
    const widened: u64 = @bitCast(@as(i64, @bitCast(low << shift)) >> shift);
    return @bitCast(widened);
}

fn buildDenseSwitchModule(gpa: Allocator, use_table: bool) !ir.Module {
    var module = ir.Module.empty;
    errdefer module.deinit(gpa);
    var builder = ir.Builder.init(gpa, &module);
    const i64_ty = try builder.addIntType(true, 64);
    const func = try builder.addFunction("dense", i64_ty, 1);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    var bodies: [64]ir.BasicBlockIdx = undefined;
    var checks: [64]ir.BasicBlockIdx = undefined;
    if (!use_table) {
        for (0..64) |i| checks[i] = try builder.appendBlock();
    }
    for (0..64) |i| bodies[i] = try builder.appendBlock();
    const trap_block = if (use_table) null else try builder.appendBlock();

    builder.setCurrentBlock(entry);
    if (use_table) {
        _ = try builder.buildTableSwitch(@as(ir.Value, @fromBackingInt(@intCast(0))), -32, &bodies);
    } else {
        _ = try builder.buildBr(checks[0]);
    }

    if (!use_table) {
        for (0..64) |i| {
            const value = @as(i64, @intCast(i)) - 32;
            builder.setCurrentBlock(checks[i]);
            const case_value = try builder.buildIntConst(i64_ty, value);
            const equal = try builder.buildIcmp(.icmp_eq, i64_ty, @as(ir.Value, @fromBackingInt(@intCast(0))), case_value);
            const next = if (i + 1 < checks.len) checks[i + 1] else trap_block.?;
            _ = try builder.buildCondBr(equal, bodies[i], next);
        }
    }
    for (0..64) |i| {
        const value = @as(i64, @intCast(i)) - 32;
        builder.setCurrentBlock(bodies[i]);
        const result = try builder.buildIntConst(i64_ty, value);
        _ = try builder.buildRet(result);
    }
    if (!use_table) {
        builder.setCurrentBlock(trap_block.?);
        _ = try builder.buildTrap();
    }
    return module;
}

test "sim executes add of two params" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const func = try builder.addFunction("add", i32_ty, 2);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const a = @as(ir.Value, @fromBackingInt(@intCast(0)));
    const b = @as(ir.Value, @fromBackingInt(@intCast(1)));
    const sum = try builder.buildAdd(i32_ty, a, b);
    _ = try builder.buildRet(sum);

    var sim = try Simulator.init(std.testing.allocator, &module, @as(usize, @backingInt(func)));
    defer sim.deinit();
    try sim.writeSlot(0, 3);
    try sim.writeSlot(1, 7);
    try sim.run();
    try std.testing.expectEqual(10, sim.retval);
}

test "sim table switch traps out of range and executes fewer instructions than a ladder" {
    var table_module = try buildDenseSwitchModule(std.testing.allocator, true);
    defer table_module.deinit(std.testing.allocator);
    var table_sim = try Simulator.init(std.testing.allocator, &table_module, 0);
    defer table_sim.deinit();
    try table_sim.writeSlot(0, 31);
    try table_sim.run();
    try std.testing.expectEqual(@as(i64, 31), table_sim.retval);
    try std.testing.expectEqual(@as(u64, 3), table_sim.instructions_executed);

    var ladder_module = try buildDenseSwitchModule(std.testing.allocator, false);
    defer ladder_module.deinit(std.testing.allocator);
    var ladder_sim = try Simulator.init(std.testing.allocator, &ladder_module, 0);
    defer ladder_sim.deinit();
    try ladder_sim.writeSlot(0, 31);
    try ladder_sim.run();
    try std.testing.expectEqual(table_sim.retval, ladder_sim.retval);
    try std.testing.expectEqual(@as(u64, 195), ladder_sim.instructions_executed);
    try std.testing.expect(table_sim.instructions_executed < ladder_sim.instructions_executed);

    for ([_]i64{ -33, 32 }) |value| {
        var sim = try Simulator.init(std.testing.allocator, &table_module, 0);
        defer sim.deinit();
        try sim.writeSlot(0, value);
        try std.testing.expectError(error.Trap, sim.run());
    }
}

test "sim reports a hard error on trap" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const void_ty = try builder.addVoidType();
    const func = try builder.addFunction("stop", void_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    _ = try builder.buildTrap();

    var sim = try Simulator.init(std.testing.allocator, &module, @backingInt(func));
    defer sim.deinit();
    try std.testing.expectError(error.Trap, sim.run());
    try std.testing.expect(!sim.halted);
}

test "sim executes conditional branch between two blocks" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const func = try builder.addFunction("pick", i32_ty, 1);
    builder.setCurrentFunction(func);
    const bb0 = try builder.appendBlock();
    const bb1 = try builder.appendBlock();
    const bb2 = try builder.appendBlock();
    builder.setCurrentBlock(bb0);
    const flag = @as(ir.Value, @fromBackingInt(@intCast(0)));
    const zero = try builder.buildIntConst(i32_ty, 0);
    const cond = try builder.buildIcmp(.icmp_eq, i32_ty, flag, zero);
    _ = try builder.buildCondBr(cond, bb1, bb2);
    builder.setCurrentBlock(bb1);
    const v42 = try builder.buildIntConst(i32_ty, 42);
    _ = try builder.buildRet(v42);
    builder.setCurrentBlock(bb2);
    const v7 = try builder.buildIntConst(i32_ty, 7);
    _ = try builder.buildRet(v7);

    // flag == 0 → bb1 → 42
    {
        var sim = try Simulator.init(std.testing.allocator, &module, @as(usize, @backingInt(func)));
        defer sim.deinit();
        try sim.writeSlot(0, 0);
        try sim.run();
        try std.testing.expectEqual(42, sim.retval);
    }
    // flag != 0 → bb2 → 7
    {
        var sim = try Simulator.init(std.testing.allocator, &module, @as(usize, @backingInt(func)));
        defer sim.deinit();
        try sim.writeSlot(0, 1);
        try sim.run();
        try std.testing.expectEqual(7, sim.retval);
    }
}

test "sim detects uninitialized slot read" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const func = try builder.addFunction("use_undef", i32_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    // ret reads slot 5, which no instruction defines (param_count=0).
    _ = try builder.buildRet(@as(ir.Value, @fromBackingInt(@intCast(5))));

    var sim = try Simulator.init(std.testing.allocator, &module, @as(usize, @backingInt(func)));
    defer sim.deinit();
    const err = sim.run() catch |e| e;
    try std.testing.expectEqual(error.UninitializedSlot, err);
}

test "sim executes function call" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const callee = try builder.addFunction("callee", i32_ty, 1);
    builder.setCurrentFunction(callee);
    const c_entry = try builder.appendBlock();
    builder.setCurrentBlock(c_entry);
    const n = @as(ir.Value, @fromBackingInt(@intCast(0)));
    const doubled = try builder.buildMul(i32_ty, n, @as(ir.Value, @fromBackingInt(@intCast(0))));
    _ = doubled;
    _ = try builder.buildRet(n);

    const caller = try builder.addFunction("caller", i32_ty, 1);
    builder.setCurrentFunction(caller);
    const m_entry = try builder.appendBlock();
    builder.setCurrentBlock(m_entry);
    const arg = @as(ir.Value, @fromBackingInt(@intCast(0)));
    _ = try builder.buildCall(callee, i32_ty, &.{arg});
    const one = try builder.buildIntConst(i32_ty, 1);
    const result = try builder.buildAdd(i32_ty, one, @as(ir.Value, @fromBackingInt(@intCast(1))));
    _ = try builder.buildRet(result);

    // caller(5) -> callee(5) returns 5; 1 + 5 = 6
    var sim = try Simulator.init(std.testing.allocator, &module, @as(usize, @backingInt(caller)));
    defer sim.deinit();
    try sim.writeSlot(0, 5);
    try sim.run();
    try std.testing.expectEqual(6, sim.retval);
}

test "sim evaluates integer conversions" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const i64_ty = try builder.addIntType(true, 64);

    // sext/zext read an i32-typed instruction result; trunc re-extends in the
    // destination's signedness.
    const func = try builder.addFunction("conv", i64_ty, 1);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const p = @as(ir.Value, @fromBackingInt(@intCast(0)));

    const narrow = try builder.buildTrunc(i32_ty, p); // i64 -> i32
    _ = try builder.buildRet(try builder.buildSext(i64_ty, narrow));

    // p = 0x0000_0007_FFFF_FFF8: trunc to i32 keeps 0xFFFF_FFF8 (sign-extended
    // slot), sext re-extends the low 32 bits -> -8.
    {
        var sim = try Simulator.init(std.testing.allocator, &module, @backingInt(func));
        defer sim.deinit();
        try sim.writeSlot(0, 0x0000_0007_FFFF_FFF8);
        try sim.run();
        try std.testing.expectEqual(@as(i64, -8), sim.retval);
    }

    // Zero-extend: zext u32 <- i32(-1) = 0x0000_0000_FFFF_FFFF.
    {
        var module2 = ir.Module.empty;
        defer module2.deinit(std.testing.allocator);
        var builder2 = ir.Builder.init(std.testing.allocator, &module2);
        const i64_ty2 = try builder2.addIntType(true, 64);
        const u32_ty2 = try builder2.addIntType(false, 32);
        const u64_ty2 = try builder2.addIntType(false, 64);
        const func2 = try builder2.addFunction("zext_fn", u64_ty2, 1);
        builder2.setCurrentFunction(func2);
        const entry2 = try builder2.appendBlock();
        builder2.setCurrentBlock(entry2);
        const neg = try builder2.buildIntConst(i64_ty2, -1);
        const as_u32 = try builder2.buildTrunc(u32_ty2, neg);
        _ = try builder2.buildRet(try builder2.buildZext(u64_ty2, as_u32));

        var sim = try Simulator.init(std.testing.allocator, &module2, @backingInt(func2));
        defer sim.deinit();
        try sim.run();
        try std.testing.expectEqual(@as(i64, 0x0000_0000_FFFF_FFFF), sim.retval);
    }

    // Trunc to i8 with signed destination: 0x1FF -> low 8 bits 0xFF -> -1.
    {
        var module3 = ir.Module.empty;
        defer module3.deinit(std.testing.allocator);
        var builder3 = ir.Builder.init(std.testing.allocator, &module3);
        const i64_ty3 = try builder3.addIntType(true, 64);
        const i8_ty3 = try builder3.addIntType(true, 8);
        const func3 = try builder3.addFunction("trunc_i8", i64_ty3, 1);
        builder3.setCurrentFunction(func3);
        const entry3 = try builder3.appendBlock();
        builder3.setCurrentBlock(entry3);
        const big = try builder3.buildIntConst(i64_ty3, 0x1FF);
        const as_i8 = try builder3.buildTrunc(i8_ty3, big);
        _ = try builder3.buildRet(try builder3.buildSext(i64_ty3, as_i8));

        var sim = try Simulator.init(std.testing.allocator, &module3, @backingInt(func3));
        defer sim.deinit();
        try sim.run();
        try std.testing.expectEqual(@as(i64, -1), sim.retval);
    }
}

test "sim evaluates float-int conversions" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i64_ty = try builder.addIntType(true, 64);
    const f64_ty = try builder.addFloatType(.f64);

    // fptosi truncates toward zero: 3.7 -> 3, -3.7 -> -3.
    {
        const func = try builder.addFunction("f2i", i64_ty, 0);
        builder.setCurrentFunction(func);
        const entry = try builder.appendBlock();
        builder.setCurrentBlock(entry);
        const f = try builder.buildFloatConst(f64_ty, 3.7);
        _ = try builder.buildRet(try builder.buildFptosi(i64_ty, f));

        var sim = try Simulator.init(std.testing.allocator, &module, @backingInt(func));
        defer sim.deinit();
        try sim.run();
        try std.testing.expectEqual(@as(i64, 3), sim.retval);
    }
    {
        const func = try builder.addFunction("f2i_neg", i64_ty, 0);
        builder.setCurrentFunction(func);
        const entry = try builder.appendBlock();
        builder.setCurrentBlock(entry);
        const f = try builder.buildFloatConst(f64_ty, -3.7);
        _ = try builder.buildRet(try builder.buildFptosi(i64_ty, f));

        var sim = try Simulator.init(std.testing.allocator, &module, @backingInt(func));
        defer sim.deinit();
        try sim.run();
        try std.testing.expectEqual(@as(i64, -3), sim.retval);
    }

    // sitofp: -7 -> -7.0 (bit-compared through the slot).
    {
        const func = try builder.addFunction("i2f", f64_ty, 0);
        builder.setCurrentFunction(func);
        const entry = try builder.appendBlock();
        builder.setCurrentBlock(entry);
        const v = try builder.buildIntConst(i64_ty, -7);
        const f = try builder.buildSitofp(f64_ty, v);
        const back = try builder.buildFptosi(i64_ty, f);
        _ = try builder.buildRet(back);

        var sim = try Simulator.init(std.testing.allocator, &module, @backingInt(func));
        defer sim.deinit();
        try sim.run();
        try std.testing.expectEqual(@as(i64, -7), sim.retval);
    }
}

test "sim evaluates fptrunc, fpext, and bitcast" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i64_ty = try builder.addIntType(true, 64);
    const f32_ty = try builder.addFloatType(.f32);
    const f64_ty = try builder.addFloatType(.f64);

    // f64 1.5 -> f32 -> f64 -> fptosi = 1.
    const func = try builder.addFunction("float_roundtrip", i64_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const f = try builder.buildFloatConst(f64_ty, 1.5);
    const f32v = try builder.buildFptrunc(f32_ty, f);
    const f64v = try builder.buildFpext(f64_ty, f32v);
    _ = try builder.buildRet(try builder.buildFptosi(i64_ty, f64v));

    var sim = try Simulator.init(std.testing.allocator, &module, @backingInt(func));
    defer sim.deinit();
    try sim.run();
    try std.testing.expectEqual(@as(i64, 1), sim.retval);

    // bitcast f64 -> u64 copies the raw slot bits; bitcast back restores.
    {
        var module2 = ir.Module.empty;
        defer module2.deinit(std.testing.allocator);
        var builder2 = ir.Builder.init(std.testing.allocator, &module2);
        const i64_ty2 = try builder2.addIntType(true, 64);
        const u64_ty2 = try builder2.addIntType(false, 64);
        const f64_ty2 = try builder2.addFloatType(.f64);
        const func2 = try builder2.addFunction("bit_roundtrip", f64_ty2, 0);
        builder2.setCurrentFunction(func2);
        const entry2 = try builder2.appendBlock();
        builder2.setCurrentBlock(entry2);
        const f2 = try builder2.buildFloatConst(f64_ty2, -2.75);
        const as_u = try builder2.buildBitcast(u64_ty2, f2);
        _ = try builder2.buildRet(try builder2.buildBitcast(f64_ty2, as_u));

        var sim2 = try Simulator.init(std.testing.allocator, &module2, @backingInt(func2));
        defer sim2.deinit();
        try sim2.run();
        try std.testing.expectEqual(@as(f64, -2.75), @as(f64, @bitCast(sim2.retval)));
        _ = i64_ty2;
    }
}

test "sim evaluates inttoptr and ptrtoint as identity" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i64_ty = try builder.addIntType(true, 64);
    const ptr_ty = try builder.addPointerType(i64_ty);

    const func = try builder.addFunction("ptr_roundtrip", i64_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const v = try builder.buildIntConst(i64_ty, 0xDEAD_BEEF);
    const p = try builder.buildIntToPtr(ptr_ty, v);
    _ = try builder.buildRet(try builder.buildPtrToInt(i64_ty, p));

    var sim = try Simulator.init(std.testing.allocator, &module, @backingInt(func));
    defer sim.deinit();
    try sim.run();
    try std.testing.expectEqual(@as(i64, 0xDEAD_BEEF), sim.retval);
}

test "sim reads and writes packed and unaligned integers" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i64_ty = try builder.addIntType(true, 64);
    const i8_ty = try builder.addIntType(true, 8);
    const u8_ty = try builder.addIntType(false, 8);
    const u16_ty = try builder.addIntType(false, 16);
    const ptr_ty = try builder.addPointerType(i64_ty);

    const func = try builder.addFunction("packed_memory", i64_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    // Reserve simulator memory beyond the SSA slots used by this function.
    _ = try builder.buildAllocaBytes(ptr_ty, 512);
    const bytes = try builder.buildAllocaBytes(ptr_ty, 2);
    const minus_two = try builder.buildIntConst(i8_ty, -2);
    _ = try builder.buildStore(i8_ty, bytes, minus_two);
    const one = try builder.buildIntConst(i64_ty, 1);
    const second = try builder.buildPtrAdd(ptr_ty, bytes, one);
    const two_hundred = try builder.buildIntConst(u8_ty, 200);
    _ = try builder.buildStore(u8_ty, second, two_hundred);

    const wide = try builder.buildAllocaBytes(ptr_ty, 4);
    const unaligned = try builder.buildPtrAdd(ptr_ty, wide, one);
    const wide_value = try builder.buildIntConst(u16_ty, 0xabcd);
    _ = try builder.buildStore(u16_ty, unaligned, wide_value);

    const signed_byte = try builder.buildLoad(i8_ty, bytes);
    const unsigned_byte = try builder.buildLoad(u8_ty, second);
    const wide_result = try builder.buildLoad(u16_ty, unaligned);
    const signed_wide = try builder.buildSext(i64_ty, signed_byte);
    const unsigned_wide = try builder.buildZext(i64_ty, unsigned_byte);
    const wide_extended = try builder.buildZext(i64_ty, wide_result);
    const sum = try builder.buildAdd(i64_ty, signed_wide, unsigned_wide);
    _ = try builder.buildRet(try builder.buildAdd(i64_ty, sum, wide_extended));

    var sim = try Simulator.init(std.testing.allocator, &module, @backingInt(func));
    defer sim.deinit();
    try sim.run();
    try std.testing.expectEqual(@as(i64, 198 + 0xabcd), sim.retval);
}

test "sim executes a 64-byte hidden-slot return" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i64_ty = try builder.addIntType(true, 64);
    const ptr_ty = try builder.addPointerType(i64_ty);

    // Internal layout: env at parameter 0, hidden return slot at parameter 1.
    const callee = try builder.addFunction("fill_wide", ptr_ty, 2);
    builder.setCurrentFunction(callee);
    const callee_entry = try builder.appendBlock();
    builder.setCurrentBlock(callee_entry);
    const sret = @as(ir.Value, @fromBackingInt(@intCast(1)));
    for (0..8) |i| {
        const offset = try builder.buildIntConst(i64_ty, @intCast(i * 8));
        const address = if (i == 0) sret else try builder.buildPtrAdd(ptr_ty, sret, offset);
        const word = try builder.buildIntConst(i64_ty, @intCast(10 + i));
        _ = try builder.buildStore(i64_ty, address, word);
    }
    _ = try builder.buildRet(sret);

    const caller = try builder.addFunction("caller", i64_ty, 0);
    builder.setCurrentFunction(caller);
    const caller_entry = try builder.appendBlock();
    builder.setCurrentBlock(caller_entry);
    // Keep aggregate memory above the SSA slots used by the callee's frame.
    _ = try builder.buildAllocaBytes(ptr_ty, 512);
    const wide = try builder.buildAllocaBytes(ptr_ty, 64);
    const null_env = try builder.buildIntConst(i64_ty, 0);
    const result = try builder.buildCall(callee, ptr_ty, &.{ null_env, wide });

    var total = try builder.buildIntConst(i64_ty, 0);
    for (0..8) |i| {
        const offset = try builder.buildIntConst(i64_ty, @intCast(i * 8));
        const address = if (i == 0) result else try builder.buildPtrAdd(ptr_ty, result, offset);
        const word = try builder.buildLoad(i64_ty, address);
        total = try builder.buildAdd(i64_ty, total, word);
    }
    _ = try builder.buildRet(total);

    var sim = try Simulator.init(std.testing.allocator, &module, @backingInt(caller));
    defer sim.deinit();
    try sim.run();
    try std.testing.expectEqual(@as(i64, 108), sim.retval);
}
