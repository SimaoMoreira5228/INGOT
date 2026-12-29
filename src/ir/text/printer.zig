const std = @import("std");
const block_order = @import("../block_order.zig");
const ir = @import("../mod.zig");
const gc_text = @import("gc.zig");
const struct_text = @import("struct_text.zig");
const types = @import("../types.zig");
const bigint = @import("../bigint.zig");
const asm_text = @import("asm_text.zig");
const debug_text = @import("debug.zig");
const call_printer_mod = @import("call_printer.zig");

const Type = types.Type;

pub const Printer = struct {
    gpa: std.mem.Allocator,
    module: *ir.Module,
    out: std.ArrayList(u8) = .empty,

    pub fn write(self: *Printer, text: []const u8) !void {
        try self.out.appendSlice(self.gpa, text);
    }

    pub fn print(self: *Printer, comptime fmt: []const u8, args: anytype) !void {
        try self.out.print(self.gpa, fmt, args);
    }

    pub fn writeSpaces(self: *Printer, count: usize) !void {
        for (0..count) |_| {
            try self.out.append(self.gpa, ' ');
        }
    }

    fn valueName(self: *Printer, value: *const ir.Value, buf: []u8) []const u8 {
        _ = self;
        if (value.name) |name| {
            if (name.len > 0) return name;
        }
        return std.fmt.bufPrint(buf, "{d}", .{value.id}) catch "?";
    }

    fn blockName(self: *Printer, block: *const ir.Block, buf: []u8) []const u8 {
        _ = self;
        if (block.name) |name| {
            if (name.len > 0) return name;
        }
        return std.fmt.bufPrint(buf, "block{d}", .{block.id}) catch "block?";
    }

    pub fn writeType(self: *Printer, ty: *const Type) !void {
        var buf: [512]u8 = undefined;
        try self.write(ty.name(&buf));
    }

    pub fn writeOperand(self: *Printer, value: *const ir.Value) !void {
        var buf: [16]u8 = undefined;
        try self.print("%{s}", .{self.valueName(value, &buf)});
    }

    fn writeFlags(self: *Printer, flags: ir.Flags) !void {
        if (flags.nsw) try self.write(", nsw");
        if (flags.nuw) try self.write(", nuw");
        if (flags.exact) try self.write(", exact");
        if (flags.inbounds) try self.write(", inbounds");
        if (flags.nnan) try self.write(", nnan");
        if (flags.ninf) try self.write(", ninf");
        if (flags.nsz) try self.write(", nsz");
        if (flags.reassoc) try self.write(", reassoc");
        if (flags.contract) try self.write(", contract");
        if (flags.arcp) try self.write(", arcp");
        if (flags.volatile_) try self.write(", volatile");
    }

    fn writeAtomicInfo(self: *Printer, info: ir.AtomicInfo, include_failure: bool) !void {
        try self.print(", ordering {s}", .{orderingName(info.ordering)});
        if (include_failure) {
            try self.print(", failure {s}", .{orderingName(info.failure_ordering)});
        }
        try self.writeMemory(info.memory);
    }

    fn writeMemory(self: *Printer, mem: ir.MemoryInfo) !void {
        try self.print(", align {d}", .{mem.alignment});
        if (mem.volatile_) try self.write(", volatile");
        if (mem.alias_class != 0 and mem.alias_class < self.module.alias_names.items.len) {
            const name = self.module.alias_names.items[mem.alias_class];
            if (name.len > 0) try self.print(", class @{s}", .{name});
        }
        if (mem.scope != 0) {
            if (mem.scope_kind == .no_alias) {
                try self.print(", noalias {d}", .{mem.scope});
            } else {
                try self.print(", scope {d}", .{mem.scope});
            }
        }
    }

    fn writeEdge(self: *Printer, edge: ir.Edge) !void {
        var buf: [24]u8 = undefined;
        try self.write(self.blockName(edge.block, &buf));
        if (edge.args.len == 0) return;

        try self.write("(");
        for (edge.args, 0..) |maybe_arg, i| {
            if (i > 0) try self.write(", ");
            if (maybe_arg) |arg| try self.writeOperand(arg);
        }
        try self.write(")");
    }

    fn writeAll(self: *Printer) !void {
        const wrapped = self.module.name.len > 0;
        if (wrapped) {
            try self.print("module @{s} {{\n", .{self.module.name});
        }

        const indent: usize = if (wrapped) 2 else 0;
        for (self.module.source_files.items, 0..) |path, i| {
            try self.writeSpaces(indent);
            try self.print("file @{d} \"{s}\"\n", .{ i, path });
        }
        try debug_text.writeModule(self, indent);
        for (self.module.alias_names.items[1..], 1..) |name, id| {
            if (id >= self.module.alias_parents.items.len) continue;
            const parent = self.module.alias_parents.items[id];
            if (parent == 0) continue;
            if (parent >= self.module.alias_names.items.len) continue;
            try self.writeSpaces(indent);
            try self.print("alias @{s}: @{s}\n", .{ name, self.module.alias_names.items[parent] });
        }
        for (self.module.callconvs.items) |desc| {
            try self.writeCallConv(desc, indent);
        }
        for (self.module.gc_strategies.items) |strategy| {
            try gc_text.writeStrategy(self, strategy, indent);
        }
        for (self.module.layouts.items) |layout| {
            try struct_text.writeLayout(self, layout, indent);
        }
        for (self.module.functions.items) |func| {
            try self.writeFunction(func, indent);
        }
        for (self.module.globals.items) |global| {
            try self.writeGlobal(global, indent);
        }
        for (self.module.symbol_aliases.values()) |alias| {
            try self.writeSpaces(indent);
            try self.writeLinkage(alias.linkage);
            try self.writeVisibility(alias.visibility);
            try self.print("symbol_alias @{s} = @{s}\n", .{ alias.name, alias.target });
        }

        if (wrapped) try self.write("}\n");
    }

    fn writeRegList(self: *Printer, list: []const []const u8) !void {
        for (list) |reg| {
            try self.print(" {s}", .{reg});
        }
    }

    fn writeCallConv(self: *Printer, desc: *const ir.CallConvDesc, indent: usize) !void {
        try self.writeSpaces(indent);
        try self.print("callconv @{s} on {s} {{\n", .{ desc.name, desc.target.name() });

        const field_indent = indent + 2;
        try self.writeSpaces(field_indent);
        try self.write("args:");
        try self.writeRegList(desc.args);
        try self.write("\n");

        try self.writeSpaces(field_indent);
        try self.write("fp_args:");
        try self.writeRegList(desc.fp_args);
        try self.write("\n");

        try self.writeSpaces(field_indent);
        try self.write("returns:");
        try self.writeRegList(desc.returns);
        try self.write("\n");

        try self.writeSpaces(field_indent);
        try self.write("preserved:");
        if (desc.preserved.len == 0) {
            try self.write(" none");
        } else {
            try self.writeRegList(desc.preserved);
        }
        try self.write("\n");

        try self.writeSpaces(field_indent);
        if (desc.red_zone) {
            try self.print("stack: align {d}, red zone\n", .{desc.stack_align});
        } else {
            try self.print("stack: align {d}, no red zone\n", .{desc.stack_align});
        }

        try self.writeSpaces(indent);
        try self.write("}\n");
    }

    pub fn writeCallingConvention(self: *Printer, cc: ir.CallingConvention) !void {
        switch (cc) {
            .c => {},
            .custom => |name| try self.print(" callconv @{s}", .{name}),
            else => try self.print(" {s}", .{@tagName(cc)}),
        }
    }

    fn writeFunction(self: *Printer, func: *ir.Function, indent: usize) !void {
        try self.writeSpaces(indent);
        try self.writeLinkage(func.linkage);
        try self.writeVisibility(func.visibility);
        try self.write("func");
        try self.writeCallingConvention(func.cc);
        try self.print(" @{s}(", .{func.name});

        for (func.params.items, 0..) |param, i| {
            if (i > 0) try self.write(", ");
            var buf: [16]u8 = undefined;
            try self.print("%{s}: ", .{self.valueName(param, &buf)});
            if (param.secret) try self.write("secret ");
            try self.writeType(param.ty);
            if (param.extra == .param_abi) try struct_text.writeArgAbi(self, param.extra.param_abi);
        }
        if (func.variadic) try self.write(if (func.params.items.len == 0) "..." else ", ...");
        try self.write(") -> ");
        try self.writeType(func.ret_type);
        try struct_text.writeArgAbi(self, .{ .layout = func.ret_layout });
        if (func.gc_strategy) |strategy| {
            try self.print(" gc \"{s}\"", .{strategy});
        }
        if (func.inlining != .automatic) try self.print(" inline({s})", .{@tagName(func.inlining)});
        if (func.features.avx2) try self.write(" target(avx2)");
        if (func.used) try self.write(" used");
        if (func.section) |section| try self.print(" section \"{s}\"", .{section});
        try self.write(" {\n");

        try debug_text.writeFunction(self, func, indent + 2);
        const order = try block_order.definitionsFirst(self.gpa, func);
        defer self.gpa.free(order);
        for (order) |block| {
            try self.writeBlock(block, indent + 2);
        }

        try self.writeSpaces(indent);
        try self.write("}\n");
    }

    fn writeBlock(self: *Printer, block: *ir.Block, indent: usize) !void {
        try self.writeSpaces(indent);
        var buf: [24]u8 = undefined;
        try self.write(self.blockName(block, &buf));

        if (block.params.items.len > 0) {
            try self.write("(");
            for (block.params.items, 0..) |param, i| {
                if (i > 0) try self.write(", ");
                var pbuf: [16]u8 = undefined;
                try self.print("%{s}: ", .{self.valueName(param, &pbuf)});
                try self.writeType(param.ty);
            }
            try self.write(")");
        }
        try self.write(":\n");

        var current = block.first;
        while (current) |value| : (current = value.next) {
            try self.writeInstruction(value, indent + 2);
        }
    }

    fn writeInstruction(self: *Printer, value: *ir.Value, indent: usize) !void {
        try self.writeSpaces(indent);
        if (!value.ty.isVoid()) {
            var buf: [16]u8 = undefined;
            try self.print("%{s} = ", .{self.valueName(value, &buf)});
        }
        if (value.secret) try self.write("secret ");

        switch (value.op) {
            .param => {},
            .const_int => {
                try self.write("const.");
                try self.writeType(value.ty);
                const bytes = switch (value.extra) {
                    .int_const => |b| b,
                    else => return error.InvalidExtra,
                };
                const decimal = try bigint.formatIntDecimal(self.gpa, value.ty, bytes);
                defer self.gpa.free(decimal);
                try self.write(" ");
                try self.write(decimal);
            },
            .const_float => {
                try self.write("const.");
                try self.writeType(value.ty);
                try self.print(" 0x{x}", .{value.extra.float_const});
            },
            .const_null => {
                try self.write("const.null ");
                try self.writeType(value.ty);
            },
            .add, .sub, .mul, .umulh, .udiv, .sdiv, .urem, .srem, .and_, .or_, .xor, .shl, .lshr, .ashr, .fadd, .fsub, .fmul, .fdiv => {
                try self.write(opName(value.op));
                try self.write(".");
                try self.writeType(value.ty);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeOperand(value.operands[1]);
                try self.writeFlags(value.flags);
            },
            .udiv_safe, .sdiv_safe, .urem_safe, .srem_safe => {
                const root = switch (value.op) {
                    .udiv_safe => "udiv",
                    .sdiv_safe => "sdiv",
                    .urem_safe => "urem",
                    .srem_safe => "srem",
                    else => unreachable,
                };
                try self.write(root);
                try self.write(".safe.");
                try self.writeType(value.ty);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeOperand(value.operands[1]);
                try self.writeFlags(value.flags);
            },
            .add_ovf_s,
            .add_ovf_u,
            .sub_ovf_s,
            .sub_ovf_u,
            .mul_ovf_s,
            .mul_ovf_u,
            => {
                const root = checkedRoot(value.op);
                try self.writeCheckedName(root, "ovf", checkedSigned(value.op));
                try self.writeType(value.ty.elems[0]);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeOperand(value.operands[1]);
                try self.writeFlags(value.flags);
            },
            .add_trap_s,
            .add_trap_u,
            .sub_trap_s,
            .sub_trap_u,
            .mul_trap_s,
            .mul_trap_u,
            => {
                const root = checkedRoot(value.op);
                try self.writeCheckedName(root, "trap", checkedSigned(value.op));
                try self.writeType(value.ty);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeOperand(value.operands[1]);
                try self.writeFlags(value.flags);
                try self.writeTrapSuffix(value.trap_code);
            },
            .check_bounds => {
                try self.write("check.bounds ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeOperand(value.operands[1]);
                try self.writeTrapSuffix(value.trap_code);
            },
            .check_null => {
                try self.write("check.null ");
                try self.writeOperand(value.operands[0]);
                try self.writeTrapSuffix(value.trap_code);
            },
            .trap => {
                try self.write("trap");
                if (value.trap_code != 0) try self.print(" {d}", .{value.trap_code});
            },
            .extract => {
                const index = switch (value.extra) {
                    .extract_index => |i| i,
                    else => return error.InvalidExtra,
                };
                try self.print("extract.{d} ", .{index});
                try self.writeOperand(value.operands[0]);
            },
            .vector_op => {
                const info = switch (value.extra) {
                    .vector => |extra| extra,
                    else => return error.InvalidExtra,
                };
                try self.print("vector.{s}.", .{@tagName(info.op)});
                if (info.op.immediateLimit() > 0) try self.print("{d}.", .{info.imm});
                try self.writeType(value.ty);
                try self.write(" ");
                for (value.operands, 0..) |operand, i| {
                    if (i > 0) try self.write(", ");
                    try self.writeOperand(operand);
                }
                try self.writeFlags(value.flags);
            },
            .splat => {
                try self.write("splat.");
                try self.writeType(value.ty);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
                try self.writeFlags(value.flags);
            },
            .insert => {
                const lane = switch (value.extra) {
                    .insert_lane => |index| index,
                    else => return error.InvalidExtra,
                };
                try self.print("insert.{d}.", .{lane});
                try self.writeType(value.ty);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeOperand(value.operands[1]);
                try self.writeFlags(value.flags);
            },
            .shuffle => {
                const mask = switch (value.extra) {
                    .shuffle => |indices| indices,
                    else => return error.InvalidExtra,
                };
                try self.write("shuffle.");
                try self.writeType(value.ty);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeOperand(value.operands[1]);
                try self.write(", [");
                for (mask, 0..) |lane, i| {
                    if (i > 0) try self.write(", ");
                    try self.print("{d}", .{lane});
                }
                try self.write("]");
                try self.writeFlags(value.flags);
            },
            .fneg, .fabs, .popcount, .byteswap, .ctz, .clz => {
                try self.write(opName(value.op));
                try self.write(".");
                try self.writeType(value.ty);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
                try self.writeFlags(value.flags);
            },
            .icmp, .fcmp => {
                try self.write(opName(value.op));
                try self.write(".");
                try self.write(@tagName(value.extra.cmp));
                try self.write(".");
                try self.writeType(value.operands[0].ty);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeOperand(value.operands[1]);
            },
            .sext, .zext, .trunc, .bitcast, .sitofp, .uitofp, .fptosi, .fptoui, .fpext, .fptrunc => {
                try self.write(opName(value.op));
                try self.write(".");
                try self.writeType(value.ty);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
            },
            .select => {
                try self.write("select ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeOperand(value.operands[1]);
                try self.write(", ");
                try self.writeOperand(value.operands[2]);
            },
            .freeze => {
                try self.write("freeze ");
                try self.writeOperand(value.operands[0]);
            },
            .ptradd => {
                try self.write("ptradd ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeOperand(value.operands[1]);
                try self.writeFlags(value.flags);
                if (value.extra == .inrange) {
                    if (value.extra.inrange == ir.inrange_end) {
                        try self.write(", inrange(end)");
                    } else {
                        try self.print(", inrange({d})", .{value.extra.inrange});
                    }
                }
            },
            .ref_derive => {
                try self.write("ref.derive ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeOperand(value.operands[1]);
            },
            .gc_load_ref => {
                try self.write("gc.load_ref ");
                try self.writeOperand(value.operands[0]);
            },
            .gc_store_ref => {
                try self.write("gc.store_ref ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeOperand(value.operands[1]);
            },
            .alloca => {
                try self.write("alloca.");
                try self.writeType(value.extra.alloca.elem_ty);
                if (value.operands.len == 1) {
                    try self.write(" ");
                    try self.writeOperand(value.operands[0]);
                }
                try self.print(", align {d}", .{value.extra.alloca.alignment});
            },
            .load => {
                try self.write("load.");
                try self.writeType(value.ty);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
                try self.writeMemory(value.extra.memory);
            },
            .store => {
                try self.write("store.");
                try self.writeType(value.operands[1].ty);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeOperand(value.operands[1]);
                try self.writeMemory(value.extra.memory);
            },
            .atomic_load => {
                try self.write("atomic.load.");
                try self.writeType(value.ty);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
                try self.writeAtomicInfo(value.extra.atomic, false);
            },
            .atomic_store => {
                try self.write("atomic.store.");
                try self.writeType(value.operands[1].ty);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeOperand(value.operands[1]);
                try self.writeAtomicInfo(value.extra.atomic, false);
            },
            .atomic_rmw => {
                const info = switch (value.extra) {
                    .atomic => |a| a,
                    else => return error.InvalidExtra,
                };
                try self.write("atomic.rmw.");
                try self.write(atomicRmwName(info.rmw_op));
                try self.write(".");
                try self.writeType(value.ty);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeOperand(value.operands[1]);
                try self.writeAtomicInfo(info, false);
            },
            .atomic_cmpxchg => {
                try self.write("atomic.cmpxchg.");
                try self.writeType(value.ty);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeOperand(value.operands[1]);
                try self.write(", ");
                try self.writeOperand(value.operands[2]);
                try self.writeAtomicInfo(value.extra.atomic, true);
            },
            .fence => {
                try self.write("fence.");
                try self.write(orderingName(value.extra.fence));
            },
            .call => try call_printer_mod.writeCall(self, value),
            .stack_save => try self.write("stack_save.ptr"),
            .frame_address => try self.write("frame_address.ptr"),
            .prefetch => {
                const info = value.extra.prefetch;
                try self.write(if (info.write) "prefetch.write." else "prefetch.read.");
                try self.write(([_][]const u8{ "0", "1", "2", "3" })[info.locality]);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
            },
            .asm_ => try asm_text.write(self, value),
            .stack_restore => {
                try self.write("stack_restore ");
                try self.writeOperand(value.operands[0]);
            },
            .va_start => {
                try self.write("va_start ");
                try self.writeOperand(value.operands[0]);
            },
            .va_arg => {
                try self.write("va_arg.");
                try self.writeType(value.ty);
                if (value.extra == .param_abi) try struct_text.writeArgAbi(self, value.extra.param_abi);
                try self.write(" ");
                try self.writeOperand(value.operands[0]);
            },
            .va_area => try self.write("va_area.ptr"),
            .global_addr => {
                try self.write("global.addr @");
                try self.write(value.extra.global.name);
            },
            .br => {
                try self.write("br ");
                try self.writeEdge(value.extra.br);
            },
            .brif => {
                try self.write("brif ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeEdge(value.extra.brif.then_edge);
                try self.write(", ");
                try self.writeEdge(value.extra.brif.else_edge);
            },
            .switch_ => {
                const info = value.extra.switch_;
                try self.write("switch ");
                try self.writeOperand(value.operands[0]);
                try self.write(", ");
                try self.writeEdge(info.default_edge);
                for (info.cases) |case| {
                    try self.print(", {d} ", .{case.value});
                    try self.writeEdge(case.edge);
                }
            },
            .ret => {
                try self.write("ret");
                for (value.operands, 0..) |operand, i| {
                    if (i == 0) try self.write(" ") else try self.write(", ");
                    try self.writeOperand(operand);
                }
            },
            .unreachable_ => try self.write("unreachable"),
            .safepoint_poll => try self.write("safepoint.poll"),
        }

        if (value.frame_state.len > 0) {
            try self.write(", frame_state(");
            for (value.frame_state, 0..) |operand, i| {
                if (i > 0) try self.write(", ");
                try self.writeOperand(operand);
            }
            try self.write(")");
        }
        if (value.source_loc) |loc| {
            try self.write(", ");
            try debug_text.writeLoc(self, loc);
        }

        try self.write("\n");
    }

    fn writeTrapSuffix(self: *Printer, trap_code: u16) !void {
        if (trap_code != 0) try self.print(", trap {d}", .{trap_code});
    }

    fn writeCheckedName(self: *Printer, root: []const u8, mode: []const u8, signed: bool) !void {
        try self.write(root);
        try self.write(".");
        try self.write(mode);
        try self.write(".");
        try self.write(if (signed) "s" else "u");
        try self.write(".");
    }

    fn writeLinkage(self: *Printer, linkage: ir.Linkage) !void {
        switch (linkage) {
            .exported => {},
            .local => try self.write("local "),
            .weak => try self.write("weak "),
            .available => try self.write("available "),
        }
    }

    fn writeVisibility(self: *Printer, visibility: ir.Visibility) !void {
        if (visibility == .default) return;
        try self.print("{s} ", .{@tagName(visibility)});
    }

    fn writeGlobal(self: *Printer, global: *ir.Global, indent: usize) !void {
        try self.writeSpaces(indent);
        try self.writeLinkage(global.linkage);
        try self.writeVisibility(global.visibility);
        if (global.thread_local) try self.write("thread_local ");
        if (global.is_const) try self.write("const ");
        if (global.is_extern) {
            try self.write("extern ");
        } else {
            try self.write("global ");
        }
        try self.print("@{s}: ", .{global.name});
        try self.writeType(global.ty);
        if (global.section) |section| try self.print(", section \"{s}\"", .{section});
        if (global.init) |init| {
            try self.write(" = ");
            try self.writeGlobalInit(global.ty, init);
        }
        if (global.alignment != 1) try self.print(", align {d}", .{global.alignment});
        for (global.relocs) |reloc| {
            try self.print(", reloc({d}, @{s}", .{ reloc.offset, reloc.symbol });
            if (reloc.addend != 0) try self.print(", {d}", .{reloc.addend});
            try self.write(")");
        }
        try self.write("\n");
    }

    fn writeGlobalInit(self: *Printer, ty: *const Type, init: []const u8) !void {
        if (ty.isInt()) {
            const canonical = try ir.canonicalIntConst(self.gpa, ty, init);
            defer self.gpa.free(canonical);
            const decimal = try bigint.formatIntDecimal(self.gpa, ty, canonical);
            defer self.gpa.free(decimal);
            try self.write(decimal);
            return;
        }
        var raw: u128 = 0;
        for (init, 0..) |byte, i| {
            if (i >= 16) break;
            raw |= @as(u128, byte) << @intCast(i * 8);
        }
        if (ty.isFloat()) {
            try self.print("0x{x}", .{@as(u64, @truncate(raw))});
        } else if (ty.isPointer()) {
            try self.print("0x{x}", .{@as(u64, @truncate(raw))});
        } else if (ty.isVector()) {
            try self.write("{ ");
            for (init, 0..) |byte, i| {
                if (i > 0) try self.write(", ");
                try self.print("0x{x}", .{byte});
            }
            try self.write(" }");
        } else {
            try self.write("zeroinitializer");
        }
    }
};

fn opName(op: ir.Op) []const u8 {
    return switch (op) {
        .and_ => "and",
        .or_ => "or",
        else => @tagName(op),
    };
}

fn orderingName(ordering: ir.MemoryOrdering) []const u8 {
    return @tagName(ordering);
}

fn atomicRmwName(op: ir.AtomicRmwOp) []const u8 {
    return switch (op) {
        .xchg => "xchg",
        .add => "add",
        .sub => "sub",
        .and_ => "and",
        .or_ => "or",
        .xor => "xor",
    };
}

fn checkedRoot(op: ir.Op) []const u8 {
    return switch (op) {
        .add_ovf_s, .add_ovf_u, .add_trap_s, .add_trap_u => "add",
        .sub_ovf_s, .sub_ovf_u, .sub_trap_s, .sub_trap_u => "sub",
        .mul_ovf_s, .mul_ovf_u, .mul_trap_s, .mul_trap_u => "mul",
        else => unreachable,
    };
}

fn checkedSigned(op: ir.Op) bool {
    return switch (op) {
        .add_ovf_s,
        .add_trap_s,
        .sub_ovf_s,
        .sub_trap_s,
        .mul_ovf_s,
        .mul_trap_s,
        => true,
        else => false,
    };
}

pub fn printModule(gpa: std.mem.Allocator, module: *ir.Module) ![]u8 {
    var printer = Printer{
        .gpa = gpa,
        .module = module,
    };
    errdefer printer.out.deinit(gpa);

    try printer.writeAll();
    return try printer.out.toOwnedSlice(gpa);
}
