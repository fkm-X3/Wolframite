//! `disasm` — Tungsten-aware disassembler for object files.
//!
//! Parses a Tungsten-emitted relocatable object (ELF64 on Linux, PE/COFF on
//! Windows) and disassembles each `.text` function, annotating function
//! symbols, relocation sites, and raw instruction bytes.
//!
//! Reuses the x86-64 decoder from `check_codegen.zig` and the `ferro_reader`
//! object reader, so no ELF/PE parsing is re-implemented here.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ferro_types = @import("ferro_types.zig");
const Object = ferro_types.Object;
const Section = ferro_types.Section;
const Relocation = ferro_types.Relocation;
const RelocKind = ferro_types.RelocKind;
const check_codegen = @import("check_codegen.zig");
const codegen = @import("codegen.zig");
const ir = @import("ir.zig");
const obj_elf = @import("obj_elf.zig");
const obj_pe = @import("obj_pe.zig");
const ferro = @import("ferro.zig");
const DecodedInstruction = check_codegen.DecodedInstruction;
const decodeInstruction = check_codegen.decodeInstruction;

pub const DisasmError = error{
    ObjectReadFailed,
    NoTextSection,
};

/// Function symbol recorded in .text: name, offset within .text, size in bytes.
const FuncSym = struct {
    name: []const u8,
    offset: u64,
    size: u64,
};

/// A single annotated instruction line.
pub const InstLine = struct {
    /// Byte offset within `.text`.
    offset: u64,
    /// Hex bytes of the instruction.
    bytes: []const u8,
    /// Disassembly mnemonic + operands (text form).
    text: []const u8,
    /// Inline annotation (relocation target), or empty.
    annotation: []const u8,
};

/// One function's disassembly.
pub const FuncDisasm = struct {
    name: []const u8,
    offset: u64,
    size: u64,
    lines: std.ArrayList(InstLine),
    pub fn deinit(self: *FuncDisasm, gpa: Allocator) void {
        gpa.free(self.name);
        for (self.lines.items) |*l| {
            gpa.free(l.text);
            gpa.free(l.annotation);
            gpa.free(l.bytes);
        }
        self.lines.deinit(gpa);
    }
};

/// Full disassembly report: one entry per `.text` function.
pub const Report = struct {
    funcs: std.ArrayList(FuncDisasm),
    pub fn deinit(self: *Report, gpa: Allocator) void {
        for (self.funcs.items) |*f| f.deinit(gpa);
        self.funcs.deinit(gpa);
    }
};

/// Disassemble every `.text` function in `obj`. Returns a `Report` the caller
/// must deinit.
pub fn disassembleObject(gpa: Allocator, obj: *const Object) !Report {
    const text_sec = findSection(obj, ".text") orelse return error.NoTextSection;
    const text = text_sec.content;

    // Build function map: symbol name -> (offset, size) within .text.
    var funcs = std.ArrayList(FuncSym).empty;
    for (obj.symbols.items) |sym| {
        if (sym.section == null) continue;
        if (!std.mem.eql(u8, sym.section.?, ".text")) continue;
        if (sym.name.len == 0 or sym.name[0] == '.') continue;
        if (std.mem.startsWith(u8, sym.name, codegen.table_switch_symbol_prefix)) continue;
        try funcs.append(gpa, .{ .name = sym.name, .offset = sym.value, .size = sym.size });
    }
    defer funcs.deinit(gpa);
    std.mem.sort(FuncSym, funcs.items, {}, byOffset);

    var tables = std.ArrayList(FuncSym).empty;
    for (obj.symbols.items) |sym| {
        if (sym.section == null) continue;
        if (!std.mem.eql(u8, sym.section.?, ".text")) continue;
        if (!std.mem.startsWith(u8, sym.name, codegen.table_switch_symbol_prefix)) continue;
        try tables.append(gpa, .{ .name = sym.name, .offset = sym.value, .size = sym.size });
    }
    defer tables.deinit(gpa);
    std.mem.sort(FuncSym, tables.items, {}, byOffset);

    // Collect .text relocations for inline annotation (linear scan per
    // instruction keeps the code simple and avoids a second index structure).
    var text_relocs = std.ArrayList(Relocation).empty;
    defer text_relocs.deinit(gpa);
    for (obj.relocations.items) |rel| {
        if (rel.section_idx == 1) {
            try text_relocs.append(gpa, rel);
        }
    }

    var report = Report{ .funcs = .empty };
    errdefer report.deinit(gpa);

    var pc: u64 = 0;
    while (pc < text.len) {
        const func = findFuncAt(funcs.items, pc);
        if (func == null) {
            if (findFuncAt(tables.items, pc)) |table| {
                if (table.offset == pc) {
                    try report.funcs.append(gpa, .{
                        .name = try gpa.dupe(u8, table.name),
                        .offset = table.offset,
                        .size = table.size,
                        .lines = .empty,
                    });
                    const table_lines = &report.funcs.items[report.funcs.items.len - 1].lines;
                    try table_lines.append(gpa, .{
                        .offset = table.offset,
                        .bytes = try gpa.dupe(u8, text[table.offset..][0..@intCast(table.size)]),
                        .text = try std.fmt.allocPrint(gpa, "table_switch[{d}] (signed rel32)", .{table.size / 4}),
                        .annotation = try gpa.dupe(u8, ""),
                    });
                    pc += table.size;
                    continue;
                }
            }
        }
        const func_name = if (func) |f| f.name else "";
        const func_end = if (func) |f| @min(f.offset + f.size, text.len) else text.len;

        // report owns this FuncDisasm from the start, so any error is cleaned
        // up by report.deinit via the errdefer above.
        try report.funcs.append(gpa, .{
            .name = try gpa.dupe(u8, func_name),
            .offset = if (func) |f| f.offset else pc,
            .size = if (func) |f| f.size else func_end - pc,
            .lines = .empty,
        });
        const fd = &report.funcs.items[report.funcs.items.len - 1];

        var cur: u64 = pc;
        while (cur < func_end) {
            const decoded = if (decodeInstruction(text[cur..])) |d| d else |_| {
                try fd.lines.append(gpa, .{
                    .offset = cur,
                    .bytes = try gpa.dupe(u8, text[cur..func_end]),
                    .text = try gpa.dupe(u8, "<undecodable>"),
                    .annotation = try gpa.dupe(u8, ""),
                });
                cur = func_end; // advance past so we don't loop forever
                break;
            };
            const inst_bytes = text[cur .. cur + @as(usize, decoded.len)];
            const mnemonic = try mnemonicText(gpa, decoded);

            const annotation = try relocAnnotationFor(gpa, text_relocs.items, cur, @as(u64, decoded.len));

            try fd.lines.append(gpa, .{
                .offset = cur,
                .bytes = try gpa.dupe(u8, inst_bytes),
                .text = mnemonic,
                .annotation = annotation,
            });
            cur += @as(u64, decoded.len);
        }

        pc = cur;
    }

    return report;
}

/// Build the inline relocation annotation string for all relocations at
/// `offset`, or an empty string when none apply.
fn relocAnnotationFor(gpa: Allocator, relocs: []const Relocation, offset: u64, inst_len: u64) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(gpa);
    var first = true;
    for (relocs) |rel| {
        if (rel.offset < offset or rel.offset >= offset + inst_len) continue;
        if (!first) try out.appendSlice(gpa, ", ");
        first = false;
        const s = try std.fmt.allocPrint(gpa, "{s} {s} +{d}", .{ relocKindName(rel.kind), rel.symbol, rel.addend });
        defer gpa.free(s);
        try out.appendSlice(gpa, s);
    }
    if (first) return try gpa.dupe(u8, "");
    return try out.toOwnedSlice(gpa);
}

fn relocKindName(kind: RelocKind) []const u8 {
    return switch (kind) {
        .pc32 => "PC32",
        .addr64 => "ADDR64",
        .abs32 => "ABS32",
        .secrel32 => "SECREL32",
        .tpoff32 => "TPOFF32",
    };
}

fn byOffset(_: void, a: FuncSym, b: FuncSym) bool {
    return a.offset < b.offset;
}

fn findSection(obj: *const Object, name: []const u8) ?*const Section {
    for (obj.sections.items) |*sec| {
        if (std.mem.eql(u8, sec.name, name)) return sec;
    }
    return null;
}

fn findFuncAt(funcs: []const FuncSym, pc: u64) ?*const FuncSym {
    var lo: usize = 0;
    var hi = funcs.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        const f = funcs[mid];
        if (pc < f.offset) {
            hi = mid;
        } else if (pc >= f.offset + f.size) {
            lo = mid + 1;
        } else {
            return &funcs[mid];
        }
    }
    return null;
}

fn mnemonicText(gpa: Allocator, d: DecodedInstruction) ![]const u8 {
    if (!d.has_rex and d.opcode == 0xcc and d.opcode2 == 0) {
        return gpa.dupe(u8, "int3");
    }
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(gpa);
    if (d.has_rex) {
        const s = try std.fmt.allocPrint(gpa, "{x} ", .{d.rex});
        defer gpa.free(s);
        try out.appendSlice(gpa, s);
    }
    const s0 = try std.fmt.allocPrint(gpa, "{x}", .{d.opcode});
    defer gpa.free(s0);
    try out.appendSlice(gpa, s0);
    if (d.opcode2 != 0) {
        const s2 = try std.fmt.allocPrint(gpa, " {x}", .{d.opcode2});
        defer gpa.free(s2);
        try out.appendSlice(gpa, s2);
    }
    if (d.has_modrm) {
        const s3 = try std.fmt.allocPrint(gpa, " {x}", .{d.modrm});
        defer gpa.free(s3);
        try out.appendSlice(gpa, s3);
    }
    if (d.has_sib) {
        const s4 = try std.fmt.allocPrint(gpa, " {x}", .{d.sib});
        defer gpa.free(s4);
        try out.appendSlice(gpa, s4);
    }
    if (d.disp_len > 0) {
        const s5 = try std.fmt.allocPrint(gpa, " disp{d}={d}", .{ d.disp_len, d.disp });
        defer gpa.free(s5);
        try out.appendSlice(gpa, s5);
    }
    if (d.imm_len > 0) {
        const s6 = try std.fmt.allocPrint(gpa, " imm{d}={x}", .{ d.imm_len, d.imm });
        defer gpa.free(s6);
        try out.appendSlice(gpa, s6);
    }
    return try out.toOwnedSlice(gpa);
}

test "disasm renders trap as int3" {
    const decoded = try decodeInstruction(&.{0xcc});
    const text = try mnemonicText(std.testing.allocator, decoded);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("int3", text);
}

fn expectTableSwitch(report: *const Report) !void {
    var saw_table = false;
    for (report.funcs.items) |function| {
        try std.testing.expect(function.name.len == 0 or function.name[0] != '.');
        if (!std.mem.startsWith(u8, function.name, codegen.table_switch_symbol_prefix)) continue;
        saw_table = true;
        try std.testing.expectEqual(@as(u64, 12), function.size);
        try std.testing.expectEqual(@as(usize, 1), function.lines.items.len);
        try std.testing.expectEqualStrings("table_switch[3] (signed rel32)", function.lines.items[0].text);
    }
    try std.testing.expect(saw_table);
}

test "disasm renders native table switch data separately from code" {
    const gpa = std.testing.allocator;
    var module = ir.Module.empty;
    defer module.deinit(gpa);
    var builder = ir.Builder.init(gpa, &module);
    const i64_ty = try builder.addIntType(true, 64);
    const func = try builder.addFunction("pick", i64_ty, 1);
    builder.setCurrentFunction(func);
    const entry = try builder.appendBlock();
    var targets: [3]ir.BasicBlockIdx = undefined;
    for (0..targets.len) |i| targets[i] = try builder.appendBlock();
    builder.setCurrentBlock(entry);
    _ = try builder.buildTableSwitch(@as(ir.Value, @fromBackingInt(@intCast(0))), -1, &targets);
    for (targets, 0..) |target, i| {
        builder.setCurrentBlock(target);
        const value = try builder.buildIntConst(i64_ty, @as(i64, @intCast(i)) - 1);
        _ = try builder.buildRet(value);
    }

    var cg = codegen.CodeGen.init(gpa, &module);
    defer cg.deinit();
    const input = try cg.emitObjectModule();
    var writer = obj_elf.Writer.init(gpa);
    defer writer.deinit();
    const bytes = try writer.writeObject(input);
    defer gpa.free(bytes);

    const path = "disasm_table_switch_test.o";
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    var object = try ferro.readObject(std.testing.io, gpa, path);
    defer {
        object.deinit(gpa);
        std.Io.Dir.cwd().deleteFile(std.testing.io, path) catch {};
    }

    var report = try disassembleObject(gpa, &object);
    defer report.deinit(gpa);
    try expectTableSwitch(&report);

    var check = try check_codegen.checkObject(gpa, &object);
    defer check.deinit(gpa);
    for (check.violations.items) |violation| {
        std.debug.print("violation in {s} at {d}: {s}\n", .{ violation.function, violation.offset, violation.message });
    }
    try std.testing.expectEqual(@as(usize, 0), check.violations.items.len);

    const pe_syms_ptr: [*]const obj_pe.Symbol = @ptrCast(input.symbols.ptr);
    const pe_relocs_ptr: [*]const obj_pe.Reloc = @ptrCast(input.relocs.ptr);
    var pe_writer = obj_pe.Writer.init(gpa);
    defer pe_writer.deinit();
    const pe_bytes = try pe_writer.writeObject(.{
        .text = input.text,
        .data = input.data,
        .bss_size = input.bss_size,
        .symbols = pe_syms_ptr[0..input.symbols.len],
        .relocs = pe_relocs_ptr[0..input.relocs.len],
    });
    defer gpa.free(pe_bytes);

    const pe_path = "disasm_table_switch_test.obj";
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = pe_path, .data = pe_bytes });
    var pe_object = try ferro.readObject(std.testing.io, gpa, pe_path);
    defer {
        pe_object.deinit(gpa);
        std.Io.Dir.cwd().deleteFile(std.testing.io, pe_path) catch {};
    }
    var pe_report = try disassembleObject(gpa, &pe_object);
    defer pe_report.deinit(gpa);
    try expectTableSwitch(&pe_report);

    var pe_check = try check_codegen.checkObject(gpa, &pe_object);
    defer pe_check.deinit(gpa);
    for (pe_check.violations.items) |violation| {
        std.debug.print("violation in {s} at {d}: {s}\n", .{ violation.function, violation.offset, violation.message });
    }
    try std.testing.expectEqual(@as(usize, 0), pe_check.violations.items.len);
}
