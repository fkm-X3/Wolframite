const std = @import("std");
const ir = @import("ir.zig");
const obj_elf = @import("obj_elf.zig");
const obj_pe = @import("obj_pe.zig");
const ferro = @import("ferro.zig");
const Allocator = std.mem.Allocator;

pub const table_switch_symbol_prefix = "__wfr_switch_";

/// Selects which function and global definitions are emitted into an object.
/// Unselected definitions remain available as undefined symbol references, so
/// another object can provide them at link time. Each slice is indexed by the
/// corresponding IR handle's backing integer.
pub const EmitSelection = struct {
    functions: []const bool,
    globals: []const bool,
};

const PendingTableSwitch = struct {
    operands: []const u32,
    current_block: u32,
    lea_disp_site: usize,
    table_offset: usize = 0,
    stub_offsets: std.ArrayList(u32) = .empty,
};

const BranchPatch = struct {
    site: usize,
    target: u32,
    is_je: bool,
};

pub const CodeGen = struct {
    gpa: Allocator,
    module: *const ir.Module,

    param_count: u32,
    value_offsets: std.AutoHashMapUnmanaged(ir.Value, i32),
    alloca_offsets: std.AutoHashMapUnmanaged(u32, i32),
    current_func_name: []const u8 = "",

    // Per-function block start offsets (byte offsets into obj_text) and
    // branch patch records, used to resolve branch targets and phi nodes.
    block_offsets: std.ArrayList(u32),
    branch_patches: std.ArrayList(BranchPatch),
    table_switches: std.ArrayList(PendingTableSwitch),

    // Object-emission state (only populated when emitting an object file).
    obj_text: std.ArrayList(u8),
    obj_data: std.ArrayList(u8),
    obj_relocs: std.ArrayList(obj_elf.Reloc),
    obj_symbols: std.ArrayList(obj_elf.Symbol),
    selection: ?EmitSelection = null,

    pub fn init(gpa: Allocator, module: *const ir.Module) @This() {
        return .{
            .gpa = gpa,
            .module = module,
            .param_count = 0,
            .value_offsets = .{},
            .alloca_offsets = .{},
            .block_offsets = .empty,
            .branch_patches = .empty,
            .table_switches = .empty,
            .obj_text = .empty,
            .obj_data = .empty,
            .obj_relocs = .empty,
            .obj_symbols = .empty,
        };
    }

    pub fn initSelected(gpa: Allocator, module: *const ir.Module, selection: EmitSelection) @This() {
        var self = init(gpa, module);
        self.selection = selection;
        return self;
    }

    pub fn deinit(self: *@This()) void {
        self.value_offsets.deinit(self.gpa);
        self.alloca_offsets.deinit(self.gpa);
        self.block_offsets.deinit(self.gpa);
        self.branch_patches.deinit(self.gpa);
        self.clearTableSwitches();
        self.table_switches.deinit(self.gpa);
        self.obj_text.deinit(self.gpa);
        self.obj_data.deinit(self.gpa);

        // Symbol names and relocation symbol names are individually
        // gpa-allocated (dupe/allocPrint) — free them before dropping the
        // ArrayList buffers.
        for (self.obj_symbols.items) |sym| {
            self.gpa.free(sym.name);
        }
        self.obj_symbols.deinit(self.gpa);

        for (self.obj_relocs.items) |rel| {
            self.gpa.free(rel.symbol);
        }
        self.obj_relocs.deinit(self.gpa);
    }

    // ========================================================================
    // Object emission: byte-level x86-64 encoder
    // ========================================================================

    /// Emit the whole module into `obj_text`/`obj_data` and populate
    /// `obj_symbols`/`obj_relocs`, producing an `obj_elf.ObjectInput` (the same
    /// input model feeds both the ELF64 and PE/COFF writers).
    pub fn emitObjectModule(self: *@This()) !obj_elf.ObjectInput {
        const data_section: u16 = 2;
        if (self.selection) |selection| {
            if (selection.functions.len != self.module.functions.items.len or
                selection.globals.len != self.module.globals.items.len)
            {
                return error.InvalidEmitSelection;
            }
        }

        // Emit globals first so their addresses are known when referenced.
        if (self.module.globals.items.len > 0) {
            for (self.module.globals.items, 0..) |global, global_idx| {
                const gname = self.module.strings.get(global.name);
                if (self.selection) |selection| {
                    if (!selection.globals[global_idx]) {
                        try self.appendUndefinedSymbol(gname);
                        continue;
                    }
                }
                const data_off = @as(u64, @intCast(self.obj_data.items.len));
                switch (global.kind) {
                    .string => |data| {
                        const bytes = self.module.strings.get(data);
                        try self.obj_data.appendSlice(self.gpa, bytes);
                        try self.obj_data.append(self.gpa, 0);
                        try self.obj_symbols.append(self.gpa, .{
                            .name = try self.gpa.dupe(u8, gname),
                            .section_idx = data_section,
                            .value = data_off,
                            .size = @as(u64, @intCast(bytes.len)) + 1,
                            .binding = .global,
                            .is_func = false,
                        });
                    },
                    .data => |data| {
                        try self.obj_data.appendSlice(self.gpa, data.bytes);
                        for (data.relocations) |relocation| {
                            const target = self.module.globals.items[@backingInt(relocation.global)];
                            const target_name = self.module.strings.get(target.name);
                            try self.relocData(data_off + relocation.offset, target_name, .addr64, 0);
                        }
                        try self.obj_symbols.append(self.gpa, .{
                            .name = try self.gpa.dupe(u8, gname),
                            .section_idx = data_section,
                            .value = data_off,
                            .size = @as(u64, @intCast(data.bytes.len)),
                            .binding = .global,
                            .is_func = false,
                        });
                    },
                    .fn_array => |funcs| {
                        for (funcs, 0..) |func_idx, j| {
                            const fname = self.module.strings.get(self.module.functions.items[func_idx].name);
                            const symbol = try std.fmt.allocPrint(self.gpa, "_{s}", .{fname});
                            defer self.gpa.free(symbol);
                            try self.obj_data.appendSlice(self.gpa, &[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0 });
                            const entry_off = data_off + @as(u64, @intCast(j)) * 8;
                            try self.relocData(entry_off, symbol, .addr64, 0);
                        }
                        try self.obj_symbols.append(self.gpa, .{
                            .name = try self.gpa.dupe(u8, gname),
                            .section_idx = data_section,
                            .value = data_off,
                            .size = @as(u64, @intCast(funcs.len)) * 8,
                            .binding = .global,
                            .is_func = false,
                        });
                    },
                }
            }
        }

        // Emit externs as undefined symbols.
        for (self.module.externs.items) |ext| {
            const ename = self.module.strings.get(ext.name);
            try self.appendUndefinedSymbol(ename);
        }

        // Emit selected function bodies. Other functions become undefined
        // symbols and are supplied by their owning objects at link time.
        for (self.module.functions.items, 0..) |*func, function_idx| {
            if (self.selection) |selection| {
                if (!selection.functions[function_idx]) {
                    const name = self.module.strings.get(func.name);
                    const symbol = try std.fmt.allocPrint(self.gpa, "_{s}", .{name});
                    defer self.gpa.free(symbol);
                    try self.appendUndefinedSymbol(symbol);
                    continue;
                }
            }
            try self.emitFunctionObject(func);
        }

        // Ensure every relocation target has a symbol table entry: defined
        // symbols (functions, globals) are already present, but externally
        // referenced helpers (e.g. wfr_std_alloc) need an undefined entry.
        {
            var seen = std.StringHashMap(void).init(self.gpa);
            defer seen.deinit();
            for (self.obj_symbols.items) |sym| {
                try seen.put(sym.name, {});
            }
            for (self.obj_relocs.items) |rel| {
                if (seen.contains(rel.symbol)) continue;
                try seen.put(rel.symbol, {});
                try self.obj_symbols.append(self.gpa, .{
                    .name = try self.gpa.dupe(u8, rel.symbol),
                    .section_idx = 0,
                    .value = 0,
                    .size = 0,
                    .binding = .global,
                    .is_func = false,
                });
            }
        }

        return obj_elf.ObjectInput{
            .text = self.obj_text.items,
            .data = self.obj_data.items,
            .bss_size = 0,
            .symbols = self.obj_symbols.items,
            .relocs = self.obj_relocs.items,
        };
    }

    fn appendUndefinedSymbol(self: *@This(), name: []const u8) !void {
        try self.obj_symbols.append(self.gpa, .{
            .name = try self.gpa.dupe(u8, name),
            .section_idx = 0,
            .value = 0,
            .size = 0,
            .binding = .global,
            .is_func = false,
        });
    }

    fn emitFunctionObject(self: *@This(), func: *const ir.Function) !void {
        self.value_offsets.clearRetainingCapacity();
        self.alloca_offsets.clearRetainingCapacity();
        self.param_count = func.param_count;
        self.block_offsets.clearRetainingCapacity();
        self.branch_patches.clearRetainingCapacity();
        self.clearTableSwitches();

        const name = self.module.strings.get(func.name);
        self.current_func_name = name;
        const fname = try std.fmt.allocPrint(self.gpa, "_{s}", .{name});

        const func_start = @as(u64, @intCast(self.obj_text.items.len));
        try self.obj_symbols.append(self.gpa, .{
            .name = fname,
            .section_idx = 1, // .text (section 1; section 0 is ELF NULL / SHN_UNDEF)
            .value = func_start,
            .size = 0,
            .binding = .global,
            .is_func = true,
        });

        // Prologue: push rbp; mov rbp, rsp
        try self.o8(0x55);
        try self.o8(0x48);
        try self.o8(0x89);
        try self.o8(0xe5);

        var value_slots: u32 = self.param_count;
        var alloca_data_slots: u32 = 0;
        for (func.instructions.items) |inst| {
            if (inst.producesValue()) value_slots += 1;
            if (inst.opcode == .alloca) alloca_data_slots += allocaSlotCount(func, inst);
        }

        const raw_size: u32 = 32 + (value_slots + alloca_data_slots) * 8;
        // On Windows x64, after `call _main` from the entry stub, RSP ≡ 0 mod 16
        // at entry. After `push rbp`, RSP ≡ 8 mod 16 inside _main. For subsequent
        // CALL instructions, RSP must be ≡ 0 mod 16 before each call, so
        // frame_size must be ≡ 8 mod 16 (8 - frame_size ≡ 0 mod 16).
        const frame_size: u32 = ((raw_size + 7) & ~@as(u32, 15)) + 8;

        var offset: i32 = 0;
        {
            var i: u32 = 0;
            while (i < self.param_count) : (i += 1) {
                offset -= 8;
                try self.value_offsets.put(self.gpa, @fromBackingInt(@intCast(i)), offset);
            }
        }

        // Assign frame offsets to value-producing instructions.
        {
            var i: u32 = 0;
            while (i < @as(u32, @intCast(func.instructions.items.len))) : (i += 1) {
                const inst = func.instructions.items[i];
                const value_idx = self.param_count + i;
                if (inst.opcode == .alloca) {
                    const slots = allocaSlotCount(func, inst);
                    offset -= @as(i32, @intCast(slots * 8));
                    const data_off = offset;
                    offset -= 8;
                    try self.value_offsets.put(self.gpa, @fromBackingInt(@intCast(value_idx)), offset);
                    try self.alloca_offsets.put(self.gpa, i, data_off);
                } else if (inst.producesValue()) {
                    offset -= 8;
                    try self.value_offsets.put(self.gpa, @fromBackingInt(@intCast(value_idx)), offset);
                }
            }
        }

        // Stack-passed parameters (index >= 4 on Win64, >= 6 on SysV).
        {
            const first_stack: u32 = if (self.module.target == .linux_x86_64) 6 else 4;
            const stack_base: u32 = if (self.module.target == .linux_x86_64) 16 else 48;
            var i: u32 = first_stack;
            while (i < self.param_count) : (i += 1) {
                const off = self.value_offsets.get(@fromBackingInt(@intCast(i))) orelse unreachable;
                const disp_raw: u32 = stack_base + (i - first_stack) * 8;
                if (self.module.target == .linux_x86_64) {
                    // mov rax, qword [rbp + disp] ( SysV: stack args at rbp+16... )
                    try self.o8(0x48);
                    try self.o8(0x8b);
                    try self.o8(0x85);
                    try self.emitI32(@bitCast(disp_raw));
                } else {
                    try self.o8(0x48);
                    try self.o8(0x8b);
                    try self.o8(0x84);
                    try self.o8(0x24);
                    try self.emitI32(@bitCast(disp_raw));
                }
                try self.o8(0x48);
                try self.o8(0x89);
                try self.o8(0x85);
                try self.emitI32(off);
            }
        }

        if (frame_size > 0) {
            // sub rsp, imm32
            try self.o8(0x48);
            try self.o8(0x81);
            try self.o8(0xec);
            try self.emitI32(@intCast(frame_size));

            // Windows grows the stack one guard page at a time. Probe from
            // the old stack pointer toward the new one so no access jumps
            // over the guard page in an aggregate-heavy function.
            if (self.module.target != .linux_x86_64 and frame_size >= 4096) {
                var probe_offset: u32 = frame_size;
                while (probe_offset > 4096) {
                    probe_offset -= 4096;
                    // mov byte ptr [rsp + disp32], 0
                    try self.o8(0xc6);
                    try self.o8(0x84);
                    try self.o8(0x24);
                    try self.emitI32(@intCast(probe_offset));
                    try self.o8(0);
                }
                try self.o8(0xc6);
                try self.o8(0x84);
                try self.o8(0x24);
                try self.emitI32(0);
                try self.o8(0);
            }
        }

        if (self.module.target == .linux_x86_64) {
            // SysV: RDI, RSI, RDX, RCX, R8, R9
            const sysv_rex = [_]u8{ 0x48, 0x48, 0x48, 0x48, 0x4c, 0x4c };
            const sysv_modrm = [_]u8{ 0xbf, 0xb6, 0xba, 0xb9, 0x8d, 0x8d }; // mov [rbp+off], rdi/rsi/rdx/rcx/r8/r9? placeholder
            // Actually emit: mov [rbp+off], reg  (store from reg). Use 0x89 with modrm reg encoding:
            // rdi=7 -> modrm 0xbf? mod=10,reg=7,r/m=5 => 0xbf yes. rsi=6 -> 0xb5? mod=10,reg=6 => 0xb5. rdx=2 -> 0x95? mod=10,reg=2 => 0x95. rcx=1 -> 0x8d? mod=10,reg=1 => 0x8d. r8=8 (REX.B) handled via rex 0x4c and reg 0 -> 0x85. r9 -> 0x8d with rex.
            const sysv_store_modrm = [_]u8{ 0xbd, 0xb5, 0x95, 0x8d, 0x85, 0x8d };
            _ = sysv_modrm;
            var i: u32 = 0;
            while (i < self.param_count and i < 6) : (i += 1) {
                const off = self.value_offsets.get(@fromBackingInt(@intCast(i))) orelse unreachable;
                try self.o8(sysv_rex[i]);
                try self.o8(0x89);
                try self.o8(sysv_store_modrm[i]);
                try self.emitI32(off);
            }
        } else {
            const reg_rex = [_]u8{ 0x48, 0x48, 0x4c, 0x4c }; // rcx, rdx, r8, r9
            const reg_modrm = [_]u8{ 0x8d, 0x95, 0x85, 0x8d }; // [rbp+disp32]
            var i: u32 = 0;
            while (i < self.param_count and i < 4) : (i += 1) {
                const off = self.value_offsets.get(@fromBackingInt(@intCast(i))) orelse unreachable;
                try self.o8(reg_rex[i]);
                try self.o8(0x89);
                try self.o8(reg_modrm[i]);
                try self.emitI32(off);
            }
        }

        for (func.blocks.items, 0..) |blk, blk_idx| {
            const _block = blk;
            // Record this block's start offset for branch target resolution.
            try self.block_offsets.append(self.gpa, @intCast(self.obj_text.items.len));

            const start = @backingInt(_block.first_inst);
            var rel: u32 = 0;
            while (rel < _block.inst_count) : (rel += 1) {
                const inst = func.instructions.items[start + rel];
                const is_last = rel == _block.inst_count - 1;
                const value_idx = self.param_count + start + rel;

                if (is_last and inst.isTerminator()) {
                    try self.emitControlFlowObject(func, inst, @intCast(blk_idx));
                } else {
                    try self.emitInstructionObject(func, inst, value_idx);
                }
            }
        }

        // Table entries target these stubs rather than the blocks directly so
        // each edge performs the same phi resolution as an ordinary branch.
        try self.emitTableSwitchStubs(func);

        // Patch recorded branch targets now that all block offsets are known.
        for (self.branch_patches.items) |bp| {
            if (bp.target >= self.block_offsets.items.len) continue;
            const target_off = self.block_offsets.items[bp.target];
            const disp: i32 = @intCast(@as(i64, target_off) - @as(i64, @intCast(bp.site + 4)));
            // Write disp (little-endian i32) at site.
            const bytes = self.obj_text.items;
            const u: u32 = @bitCast(disp);
            bytes[bp.site] = @truncate(u);
            bytes[bp.site + 1] = @truncate(u >> 8);
            bytes[bp.site + 2] = @truncate(u >> 16);
            bytes[bp.site + 3] = @truncate(u >> 24);
        }

        // Epilogue: leave; ret
        try self.o8(0xc9);
        try self.o8(0xc3);

        // Patch function size.
        const func_end = @as(u64, @intCast(self.obj_text.items.len));
        const sym_idx = self.obj_symbols.items.len - 1;
        self.obj_symbols.items[sym_idx].size = func_end - func_start;

        // Keep table bytes outside the function symbol: disassemblers treat
        // the reserved symbols as data ranges rather than x86 instructions.
        try self.emitTableSwitchData();
    }

    fn clearTableSwitches(self: *@This()) void {
        for (self.table_switches.items) |*table| table.stub_offsets.deinit(self.gpa);
        self.table_switches.clearRetainingCapacity();
    }

    fn emitTableSwitchStubs(self: *@This(), func: *const ir.Function) !void {
        for (self.table_switches.items) |*table| {
            for (table.operands[4..]) |target| {
                try table.stub_offsets.append(self.gpa, @intCast(self.obj_text.items.len));
                try self.emitPhiResolutionObject(func, table.current_block, target);
                try self.o8(0xe9);
                const site = self.obj_text.items.len;
                try self.emitI32(0);
                try self.branch_patches.append(self.gpa, .{ .site = site, .target = target, .is_je = false });
            }
        }
    }

    fn emitTableSwitchData(self: *@This()) !void {
        for (self.table_switches.items, 0..) |*table, table_idx| {
            table.table_offset = self.obj_text.items.len;
            const table_name = try std.fmt.allocPrint(self.gpa, "{s}{s}_{d}", .{ table_switch_symbol_prefix, self.current_func_name, table_idx });
            try self.obj_symbols.append(self.gpa, .{
                .name = table_name,
                .section_idx = 1,
                .value = @intCast(table.table_offset),
                .size = @as(u64, @intCast(table.operands[3])) * 4,
                .binding = .global,
                .is_func = false,
            });

            const table_disp: i64 = @as(i64, @intCast(table.table_offset)) - @as(i64, @intCast(table.lea_disp_site + 4));
            if (table_disp < std.math.minInt(i32) or table_disp > std.math.maxInt(i32)) return error.TableSwitchOutOfRange;
            const table_u: u32 = @bitCast(@as(i32, @intCast(table_disp)));
            for (0..4) |i| self.obj_text.items[table.lea_disp_site + i] = @truncate(table_u >> @intCast(i * 8));

            for (table.stub_offsets.items) |stub_offset| {
                const target_disp = @as(i64, @intCast(stub_offset)) - @as(i64, @intCast(table.table_offset));
                if (target_disp < std.math.minInt(i32) or target_disp > std.math.maxInt(i32)) return error.TableSwitchOutOfRange;
                try self.emitI32(@intCast(target_disp));
            }
        }
    }

    fn o8(self: *@This(), v: u8) !void {
        try self.obj_text.append(self.gpa, v);
    }

    fn emitI32(self: *@This(), v: i32) !void {
        const bytes = std.mem.asBytes(&v);
        for (bytes) |b| try self.o8(b);
    }

    fn emitI64(self: *@This(), v: i64) !void {
        const bytes = std.mem.asBytes(&v);
        for (bytes) |b| try self.o8(b);
    }

    /// Record a relocation site in .text at the current end of obj_text.
    fn relocText(self: *@This(), symbol: []const u8, kind: ferro.RelocKind, addend: i64) !void {
        const name = try self.gpa.dupe(u8, symbol);
        try self.obj_relocs.append(self.gpa, .{
            .section_idx = 1, // .text (section 1)
            .offset = @as(u64, @intCast(self.obj_text.items.len)),
            .symbol = name,
            .kind = kind,
            .addend = addend,
        });
    }

    /// Record a relocation site in .data at the given offset.
    fn relocData(self: *@This(), offset: u64, symbol: []const u8, kind: ferro.RelocKind, addend: i64) !void {
        const name = try self.gpa.dupe(u8, symbol);
        try self.obj_relocs.append(self.gpa, .{
            .section_idx = 2, // .data (section 2)
            .offset = offset,
            .symbol = name,
            .kind = kind,
            .addend = addend,
        });
    }

    fn valueOff(self: *@This(), v: u32) !i32 {
        return self.value_offsets.get(@fromBackingInt(@intCast(v))).?;
    }

    fn emitInstructionObject(self: *@This(), func: *const ir.Function, inst: ir.Instruction, value_idx: u32) !void {
        const ops = func.getOperands(inst.operands);

        switch (inst.opcode) {
            .trap => try self.o8(0xcc),
            .table_switch => unreachable,
            .iconst => {
                const bits: u64 = (@as(u64, ops[1]) << 32) | ops[0];
                const r = try self.valueOffsetOf(value_idx);
                // mov rax, imm64
                try self.o8(0x48);
                try self.o8(0xb8);
                try self.emitI64(@bitCast(bits));
                // mov [rbp + r], rax (modrm 0x85 = mod=10, reg=rax, r/m=rbp)
                try self.o8(0x48);
                try self.o8(0x89);
                try self.o8(0x85);
                try self.emitI32(r);
            },
            .fconst => {
                const bits: u64 = (@as(u64, ops[1]) << 32) | ops[0];
                // mov rax, imm64
                try self.o8(0x48);
                try self.o8(0xb8);
                try self.emitI64(@bitCast(bits));
                // movq xmm0, rax — the 64-bit form needs the operand-size
                // and REX.W prefixes; without them 0f 6e is the 32-bit movd,
                // which drops the high half of the float's bit pattern.
                try self.o8(0x66);
                try self.o8(0x48);
                try self.o8(0x0f);
                try self.o8(0x6e);
                try self.o8(0xc0);
                const r = try self.valueOffsetOf(value_idx);
                // movsd [rbp + r], xmm0 (modrm 0x85 = mod=10, reg=xmm0, r/m=rbp)
                try self.o8(0xf2);
                try self.o8(0x0f);
                try self.o8(0x11);
                try self.o8(0x85);
                try self.emitI32(r);
            },
            .add, .sub, .mul, .and_op, .or_op, .xor_op => |op| {
                const r = try self.valueOffsetOf(value_idx);
                const a = try self.valueOff(ops[0]);
                const b = try self.valueOff(ops[1]);
                // mov rax, [rbp + a]
                try self.o8(0x48);
                try self.o8(0x8b);
                try self.o8(0x85);
                try self.emitI32(a);
                const opc: u8 = switch (op) {
                    .add => 0x03, // add rax, [rbp+b]
                    .sub => 0x2b, // sub rax, [rbp+b]
                    .mul => 0xaf, // imul rax, [rbp+b] (0x0F AF /r)
                    .and_op => 0x23, // and rax, [rbp+b]
                    .or_op => 0x0b, // or rax, [rbp+b]
                    .xor_op => 0x33, // xor rax, [rbp+b]
                    else => unreachable,
                };
                const modrm = 0x85; // mod=10, reg=0(rax), r/m=101(rbp)
                if (op == .mul) {
                    try self.o8(0x48);
                    try self.o8(0x0f);
                    try self.o8(opc);
                } else {
                    try self.o8(0x48);
                    try self.o8(opc);
                }
                try self.o8(modrm);
                try self.emitI32(b);
                // mov [rbp + r], rax
                try self.o8(0x48);
                try self.o8(0x89);
                try self.o8(0x85);
                try self.emitI32(r);
            },
            .sdiv, .udiv, .srem, .urem => |op| {
                const r = try self.valueOffsetOf(value_idx);
                const a = try self.valueOff(ops[0]);
                const b = try self.valueOff(ops[1]);
                const is_signed = op == .sdiv or op == .srem;
                const is_rem = op == .srem or op == .urem;
                // mov rax, [rbp + a]
                try self.o8(0x48);
                try self.o8(0x8b);
                try self.o8(0x85);
                try self.emitI32(a);
                if (is_signed) {
                    try self.o8(0x48);
                    try self.o8(0x99); // cqo
                } else {
                    try self.o8(0x31);
                    try self.o8(0xd2); // xor edx, edx
                }
                // div/idiv qword [rbp + b]
                try self.o8(0x48);
                try self.o8(0xf7);
                if (is_signed) {
                    try self.o8(0xbd);
                } else {
                    try self.o8(0xb5);
                }
                try self.emitI32(b);
                // mov [rbp + r], rax/rdx
                try self.o8(0x48);
                try self.o8(0x89);
                if (is_rem) {
                    try self.o8(0x95);
                } else {
                    try self.o8(0x85);
                }
                try self.emitI32(r);
            },
            .shl, .shr => |op| {
                const r = try self.valueOffsetOf(value_idx);
                const a = try self.valueOff(ops[0]);
                const b = try self.valueOff(ops[1]);
                // mov rax, [rbp + a]
                try self.o8(0x48);
                try self.o8(0x8b);
                try self.o8(0x85);
                try self.emitI32(a);
                // mov cl, byte [rbp + b]
                try self.o8(0x8a);
                try self.o8(0x4d);
                try self.emitI32(b);
                const mnemonic: u8 = if (op == .shl) 0xe3 else if (self.isSignedType(inst.type_idx)) 0xef else 0xc1; // shl/sar/shr rax, cl
                try self.o8(0x48);
                try self.o8(0x0f);
                try self.o8(mnemonic);
                // mov [rbp + r], rax
                try self.o8(0x48);
                try self.o8(0x89);
                try self.o8(0x85);
                try self.emitI32(r);
            },
            .fadd, .fsub, .fmul, .fdiv => |op| {
                const r = try self.valueOffsetOf(value_idx);
                const a = try self.valueOff(ops[0]);
                const b = try self.valueOff(ops[1]);
                const float = switch (self.module.getIrType(inst.type_idx)) {
                    .float => |f| f,
                    else => unreachable,
                };
                const mv: u8 = if (float == .f64) 0xf2 else 0xf3; // movsd/movss prefix
                const mn: u8 = switch (op) {
                    .fadd => 0x58, // addsd/addss xmm0, xmm1
                    .fsub => 0x5c, // subsd/subss
                    .fmul => 0x59, // mulsd/mulss
                    .fdiv => 0x5e, // divsd/divss
                    else => unreachable,
                };
                // {mv} xmm0, [rbp + a] (modrm 0x85 = mod=10, reg=xmm0, r/m=rbp)
                try self.o8(mv);
                try self.o8(0x0f);
                try self.o8(0x10);
                try self.o8(0x85);
                try self.emitI32(a);
                // {mv} xmm1, [rbp + b] (modrm 0x8d = mod=10, reg=xmm1, r/m=rbp)
                try self.o8(mv);
                try self.o8(0x0f);
                try self.o8(0x10);
                try self.o8(0x8d);
                try self.emitI32(b);
                // {mn} xmm0, xmm1 (modrm 0xc1 = mod=11, reg=xmm0, r/m=xmm1;
                // 0xc0 would name xmm0 twice and double the left operand)
                try self.o8(mv);
                try self.o8(0x0f);
                try self.o8(mn);
                try self.o8(0xc1);
                // {mv} [rbp + r], xmm0 (modrm 0x85)
                try self.o8(mv);
                try self.o8(0x0f);
                try self.o8(0x11);
                try self.o8(0x85);
                try self.emitI32(r);
            },
            .icmp_eq, .icmp_ne, .icmp_slt, .icmp_sle, .icmp_sgt, .icmp_sge, .icmp_ult, .icmp_ule, .icmp_ugt, .icmp_uge => |cond| {
                const r = try self.valueOffsetOf(value_idx);
                const a = try self.valueOff(ops[0]);
                const b = try self.valueOff(ops[1]);
                const sc: u8 = switch (cond) {
                    .icmp_eq => 0x94,
                    .icmp_ne => 0x95,
                    .icmp_slt => 0x9c,
                    .icmp_sle => 0x9e,
                    .icmp_sgt => 0x9f,
                    .icmp_sge => 0x9d,
                    .icmp_ult => 0x92,
                    .icmp_ule => 0x96,
                    .icmp_ugt => 0x97,
                    .icmp_uge => 0x93,
                    else => unreachable,
                };
                // mov rax, [rbp + a]
                try self.o8(0x48);
                try self.o8(0x8b);
                try self.o8(0x85);
                try self.emitI32(a);
                // cmp rax, [rbp + b]
                try self.o8(0x48);
                try self.o8(0x3b);
                try self.o8(0x85);
                try self.emitI32(b);
                // {sc} al
                try self.o8(0x0f);
                try self.o8(sc);
                try self.o8(0xc0);
                // movzx eax, al
                try self.o8(0x0f);
                try self.o8(0xb6);
                try self.o8(0xc0);
                // mov [rbp + r], rax
                try self.o8(0x48);
                try self.o8(0x89);
                try self.o8(0x85);
                try self.emitI32(r);
            },
            .fcmp_oeq, .fcmp_one, .fcmp_olt, .fcmp_ole, .fcmp_ogt, .fcmp_oge => |cond| {
                const r = try self.valueOffsetOf(value_idx);
                const a = try self.valueOff(ops[0]);
                const b = try self.valueOff(ops[1]);
                const float = switch (self.module.getIrType(inst.type_idx)) {
                    .float => |f| f,
                    else => unreachable,
                };
                const mv: u8 = if (float == .f64) 0xf2 else 0xf3; // movsd/movss prefix
                const sc: u8 = switch (cond) {
                    .fcmp_oeq => 0x94, // sete
                    .fcmp_one => 0x95, // setne
                    .fcmp_olt => 0x92, // setb
                    .fcmp_ole => 0x96, // setbe
                    .fcmp_ogt => 0x97, // seta
                    .fcmp_oge => 0x93, // setae
                    else => unreachable,
                };
                // {mv} xmm0, [rbp + a] (modrm 0x85 = mod=10, reg=xmm0, r/m=rbp)
                try self.o8(mv);
                try self.o8(0x0f);
                try self.o8(0x10);
                try self.o8(0x85);
                try self.emitI32(a);
                // ucomisd/ucomiss xmm0, [rbp + b]: the ordered comparison.
                if (float == .f64) {
                    try self.o8(0x66);
                    try self.o8(0x0f);
                    try self.o8(0x2e);
                } else {
                    try self.o8(0x0f);
                    try self.o8(0x2f);
                }
                try self.o8(0x85);
                try self.emitI32(b);
                // {sc} al: the comparison flag.
                try self.o8(0x0f);
                try self.o8(sc);
                try self.o8(0xc0);
                // setnp dl: PF clear only when the operands were ordered, so
                // an unordered pair (NaN) compares false for every operator.
                try self.o8(0x0f);
                try self.o8(0x9b);
                try self.o8(0xc2);
                // and al, dl
                try self.o8(0x22);
                try self.o8(0xc2);
                // movzx eax, al
                try self.o8(0x0f);
                try self.o8(0xb6);
                try self.o8(0xc0);
                // mov [rbp + r], rax
                try self.o8(0x48);
                try self.o8(0x89);
                try self.o8(0x85);
                try self.emitI32(r);
            },
            .alloca => {
                const r = try self.valueOffsetOf(value_idx);
                const data_off = try self.allocaOffset(self.instIdx(value_idx));
                // lea rax, [rbp + data_off]
                try self.o8(0x48);
                try self.o8(0x8d);
                try self.o8(0x85);
                try self.emitI32(data_off);
                // mov [rbp + r], rax
                try self.o8(0x48);
                try self.o8(0x89);
                try self.o8(0x85);
                try self.emitI32(r);
            },
            .load => {
                const r = try self.valueOffsetOf(value_idx);
                const ptr = try self.valueOff(ops[0]);
                // mov rax, [rbp + ptr]
                try self.o8(0x48);
                try self.o8(0x8b);
                try self.o8(0x85);
                try self.emitI32(ptr);
                // Load the pointee at its actual integer width; other types
                // retain the slot-sized representation.
                try self.emitLoadMemory(inst.type_idx);
                // mov [rbp + r], rax
                try self.o8(0x48);
                try self.o8(0x89);
                try self.o8(0x85);
                try self.emitI32(r);
            },
            .store => {
                const ptr = try self.valueOff(ops[0]);
                const val = try self.valueOff(ops[1]);
                // mov rax, [rbp + ptr]
                try self.o8(0x48);
                try self.o8(0x8b);
                try self.o8(0x85);
                try self.emitI32(ptr);
                // mov rdx, [rbp + val]
                try self.o8(0x48);
                try self.o8(0x8b);
                try self.o8(0x95);
                try self.emitI32(val);
                // Store the value at the width carried by the instruction.
                try self.emitStoreMemory(inst.type_idx);
            },
            .ptr_add => {
                const r = try self.valueOffsetOf(value_idx);
                const a = try self.valueOff(ops[0]);
                const b = try self.valueOff(ops[1]);
                // mov rax, [rbp + a]
                try self.o8(0x48);
                try self.o8(0x8b);
                try self.o8(0x85);
                try self.emitI32(a);
                // add rax, [rbp + b]
                try self.o8(0x48);
                try self.o8(0x03);
                try self.o8(0x85);
                try self.emitI32(b);
                // mov [rbp + r], rax
                try self.o8(0x48);
                try self.o8(0x89);
                try self.o8(0x85);
                try self.emitI32(r);
                // DEBUG int3 after ptr_add

            },
            .malloc => {
                const r = try self.valueOffsetOf(value_idx);
                // Route heap allocation through wfr_std_alloc(size) — the runtime
                // handles OS details per target (HeapAlloc on Windows, anonymous
                // mappings on Linux). Standard 1-argument call preamble.
                var call_ops = [_]u32{ 0, ops[0] };
                const extra_stack = try self.emitCallSetupObject(&call_ops, 1);
                // call wfr_std_alloc (relocation)
                try self.o8(0xe8);
                try self.relocText("wfr_std_alloc", .pc32, -4);
                try self.emitI32(0); // placeholder
                if (extra_stack > 0) {
                    try self.o8(0x48);
                    try self.o8(0x81);
                    try self.o8(0xc4);
                    try self.emitI32(@intCast(extra_stack));
                }
                // mov [rbp + r], rax
                try self.o8(0x48);
                try self.o8(0x89);
                try self.o8(0x85);
                try self.emitI32(r);
            },
            .global_addr => {
                const r = try self.valueOffsetOf(value_idx);
                const global = self.module.globals.items[ops[0]];
                const gname = self.module.strings.get(global.name);
                // lea rax, [rel __g{d}] (relocation)
                try self.o8(0x48);
                try self.o8(0x8d);
                try self.o8(0x05);
                try self.relocText(gname, .pc32, -4);
                try self.emitI32(0); // placeholder
                // mov [rbp + r], rax
                try self.o8(0x48);
                try self.o8(0x89);
                try self.o8(0x85);
                try self.emitI32(r);
            },
            .func_addr => {
                const r = try self.valueOffsetOf(value_idx);
                const target_func = &self.module.functions.items[ops[0]];
                const target_name = self.module.strings.get(target_func.name);
                const fname = try std.fmt.allocPrint(self.gpa, "_{s}", .{target_name});
                defer self.gpa.free(fname);
                // lea rax, [rel _{name}] (relocation)
                try self.o8(0x48);
                try self.o8(0x8d);
                try self.o8(0x05);
                try self.relocText(fname, .pc32, -4);
                try self.emitI32(0); // placeholder
                // mov [rbp + r], rax
                try self.o8(0x48);
                try self.o8(0x89);
                try self.o8(0x85);
                try self.emitI32(r);
            },
            .call => {
                const target_func = &self.module.functions.items[ops[0]];
                const target_name = self.module.strings.get(target_func.name);
                const fname = try std.fmt.allocPrint(self.gpa, "_{s}", .{target_name});
                defer self.gpa.free(fname);
                const arg_count: u32 = @intCast(ops.len - 1);
                const extra_stack = try self.emitCallSetupObject(ops, arg_count);
                // call _{name} (relocation)
                try self.o8(0xe8);
                try self.relocText(fname, .pc32, -4);
                try self.emitI32(0); // placeholder
                if (extra_stack > 0) {
                    try self.o8(0x48);
                    try self.o8(0x81);
                    try self.o8(0xc4);
                    try self.emitI32(@intCast(extra_stack));
                }
                if (inst.producesValue()) {
                    const r = try self.valueOffsetOf(value_idx);
                    try self.o8(0x48);
                    try self.o8(0x89);
                    try self.o8(0x85);
                    try self.emitI32(r);
                }
            },
            .call_ptr => {
                const callee_off = try self.valueOff(ops[0]);
                const visible_arg_count: u32 = if (ops.len > 1) @intCast(ops.len - 1) else 0;
                const total_arg_count: u32 = visible_arg_count + 1;

                if (self.module.target == .linux_x86_64) {
                    // SysV path.
                    const reg_rex = [_]u8{ 0x48, 0x48, 0x48, 0x48, 0x4c, 0x4c };
                    const reg_modrm_store = [_]u8{ 0xbd, 0xb5, 0x95, 0x8d, 0x85, 0x8d }; // mov reg, [rbp+disp]
                    const num_stack_args_total: u32 = if (total_arg_count > 6) total_arg_count - 6 else 0;
                    var extra_stack: u32 = 0;
                    if (num_stack_args_total > 0) {
                        extra_stack = num_stack_args_total * 8;
                        if (extra_stack % 16 != 0) extra_stack += 8;
                    }
                    if (extra_stack > 0) {
                        try self.o8(0x48);
                        try self.o8(0x81);
                        try self.o8(0xec);
                        try self.emitI32(@intCast(extra_stack));
                    }
                    // mov r10, [rbp + callee_off]
                    try self.o8(0x4c);
                    try self.o8(0x8b);
                    try self.o8(0x95);
                    try self.emitI32(callee_off);
                    // Stack args first
                    {
                        var i: u32 = 0;
                        while (i < visible_arg_count) : (i += 1) {
                            const arg_slot = i + 1;
                            if (arg_slot >= 6) {
                                const stack_pos: i32 = @intCast((arg_slot - 6) * 8);
                                const arg_off = try self.valueOff(ops[1 + i]);
                                try self.o8(0x48);
                                try self.o8(0x8b);
                                try self.o8(0x85);
                                try self.emitI32(arg_off);
                                try self.o8(0x48);
                                try self.o8(0x89);
                                try self.o8(0x84);
                                try self.o8(0x24);
                                try self.emitI32(stack_pos);
                            }
                        }
                    }
                    // Hidden env as argument 0: mov rdi, qword [r10+8]
                    try self.o8(0x49);
                    try self.o8(0x8b);
                    try self.o8(0x7a);
                    try self.o8(0x08);

                    // Visible args in register slots 1..5
                    {
                        var i: u32 = 0;
                        while (i < visible_arg_count) : (i += 1) {
                            const arg_slot = i + 1;
                            if (arg_slot < 6 and arg_slot >= 1) {
                                const arg_off = try self.valueOff(ops[1 + i]);
                                const reg_idx = arg_slot; // 1..5
                                try self.o8(reg_rex[reg_idx]);
                                try self.o8(0x8b);
                                try self.o8(reg_modrm_store[reg_idx]);
                                try self.emitI32(arg_off);
                            }
                        }
                    }
                    // Callee address last, then call
                    try self.o8(0x49);
                    try self.o8(0x8b);
                    try self.o8(0x42); // mov rax, qword [r10+0]
                    try self.o8(0x00);
                    try self.o8(0xff);
                    try self.o8(0xd0); // call rax
                    if (extra_stack > 0) {
                        try self.o8(0x48);
                        try self.o8(0x81);
                        try self.o8(0xc4);
                        try self.emitI32(@intCast(extra_stack));
                    }
                    if (inst.producesValue()) {
                        const r = try self.valueOffsetOf(value_idx);
                        try self.o8(0x48);
                        try self.o8(0x89);
                        try self.o8(0x85);
                        try self.emitI32(r);
                    }
                } else {
                    // Win64 path (original).
                    const reg_rex = [_]u8{ 0x48, 0x48, 0x4c, 0x4c };
                    const reg_modrm = [_]u8{ 0x8d, 0x95, 0x85, 0x8d };
                    const num_stack_args_total: u32 = if (total_arg_count > 4) total_arg_count - 4 else 0;
                    var extra_stack: u32 = 32;
                    if (num_stack_args_total > 0) {
                        extra_stack += num_stack_args_total * 8;
                        if (extra_stack % 16 != 0) extra_stack += 8;
                    }
                    if (extra_stack > 0) {
                        try self.o8(0x48);
                        try self.o8(0x81);
                        try self.o8(0xec);
                        try self.emitI32(@intCast(extra_stack));
                    }
                    // mov r10, [rbp + callee_off]
                    try self.o8(0x4c);
                    try self.o8(0x8b);
                    try self.o8(0x95);
                    try self.emitI32(callee_off);
                    // Stack args first
                    {
                        var i: u32 = 0;
                        while (i < visible_arg_count) : (i += 1) {
                            const arg_slot = i + 1;
                            if (arg_slot >= 4) {
                                const stack_pos: i32 = 32 + @as(i32, @intCast(arg_slot - 4)) * 8;
                                const arg_off = try self.valueOff(ops[1 + i]);
                                try self.o8(0x48);
                                try self.o8(0x8b);
                                try self.o8(0x85);
                                try self.emitI32(arg_off);
                                try self.o8(0x48);
                                try self.o8(0x89);
                                try self.o8(0x84);
                                try self.o8(0x24);
                                try self.emitI32(stack_pos);
                            }
                        }
                    }
                    // Hidden env as argument 0: mov rcx, qword [r10+8]
                    try self.o8(0x49);
                    try self.o8(0x8b);
                    try self.o8(0x4a);
                    try self.o8(0x08);
                    // Visible args in register slots
                    {
                        var i: u32 = 0;
                        while (i < visible_arg_count) : (i += 1) {
                            const arg_slot = i + 1;
                            if (arg_slot < 4) {
                                const arg_off = try self.valueOff(ops[1 + i]);
                                const reg_idx = arg_slot; // 1..3
                                try self.o8(reg_rex[reg_idx]);
                                try self.o8(0x8b);
                                try self.o8(reg_modrm[reg_idx]);
                                try self.emitI32(arg_off);
                            }
                        }
                    }
                    // Callee address last, then call
                    try self.o8(0x49);
                    try self.o8(0x8b);
                    try self.o8(0x42); // mov rax, qword [r10+0]
                    try self.o8(0x00);
                    try self.o8(0xff);
                    try self.o8(0xd0); // call rax
                    if (extra_stack > 0) {
                        try self.o8(0x48);
                        try self.o8(0x81);
                        try self.o8(0xc4);
                        try self.emitI32(@intCast(extra_stack));
                    }
                    if (inst.producesValue()) {
                        const r = try self.valueOffsetOf(value_idx);
                        try self.o8(0x48);
                        try self.o8(0x89);
                        try self.o8(0x85);
                        try self.emitI32(r);
                    }
                }
            },
            .extern_call => {
                const ext_name = self.module.strings.get(self.module.externs.items[ops[0]].name);
                const arg_count: u32 = @intCast(ops.len - 1);
                const extra_stack = try self.emitCallSetupObject(ops, arg_count);
                // call {ext_name} (relocation)
                try self.o8(0xe8);
                try self.relocText(ext_name, .pc32, -4);
                try self.emitI32(0); // placeholder
                if (extra_stack > 0) {
                    try self.o8(0x48);
                    try self.o8(0x81);
                    try self.o8(0xc4);
                    try self.emitI32(@intCast(extra_stack));
                }
                if (inst.producesValue()) {
                    const r = try self.valueOffsetOf(value_idx);
                    try self.storeExternResult(inst.type_idx, r);
                }
            },
            .phi => {
                try self.o8(0x90); // nop placeholder
            },
            .sext, .zext, .trunc, .fptosi, .sitofp, .fptrunc, .fpext, .inttoptr, .ptrtoint, .bitcast => |op| {
                const r = try self.valueOffsetOf(value_idx);
                const a = try self.valueOff(ops[0]);
                try self.emitConversionObject(func, op, ops[0], inst.type_idx, a, r);
            },
            else => return error.UnsupportedOpcode,
        }
    }

    /// The type recorded for the instruction defining `value`, or null when
    /// unknown (parameters carry no type in the IR; out-of-range values are
    /// treated the same way).
    fn sourceTypeOf(self: *@This(), func: *const ir.Function, value: u32) ?ir.TypeIdx {
        if (value < self.param_count) return null;
        const inst_idx = value - self.param_count;
        if (inst_idx >= func.instructions.items.len) return null;
        return func.instructions.items[inst_idx].type_idx;
    }

    fn loadRaxFromFrame(self: *@This(), off: i32) !void {
        // mov rax, [rbp + off]
        try self.o8(0x48);
        try self.o8(0x8b);
        try self.o8(0x85);
        try self.emitI32(off);
    }

    fn storeRaxToFrame(self: *@This(), off: i32) !void {
        // mov [rbp + off], rax
        try self.o8(0x48);
        try self.o8(0x89);
        try self.o8(0x85);
        try self.emitI32(off);
    }

    /// Load `[rax]` into rax using the pointee's integer width and signedness.
    /// Narrow integers live extended in SSA slots, while their memory form is
    /// packed. Non-integer values keep the original eight-byte slot access.
    fn emitLoadMemory(self: *@This(), type_idx: ir.TypeIdx) !void {
        switch (self.module.getIrType(type_idx)) {
            .int => |it| switch (it.bits) {
                8 => {
                    if (it.signed) {
                        // movsx rax, byte ptr [rax]
                        try self.o8(0x48);
                        try self.o8(0x0f);
                        try self.o8(0xbe);
                    } else {
                        // movzx eax, byte ptr [rax]
                        try self.o8(0x0f);
                        try self.o8(0xb6);
                    }
                    try self.o8(0x00);
                },
                16 => {
                    if (it.signed) {
                        // movsx rax, word ptr [rax]
                        try self.o8(0x48);
                        try self.o8(0x0f);
                        try self.o8(0xbf);
                    } else {
                        // movzx eax, word ptr [rax]
                        try self.o8(0x0f);
                        try self.o8(0xb7);
                    }
                    try self.o8(0x00);
                },
                32 => {
                    if (it.signed) {
                        // movsxd rax, dword ptr [rax]
                        try self.o8(0x48);
                        try self.o8(0x63);
                    } else {
                        // mov eax, dword ptr [rax]
                        try self.o8(0x8b);
                    }
                    try self.o8(0x00);
                },
                64 => {
                    // mov rax, qword ptr [rax]
                    try self.o8(0x48);
                    try self.o8(0x8b);
                    try self.o8(0x00);
                },
                else => return error.UnsupportedIntWidth,
            },
            else => {
                // mov rax, [rax]
                try self.o8(0x48);
                try self.o8(0x8b);
                try self.o8(0x00);
            },
        }
    }

    /// Store rdx to `[rax]` at the instruction's integer width. Non-integer
    /// values retain the eight-byte slot representation.
    fn emitStoreMemory(self: *@This(), type_idx: ir.TypeIdx) !void {
        switch (self.module.getIrType(type_idx)) {
            .int => |it| switch (it.bits) {
                8 => {
                    // mov byte ptr [rax], dl
                    try self.o8(0x88);
                    try self.o8(0x10);
                },
                16 => {
                    // mov word ptr [rax], dx
                    try self.o8(0x66);
                    try self.o8(0x89);
                    try self.o8(0x10);
                },
                32 => {
                    // mov dword ptr [rax], edx
                    try self.o8(0x89);
                    try self.o8(0x10);
                },
                64 => {
                    // mov qword ptr [rax], rdx
                    try self.o8(0x48);
                    try self.o8(0x89);
                    try self.o8(0x10);
                },
                else => return error.UnsupportedIntWidth,
            },
            else => {
                // mov [rax], rdx
                try self.o8(0x48);
                try self.o8(0x89);
                try self.o8(0x10);
            },
        }
    }

    /// Store a C return value in the 64-bit slot representation used by the
    /// IR. Narrow integer returns arrive in AL/AX/EAX, so extend them according
    /// to their signedness before any later 64-bit slot operation reads them.
    fn storeExternResult(self: *@This(), type_idx: ir.TypeIdx, off: i32) !void {
        switch (self.module.getIrType(type_idx)) {
            .float => try self.storeXmm0ToFrame(try self.floatPrefix(type_idx), off),
            .int => |it| {
                if (it.bits < 64) {
                    if (it.signed) {
                        switch (it.bits) {
                            8 => {
                                // movsx rax, al
                                try self.o8(0x48);
                                try self.o8(0x0f);
                                try self.o8(0xbe);
                                try self.o8(0xc0);
                            },
                            16 => {
                                // movsx rax, ax
                                try self.o8(0x48);
                                try self.o8(0x0f);
                                try self.o8(0xbf);
                                try self.o8(0xc0);
                            },
                            32 => {
                                // movsxd rax, eax
                                try self.o8(0x48);
                                try self.o8(0x63);
                                try self.o8(0xc0);
                            },
                            else => return error.UnsupportedIntWidth,
                        }
                    } else {
                        switch (it.bits) {
                            8 => {
                                // movzx rax, al
                                try self.o8(0x48);
                                try self.o8(0x0f);
                                try self.o8(0xb6);
                                try self.o8(0xc0);
                            },
                            16 => {
                                // movzx rax, ax
                                try self.o8(0x48);
                                try self.o8(0x0f);
                                try self.o8(0xb7);
                                try self.o8(0xc0);
                            },
                            32 => {
                                // mov eax, eax (zeroes the upper half)
                                try self.o8(0x89);
                                try self.o8(0xc0);
                            },
                            else => return error.UnsupportedIntWidth,
                        }
                    }
                }
                try self.storeRaxToFrame(off);
            },
            .bool_type => {
                // A C _Bool result is in AL; discard unspecified upper bits.
                try self.o8(0x48);
                try self.o8(0x0f);
                try self.o8(0xb6);
                try self.o8(0xc0);
                try self.storeRaxToFrame(off);
            },
            else => try self.storeRaxToFrame(off),
        }
    }

    fn loadXmm0FromFrame(self: *@This(), prefix: u8, off: i32) !void {
        // movsd/movss xmm0, [rbp + off]
        try self.o8(prefix);
        try self.o8(0x0f);
        try self.o8(0x10);
        try self.o8(0x85);
        try self.emitI32(off);
    }

    fn storeXmm0ToFrame(self: *@This(), prefix: u8, off: i32) !void {
        // movsd/movss [rbp + off], xmm0
        try self.o8(prefix);
        try self.o8(0x0f);
        try self.o8(0x11);
        try self.o8(0x85);
        try self.emitI32(off);
    }

    /// SSE prefix for a scalar float type: f64 = F2 (repne), f32 = F3 (rep).
    fn floatPrefix(self: *@This(), type_idx: ir.TypeIdx) !u8 {
        return switch (self.module.getIrType(type_idx)) {
            .float => |f| switch (f) {
                .f64 => @as(u8, 0xf2),
                .f32 => @as(u8, 0xf3),
                else => error.UnsupportedFloatType,
            },
            else => error.UnsupportedFloatType,
        };
    }

    /// SSE prefix for a conversion's *source* operand. Slot loads are typed
    /// by their 8-byte slot (i64) even when they carry a float's bit pattern,
    /// so any non-float source falls back to the canonical f64 form — the
    /// same fallback `sourceIntBits` makes for integer widths.
    fn sourceFloatPrefix(self: *@This(), src_type: ?ir.TypeIdx) !u8 {
        const t = src_type orelse return 0xf2;
        return switch (self.module.getIrType(t)) {
            .float => |f| switch (f) {
                .f64 => @as(u8, 0xf2),
                .f32 => @as(u8, 0xf3),
                else => error.UnsupportedFloatType,
            },
            else => 0xf2,
        };
    }

    /// Source width in bits for an integer conversion operand; unknown types
    /// (parameters) are treated as full 64-bit values, matching the slot
    /// model (narrow ints live extended to 64 bits per their signedness).
    fn sourceIntBits(self: *@This(), src_type: ?ir.TypeIdx) u16 {
        const t = src_type orelse return 64;
        return switch (self.module.getIrType(t)) {
            .int => |it| it.bits,
            else => 64,
        };
    }

    /// Emit a conversion instruction: load the source into rax or xmm0,
    /// apply the conversion, and store to the result slot. Mirrors the
    /// simulator's semantics: extensions take the low source bits and
    /// re-extend, truncations re-extend in the destination's signedness, and
    /// the slot-level reinterpretations (`inttoptr`, `ptrtoint`, `bitcast`)
    /// copy the raw 64 bits.
    fn emitConversionObject(
        self: *@This(),
        func: *const ir.Function,
        op: ir.Opcode,
        src_value: u32,
        dst_type_idx: ir.TypeIdx,
        src_off: i32,
        res_off: i32,
    ) !void {
        switch (op) {
            .sext, .zext => {
                try self.loadRaxFromFrame(src_off);
                const src_bits = self.sourceIntBits(self.sourceTypeOf(func, src_value));
                if (op == .sext) {
                    switch (src_bits) {
                        8 => {
                            // movsx rax, al
                            try self.o8(0x48);
                            try self.o8(0x0f);
                            try self.o8(0xbe);
                            try self.o8(0xc0);
                        },
                        16 => {
                            // movsx rax, ax
                            try self.o8(0x48);
                            try self.o8(0x0f);
                            try self.o8(0xbf);
                            try self.o8(0xc0);
                        },
                        32 => {
                            // movsxd rax, eax
                            try self.o8(0x48);
                            try self.o8(0x63);
                            try self.o8(0xc0);
                        },
                        else => {
                            // mov rax, rax (already sign-extended in the slot)
                            try self.o8(0x48);
                            try self.o8(0x89);
                            try self.o8(0xc0);
                        },
                    }
                } else {
                    switch (src_bits) {
                        8 => {
                            // movzx rax, al
                            try self.o8(0x48);
                            try self.o8(0x0f);
                            try self.o8(0xb6);
                            try self.o8(0xc0);
                        },
                        16 => {
                            // movzx rax, ax
                            try self.o8(0x48);
                            try self.o8(0x0f);
                            try self.o8(0xb7);
                            try self.o8(0xc0);
                        },
                        32 => {
                            // mov eax, eax (zeroes the upper half)
                            try self.o8(0x89);
                            try self.o8(0xc0);
                        },
                        else => {}, // 64-bit: already zero-extended in the slot
                    }
                }
                try self.storeRaxToFrame(res_off);
            },
            .trunc => {
                try self.loadRaxFromFrame(src_off);
                switch (self.module.getIrType(dst_type_idx)) {
                    .int => |dst| {
                        if (dst.bits < 64) {
                            if (dst.signed) {
                                // movsx rax, r/m8/16 or movsxd rax, eax:
                                // take the low bits and sign-extend.
                                switch (dst.bits) {
                                    8 => {
                                        try self.o8(0x48);
                                        try self.o8(0x0f);
                                        try self.o8(0xbe);
                                        try self.o8(0xc0);
                                    },
                                    16 => {
                                        try self.o8(0x48);
                                        try self.o8(0x0f);
                                        try self.o8(0xbf);
                                        try self.o8(0xc0);
                                    },
                                    32 => {
                                        try self.o8(0x48);
                                        try self.o8(0x63);
                                        try self.o8(0xc0);
                                    },
                                    else => return error.UnsupportedIntWidth,
                                }
                            } else {
                                // movzx rax, r/m8/16 or mov eax, eax:
                                // take the low bits and zero-extend.
                                switch (dst.bits) {
                                    8 => {
                                        try self.o8(0x48);
                                        try self.o8(0x0f);
                                        try self.o8(0xb6);
                                        try self.o8(0xc0);
                                    },
                                    16 => {
                                        try self.o8(0x48);
                                        try self.o8(0x0f);
                                        try self.o8(0xb7);
                                        try self.o8(0xc0);
                                    },
                                    32 => {
                                        try self.o8(0x89);
                                        try self.o8(0xc0);
                                    },
                                    else => return error.UnsupportedIntWidth,
                                }
                            }
                        }
                        // 64-bit destination: the slot already holds the value.
                    },
                    else => return error.UnsupportedConversion,
                }
                try self.storeRaxToFrame(res_off);
            },
            .fptosi => {
                const src_type = self.sourceTypeOf(func, src_value);
                const prefix = try self.sourceFloatPrefix(src_type);
                try self.loadXmm0FromFrame(prefix, src_off);
                // cvttsd2si/cvttss2si rax, xmm0 (truncate toward zero)
                try self.o8(prefix);
                try self.o8(0x48);
                try self.o8(0x0f);
                try self.o8(0x2c);
                try self.o8(0xc0);
                try self.storeRaxToFrame(res_off);
            },
            .sitofp => {
                const prefix = try self.floatPrefix(dst_type_idx);
                // cvtsi2sd/cvtsi2ss xmm0, qword [rbp + src]
                try self.o8(prefix);
                try self.o8(0x48);
                try self.o8(0x0f);
                try self.o8(0x2a);
                try self.o8(0x85);
                try self.emitI32(src_off);
                try self.storeXmm0ToFrame(prefix, res_off);
            },
            .fptrunc, .fpext => {
                const src_type = self.sourceTypeOf(func, src_value);
                const src_prefix = try self.sourceFloatPrefix(src_type);
                const dst_prefix = try self.floatPrefix(dst_type_idx);
                const src_bits: u16 = if (src_type) |t| switch (self.module.getIrType(t)) {
                    .float => |ft| @backingInt(ft),
                    else => 64,
                } else 64;
                const dst_bits: u16 = switch (self.module.getIrType(dst_type_idx)) {
                    .float => |ft| @backingInt(ft),
                    else => 64,
                };
                try self.loadXmm0FromFrame(src_prefix, src_off);
                if (src_bits != dst_bits) {
                    // cvtsd2ss (f64 -> f32) / cvtss2sd (f32 -> f64): the
                    // prefix follows the source type. Equal widths are a
                    // slot-level no-op (rounding already matches).
                    try self.o8(src_prefix);
                    try self.o8(0x0f);
                    try self.o8(0x5a);
                    try self.o8(0xc0);
                }
                try self.storeXmm0ToFrame(dst_prefix, res_off);
            },
            // Slot-level reinterpretations: copy the raw 64 bits.
            .inttoptr, .ptrtoint, .bitcast => {
                try self.loadRaxFromFrame(src_off);
                try self.storeRaxToFrame(res_off);
            },
            else => return error.UnsupportedOpcode,
        }
    }

    fn valueOffsetOf(self: *@This(), value_idx: u32) !i32 {
        return self.value_offsets.get(@fromBackingInt(@intCast(value_idx))).?;
    }

    fn isSignedType(self: *@This(), type_idx: ir.TypeIdx) bool {
        return switch (self.module.getIrType(type_idx)) {
            .int => |it| it.signed,
            else => false,
        };
    }

    /// Convert a value_idx back to the instruction index within its function.
    fn instIdx(self: *@This(), value_idx: u32) u32 {
        return value_idx - self.param_count;
    }

    fn allocaOffset(self: *@This(), inst_idx: u32) !i32 {
        return self.alloca_offsets.get(inst_idx).?;
    }

    /// Shared call preamble for object emission: reserve shadow space + stack
    /// arg space, marshal args into registers/stack. Returns bytes reserved.
    fn emitCallSetupObject(self: *@This(), ops: []const u32, arg_count: u32) !u32 {
        if (self.module.target == .linux_x86_64) {
            // SysV: RDI, RSI, RDX, RCX, R8, R9 (6 regs), no shadow space.
            const reg_rex = [_]u8{ 0x48, 0x48, 0x48, 0x48, 0x4c, 0x4c };
            const reg_modrm = [_]u8{ 0xbd, 0xb5, 0x95, 0x8d, 0x85, 0x8d }; // mov reg, [rbp+disp]
            // Here we load arg into register: mov reg, [rbp+arg_off]. modrm reg field = target reg.
            // rdi=7 -> bf? Wait mov r64, r/m64: opcode 0x8b, modrm = mod(10)<<6 | reg<<3 | r/m(5). reg=rdi(7) => 0xbf. yes.
            const num_reg_args: u32 = @min(arg_count, 6);
            const num_stack_args: u32 = if (arg_count > 6) arg_count - 6 else 0;

            var extra_stack: u32 = 0;
            if (num_stack_args > 0) {
                extra_stack = num_stack_args * 8;
                if (extra_stack % 16 != 0) extra_stack += 8;
            }
            // Ensure 16-byte alignment of RSP before call: if no stack args, allocate 0?
            // SysV requires RSP 16-aligned before call; caller's RSP already aligned if frame is.
            // But to be safe, if extra_stack==0, no adjustment needed.

            if (extra_stack > 0) {
                try self.o8(0x48);
                try self.o8(0x81);
                try self.o8(0xec);
                try self.emitI32(@intCast(extra_stack));
            }

            {
                var i: u32 = 0;
                while (i < num_reg_args) : (i += 1) {
                    const arg_off = try self.valueOff(ops[1 + i]);
                    try self.o8(reg_rex[i]);
                    try self.o8(0x8b);
                    try self.o8(reg_modrm[i]);
                    try self.emitI32(arg_off);
                }
            }

            {
                var i: u32 = arg_count;
                while (i > 6) {
                    i -= 1;
                    const arg_off = try self.valueOff(ops[1 + i]);
                    const stack_pos: i32 = @intCast((i - 6) * 8);
                    try self.o8(0x48);
                    try self.o8(0x8b);
                    try self.o8(0x85);
                    try self.emitI32(arg_off);
                    try self.o8(0x48);
                    try self.o8(0x89);
                    try self.o8(0x84);
                    try self.o8(0x24);
                    try self.emitI32(stack_pos);
                }
            }

            return extra_stack;
        }

        // Win64 path (original).
        const reg_rex = [_]u8{ 0x48, 0x48, 0x4c, 0x4c };
        const reg_modrm = [_]u8{ 0x8d, 0x95, 0x85, 0x8d }; // [rbp+disp32] for rcx/rdx/r8/r9
        const num_reg_args: u32 = @min(arg_count, 4);
        const num_stack_args: u32 = if (arg_count > 4) arg_count - 4 else 0;

        var extra_stack: u32 = 32;
        if (num_stack_args > 0) {
            extra_stack += num_stack_args * 8;
            if (extra_stack % 16 != 0) extra_stack += 8;
        }

        if (extra_stack > 0) {
            try self.o8(0x48);
            try self.o8(0x81);
            try self.o8(0xec);
            try self.emitI32(@intCast(extra_stack));
        }

        {
            var i: u32 = 0;
            while (i < num_reg_args) : (i += 1) {
                const arg_off = try self.valueOff(ops[1 + i]);
                try self.o8(reg_rex[i]);
                try self.o8(0x8b);
                try self.o8(reg_modrm[i]);
                try self.emitI32(arg_off);
            }
        }

        {
            var i: u32 = arg_count;
            while (i > 4) {
                i -= 1;
                const arg_off = try self.valueOff(ops[1 + i]);
                const stack_pos: i32 = 32 + @as(i32, @intCast(i - 4)) * @as(i32, 8);
                try self.o8(0x48);
                try self.o8(0x8b);
                try self.o8(0x85);
                try self.emitI32(arg_off);
                try self.o8(0x48);
                try self.o8(0x89);
                try self.o8(0x84);
                try self.o8(0x24);
                try self.emitI32(stack_pos);
            }
        }

        return extra_stack;
    }

    fn emitPhiResolutionObject(self: *@This(), func: *const ir.Function, from_block: u32, to_block: u32) !void {
        if (to_block >= func.blocks.items.len) return;
        const target_block = func.blocks.items[to_block];
        const start = @backingInt(target_block.first_inst);
        var rel: u32 = 0;
        while (rel < target_block.inst_count) : (rel += 1) {
            const inst = func.instructions.items[start + rel];
            if (inst.opcode != .phi) break;
            const value_idx = self.param_count + start + rel;
            const phi_off = self.valueOff(value_idx) catch continue;
            const ops = func.getOperands(inst.operands);
            var incoming_value: ?u32 = null;
            var i: usize = 0;
            while (i + 1 < ops.len) : (i += 2) {
                if (ops[i + 1] == from_block) {
                    incoming_value = ops[i];
                    break;
                }
            }
            if (incoming_value) |iv| {
                const inc_off = self.valueOff(iv) catch continue;
                // mov rax, [rbp + inc_off]
                try self.o8(0x48);
                try self.o8(0x8b);
                try self.o8(0x85);
                try self.emitI32(inc_off);
                // mov [rbp + phi_off], rax
                try self.o8(0x48);
                try self.o8(0x89);
                try self.o8(0x85);
                try self.emitI32(phi_off);
            }
        }
    }

    fn emitTableSwitchDispatch(self: *@This(), ops: []const u32, current_block: u32) !void {
        if (ops.len < 4 or ops[3] == 0 or ops.len != 4 + @as(usize, @intCast(ops[3]))) return error.InvalidTableSwitch;

        const scrutinee_off = try self.valueOff(ops[0]);
        // mov rax, [rbp + scrutinee_off]
        try self.o8(0x48);
        try self.o8(0x8b);
        try self.o8(0x85);
        try self.emitI32(scrutinee_off);
        // mov rcx, rax
        try self.o8(0x48);
        try self.o8(0x89);
        try self.o8(0xc1);

        const first_bits = (@as(u64, ops[2]) << 32) | ops[1];
        if (first_bits != 0) {
            // mov rdx, first_value; sub rcx, rdx
            try self.o8(0x48);
            try self.o8(0xba);
            try self.emitI64(@bitCast(first_bits));
            try self.o8(0x48);
            try self.o8(0x29);
            try self.o8(0xd1);
        }

        // Unsigned comparison handles both underflow and values above the
        // table. Table sizes are bounded by the u16 operand-slice length.
        try self.o8(0x48);
        try self.o8(0x81);
        try self.o8(0xf9);
        try self.emitI32(@intCast(ops[3] - 1));
        // ja local_trap
        try self.o8(0x0f);
        try self.o8(0x87);
        const trap_branch_site = self.obj_text.items.len;
        try self.emitI32(0);

        // lea rdx, [rip + table]
        try self.o8(0x48);
        try self.o8(0x8d);
        try self.o8(0x15);
        const lea_disp_site = self.obj_text.items.len;
        try self.emitI32(0);
        try self.table_switches.append(self.gpa, .{
            .operands = ops,
            .current_block = current_block,
            .lea_disp_site = lea_disp_site,
        });

        // movsxd rcx, dword [rdx + rcx * 4]
        try self.o8(0x48);
        try self.o8(0x63);
        try self.o8(0x0c);
        try self.o8(0x8a);
        // add rdx, rcx; jmp rdx
        try self.o8(0x48);
        try self.o8(0x03);
        try self.o8(0xd1);
        try self.o8(0xff);
        try self.o8(0xe2);

        const trap_offset = self.obj_text.items.len;
        try self.o8(0xcc);
        const trap_disp: i32 = @intCast(@as(i64, @intCast(trap_offset)) - @as(i64, @intCast(trap_branch_site + 4)));
        const trap_u: u32 = @bitCast(trap_disp);
        for (0..4) |i| self.obj_text.items[trap_branch_site + i] = @truncate(trap_u >> @intCast(i * 8));
    }

    fn emitControlFlowObject(self: *@This(), func: *const ir.Function, inst: ir.Instruction, current_block: u32) !void {
        const ops = func.getOperands(inst.operands);
        switch (inst.opcode) {
            .br => {
                const target: u32 = ops[0];
                // Resolve phi nodes in the target block for this predecessor.
                try self.emitPhiResolutionObject(func, current_block, target);
                if (target != current_block + 1) {
                    // jmp rel32 (placeholder, patched later)
                    try self.o8(0xe9);
                    const site = self.obj_text.items.len;
                    try self.emitI32(0);
                    try self.branch_patches.append(self.gpa, .{ .site = site, .target = target, .is_je = false });
                }
            },
            .cond_br => {
                const cond_off = try self.valueOff(ops[0]);
                const true_target: u32 = ops[1];
                const false_target: u32 = ops[2];
                // mov rax, [rbp + cond_off] (modrm 0x85)
                try self.o8(0x48);
                try self.o8(0x8b);
                try self.o8(0x85);
                try self.emitI32(cond_off);
                // cmp rax, 0
                try self.o8(0x48);
                try self.o8(0x83);
                try self.o8(0xf8);
                try self.o8(0x00);
                // jne true_inline (rel32): 0F 85
                try self.o8(0x0f);
                try self.o8(0x85);
                const jne_site = self.obj_text.items.len;
                try self.emitI32(0);
                // false path:
                try self.emitPhiResolutionObject(func, current_block, false_target);
                try self.o8(0xe9);
                const false_jmp_site = self.obj_text.items.len;
                try self.emitI32(0);
                try self.branch_patches.append(self.gpa, .{ .site = false_jmp_site, .target = false_target, .is_je = false });
                // true_inline:
                const true_inline = self.obj_text.items.len;
                const disp: i32 = @intCast(@as(i64, @intCast(true_inline)) - @as(i64, @intCast(jne_site + 4)));
                const u: u32 = @bitCast(disp);
                self.obj_text.items[jne_site] = @truncate(u);
                self.obj_text.items[jne_site + 1] = @truncate(u >> 8);
                self.obj_text.items[jne_site + 2] = @truncate(u >> 16);
                self.obj_text.items[jne_site + 3] = @truncate(u >> 24);
                // true path:
                try self.emitPhiResolutionObject(func, current_block, true_target);
                try self.o8(0xe9);
                const true_jmp_site = self.obj_text.items.len;
                try self.emitI32(0);
                try self.branch_patches.append(self.gpa, .{ .site = true_jmp_site, .target = true_target, .is_je = false });
            },
            .table_switch => try self.emitTableSwitchDispatch(ops, current_block),
            .ret => {
                const val_off = try self.valueOff(ops[0]);
                // mov rax, [rbp + val_off] (modrm 0x85)
                try self.o8(0x48);
                try self.o8(0x8b);
                try self.o8(0x85);
                try self.emitI32(val_off);
                try self.o8(0xc9);
                try self.o8(0xc3);
            },
            .ret_void => {
                try self.o8(0xc9);
                try self.o8(0xc3);
            },
            .trap => try self.o8(0xcc),
            else => unreachable,
        }
    }

    /// Returns true if any instruction in the module calls `malloc`.
    fn moduleUsesMalloc(self: *const @This()) bool {
        for (self.module.functions.items) |func| {
            for (func.instructions.items) |inst| {
                if (inst.opcode == .malloc) return true;
            }
        }
        return false;
    }

    /// Number of 8-byte frame slots an `alloca` occupies. An operand-less
    /// alloca reserves 8 bytes; an alloca with a size operand reserves
    /// `ceil(size / 8)` slots.
    fn allocaSlotCount(func: *const ir.Function, inst: ir.Instruction) u32 {
        const ops = func.getOperands(inst.operands);
        const size: u32 = if (ops.len == 0) 8 else ops[0];
        return (size + 7) / 8;
    }
};

// ============================================================================
// Tests
// ============================================================================

test "object emission: trap emits int3" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const void_ty = try builder.addVoidType();
    const func = try builder.addFunction("stop", void_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    _ = try builder.buildTrap();

    var cg = CodeGen.init(std.testing.allocator, &module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();
    try std.testing.expect(std.mem.indexOfScalar(u8, input.text, 0xcc) != null);
}

test "object emission: selection leaves other definitions undefined" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i64_ty = try builder.addIntType(true, 64);
    const caller = try builder.addFunction("caller", i64_ty, 0);
    const callee = try builder.addFunction("callee", i64_ty, 0);
    const shared = try builder.addStringGlobal("shared", "bytes");

    builder.setCurrentFunction(caller);
    const caller_entry = try builder.appendBlock();
    builder.setCurrentBlock(caller_entry);
    _ = try builder.buildRet(try builder.buildCall(callee, i64_ty, &.{}));

    builder.setCurrentFunction(callee);
    const callee_entry = try builder.appendBlock();
    builder.setCurrentBlock(callee_entry);
    _ = try builder.buildRet(try builder.buildIntConst(i64_ty, 7));

    var cg = CodeGen.initSelected(std.testing.allocator, &module, .{
        .functions = &.{ true, false },
        .globals = &.{false},
    });
    defer cg.deinit();
    const input = try cg.emitObjectModule();
    _ = shared;

    var caller_defined = false;
    var callee_undefined = false;
    var global_undefined = false;
    for (input.symbols) |symbol| {
        if (std.mem.eql(u8, symbol.name, "_caller")) {
            caller_defined = symbol.section_idx == 1;
        } else if (std.mem.eql(u8, symbol.name, "_callee")) {
            callee_undefined = symbol.section_idx == 0;
        } else if (std.mem.eql(u8, symbol.name, "shared")) {
            global_undefined = symbol.section_idx == 0;
        }
    }
    try std.testing.expect(caller_defined);
    try std.testing.expect(callee_undefined);
    try std.testing.expect(global_undefined);
    try std.testing.expectEqual(@as(usize, 0), input.data.len);
    try std.testing.expect(input.text.len != 0);
}

test "object emission: narrow integer memory access uses its actual width" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const u8_ty = try builder.addIntType(false, 8);
    const i64_ty = try builder.addIntType(true, 64);
    const ptr_ty = try builder.addPointerType(i64_ty);
    const func = try builder.addFunction("byte_roundtrip", u8_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const storage = try builder.buildAllocaBytes(ptr_ty, 1);
    const byte = try builder.buildIntConst(u8_ty, 0xab);
    _ = try builder.buildStore(u8_ty, storage, byte);
    _ = try builder.buildRet(try builder.buildLoad(u8_ty, storage));

    var cg = CodeGen.init(std.testing.allocator, &module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();
    try std.testing.expect(std.mem.indexOf(u8, input.text, &.{ 0x88, 0x10 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, input.text, &.{ 0x0f, 0xb6, 0x00 }) != null);
}

test "object emission: xor reads its memory operand into the result register" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i64_ty = try builder.addIntType(true, 64);
    const func = try builder.addFunction("xor_values", i64_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const left = try builder.buildIntConst(i64_ty, 1);
    const right = try builder.buildIntConst(i64_ty, 1);
    _ = try builder.buildRet(try builder.buildXor(i64_ty, left, right));

    var cg = CodeGen.init(std.testing.allocator, &module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();
    try std.testing.expect(std.mem.indexOf(u8, input.text, &.{ 0x48, 0x33, 0x85 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, input.text, &.{ 0x48, 0x31, 0x85 }) == null);
}

test "object emission: Windows large frames probe stack pages downward" {
    var module = ir.Module.empty;
    module.target = .windows_x86_64;
    defer module.deinit(std.testing.allocator);

    var builder = ir.Builder.init(std.testing.allocator, &module);
    const void_ty = try builder.addVoidType();
    const i64_ty = try builder.addIntType(true, 64);
    const ptr_ty = try builder.addPointerType(i64_ty);
    const func = try builder.addFunction("large_frame", void_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    _ = try builder.buildAllocaBytes(ptr_ty, 8192);
    _ = try builder.buildRetVoid();

    var cg = CodeGen.init(std.testing.allocator, &module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();

    // Each instruction is mov byte ptr [rsp + disp32], 0. The displacements
    // decrease from the old stack pointer toward the new one, ending at zero.
    const probes = [_]u8{
        0xc6, 0x84, 0x24, 0x28, 0x10, 0x00, 0x00, 0x00,
        0xc6, 0x84, 0x24, 0x28, 0x00, 0x00, 0x00, 0x00,
        0xc6, 0x84, 0x24, 0x00, 0x00, 0x00, 0x00, 0x00,
    };
    try std.testing.expect(std.mem.indexOf(u8, input.text, &probes) != null);
}

test "object emission: trivial main returns 42 (ELF64)" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);

    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const void_ty = try builder.addVoidType();
    _ = void_ty;

    const main = try builder.addFunction("main", i32_ty, 0);
    builder.setCurrentFunction(main);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    const forty_two = try builder.buildIntConst(i32_ty, 42);
    _ = try builder.buildRet(forty_two);

    var cg = CodeGen.init(std.testing.allocator, &module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();

    var w = obj_elf.Writer.init(std.testing.allocator);
    defer w.deinit();
    const bytes = try w.writeObject(input);
    defer std.testing.allocator.free(bytes);

    // ELF header checks.
    try std.testing.expectEqualSlices(u8, bytes[0..4], &[_]u8{ 0x7f, 'E', 'L', 'F' });
    try std.testing.expectEqual(2, bytes[4]); // ELFCLASS64
    try std.testing.expectEqual(1, bytes[5]); // ELFDATA2LSB
    try std.testing.expectEqual(1, readU16(bytes, 16)); // ET_REL
    try std.testing.expectEqual(62, readU16(bytes, 18)); // EM_X86_64

    // .text section present with code.
    const e_shoff = readU64(bytes, 40);
    const e_shnum = readU16(bytes, 60);
    try std.testing.expectEqual(9, e_shnum);
    const sh_text_off = e_shoff + 1 * 64;
    try std.testing.expectEqual(1, readU32(bytes, sh_text_off + 4)); // SHT_PROGBITS
    const text_off = readU64(bytes, sh_text_off + 24);
    const text_size = readU64(bytes, sh_text_off + 32);
    try std.testing.expect(text_size > 0);
    // Should contain ret (0xc3) somewhere in .text.
    var found_ret = false;
    for (bytes[text_off .. text_off + text_size]) |b| {
        if (b == 0xc3) found_ret = true;
    }
    try std.testing.expect(found_ret);

    // _main symbol in .text.
    const sh_symtab_off = e_shoff + 4 * 64;
    const symtab_offset = readU64(bytes, sh_symtab_off + 24);
    const sym1 = symtab_offset + 24; // skip STN_UNDEF
    try std.testing.expectEqual(1, readU16(bytes, sym1 + 6)); // st_shndx = .text (1)
}

test "object emission: extern call produces undefined symbol + PC32 relocation (ELF64)" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);

    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const void_ty = try builder.addVoidType();

    const main = try builder.addFunction("main", i32_ty, 0);
    builder.setCurrentFunction(main);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    _ = try builder.buildExternCall("wfr_std_print", void_ty, &[_]ir.Value{});
    const zero = try builder.buildIntConst(i32_ty, 0);
    _ = try builder.buildRet(zero);

    var cg = CodeGen.init(std.testing.allocator, &module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();

    var w = obj_elf.Writer.init(std.testing.allocator);
    defer w.deinit();
    const bytes = try w.writeObject(input);
    defer std.testing.allocator.free(bytes);

    // ELF header.
    try std.testing.expectEqualSlices(u8, bytes[0..4], &[_]u8{ 0x7f, 'E', 'L', 'F' });

    // wfr_std_print is an undefined symbol resolved against wfr_std at link time.
    const e_shoff = readU64(bytes, 40);
    const sh_symtab_off = e_shoff + 4 * 64;
    const symtab_offset = readU64(bytes, sh_symtab_off + 24);
    // symbol order: 0=STN_UNDEF, 1=wfr_std_print (extern), 2=_main (function)
    const sym_print = symtab_offset + 24 * 1;
    try std.testing.expectEqual(0, readU16(bytes, sym_print + 6)); // st_shndx = SHN_UNDEF

    // .rela.text has a PC32 relocation for wfr_std_print.
    const sh_rela_off = e_shoff + 6 * 64;
    try std.testing.expectEqual(4, readU32(bytes, sh_rela_off + 4)); // SHT_RELA
    const rela_off = readU64(bytes, sh_rela_off + 24);
    const rela_size = readU64(bytes, sh_rela_off + 32);
    try std.testing.expectEqual(24, rela_size);
    const r_type: u32 = @truncate(readU64(bytes, rela_off + 8) & 0xFFFF_FFFF);
    try std.testing.expectEqual(2, r_type); // R_X86_64_PC32
}

test "object emission: extern results are saved from C return registers" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    module.target = .linux_x86_64;

    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const i64_ty = try builder.addIntType(true, 64);
    const f64_ty = try builder.addFloatType(.f64);

    const int_main = try builder.addFunction("int_main", i64_ty, 0);
    builder.setCurrentFunction(int_main);
    const int_entry = try builder.appendBlock();
    builder.setCurrentBlock(int_entry);
    const int_result = try builder.buildExternCall("external_int", i64_ty, &.{});
    _ = try builder.buildRet(int_result);

    const float_main = try builder.addFunction("float_main", f64_ty, 0);
    builder.setCurrentFunction(float_main);
    const float_entry = try builder.appendBlock();
    builder.setCurrentBlock(float_entry);
    const float_result = try builder.buildExternCall("external_float", f64_ty, &.{});
    _ = try builder.buildRet(float_result);

    const narrow_main = try builder.addFunction("narrow_main", i32_ty, 0);
    builder.setCurrentFunction(narrow_main);
    const narrow_entry = try builder.appendBlock();
    builder.setCurrentBlock(narrow_entry);
    const narrow_result = try builder.buildExternCall("external_i32", i32_ty, &.{});
    _ = try builder.buildRet(narrow_result);

    var cg = CodeGen.init(std.testing.allocator, &module);
    defer cg.deinit();
    _ = try cg.emitObjectModule();

    try std.testing.expectEqual(@as(usize, 3), cg.obj_relocs.items.len);
    const int_store: usize = @intCast(cg.obj_relocs.items[0].offset + 4);
    try std.testing.expectEqualSlices(u8, &.{ 0x48, 0x89, 0x85 }, cg.obj_text.items[int_store .. int_store + 3]);
    const float_store: usize = @intCast(cg.obj_relocs.items[1].offset + 4);
    try std.testing.expectEqualSlices(u8, &.{ 0xf2, 0x0f, 0x11, 0x85 }, cg.obj_text.items[float_store .. float_store + 4]);
    const narrow_store: usize = @intCast(cg.obj_relocs.items[2].offset + 4);
    try std.testing.expectEqualSlices(u8, &.{ 0x48, 0x63, 0xc0, 0x48, 0x89, 0x85 }, cg.obj_text.items[narrow_store .. narrow_store + 6]);
}

test "object emission: global string literal in .data with ADDR64 relocation (ELF64)" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);

    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const ptr_ty = try builder.addPointerType(i32_ty);
    const void_ty = try builder.addVoidType();
    _ = void_ty;

    const str_global = try builder.addStringGlobal("__g0", "hi");

    const main = try builder.addFunction("main", i32_ty, 0);
    builder.setCurrentFunction(main);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    _ = try builder.buildGlobalAddr(ptr_ty, str_global);
    const zero = try builder.buildIntConst(i32_ty, 0);
    _ = try builder.buildRet(zero);

    var cg = CodeGen.init(std.testing.allocator, &module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();

    var w = obj_elf.Writer.init(std.testing.allocator);
    defer w.deinit();
    const bytes = try w.writeObject(input);
    defer std.testing.allocator.free(bytes);

    // ELF header.
    try std.testing.expectEqualSlices(u8, bytes[0..4], &[_]u8{ 0x7f, 'E', 'L', 'F' });

    // .data section present.
    const e_shoff = readU64(bytes, 40);
    const sh_data_off = e_shoff + 2 * 64;
    try std.testing.expectEqual(1, readU32(bytes, sh_data_off + 4)); // SHT_PROGBITS
    const data_off = readU64(bytes, sh_data_off + 24);
    const data_size = readU64(bytes, sh_data_off + 32);
    try std.testing.expectEqual(3, data_size); // "hi\0"
    try std.testing.expectEqualSlices(u8, bytes[data_off .. data_off + 3], &[_]u8{ 'h', 'i', 0 });

    // __g0 symbol in .data.
    const sh_symtab_off = e_shoff + 4 * 64;
    const symtab_offset = readU64(bytes, sh_symtab_off + 24);
    const sym_g0 = symtab_offset + 24 * 1; // symbol 1 = __g0
    try std.testing.expectEqual(2, readU16(bytes, sym_g0 + 6)); // st_shndx = .data (2)

    // .rela.text has PC32 relocation for __g0 (the lea rax, [rel __g0] is RIP-relative).
    const sh_rela_off = e_shoff + 6 * 64;
    try std.testing.expectEqual(4, readU32(bytes, sh_rela_off + 4)); // SHT_RELA
    const rela_off = readU64(bytes, sh_rela_off + 24);
    const rela_size = readU64(bytes, sh_rela_off + 32);
    try std.testing.expectEqual(24, rela_size);
    const r_info = readU64(bytes, rela_off + 8);
    const r_type: u32 = @truncate(r_info & 0xFFFF_FFFF);
    try std.testing.expectEqual(2, r_type); // R_X86_64_PC32
    // addend = -4: disp is relative to the instruction after the 4-byte placeholder.
    try std.testing.expectEqual(-4, readI64(bytes, rela_off + 16));
}

test "object emission: initialized data global with an intra-data ADDR64 relocation" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);

    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);
    const ptr_ty = try builder.addPointerType(i32_ty);

    const str_global = try builder.addStringGlobal("__bytes", "hi");
    var bytes: [16]u8 = @splat(0);
    std.mem.writeInt(u64, bytes[0..8], 2, .little);
    const data_global = try builder.addDataGlobal("__text", &bytes, false, &.{
        .{ .offset = 8, .global = str_global },
    });

    const main = try builder.addFunction("main", i32_ty, 0);
    builder.setCurrentFunction(main);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    _ = try builder.buildGlobalAddr(ptr_ty, data_global);
    _ = try builder.buildRet(try builder.buildIntConst(i32_ty, 0));

    var cg = CodeGen.init(std.testing.allocator, &module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();
    try std.testing.expectEqual(@as(u64, 19), input.data.len);
    try std.testing.expectEqual(@as(u64, 2), std.mem.readInt(u64, input.data[3..11], .little));
    var found_data_reloc = false;
    for (input.relocs) |reloc| {
        if (std.mem.eql(u8, reloc.symbol, "__bytes") and reloc.offset == 11) found_data_reloc = true;
    }
    try std.testing.expect(found_data_reloc);
}

test "closure+prelude program has only wfr_std_ undefined symbols (ELF64)" {
    const api = @import("api.zig");
    const ctx = try api.Context.init(std.testing.allocator, .linux_x86_64);
    defer ctx.deinit();

    const i32_ty = try ctx.intType(true, 32);
    const i64_ty = try ctx.intType(true, 64);
    const ptr_ty = try ctx.ptrType(i32_ty);
    const sig = try ctx.funcType(i32_ty, &.{i32_ty});
    const fv_ty = try ctx.fnValueType(sig);

    // Lifted closure body.
    const lifted = try ctx.addFunction("lifted", i32_ty, 2);
    ctx.setCurrentFunction(lifted);
    {
        const entry = try ctx.appendBlock();
        ctx.setCurrentBlock(entry);
        const env_param = ctx.getParam(0);
        const x = ctx.getParam(1);
        const captured = try ctx.buildLoad(i32_ty, env_param);
        _ = try ctx.buildRet(try ctx.buildAdd(i32_ty, captured, x));
    }

    const site = try ctx.addFunction("site", i32_ty, 0);
    ctx.setCurrentFunction(site);
    const entry = try ctx.appendBlock();
    ctx.setCurrentBlock(entry);

    const fn_addr = try ctx.buildFuncAddr(i64_ty, lifted);
    const forty = try ctx.buildIntConst(i32_ty, 40);
    const env = try ctx.buildEnvRecord(&.{.{ .type_idx = i32_ty, .value = forty }});
    const fv = try ctx.buildFnValue(fv_ty, fn_addr, env);
    _ = try ctx.buildCallPtr(i32_ty, fv, &.{try ctx.buildIntConst(i32_ty, 2)});

    // prelude IO: print a string global.
    const str_global = try ctx.addStringGlobal("__g0", "hi");
    const gaddr = try ctx.buildGlobalAddr(ptr_ty, str_global);
    const void_ty = try ctx.voidType();
    _ = try ctx.buildExternCall("wfr_std_print", void_ty, &.{gaddr});

    const zero = try ctx.buildIntConst(i32_ty, 0);
    _ = try ctx.buildRet(zero);

    // Emit object module directly.
    var cg = CodeGen.init(std.testing.allocator, &ctx.module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();

    // Every undefined symbol must start with wfr_std_.
    for (input.symbols) |sym| {
        if (sym.section_idx != 0) continue; // defined symbols have section_idx != 0
        try std.testing.expect(std.mem.startsWith(u8, sym.name, "wfr_std_"));
    }
    // No relocation may reference VirtualAlloc.
    for (input.relocs) |rel| {
        try std.testing.expect(!std.mem.eql(u8, rel.symbol, "VirtualAlloc"));
    }
}

test "object emission: function call between two functions (ELF64)" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);

    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);

    // callee(i32) -> i32 { return n; }
    const callee = try builder.addFunction("callee", i32_ty, 1);
    builder.setCurrentFunction(callee);
    const c_entry = try builder.appendBlock();
    builder.setCurrentBlock(c_entry);
    const n = @as(ir.Value, @fromBackingInt(@intCast(0)));
    _ = try builder.buildRet(n);

    // main(i32) -> i32 { return callee(n); }
    const main = try builder.addFunction("main", i32_ty, 1);
    builder.setCurrentFunction(main);
    const m_entry = try builder.appendBlock();
    builder.setCurrentBlock(m_entry);
    const n2 = @as(ir.Value, @fromBackingInt(@intCast(0)));
    _ = try builder.buildCall(callee, i32_ty, &[_]ir.Value{n2});
    const zero = try builder.buildIntConst(i32_ty, 0);
    _ = try builder.buildRet(zero);

    var cg = CodeGen.init(std.testing.allocator, &module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();

    var w = obj_elf.Writer.init(std.testing.allocator);
    defer w.deinit();
    const bytes = try w.writeObject(input);
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqualSlices(u8, bytes[0..4], &[_]u8{ 0x7f, 'E', 'L', 'F' });
    try std.testing.expectEqual(1, readU16(bytes, 16)); // ET_REL
    try std.testing.expectEqual(62, readU16(bytes, 18)); // EM_X86_64

    const e_shoff = readU64(bytes, 40);
    const e_shnum = readU16(bytes, 60);
    try std.testing.expectEqual(9, e_shnum);

    // .text section with code.
    const sh_text_off = e_shoff + 1 * 64;
    try std.testing.expectEqual(1, readU32(bytes, sh_text_off + 4)); // SHT_PROGBITS
    const text_off = readU64(bytes, sh_text_off + 24);
    const text_size = readU64(bytes, sh_text_off + 32);
    try std.testing.expect(text_size > 0);
    var found_ret = false;
    for (bytes[text_off..], 0..) |b, i| {
        if (i < text_size and b == 0xc3) found_ret = true;
    }
    try std.testing.expect(found_ret);

    // Two function symbols in .text: _callee (idx 1) then _main (idx 2).
    const sh_symtab_off = e_shoff + 4 * 64;
    const symtab_offset = readU64(bytes, sh_symtab_off + 24);
    const sym_callee = symtab_offset + 24 * 1;
    const sym_main = symtab_offset + 24 * 2;
    try std.testing.expectEqual(1, readU16(bytes, sym_callee + 6)); // st_shndx = .text (1)
    try std.testing.expectEqual(1, readU16(bytes, sym_main + 6)); // st_shndx = .text (1)
    // st_info: global binding (1) << 4 | func type (2) = 0x12
    try std.testing.expectEqual(0x12, bytes[sym_callee + 4]);
    try std.testing.expectEqual(0x12, bytes[sym_main + 4]);

    // .rela.text: one PC32 relocation for _callee (symtab index 1).
    const sh_rela_off = e_shoff + 6 * 64;
    try std.testing.expectEqual(4, readU32(bytes, sh_rela_off + 4)); // SHT_RELA
    const rela_size = readU64(bytes, sh_rela_off + 32);
    try std.testing.expectEqual(24, rela_size);
    const rela_off = readU64(bytes, sh_rela_off + 24);
    const r_info = readU64(bytes, rela_off + 8);
    const r_sym: u32 = @truncate(r_info >> 32);
    const r_type: u32 = @truncate(r_info & 0xFFFF_FFFF);
    try std.testing.expectEqual(1, r_sym); // _callee
    try std.testing.expectEqual(2, r_type); // R_X86_64_PC32
    try std.testing.expectEqual(-4, readI64(bytes, rela_off + 16));
}

test "object emission: closure env + call_ptr (ELF64)" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);

    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i64_ty = try builder.addIntType(true, 64);

    // __closure_0(i64 env, i64 x) -> i64 { return *env + x; }
    const lifted = try builder.addFunction("__closure_0", i64_ty, 2);
    builder.setCurrentFunction(lifted);
    const l_entry = try builder.appendBlock();
    builder.setCurrentBlock(l_entry);
    const env_param = @as(ir.Value, @fromBackingInt(@intCast(0)));
    const x_param = @as(ir.Value, @fromBackingInt(@intCast(1)));
    const captured = try builder.buildLoad(i64_ty, env_param);
    _ = try builder.buildRet(try builder.buildAdd(i64_ty, captured, x_param));

    // caller(i64) -> i64 { fv = func_addr(__closure_0) + env{40}; return call_ptr fv(x); }
    const sig = try builder.addFunctionType(i64_ty, &.{i64_ty});
    const fv_ty = try builder.addFunctionValueType(sig);
    const caller = try builder.addFunction("caller", i64_ty, 1);
    builder.setCurrentFunction(caller);
    const c_entry = try builder.appendBlock();
    builder.setCurrentBlock(c_entry);
    const x_arg = @as(ir.Value, @fromBackingInt(@intCast(0)));

    const fn_addr = try builder.buildFuncAddr(i64_ty, lifted);
    const forty = try builder.buildIntConst(i64_ty, 40);
    const env = try builder.buildEnvRecord(&.{.{ .type_idx = i64_ty, .value = forty }});
    const fv = try builder.buildFnValue(fv_ty, fn_addr, env);
    const result = try builder.buildCallPtr(i64_ty, fv, &.{x_arg});
    _ = try builder.buildRet(result);

    var cg = CodeGen.init(std.testing.allocator, &module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();

    var w = obj_elf.Writer.init(std.testing.allocator);
    defer w.deinit();
    const bytes = try w.writeObject(input);
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqualSlices(u8, bytes[0..4], &[_]u8{ 0x7f, 'E', 'L', 'F' });

    const e_shoff = readU64(bytes, 40);
    const sh_text_off = e_shoff + 1 * 64;
    const text_off = readU64(bytes, sh_text_off + 24);
    const text_size = readU64(bytes, sh_text_off + 32);

    // Indirect call through the register: "call rax" = 0xff 0xd0.
    var found_call_rax = false;
    for (bytes[text_off..], 0..) |b, i| {
        if (i < text_size and i + 1 < text_size and b == 0xff and bytes[text_off + i + 1] == 0xd0) {
            found_call_rax = true;
        }
    }
    try std.testing.expect(found_call_rax);

    // _lifted and _caller are defined function symbols in .text.
    const sh_symtab_off = e_shoff + 4 * 64;
    const symtab_offset = readU64(bytes, sh_symtab_off + 24);
    const sym_lifted = symtab_offset + 24 * 1;
    const sym_caller = symtab_offset + 24 * 2;
    try std.testing.expectEqual(1, readU16(bytes, sym_lifted + 6)); // st_shndx = .text (1)
    try std.testing.expectEqual(1, readU16(bytes, sym_caller + 6)); // st_shndx = .text (1)

    // func_addr emitted a PC32 relocation for "_lifted" in .text.
    const sh_rela_off = e_shoff + 6 * 64;
    try std.testing.expectEqual(4, readU32(bytes, sh_rela_off + 4)); // SHT_RELA
    const rela_size = readU64(bytes, sh_rela_off + 32);
    try std.testing.expect(rela_size >= 24);
    const rela_off = readU64(bytes, sh_rela_off + 24);
    var found_pc32 = false;
    const entries = rela_size / 24;
    var e: u64 = 0;
    while (e < entries) : (e += 1) {
        const r_info = readU64(bytes, rela_off + e * 24 + 8);
        const r_type: u32 = @truncate(r_info & 0xFFFF_FFFF);
        if (r_type == 2) { // R_X86_64_PC32
            found_pc32 = true;
        }
    }
    try std.testing.expect(found_pc32);
}

test "object emission: function call between two functions (PE/COFF)" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);

    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i32_ty = try builder.addIntType(true, 32);

    const callee = try builder.addFunction("callee", i32_ty, 1);
    builder.setCurrentFunction(callee);
    const c_entry = try builder.appendBlock();
    builder.setCurrentBlock(c_entry);
    const n = @as(ir.Value, @fromBackingInt(@intCast(0)));
    _ = try builder.buildRet(n);

    const main = try builder.addFunction("main", i32_ty, 1);
    builder.setCurrentFunction(main);
    const m_entry = try builder.appendBlock();
    builder.setCurrentBlock(m_entry);
    const n2 = @as(ir.Value, @fromBackingInt(@intCast(0)));
    _ = try builder.buildCall(callee, i32_ty, &[_]ir.Value{n2});
    const zero = try builder.buildIntConst(i32_ty, 0);
    _ = try builder.buildRet(zero);

    var cg = CodeGen.init(std.testing.allocator, &module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();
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

    var w = obj_pe.Writer.init(std.testing.allocator);
    defer w.deinit();
    const bytes = try w.writeObject(pe_input);
    defer std.testing.allocator.free(bytes);

    // COFF file header.
    try std.testing.expectEqual(0x8664, readU16(bytes, 0)); // machine = AMD64
    try std.testing.expectEqual(3, readU16(bytes, 2)); // 3 sections
    try std.testing.expectEqual(0x0001, readU16(bytes, 18)); // characteristics

    // Section table (40 bytes each, starting at 20): .text, .data, .bss.
    const sh_text_off = 20 + 0 * 40;
    try std.testing.expectEqual(obj_pe.ScnCntCode | obj_pe.ScnMemExecute | obj_pe.ScnMemRead, readU32(bytes, sh_text_off + 36));
    const text_size = readU32(bytes, sh_text_off + 16);
    try std.testing.expect(text_size > 0);
    const text_ptr = readU32(bytes, sh_text_off + 20);
    try std.testing.expectEqual(text_ptr, 20 + 40 * 3); // raw data after headers
    var found_ret = false;
    for (bytes[text_ptr .. text_ptr + text_size]) |b| {
        if (b == 0xc3) found_ret = true;
    }
    try std.testing.expect(found_ret);

    const sh_data_off = 20 + 1 * 40;
    try std.testing.expectEqual(obj_pe.ScnCntInitializedData | obj_pe.ScnMemRead | obj_pe.ScnMemWrite, readU32(bytes, sh_data_off + 36));
    const sh_bss_off = 20 + 2 * 40;
    try std.testing.expectEqual(obj_pe.ScnCntUninitializedData | obj_pe.ScnMemRead | obj_pe.ScnMemWrite, readU32(bytes, sh_bss_off + 36));

    // .text relocation: PC32 (REL32 = 4) for _callee.
    const data_size = readU32(bytes, sh_data_off + 16);
    const reloc_start = text_ptr + text_size + data_size;
    try std.testing.expect(reloc_start < bytes.len);
    const r_type: u16 = @as(u16, bytes[reloc_start + 8]) | (@as(u16, bytes[reloc_start + 9]) << 8);
    try std.testing.expectEqual(obj_pe.CoffRelocRel32, r_type); // IMAGE_REL_AMD64_REL32
}

test "object emission: closure env + call_ptr (PE/COFF)" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);

    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i64_ty = try builder.addIntType(true, 64);

    const lifted = try builder.addFunction("__closure_0", i64_ty, 2);
    builder.setCurrentFunction(lifted);
    const l_entry = try builder.appendBlock();
    builder.setCurrentBlock(l_entry);
    const env_param = @as(ir.Value, @fromBackingInt(@intCast(0)));
    const x_param = @as(ir.Value, @fromBackingInt(@intCast(1)));
    const captured = try builder.buildLoad(i64_ty, env_param);
    _ = try builder.buildRet(try builder.buildAdd(i64_ty, captured, x_param));

    const sig = try builder.addFunctionType(i64_ty, &.{i64_ty});
    const fv_ty = try builder.addFunctionValueType(sig);
    const caller = try builder.addFunction("caller", i64_ty, 1);
    builder.setCurrentFunction(caller);
    const c_entry = try builder.appendBlock();
    builder.setCurrentBlock(c_entry);
    const x_arg = @as(ir.Value, @fromBackingInt(@intCast(0)));

    const fn_addr = try builder.buildFuncAddr(i64_ty, lifted);
    const forty = try builder.buildIntConst(i64_ty, 40);
    const env = try builder.buildEnvRecord(&.{.{ .type_idx = i64_ty, .value = forty }});
    const fv = try builder.buildFnValue(fv_ty, fn_addr, env);
    const result = try builder.buildCallPtr(i64_ty, fv, &.{x_arg});
    _ = try builder.buildRet(result);

    var cg = CodeGen.init(std.testing.allocator, &module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();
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

    var w = obj_pe.Writer.init(std.testing.allocator);
    defer w.deinit();
    const bytes = try w.writeObject(pe_input);
    defer std.testing.allocator.free(bytes);

    try std.testing.expectEqual(0x8664, readU16(bytes, 0)); // machine = AMD64
    try std.testing.expectEqual(3, readU16(bytes, 2)); // 3 sections

    const sh_text_off = 20 + 0 * 40;
    const text_size = readU32(bytes, sh_text_off + 16);
    const text_ptr = readU32(bytes, sh_text_off + 20);
    const text_reloc_count = readU16(bytes, sh_text_off + 32); // number_of_relocations

    // Indirect call through the register: "call rax" = 0xff 0xd0.
    var found_call_rax = false;
    for (bytes[text_ptr..], 0..) |b, i| {
        if (i < text_size and i + 1 < text_size and b == 0xff and bytes[text_ptr + i + 1] == 0xd0) {
            found_call_rax = true;
        }
    }
    try std.testing.expect(found_call_rax);

    // PC32 relocation (type 4 / IMAGE_REL_AMD64_REL32) present for the func_addr'd lifted function.
    const data_size = readU32(bytes, 20 + 1 * 40 + 16);
    const reloc_start = text_ptr + text_size + data_size;
    var found_pc32 = false;
    var r: u64 = 0;
    while (r < @as(u64, @intCast(text_reloc_count)) and reloc_start + r * 10 + 10 <= bytes.len) : (r += 1) {
        const r_type: u16 = @as(u16, bytes[reloc_start + r * 10 + 8]) | (@as(u16, bytes[reloc_start + r * 10 + 9]) << 8);
        if (r_type == obj_pe.CoffRelocRel32) { // IMAGE_REL_AMD64_REL32
            found_pc32 = true;
        }
    }
    try std.testing.expect(found_pc32);
}

fn readU16(bytes: []const u8, off: usize) u16 {
    return @as(u16, bytes[off]) | (@as(u16, bytes[off + 1]) << 8);
}

fn readU32(bytes: []const u8, off: usize) u32 {
    return @as(u32, bytes[off]) | (@as(u32, bytes[off + 1]) << 8) | (@as(u32, bytes[off + 2]) << 16) | (@as(u32, bytes[off + 3]) << 24);
}

fn readU64(bytes: []const u8, off: usize) u64 {
    var v: u64 = 0;
    var i: u6 = 0;
    while (i < 8) : (i += 1) {
        v |= @as(u64, bytes[off + @as(usize, i)]) << i * 8;
    }
    return v;
}

fn readI64(bytes: []const u8, off: usize) i64 {
    return @bitCast(readU64(bytes, off));
}

test "object emission: integer conversions emit movsx/movzx/movsxd (ELF64)" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i8_ty = try builder.addIntType(true, 8);
    const i32_ty = try builder.addIntType(true, 32);
    const i64_ty = try builder.addIntType(true, 64);
    const u16_ty = try builder.addIntType(false, 16);
    const u32_ty = try builder.addIntType(false, 32);
    const u64_ty = try builder.addIntType(false, 64);
    const f64_ty = try builder.addFloatType(.f64);
    const ptr_ty = try builder.addPointerType(i64_ty);

    const func = try builder.addFunction("conv", i64_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);

    // All conversions consume instruction-defined sources so codegen knows
    // the source width.
    const big = try builder.buildIntConst(i64_ty, 0x1234_5678_9ABC_DEF0);
    const a = try builder.buildTrunc(i8_ty, big); // movsx rax, al
    const b = try builder.buildTrunc(u16_ty, big); // movzx rax, ax
    _ = try builder.buildSext(i64_ty, b); // movsx rax, ax
    _ = try builder.buildZext(u64_ty, a); // movzx rax, al
    _ = try builder.buildTrunc(i32_ty, big); // movsxd rax, eax
    _ = try builder.buildTrunc(u32_ty, big); // mov eax, eax
    const p = try builder.buildIntToPtr(ptr_ty, big); // raw slot copy
    _ = try builder.buildPtrToInt(i64_ty, p); // raw slot copy
    _ = try builder.buildBitcast(f64_ty, big); // raw slot copy
    _ = try builder.buildRet(big);

    var cg = CodeGen.init(std.testing.allocator, &module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();
    const text = input.text;

    // movsx rax, al (trunc to i8)
    try std.testing.expect(std.mem.indexOf(u8, text, &[_]u8{ 0x48, 0x0f, 0xbe, 0xc0 }) != null);
    // movzx rax, ax (trunc to u16)
    try std.testing.expect(std.mem.indexOf(u8, text, &[_]u8{ 0x48, 0x0f, 0xb7, 0xc0 }) != null);
    // movsx rax, ax (sext i16 -> i64)
    try std.testing.expect(std.mem.indexOf(u8, text, &[_]u8{ 0x48, 0x0f, 0xbf, 0xc0 }) != null);
    // movzx rax, al (zext u8 -> u64)
    try std.testing.expect(std.mem.indexOf(u8, text, &[_]u8{ 0x48, 0x0f, 0xb6, 0xc0 }) != null);
    // movsxd rax, eax (trunc to i32, signed)
    try std.testing.expect(std.mem.indexOf(u8, text, &[_]u8{ 0x48, 0x63, 0xc0 }) != null);
}

test "object emission: float conversions emit cvt instructions (ELF64)" {
    var module = ir.Module.empty;
    defer module.deinit(std.testing.allocator);
    var builder = ir.Builder.init(std.testing.allocator, &module);
    const i64_ty = try builder.addIntType(true, 64);
    const f32_ty = try builder.addFloatType(.f32);
    const f64_ty = try builder.addFloatType(.f64);

    const func = try builder.addFunction("fconv", i64_ty, 0);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    builder.setCurrentBlock(entry);

    const iv = try builder.buildIntConst(i64_ty, 42);
    _ = try builder.buildSitofp(f64_ty, iv); // cvtsi2sd xmm0, qword [rbp+d]
    _ = try builder.buildSitofp(f32_ty, iv); // cvtsi2ss xmm0, qword [rbp+d]
    const f = try builder.buildFloatConst(f64_ty, 1.5);
    _ = try builder.buildFptosi(i64_ty, f); // cvttsd2si rax, xmm0
    const f32v = try builder.buildFptrunc(f32_ty, f); // movsd load; cvtsd2ss; movss store
    _ = try builder.buildFpext(f64_ty, f32v); // movss load; cvtss2sd; movsd store
    _ = try builder.buildFptosi(i64_ty, f32v); // cvttss2si rax, xmm0
    _ = try builder.buildRet(iv);

    var cg = CodeGen.init(std.testing.allocator, &module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();
    const text = input.text;

    // cvtsi2sd xmm0, qword [rbp+disp32]
    try std.testing.expect(std.mem.indexOf(u8, text, &[_]u8{ 0xf2, 0x48, 0x0f, 0x2a, 0x85 }) != null);
    // cvtsi2ss xmm0, qword [rbp+disp32]
    try std.testing.expect(std.mem.indexOf(u8, text, &[_]u8{ 0xf3, 0x48, 0x0f, 0x2a, 0x85 }) != null);
    // cvttsd2si rax, xmm0
    try std.testing.expect(std.mem.indexOf(u8, text, &[_]u8{ 0xf2, 0x48, 0x0f, 0x2c, 0xc0 }) != null);
    // cvttss2si rax, xmm0
    try std.testing.expect(std.mem.indexOf(u8, text, &[_]u8{ 0xf3, 0x48, 0x0f, 0x2c, 0xc0 }) != null);
    // movsd xmm0, [rbp+disp32] / movss xmm0, [rbp+disp32]
    try std.testing.expect(std.mem.indexOf(u8, text, &[_]u8{ 0xf2, 0x0f, 0x10, 0x85 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, &[_]u8{ 0xf3, 0x0f, 0x10, 0x85 }) != null);
    // cvtsd2ss xmm0, xmm0 / cvtss2sd xmm0, xmm0
    try std.testing.expect(std.mem.indexOf(u8, text, &[_]u8{ 0xf2, 0x0f, 0x5a, 0xc0 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, &[_]u8{ 0xf3, 0x0f, 0x5a, 0xc0 }) != null);
    // movss [rbp+disp32], xmm0 / movsd [rbp+disp32], xmm0
    try std.testing.expect(std.mem.indexOf(u8, text, &[_]u8{ 0xf3, 0x0f, 0x11, 0x85 }) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, &[_]u8{ 0xf2, 0x0f, 0x11, 0x85 }) != null);
}
