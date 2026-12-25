const std = @import("std");
const ir = @import("../../ir/mod.zig");
const types = @import("../../ir/types.zig");
const builder_mod = @import("../../ir/builder.zig");
const parser = @import("parser.zig");
const syntax = @import("syntax.zig");
const support = @import("lower_support.zig");
const inst_mod = @import("lower_inst.zig");

const Type = types.Type;
const Value = ir.Value;
const Block = ir.Block;
const Function = ir.Function;
const Module = ir.Module;
const Error = support.Error;
const Env = support.Env;

pub const max_data_size: usize = 1 << 28;

const PhiInfo = struct {
    target: *Block,
    param: *Value,
    ty: *const Type,
    incoming: []const parser.PhiIncoming,
};

pub fn lowerModule(module: *Module, ast: parser.Module, temp: std.mem.Allocator) Error!void {
    try lowerData(module, ast.data, temp);
    try createFunctions(module, ast.functions, temp);
    try markThreadLocals(module, ast.thread_symbols);

    for (ast.functions) |func| {
        try lowerFunction(module, func, temp);
    }
}

fn markThreadLocals(module: *Module, names: []const []const u8) Error!void {
    const i8_ty = try module.ctx.typeInt(8);
    for (names) |name| {
        const global = module.global_map.get(name) orelse try module.createGlobal(name, i8_ty, true);
        global.thread_local = true;
    }
}

fn lowerData(module: *Module, data_list: []const parser.Data, temp: std.mem.Allocator) Error!void {
    const ctx = module.ctx;
    const i8_ty = try ctx.typeInt(8);

    for (data_list) |def| {
        var bytes: std.ArrayList(u8) = .empty;
        var alignment: u32 = def.alignment orelse 1;
        var relocs: std.ArrayList(ir.GlobalReloc) = .empty;

        for (def.items) |item| {
            switch (item) {
                .scalar => |scalar| {
                    const width = try appendScalar(ctx, temp, &bytes, scalar);
                    const width_align: u32 = @intCast(width);
                    alignment = @max(alignment, width_align);
                },
                .string => |raw| {
                    try appendDecodedString(temp, &bytes, raw);
                },
                .address => |address| {
                    try relocs.append(temp, .{
                        .offset = @intCast(bytes.items.len),
                        .symbol = address.symbol,
                        .addend = std.math.cast(i64, address.offset) orelse return error.DataTooLarge,
                    });
                    try appendZeroPadding(temp, &bytes, 8);
                    alignment = @max(alignment, 8);
                },
                .zeros => |count| {
                    if (count > max_data_size) return error.DataTooLarge;
                    const extra: usize = @intCast(count);
                    try appendZeroPadding(temp, &bytes, extra);
                },
                .align_ => |a| {
                    const current = bytes.items.len;
                    const align_size: usize = a;
                    const padded = std.math.add(usize, current, align_size - 1) catch return error.DataTooLarge;
                    const aligned = padded & ~(align_size - 1);
                    if (aligned > max_data_size) return error.DataTooLarge;
                    try bytes.resize(temp, aligned);
                    @memset(bytes.items[current..], 0);
                    alignment = @max(alignment, a);
                },
            }
        }

        if (bytes.items.len == 0) return error.EmptyData;
        if (bytes.items.len > max_data_size) return error.DataTooLarge;
        if (module.global_map.contains(def.name)) return error.DuplicateGlobal;

        const lanes: u32 = @intCast(bytes.items.len);
        const global_ty = try ctx.typeVector(lanes, i8_ty, false);
        const global = try module.createGlobal(def.name, global_ty, false);
        global.is_const = false;
        global.is_extern = false;
        global.linkage = if (def.exported) .exported else .local;
        global.alignment = alignment;
        global.init = try ctx.alloc.dupe(u8, bytes.items);
        for (relocs.items) |reloc| {
            try global.addReloc(reloc);
        }
    }
}

fn appendScalar(
    ctx: *ir.Context,
    alloc: std.mem.Allocator,
    bytes: *std.ArrayList(u8),
    scalar: parser.Scalar,
) Error!usize {
    switch (scalar.ty) {
        .b, .h, .w, .l => {
            const value = switch (scalar.value) {
                .int => |v| v,
                else => return error.TypeMismatch,
            };
            const width: usize = switch (scalar.ty) {
                .b => 1,
                .h => 2,
                .w => 4,
                .l => 8,
                else => unreachable,
            };
            const raw: u128 = @bitCast(value);
            try appendLittle(alloc, bytes, raw, width);
            return width;
        },
        .s, .d => {
            const width: usize = if (scalar.ty == .s) 4 else 8;
            const float_ty = try syntax.mapType(ctx, scalar.ty);
            const bits: u64 = switch (scalar.value) {
                .float => |text| try syntax.parseFloatBits(float_ty, text),
                .int => |v| blk: {
                    const raw: u128 = @bitCast(v);
                    break :blk @truncate(raw);
                },
                else => return error.TypeMismatch,
            };
            try appendLittle(alloc, bytes, @as(u128, bits), width);
            return width;
        },
    }
}

fn appendLittle(
    alloc: std.mem.Allocator,
    bytes: *std.ArrayList(u8),
    value: u128,
    width: usize,
) Error!void {
    var i: usize = 0;
    while (i < width) : (i += 1) {
        const shift: u7 = @intCast(i * 8);
        try bytes.append(alloc, @truncate(value >> shift));
    }
}

fn appendZeroPadding(alloc: std.mem.Allocator, bytes: *std.ArrayList(u8), count: usize) Error!void {
    const new_len = std.math.add(usize, bytes.items.len, count) catch return error.DataTooLarge;
    if (new_len > max_data_size) return error.DataTooLarge;
    const old_len = bytes.items.len;
    try bytes.resize(alloc, new_len);
    @memset(bytes.items[old_len..], 0);
}

fn appendDecodedString(alloc: std.mem.Allocator, bytes: *std.ArrayList(u8), raw: []const u8) Error!void {
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c != '\\') {
            try bytes.append(alloc, c);
            i += 1;
            continue;
        }

        i += 1;
        if (i >= raw.len) return error.InvalidEscape;
        const esc = raw[i];
        i += 1;

        switch (esc) {
            'a' => try bytes.append(alloc, 0x07),
            'b' => try bytes.append(alloc, 0x08),
            'f' => try bytes.append(alloc, 0x0c),
            'n' => try bytes.append(alloc, 0x0a),
            'r' => try bytes.append(alloc, 0x0d),
            't' => try bytes.append(alloc, 0x09),
            'v' => try bytes.append(alloc, 0x0b),
            '\\' => try bytes.append(alloc, '\\'),
            '"' => try bytes.append(alloc, '"'),
            '\'' => try bytes.append(alloc, '\''),
            '?' => try bytes.append(alloc, '?'),
            'x' => {
                var value: u8 = 0;
                var digits: usize = 0;
                while (i < raw.len and digits < 2) : (digits += 1) {
                    const digit = hexDigit(raw[i]) orelse break;
                    value = value *% 16 +% digit;
                    i += 1;
                }
                if (digits == 0) return error.InvalidEscape;
                try bytes.append(alloc, value);
            },
            '0'...'7' => {
                var value: u8 = esc - '0';
                var digits: usize = 1;
                while (i < raw.len and digits < 3) : (digits += 1) {
                    const ch = raw[i];
                    if (ch < '0' or ch > '7') break;
                    value = value *% 8 +% (ch - '0');
                    i += 1;
                }
                try bytes.append(alloc, value);
            },
            else => return error.InvalidEscape,
        }
    }
}

fn hexDigit(c: u8) ?u8 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

fn createFunctions(
    module: *Module,
    functions: []const parser.Function,
    temp: std.mem.Allocator,
) Error!void {
    const ctx = module.ctx;
    for (functions) |func| {
        if (module.findFunction(func.name) != null) return error.DuplicateFunction;

        const ret_ty = if (func.ret) |bt|
            try syntax.mapType(ctx, bt)
        else
            try ctx.typeVoid();

        const param_types = try temp.alloc(*const Type, func.params.len);
        for (func.params, 0..) |param, i| {
            param_types[i] = try syntax.mapType(ctx, param.ty);
        }

        const created = try module.createFunction(func.name, .c, param_types, ret_ty);
        created.variadic = func.variadic;
        created.linkage = if (func.exported) .exported else .local;
    }
}

fn lowerFunction(module: *Module, ast_fn: parser.Function, temp: std.mem.Allocator) Error!void {
    const func = module.findFunction(ast_fn.name) orelse return error.UndefinedFunction;
    const ctx = module.ctx;

    if (ast_fn.blocks.len == 0) return error.MissingBlock;
    if (ast_fn.params.len != func.params.items.len) return error.InvalidType;

    var locals = std.StringHashMap(*Value).init(temp);
    for (ast_fn.params, 0..) |param, i| {
        if (locals.contains(param.name)) return error.DuplicateValue;
        const param_value = func.params.items[i];
        param_value.name = try ctx.alloc.dupe(u8, param.name);
        try locals.put(param.name, param_value);
    }

    const ir_blocks = try temp.alloc(*Block, ast_fn.blocks.len);
    var block_map = std.StringHashMap(*Block).init(temp);
    for (ast_fn.blocks, 0..) |ast_block, i| {
        if (block_map.contains(ast_block.name)) return error.DuplicateBlock;
        const block = try func.createBlock(ast_block.name);
        ir_blocks[i] = block;
        try block_map.put(ast_block.name, block);
    }

    const phis_by_block = try temp.alloc(std.ArrayList(*PhiInfo), ir_blocks.len);
    for (phis_by_block) |*list| {
        list.* = .empty;
    }

    for (ast_fn.blocks, 0..) |ast_block, bi| {
        const block = ir_blocks[bi];
        var seen_non_phi = false;

        for (ast_block.insts) |inst| {
            if (!syntax.eq(inst.op, "phi")) {
                seen_non_phi = true;
                continue;
            }
            if (seen_non_phi) return error.InvalidPhiPlacement;

            const result_name = inst.result orelse return error.InvalidPhiPlacement;
            const phi_ty = try syntax.mapType(ctx, inst.ty orelse return error.InvalidType);
            if (locals.contains(result_name)) return error.DuplicateValue;

            const param = try block.addParam(phi_ty, result_name);
            try locals.put(result_name, param);

            const info = try temp.create(PhiInfo);
            info.* = .{
                .target = block,
                .param = param,
                .ty = phi_ty,
                .incoming = inst.phi,
            };
            try phis_by_block[bi].append(temp, info);

            for (inst.phi, 0..) |incoming, incoming_i| {
                if (!block_map.contains(incoming.label)) return error.UndefinedBlock;
                for (inst.phi[0..incoming_i]) |previous| {
                    if (std.mem.eql(u8, previous.label, incoming.label)) {
                        return error.DuplicatePhiPredecessor;
                    }
                }
            }
        }
    }

    var b = try builder_mod.FunctionBuilder.init(func);
    var env = Env{
        .func = func,
        .b = &b,
        .temp = temp,
        .locals = &locals,
        .blocks = &block_map,
    };

    for (ast_fn.blocks, 0..) |ast_block, bi| {
        const block = ir_blocks[bi];
        b.at(block);

        for (ast_block.insts) |inst| {
            if (syntax.eq(inst.op, "phi")) continue;
            if (block.last) |last| {
                if (last.isTerminator()) return error.BlockTerminated;
            }
            try inst_mod.lowerInst(&env, block, inst);
        }

        if (block.last == null or !block.last.?.isTerminator()) {
            if (bi + 1 < ir_blocks.len) {
                _ = try b.br(ir_blocks[bi + 1]);
            } else {
                return error.MissingTerminator;
            }
        }
    }

    for (ast_fn.blocks, 0..) |ast_block, bi| {
        const block = ir_blocks[bi];
        const term = block.last orelse return error.MissingTerminator;

        switch (term.extra) {
            .br => |*edge| {
                try fillEdge(&env, block, edge, ast_block.name, phis_by_block);
            },
            .brif => |*info| {
                try fillEdge(&env, block, &info.then_edge, ast_block.name, phis_by_block);
                try fillEdge(&env, block, &info.else_edge, ast_block.name, phis_by_block);
            },
            else => {},
        }
    }
}

fn fillEdge(
    env: *Env,
    pred_block: *Block,
    edge: *ir.Edge,
    pred_name: []const u8,
    phis_by_block: []const std.ArrayList(*PhiInfo),
) Error!void {
    const target_bi: usize = @intCast(edge.block.id);
    if (target_bi >= phis_by_block.len) return error.InvalidEdge;

    const phis = phis_by_block[target_bi].items;
    if (edge.args.len != phis.len) return error.InvalidEdge;

    for (phis, 0..) |phi, i| {
        const incoming = findIncoming(phi.incoming, pred_name) orelse return error.MissingPhiIncoming;
        const value = try env.resolveOperand(pred_block, incoming, phi.ty);
        if (!value.ty.eql(phi.ty)) return error.TypeMismatch;
        edge.args[i] = value;
    }
}

fn findIncoming(incoming: []const parser.PhiIncoming, pred_name: []const u8) ?parser.Operand {
    for (incoming) |entry| {
        if (std.mem.eql(u8, entry.label, pred_name)) return entry.value;
    }
    return null;
}
