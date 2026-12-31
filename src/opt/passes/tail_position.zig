const std = @import("std");
const ir = @import("../../ir/mod.zig");
const edit = @import("../../ir/edit.zig");
const verifier = @import("../../ir/verifier.zig");

const Value = ir.Value;
const Function = ir.Function;

// NOTE: what a sibling call may pass in registers on every target.
const max_int_arguments = 6;
const max_float_arguments = 8;

// NOTE: calls to these may come back a second time, into a frame a tail call would have released.
const returning_twice = [_][]const u8{ "setjmp", "_setjmp", "sigsetjmp", "__sigsetjmp", "savectx", "vfork", "getcontext" };

// NOTE: both arms of `?:` jump to one block that returns, which hides that a call before the jump is in
// tail position. Turns such a jump into the return.
pub fn returnFromJump(func: *Function, jump: *Value) !bool {
    if (jump.op != .br) return false;

    const edge = jump.extra.br;
    const ret = edge.block.first orelse return false;
    if (ret.op != .ret or ret != edge.block.last.?) return false;

    const operands = try func.module.ctx.alloc.alloc(*Value, ret.operands.len);
    for (ret.operands, operands) |returned, *operand| {
        const index = std.mem.indexOfScalar(*Value, edge.block.params.items, returned);
        operand.* = if (index) |i| edge.args[i].? else returned;
    }
    jump.op = .ret;
    jump.operands = operands;
    jump.extra = .none;
    return true;
}

// NOTE: makes every call whose result is returned at once a jump that reuses the caller's frame. It runs
// last, since no function holding a tail call is inlined.
pub fn markSiblingCalls(module: *ir.Module) !void {
    for (module.functions.items) |func| {
        if (!mayLeaveFrame(func)) continue;

        var returned = false;
        for (func.blocks.items) |block| {
            const terminator = block.last orelse continue;
            const call = terminator.prev orelse continue;
            if (call.op != .call or call.extra != .call) continue;
            if (!isSibling(func, call)) continue;

            if (try returnFromJump(func, terminator)) returned = true;
            if (!returnsResultOf(terminator, call)) continue;

            call.extra.call.tail = true;
        }
        if (returned) try edit.rebuildPreds(func);
    }
}

// NOTE: false when something may still point into the frame once the function has gone.
fn mayLeaveFrame(func: *const Function) bool {
    if (func.variadic or func.gc_strategy != null or !func.cc.isC()) return false;

    for (func.values.items) |value| {
        if (value.block == null) continue;
        if (value.secret or value.frame_state.len != 0) return false;

        switch (value.op) {
            .alloca, .frame_address, .stack_save, .asm_ => return false,
            .call => if (returnsTwice(value)) return false,
            else => {},
        }
    }
    return true;
}

fn returnsTwice(call: *const Value) bool {
    if (call.extra != .call) return false;

    const name = switch (call.extra.call.callee) {
        .function => |callee| callee.name,
        .symbol => |symbol| symbol,
        .indirect => return false,
    };
    for (returning_twice) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

fn isSibling(func: *Function, call: *Value) bool {
    const info = call.extra.call;
    if (info.tail or !info.cc.isC() or info.named_args != null) return false;
    if (info.args_abi.len != 0 or info.result_layout != null) return false;
    if (info.callee == .function and info.callee.function.variadic) return false;
    verifier.verifyCTailSignature(func, call, info) catch return false;

    const arguments = if (info.callee == .indirect) call.operands[1..] else call.operands;
    var ints: usize = 0;
    var floats: usize = 0;
    for (arguments) |argument| {
        if (argument.ty.isFloat()) {
            floats += 1;
        } else {
            ints += 1;
        }
    }
    return ints <= max_int_arguments and floats <= max_float_arguments;
}

fn returnsResultOf(terminator: *const Value, call: *const Value) bool {
    if (terminator.op != .ret) return false;
    if (call.ty.isVoid()) return terminator.operands.len == 0;
    return terminator.operands.len == 1 and terminator.operands[0] == call;
}
