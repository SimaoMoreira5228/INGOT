const std = @import("std");
const mir = @import("../../../src/mir/mod.zig");
const sched_model = @import("../../../src/sched/model.zig");
const x86_config = @import("../../../src/backend/x86_64/mir/config.zig");
const aarch64_config = @import("../../../src/backend/aarch64/mir/config.zig");
const riscv64_config = @import("../../../src/backend/riscv64/mir/config.zig");
const x86_encode = @import("x86_64_gen");
const aarch64_encode = @import("aarch64_gen");
const riscv64_encode = @import("riscv64_gen");

fn i64Type() mir.MirType {
    return .{ .kind = .int, .bits = 64 };
}

fn f64Type() mir.MirType {
    return .{ .kind = .float, .bits = 64 };
}

test "target schedule models consume generated metadata" {
    const load_inst = mir.Inst{ .op = .load, .ty = i64Type() };
    const mul_inst = mir.Inst{ .op = .mul, .ty = i64Type() };
    const div_inst = mir.Inst{ .op = .udiv, .ty = i64Type() };
    const fdiv_inst = mir.Inst{ .op = .fdiv, .ty = f64Type() };
    const call_inst = mir.Inst{ .op = .call, .ty = i64Type() };
    const brif_inst = mir.Inst{ .op = .brif, .ty = i64Type() };
    const add_inst = mir.Inst{ .op = .add, .ty = i64Type() };
    const store_inst = mir.Inst{ .op = .store, .ty = i64Type() };
    const vector_mul = mir.Inst{
        .op = .mul,
        .ty = .{ .kind = .vector, .bits = 32, .lanes = 4, .elem_kind = .int },
    };

    const x86_load = x86_config.schedule_model.schedule(&load_inst);
    try std.testing.expectEqual(x86_encode.instDesc(.MOV64rm).sched.latency, x86_load.latency);
    try std.testing.expectEqual(sched_model.Unit.mem, x86_load.unit);
    const x86_mul = x86_config.schedule_model.schedule(&mul_inst);
    try std.testing.expectEqual(x86_encode.instDesc(.IMUL64rr).sched.latency, x86_mul.latency);
    try std.testing.expectEqual(sched_model.Unit.mul, x86_mul.unit);
    const x86_div = x86_config.schedule_model.schedule(&div_inst);
    try std.testing.expectEqual(x86_encode.instDesc(.DIV64r).sched.latency, x86_div.latency);
    try std.testing.expectEqual(sched_model.Unit.div, x86_div.unit);
    const x86_fdiv = x86_config.schedule_model.schedule(&fdiv_inst);
    try std.testing.expectEqual(x86_encode.instDesc(.DIVSDrr).sched.latency, x86_fdiv.latency);
    try std.testing.expectEqual(sched_model.Unit.fp, x86_fdiv.unit);
    const x86_call = x86_config.schedule_model.schedule(&call_inst);
    try std.testing.expectEqual(x86_encode.instDesc(.CALLrel32).sched.latency, x86_call.latency);
    try std.testing.expectEqual(sched_model.Unit.call, x86_call.unit);
    const x86_brif = x86_config.schedule_model.schedule(&brif_inst);
    try std.testing.expectEqual(x86_encode.instDesc(.JCCrel32).sched.latency, x86_brif.latency);
    try std.testing.expectEqual(sched_model.Unit.branch, x86_brif.unit);
    const x86_add = x86_config.schedule_model.schedule(&add_inst);
    try std.testing.expectEqual(x86_encode.instDesc(.ADD64rr).sched.latency, x86_add.latency);
    const x86_store = x86_config.schedule_model.schedule(&store_inst);
    try std.testing.expectEqual(x86_encode.instDesc(.MOV64mr).sched.latency, x86_store.latency);
    const x86_vec_mul = x86_config.schedule_model.schedule(&vector_mul);
    try std.testing.expectEqual(x86_encode.instDesc(.PMULLD).sched.latency, x86_vec_mul.latency);

    const aarch64_load = aarch64_config.schedule_model.schedule(&load_inst);
    try std.testing.expectEqual(aarch64_encode.instDesc(.LDR64rt).sched.latency, aarch64_load.latency);
    try std.testing.expectEqual(sched_model.Unit.mem, aarch64_load.unit);
    const aarch64_mul = aarch64_config.schedule_model.schedule(&mul_inst);
    try std.testing.expectEqual(aarch64_encode.instDesc(.MUL64rr).sched.latency, aarch64_mul.latency);
    const aarch64_div = aarch64_config.schedule_model.schedule(&div_inst);
    try std.testing.expectEqual(aarch64_encode.instDesc(.UDIV64rr).sched.latency, aarch64_div.latency);
    const aarch64_fadd = aarch64_config.schedule_model.schedule(&mir.Inst{ .op = .fadd, .ty = f64Type() });
    try std.testing.expectEqual(aarch64_encode.instDesc(.FADD64rr).sched.latency, aarch64_fadd.latency);
    try std.testing.expectEqual(sched_model.Unit.fp, aarch64_fadd.unit);
    const aarch64_call = aarch64_config.schedule_model.schedule(&call_inst);
    try std.testing.expectEqual(aarch64_encode.instDesc(.BL).sched.latency, aarch64_call.latency);
    const aarch64_brif = aarch64_config.schedule_model.schedule(&brif_inst);
    try std.testing.expectEqual(aarch64_encode.instDesc(.BCC).sched.latency, aarch64_brif.latency);
    const aarch64_add = aarch64_config.schedule_model.schedule(&add_inst);
    try std.testing.expectEqual(aarch64_encode.instDesc(.ADD64rr).sched.latency, aarch64_add.latency);

    const riscv_load = riscv64_config.schedule_model.schedule(&load_inst);
    try std.testing.expectEqual(riscv64_encode.instDesc(.LD).sched.latency, riscv_load.latency);
    try std.testing.expectEqual(sched_model.Unit.mem, riscv_load.unit);
    const riscv_mul = riscv64_config.schedule_model.schedule(&mul_inst);
    try std.testing.expectEqual(riscv64_encode.instDesc(.MUL).sched.latency, riscv_mul.latency);
    try std.testing.expectEqual(sched_model.Unit.mul, riscv_mul.unit);
    const riscv_div = riscv64_config.schedule_model.schedule(&div_inst);
    try std.testing.expectEqual(riscv64_encode.instDesc(.DIVU).sched.latency, riscv_div.latency);
    try std.testing.expectEqual(sched_model.Unit.div, riscv_div.unit);
    const riscv_fadd = riscv64_config.schedule_model.schedule(&mir.Inst{ .op = .fadd, .ty = f64Type() });
    try std.testing.expectEqual(riscv64_encode.instDesc(.FADD64).sched.latency, riscv_fadd.latency);
    try std.testing.expectEqual(sched_model.Unit.fp, riscv_fadd.unit);
    const riscv_call = riscv64_config.schedule_model.schedule(&call_inst);
    try std.testing.expectEqual(riscv64_encode.instDesc(.JALR).sched.latency, riscv_call.latency);
    const riscv_brif = riscv64_config.schedule_model.schedule(&brif_inst);
    try std.testing.expectEqual(riscv64_encode.instDesc(.BNE).sched.latency, riscv_brif.latency);
    const riscv_add = riscv64_config.schedule_model.schedule(&add_inst);
    try std.testing.expectEqual(riscv64_encode.instDesc(.ADD).sched.latency, riscv_add.latency);

    const overrides = [_]sched_model.CpuOverride{
        .{ .op = .mul, .unit = .alu, .latency = 7 },
    };
    var overridden = x86_config.schedule_model;
    overridden.cpu = .{ .name = "test-cpu", .overrides = &overrides };
    const custom_mul = overridden.schedule(&mul_inst);
    try std.testing.expectEqual(@as(u16, 7), custom_mul.latency);
    try std.testing.expectEqual(sched_model.Unit.alu, custom_mul.unit);

    const vector_on_aarch64 = aarch64_config.schedule_model.schedule(&vector_mul);
    try std.testing.expectEqual(@as(u16, 1), vector_on_aarch64.latency);
    try std.testing.expectEqual(sched_model.Unit.other, vector_on_aarch64.unit);
}
