const std = @import("std");
const ingot = @import("ingot");
const constant_time = ingot.analysis.constant_time;
const ir = ingot.ir;
const types = ingot.types;
const verifier = ingot.verifier;
const text = ingot.text;
const binary = ingot.binary;
const interp = ingot.interp;
const qbe = ingot.qbe;
const object = ingot.object;
const cache_mod = ingot.cache;
const jit_mod = ingot.jit;
const result_output = @import("result.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const CompileOptions = object.CompileOptions;

const Command = enum {
    help,
    version,
    verify,
    interp,
    run,
    diff,
    compile,
    encode,
    from_qbe,
    dump,
    explain,
    check_ct,
};

pub fn main(init: std.process.Init) !void {
    run(init) catch |err| {
        std.debug.print("ingot: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
}

fn run(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) {
        try printUsage(init.io);
        return;
    }

    const cmd = parseCommand(args[1]) orelse {
        std.debug.print("ingot: unknown command '{s}'\n", .{args[1]});
        std.process.exit(1);
    };

    switch (cmd) {
        .help => try printUsage(init.io),
        .version => try printVersion(init.io),
        .verify => try cmdVerify(init, args[2..]),
        .interp => try cmdInterp(init, args[2..], false),
        .run => try cmdInterp(init, args[2..], true),
        .diff => try cmdDiff(init, args[2..]),
        .compile => try cmdCompile(init, args[2..]),
        .encode => try cmdEncode(init, args[2..]),
        .from_qbe => try cmdFromQbe(init, args[2..]),
        .dump => try cmdDump(init, args[2..]),
        .explain => try cmdExplain(init, args[2..]),
        .check_ct => try cmdCheckConstantTime(init, args[2..]),
    }
}

fn parseCommand(s: []const u8) ?Command {
    if (std.mem.eql(u8, s, "help") or std.mem.eql(u8, s, "--help") or std.mem.eql(u8, s, "-h")) return .help;
    if (std.mem.eql(u8, s, "version") or std.mem.eql(u8, s, "--version")) return .version;
    if (std.mem.eql(u8, s, "verify")) return .verify;
    if (std.mem.eql(u8, s, "interp")) return .interp;
    if (std.mem.eql(u8, s, "run")) return .run;
    if (std.mem.eql(u8, s, "diff")) return .diff;
    if (std.mem.eql(u8, s, "compile")) return .compile;
    if (std.mem.eql(u8, s, "encode")) return .encode;
    if (std.mem.eql(u8, s, "from-qbe")) return .from_qbe;
    if (std.mem.eql(u8, s, "dump")) return .dump;
    if (std.mem.eql(u8, s, "explain")) return .explain;
    if (std.mem.eql(u8, s, "check-ct")) return .check_ct;
    return null;
}

fn printUsage(io: Io) !void {
    var buf: [2048]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &buf);
    const w = &fw.interface;
    try w.writeAll(
        \\usage: ingot <command> [options] [file]
        \\  verify <file.ig>
        \\  interp [--func name] <file.ig> [-- args...]
        \\  run [--jit|--interp] [-O0|-O1|-O2|-O3|-Os] [--func name] <file.ig> [-- args...]
        \\  diff [-O0|-O1|-O2|-O3|-Os] [--func name] <file.ig> [-- args...]
        \\  compile [-g] [-O0|-O1|-O2|-O3|-Os] [--target t] [--format elf|coff|rdi] [--cache dir] <file.ig|.igb> -o <out>
        \\    targets: x86_64-linux, x86_64-windows, aarch64-linux, aarch64-windows, riscv64-linux
        \\    rdi output requires an x86_64 target
        \\    --pic builds ELF objects for shared libraries
        \\    hardening defaults: --no-hardening, --no-cet, --no-bti, --no-pac, --no-stack-protector, --no-stack-clash; enable: --init-locals=zero, --clear-call-clobbered
        \\    target features, x86_64 only: --features=ssse3|sse4.1|avx2|native (also taken by run, diff and explain)
        \\    plans: --plan=fixed|baseline|balanced|speed|size|interactive, --max-work-credits=N, --max-resident-bytes=N
        \\  check-ct <file.ig|.igb>
        \\  encode <file.ig> -o <out.igb>
        \\  from-qbe <file.ssa> -o <out.ig|out.igb>
        \\  dump <file.ig|.igb>
        \\  explain --why-not <vectorized|inlined|allocated> [-O0|-O1|-O2|-O3] [--target t] <file.ig|.igb> [selector]
        \\    selector: @func[:loop.N] or @caller -> @callee
        \\  explain --codegen <report> [--profile <callgrind.out>] [function]
        \\    ranks what `compile --codegen-report=` or crucible's `-fcodegen-report=` recorded: stack accesses
        \\    and copies by cause, calls not inlined and the hottest functions. The profile must be from
        \\    `valgrind --tool=callgrind --dump-instr=yes`.
        \\  version
        \\
    );
    try w.flush();
}

fn parseOptFlag(arg: []const u8) ?u8 {
    if (std.mem.eql(u8, arg, "-O0")) return 0;
    if (std.mem.eql(u8, arg, "-O1")) return 1;
    if (std.mem.eql(u8, arg, "-O2")) return 2;
    if (std.mem.eql(u8, arg, "-O3")) return 3;
    if (std.mem.eql(u8, arg, "-Os")) return 2;
    return null;
}

fn printVersion(io: Io) !void {
    var buf: [256]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &buf);
    const w = &fw.interface;
    try w.print("ingot 0.1.0 (zig {s})\n", .{@import("builtin").zig_version_string});
    try w.flush();
}

fn loadModule(init: std.process.Init, path: []const u8) !*ir.Module {
    const ctx = try init.gpa.create(ir.Context);
    ctx.* = try ir.Context.init(init.gpa);
    errdefer {
        ctx.deinit();
        init.gpa.destroy(ctx);
    }
    const source = try Io.Dir.cwd().readFileAlloc(init.io, path, ctx.alloc, .limited(64 * 1024 * 1024));
    const module = if (source.len >= 4 and std.mem.eql(u8, source[0..4], "IGB\x00"))
        try binary.decodeModule(init.gpa, ctx, source)
    else
        try text.parseModule(init.gpa, ctx, source);
    try verifier.verifyModule(init.gpa, module);
    return module;
}

fn loadModuleWithSource(init: std.process.Init, path: []const u8) !*ir.Module {
    const ctx = try init.gpa.create(ir.Context);
    ctx.* = try ir.Context.init(init.gpa);
    errdefer {
        ctx.deinit();
        init.gpa.destroy(ctx);
    }
    const source = try Io.Dir.cwd().readFileAlloc(init.io, path, ctx.alloc, .limited(64 * 1024 * 1024));
    const module = if (source.len >= 4 and std.mem.eql(u8, source[0..4], "IGB\x00"))
        try binary.decodeModule(init.gpa, ctx, source)
    else
        try text.parseModuleWithSource(init.gpa, ctx, source, path);
    try verifier.verifyModule(init.gpa, module);
    return module;
}

fn destroyModuleContext(ctx: *ir.Context) void {
    const gpa = ctx.gpa;
    ctx.deinit();
    gpa.destroy(ctx);
}

fn moduleContext(module: *ir.Module) *ir.Context {
    return module.ctx;
}

fn splitRuntimeArgs(args: []const []const u8) struct { opts: []const []const u8, rest: []const []const u8 } {
    for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) {
            return .{ .opts = args[0..i], .rest = args[i + 1 ..] };
        }
    }
    return .{ .opts = args, .rest = &.{} };
}

fn cmdVerify(init: std.process.Init, args: []const []const u8) !void {
    if (args.len < 1) return error.MissingInput;
    const module = try loadModule(init, args[0]);
    defer destroyModuleContext(moduleContext(module));
    try writeStdout(init.io, "ok\n");
}

fn cmdCheckConstantTime(init: std.process.Init, args: []const []const u8) !void {
    if (args.len < 1) return error.MissingInput;
    const module = try loadModule(init, args[0]);
    defer destroyModuleContext(moduleContext(module));

    var violations: std.ArrayList(constant_time.Violation) = .empty;
    defer violations.deinit(init.gpa);
    try constant_time.check(init.gpa, module, &violations);
    if (violations.items.len == 0) return writeStdout(init.io, "ok\n");

    for (violations.items) |violation| {
        const loc = violation.loc orelse ir.SourceLoc{};
        const file = if (loc.file < module.source_files.items.len) module.source_files.items[loc.file] else args[0];
        var buf: [1024]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "{s}:{d}:{d}: @{s}: {s}\n", .{
            file,
            loc.line,
            loc.column,
            violation.function.name,
            violation.rule.message(),
        });
        try writeStdout(init.io, line);
    }
    return error.SecretLeak;
}

fn cmdEncode(init: std.process.Init, args: []const []const u8) !void {
    var input: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-o")) {
            i += 1;
            if (i >= args.len) return error.MissingOutput;
            output = args[i];
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownOption;
        } else if (input == null) {
            input = arg;
        } else {
            return error.TooManyInputs;
        }
    }

    const in_path = input orelse return error.MissingInput;
    const out_path = output orelse return error.MissingOutput;
    const module = try loadModule(init, in_path);
    defer destroyModuleContext(moduleContext(module));

    const bytes = try binary.encodeModule(init.gpa, module);
    defer init.gpa.free(bytes);
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = out_path, .data = bytes });
}

fn cmdFromQbe(init: std.process.Init, args: []const []const u8) !void {
    var input: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-o")) {
            i += 1;
            if (i >= args.len) return error.MissingOutput;
            output = args[i];
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownOption;
        } else if (input == null) {
            input = arg;
        } else {
            return error.TooManyInputs;
        }
    }

    const in_path = input orelse return error.MissingInput;
    const out_path = output orelse return error.MissingOutput;

    const ctx = try init.gpa.create(ir.Context);
    ctx.* = try ir.Context.init(init.gpa);
    defer {
        ctx.deinit();
        init.gpa.destroy(ctx);
    }

    const source = try Io.Dir.cwd().readFileAlloc(init.io, in_path, ctx.alloc, .limited(64 * 1024 * 1024));
    const module = try qbe.importModule(init.gpa, ctx, source);

    const bytes = if (std.mem.endsWith(u8, out_path, ".igb"))
        try binary.encodeModule(init.gpa, module)
    else
        try text.printModule(init.gpa, module);
    defer init.gpa.free(bytes);
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = out_path, .data = bytes });
}

fn cmdDump(init: std.process.Init, args: []const []const u8) !void {
    if (args.len < 1) return error.MissingInput;
    const module = try loadModule(init, args[0]);
    defer destroyModuleContext(moduleContext(module));
    const out = try text.printModule(init.gpa, module);
    defer init.gpa.free(out);
    try writeStdout(init.io, out);
}

fn cmdExplain(init: std.process.Init, args: []const []const u8) !void {
    var input: ?[]const u8 = null;
    var why_not: ?[]const u8 = null;
    var report_path: ?[]const u8 = null;
    var profile_path: ?[]const u8 = null;
    var opt_level: u8 = 3;
    var target: []const u8 = "x86_64-linux";
    var features: object.TargetFeatures = .{};
    var selector_tokens: std.ArrayList([]const u8) = .empty;
    defer selector_tokens.deinit(init.gpa);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--why-not")) {
            i += 1;
            if (i >= args.len) return error.MissingWhyNot;
            why_not = args[i];
        } else if (std.mem.eql(u8, arg, "--codegen")) {
            i += 1;
            if (i >= args.len) return error.MissingInput;
            report_path = args[i];
        } else if (std.mem.eql(u8, arg, "--profile")) {
            i += 1;
            if (i >= args.len) return error.MissingInput;
            profile_path = args[i];
        } else if (std.mem.eql(u8, arg, "--target")) {
            i += 1;
            if (i >= args.len) return error.MissingTarget;
            target = args[i];
        } else if (parseOptFlag(arg)) |level| {
            opt_level = level;
        } else if (features.applyFlag(arg)) {} else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownOption;
        } else if (input == null) {
            input = arg;
        } else {
            try selector_tokens.append(init.gpa, arg);
        }
    }

    // NOTE: with a report the first name is the function to look into.
    if (report_path) |path| return explainCodegen(init, path, profile_path, input);
    const kind = why_not orelse return error.MissingWhyNot;
    if (!ingot.remarks.isValidWhyNot(kind)) return error.InvalidWhyNot;
    const path = input orelse return error.MissingInput;
    const unit = try explainVecUnit(target, features);
    const selector = if (selector_tokens.items.len == 0)
        null
    else
        try std.mem.join(init.gpa, " ", selector_tokens.items);
    defer if (selector) |selector_text| init.gpa.free(selector_text);

    const module = try loadModuleWithSource(init, path);
    defer destroyModuleContext(moduleContext(module));

    var recorder = ingot.remarks.Recorder.init(init.gpa);
    defer recorder.deinit();
    if (ingot.remarks.passMatchesWhyNot(ingot.remarks.pass_regalloc, kind)) {
        if (!std.mem.startsWith(u8, target, "x86_64")) return error.UnsupportedTarget;
        try remarkLateSpills(init.gpa, module, .{ .opt_level = opt_level, .features = features }, &recorder);
    } else {
        try ingot.opt.optimizeModuleWithOptions(init.gpa, module, opt_level, .{
            .unit = unit,
            .remarks = &recorder,
            .features = features,
        });
    }

    const output = try ingot.remarks.formatExplain(init.gpa, recorder.remarks.items, kind, selector);
    defer init.gpa.free(output);
    try writeStdout(init.io, output);
}

fn explainCodegen(
    init: std.process.Init,
    report_path: []const u8,
    profile_path: ?[]const u8,
    function: ?[]const u8,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const limit: Io.Limit = .limited(1024 * 1024 * 1024);
    const report = try Io.Dir.cwd().readFileAlloc(init.io, report_path, arena, limit);
    const profile = if (profile_path) |path|
        try Io.Dir.cwd().readFileAlloc(init.io, path, arena, limit)
    else
        null;
    try writeStdout(init.io, try ingot.remarks.hotspots.format(arena, report, profile, function));
}

fn remarkLateSpills(
    gpa: std.mem.Allocator,
    module: *ir.Module,
    options: object.CompileOptions,
    recorder: *ingot.remarks.Recorder,
) !void {
    const compiled = try object.compileModuleForArch(gpa, module, options, .x86_64);
    defer object.freeCompiled(gpa, compiled);
    for (compiled.functions) |function| {
        if (function.late_spills == 0) continue;
        var message: [96]u8 = undefined;
        try recorder.addMissed(
            ingot.remarks.pass_regalloc,
            function.name,
            "registers",
            try std.fmt.bufPrint(&message, "{d} values spilled for the whole function", .{function.late_spills}),
            "the MIN spiller left more values in registers than there are",
        );
    }
}

fn explainVecUnit(target: []const u8, features: object.TargetFeatures) !?*const ingot.encode.VecUnitDesc {
    if (std.mem.startsWith(u8, target, "x86_64")) return ingot.encode.findVecUnit(if (features.avx2) "avx2" else "sse");
    if (std.mem.startsWith(u8, target, "aarch64") or std.mem.startsWith(u8, target, "riscv64")) return null;
    return error.UnsupportedTarget;
}

fn writeStdout(io: Io, bytes: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var fw: Io.File.Writer = .init(.stdout(), io, &buf);
    try fw.interface.writeAll(bytes);
    try fw.interface.flush();
}

fn cmdCompile(init: std.process.Init, args: []const []const u8) !void {
    var input: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var opt_level: u8 = 0;
    var optimize_size = false;
    var arch: object.Arch = .x86_64;
    var format: ?object.ObjectFormat = null;
    var target_format: ?object.ObjectFormat = null;
    var debug_info = false;
    var pic = false;
    var hardening: object.HardeningOptions = .{};
    var features: object.TargetFeatures = .{};
    var cache_directory: ?[]const u8 = null;
    var report_path: ?[]const u8 = null;
    const default_limits = ingot.opt.budget.Limits{};
    var plan_contract: ?ingot.opt.budget.Contract = null;
    var max_work_credits: u64 = default_limits.max_work_credits;
    var max_resident_bytes: u64 = default_limits.max_resident_bytes;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-o")) {
            i += 1;
            if (i >= args.len) return error.MissingOutput;
            output = args[i];
        } else if (std.mem.eql(u8, arg, "--cache")) {
            i += 1;
            if (i >= args.len) return error.MissingCache;
            cache_directory = args[i];
        } else if (std.mem.eql(u8, arg, "--target")) {
            i += 1;
            if (i >= args.len) return error.MissingTarget;
            const target = args[i];
            if (std.mem.eql(u8, target, "x86_64-linux")) {
                arch = .x86_64;
                target_format = .elf;
            } else if (std.mem.eql(u8, target, "x86_64-windows")) {
                arch = .x86_64;
                target_format = .coff;
            } else if (std.mem.eql(u8, target, "aarch64-linux")) {
                arch = .aarch64;
                target_format = .elf;
            } else if (std.mem.eql(u8, target, "aarch64-windows")) {
                arch = .aarch64;
                target_format = .coff;
            } else if (std.mem.eql(u8, target, "riscv64-linux")) {
                arch = .riscv64;
                target_format = .elf;
            } else {
                return error.UnsupportedTarget;
            }
        } else if (std.mem.eql(u8, arg, "--format")) {
            i += 1;
            if (i >= args.len) return error.MissingFormat;
            const value = args[i];
            if (std.mem.eql(u8, value, "elf")) {
                format = .elf;
            } else if (std.mem.eql(u8, value, "coff")) {
                format = .coff;
            } else if (std.mem.eql(u8, value, "rdi")) {
                format = .rdi;
            } else {
                return error.UnsupportedFormat;
            }
        } else if (std.mem.eql(u8, arg, "-g") or std.mem.eql(u8, arg, "--debug")) {
            debug_info = true;
        } else if (std.mem.eql(u8, arg, "--pic")) {
            pic = true;
        } else if (std.mem.startsWith(u8, arg, "--codegen-report=")) {
            report_path = arg["--codegen-report=".len..];
        } else if (std.mem.startsWith(u8, arg, "--plan=")) {
            const value = arg["--plan=".len..];
            if (std.mem.eql(u8, value, "fixed")) {
                plan_contract = null;
            } else if (std.mem.eql(u8, value, "baseline")) {
                plan_contract = .baseline;
            } else if (std.mem.eql(u8, value, "balanced")) {
                plan_contract = .balanced;
            } else if (std.mem.eql(u8, value, "speed")) {
                plan_contract = .speed;
            } else if (std.mem.eql(u8, value, "size")) {
                plan_contract = .size;
            } else if (std.mem.eql(u8, value, "interactive")) {
                plan_contract = .interactive;
            } else {
                return error.InvalidPlan;
            }
        } else if (std.mem.startsWith(u8, arg, "--max-work-credits=")) {
            max_work_credits = std.fmt.parseInt(u64, arg["--max-work-credits=".len..], 10) catch return error.InvalidValue;
        } else if (std.mem.startsWith(u8, arg, "--max-resident-bytes=")) {
            max_resident_bytes = std.fmt.parseInt(u64, arg["--max-resident-bytes=".len..], 10) catch return error.InvalidValue;
        } else if (hardening.applyFlag(arg) or features.applyFlag(arg)) {} else if (parseOptFlag(arg)) |level| {
            opt_level = level;
            optimize_size = std.mem.eql(u8, arg, "-Os");
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownOption;
        } else if (input == null) {
            input = arg;
        } else {
            return error.TooManyInputs;
        }
    }

    var resolved_format: object.ObjectFormat = .elf;
    if (format) |explicit_format| {
        if (explicit_format == .rdi) {
            resolved_format = .rdi;
        } else {
            if (target_format) |mapped_format| {
                if (explicit_format != mapped_format) return error.IncompatibleTargetFormat;
            }
            resolved_format = explicit_format;
        }
    } else if (target_format) |mapped_format| {
        resolved_format = mapped_format;
    }
    if (resolved_format == .rdi and arch != .x86_64) return error.UnsupportedFormatForTarget;
    if (resolved_format == .coff and arch != .x86_64 and arch != .aarch64) return error.UnsupportedFormatForTarget;

    const in_path = input orelse return error.MissingInput;
    const out_path = output orelse return error.MissingOutput;
    const need_debug = debug_info or resolved_format == .rdi;
    const module = if (need_debug)
        try loadModuleWithSource(init, in_path)
    else
        try loadModule(init, in_path);
    defer destroyModuleContext(moduleContext(module));

    var cache_state: ?cache_mod.Cache = if (cache_directory) |directory|
        try cache_mod.Cache.init(init.gpa, directory)
    else
        null;
    defer if (cache_state) |*cache| cache.deinit();

    var report = object.CodegenReport.init(init.gpa);
    defer report.deinit();
    const compile_options = object.CompileOptions{
        .report = if (report_path == null) null else &report,
        .opt_level = opt_level,
        .optimize_size = optimize_size,
        .debug_info = need_debug,
        .pic = pic,
        .hardening = hardening,
        .features = features,
    };
    const bytes = if (plan_contract) |contract| blk: {
        var active_budget = ingot.opt.budget.Budget.init(contract, .{
            .max_work_credits = max_work_credits,
            .max_resident_bytes = max_resident_bytes,
        });
        var ledger = ingot.opt.budget.Ledger.init(init.gpa);
        defer ledger.deinit();
        break :blk try object.emitObjectBytesForArchFormatCachedWithFunctionOptions(
            init.gpa,
            module,
            compile_options,
            arch,
            resolved_format,
            if (cache_state) |*cache| cache else null,
            .{ .budget = &active_budget, .ledger = &ledger },
        );
    } else try object.emitObjectBytesForArchFormatCached(
        init.gpa,
        module,
        compile_options,
        arch,
        resolved_format,
        if (cache_state) |*cache| cache else null,
    );
    defer init.gpa.free(bytes);
    try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = out_path, .data = bytes });
    if (report_path) |path| {
        try Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = try report.serialize() });
    }
}

fn cmdInterp(init: std.process.Init, args: []const []const u8, allow_jit: bool) !void {
    const split = splitRuntimeArgs(args);
    var input: ?[]const u8 = null;
    var func_name: []const u8 = "main";
    var use_jit = allow_jit;
    var options = object.CompileOptions{};
    var i: usize = 0;
    while (i < split.opts.len) : (i += 1) {
        const arg = split.opts[i];
        if (std.mem.eql(u8, arg, "--func")) {
            i += 1;
            if (i >= split.opts.len) return error.MissingFunction;
            func_name = split.opts[i];
        } else if (std.mem.eql(u8, arg, "--jit")) {
            if (!allow_jit) return error.UnknownOption;
            use_jit = true;
        } else if (std.mem.eql(u8, arg, "--interp")) {
            use_jit = false;
        } else if (parseOptFlag(arg)) |level| {
            if (!allow_jit) return error.UnknownOption;
            options.opt_level = level;
            options.optimize_size = std.mem.eql(u8, arg, "-Os");
        } else if (allow_jit and options.features.applyFlag(arg)) {} else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownOption;
        } else if (input == null) {
            input = arg;
        } else {
            return error.TooManyInputs;
        }
    }

    const path = input orelse return error.MissingInput;
    const module = try loadModule(init, path);
    defer destroyModuleContext(moduleContext(module));

    const func = module.findFunction(func_name) orelse return error.FunctionNotFound;
    const parsed_args = try parseCallArgs(init.gpa, func, split.rest);
    defer freeResults(init.gpa, parsed_args);

    var result = if (use_jit)
        try runJit(init.gpa, module, func, parsed_args, options)
    else
        try interp.evalFunction(init.gpa, func, parsed_args);
    defer result.deinit(init.gpa);
    try result_output.printResult(init.gpa, init.io, result);
}

fn cmdDiff(init: std.process.Init, args: []const []const u8) !void {
    const split = splitRuntimeArgs(args);
    var input: ?[]const u8 = null;
    var func_name: []const u8 = "main";
    var options = object.CompileOptions{};
    var i: usize = 0;
    while (i < split.opts.len) : (i += 1) {
        const arg = split.opts[i];
        if (std.mem.eql(u8, arg, "--func")) {
            i += 1;
            if (i >= split.opts.len) return error.MissingFunction;
            func_name = split.opts[i];
        } else if (parseOptFlag(arg)) |level| {
            options.opt_level = level;
            options.optimize_size = std.mem.eql(u8, arg, "-Os");
        } else if (options.features.applyFlag(arg)) {} else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownOption;
        } else if (input == null) {
            input = arg;
        } else {
            return error.TooManyInputs;
        }
    }

    const path = input orelse return error.MissingInput;
    const module = try loadModule(init, path);
    defer destroyModuleContext(moduleContext(module));

    const func = module.findFunction(func_name) orelse return error.FunctionNotFound;
    const parsed_args = try parseCallArgs(init.gpa, func, split.rest);
    defer freeResults(init.gpa, parsed_args);

    var interpreted = try interp.evalFunction(init.gpa, func, parsed_args);
    defer interpreted.deinit(init.gpa);
    var compiled = try runJit(init.gpa, module, func, parsed_args, options);
    defer compiled.deinit(init.gpa);
    const same = interpreted.poison == compiled.poison and
        interpreted.bits == compiled.bits and
        interpreted.wide == null and compiled.wide == null;
    if (!same) {
        std.debug.print("mismatch: interp poison={} bits={x} jit poison={} bits={x}\n", .{
            interpreted.poison,
            interpreted.bits,
            compiled.poison,
            compiled.bits,
        });
        return error.ResultMismatch;
    }
    try writeStdout(init.io, "ok\n");
}

fn freeResults(gpa: Allocator, results: []interp.Result) void {
    for (results) |result| result.deinit(gpa);
    gpa.free(results);
}

fn parseCallArgs(gpa: Allocator, func: *ir.Function, raw: []const []const u8) ![]interp.Result {
    if (raw.len != func.params.items.len) return error.WrongArgumentCount;
    const out = try gpa.alloc(interp.Result, raw.len);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |result| result.deinit(gpa);
        gpa.free(out);
    }
    for (raw, 0..) |arg, i| {
        out[i] = try parseScalar(gpa, func.params.items[i].ty, arg);
        built += 1;
    }
    return out;
}

fn parseScalar(alloc: Allocator, ty: *const types.Type, s: []const u8) !interp.Result {
    if (ty.isInt()) {
        if (ty.bits > 128) return interp.wide.parseResult(alloc, ty, s);
        const signed = try std.fmt.parseInt(i128, s, 10);
        const bits = @as(u128, @bitCast(signed)) & maskFor(ty.bits);
        return .{ .ty = ty, .bits = bits };
    }
    if (ty.isFloat()) {
        const value = try std.fmt.parseFloat(f64, s);
        if (ty.isBf16()) {
            const narrowed: f32 = @floatCast(value);
            return .{ .ty = ty, .bits = types.f32ToBf16Bits(@bitCast(narrowed)) };
        }
        const bits: u64 = switch (ty.bits) {
            16 => @as(u16, @bitCast(@as(f16, @floatCast(value)))),
            32 => @as(u32, @bitCast(@as(f32, @floatCast(value)))),
            64 => @bitCast(value),
            else => return error.UnsupportedType,
        };
        return .{ .ty = ty, .bits = bits };
    }
    if (ty.isPointer()) {
        const value = if (std.mem.startsWith(u8, s, "0x"))
            try std.fmt.parseInt(u64, s[2..], 16)
        else
            try std.fmt.parseInt(u64, s, 10);
        return .{ .ty = ty, .bits = value };
    }
    return error.UnsupportedType;
}

fn maskFor(bits: u16) u128 {
    if (bits >= 128) return std.math.maxInt(u128);
    return (@as(u128, 1) << @intCast(bits)) - 1;
}

fn runJit(
    gpa: Allocator,
    module: *ir.Module,
    func: *ir.Function,
    args: []const interp.Result,
    options: CompileOptions,
) !interp.Result {
    for (func.params.items, args) |param, arg| {
        if (!param.ty.eql(arg.ty)) return error.ArgumentTypeMismatch;
        if (arg.wide != null) return error.UnsupportedType;
    }
    const param_types = try gpa.alloc(*const types.Type, func.params.items.len);
    defer gpa.free(param_types);
    for (func.params.items, 0..) |param, i| param_types[i] = param.ty;
    const return_type = func.ret_type;

    var jit = jit_mod.Jit.init(gpa);
    defer jit.deinit();
    try jit.addModule(module, options);
    const addr = jit.lookup(func.name) orelse return error.FunctionNotFound;

    const all_int = blk: {
        for (param_types) |param_ty| {
            if (!param_ty.isInt() and !param_ty.isPointer()) break :blk false;
        }
        break :blk true;
    };
    const all_f64 = blk: {
        for (param_types) |param_ty| {
            if (!param_ty.isFloat() or param_ty.bits != 64) break :blk false;
        }
        break :blk true;
    };

    if (all_int) {
        var regs: [6]u64 = @splat(0);
        var reg_count: usize = 0;
        for (args, param_types) |arg, param_ty| {
            if (param_ty.isInt() and param_ty.bits > 64) {
                if (param_ty.bits > 128) return error.UnsupportedType;
                if (reg_count + 2 > regs.len) return error.TooManyArguments;
                regs[reg_count] = @truncate(arg.bits);
                regs[reg_count + 1] = @truncate(arg.bits >> 64);
                reg_count += 2;
            } else {
                if (reg_count >= regs.len) return error.TooManyArguments;
                regs[reg_count] = @truncate(arg.bits);
                reg_count += 1;
            }
        }
        return callIntAbi(addr, return_type, &regs);
    }
    if (all_f64) {
        if (param_types.len > 8) return error.TooManyArguments;
        var xregs: [8]f64 = @splat(0.0);
        for (args, 0..) |arg, i| xregs[i] = @bitCast(@as(u64, @truncate(arg.bits)));
        return callFloatAbi(addr, return_type, &xregs);
    }
    return error.UnsupportedSignature;
}

fn callIntAbi(addr: *anyopaque, ret: *const types.Type, regs: *const [6]u64) !interp.Result {
    if (ret.isVoid()) {
        const f: *const fn (u64, u64, u64, u64, u64, u64) callconv(.c) void = @ptrCast(@alignCast(addr));
        f(regs[0], regs[1], regs[2], regs[3], regs[4], regs[5]);
        return .{ .ty = ret, .bits = 0 };
    }
    if (ret.isFloat()) {
        if (ret.bits != 64 and ret.bits != 32) return error.UnsupportedType;
        const f: *const fn (u64, u64, u64, u64, u64, u64) callconv(.c) f64 = @ptrCast(@alignCast(addr));
        const value = f(regs[0], regs[1], regs[2], regs[3], regs[4], regs[5]);
        const bits: u64 = if (ret.bits == 32) @as(u32, @bitCast(@as(f32, @floatCast(value)))) else @bitCast(value);
        return .{ .ty = ret, .bits = bits };
    }
    if (ret.isInt() and ret.bits > 64 and ret.bits <= 128) {
        const f: *const fn (u64, u64, u64, u64, u64, u64) callconv(.c) u128 = @ptrCast(@alignCast(addr));
        const value = f(regs[0], regs[1], regs[2], regs[3], regs[4], regs[5]);
        return .{ .ty = ret, .bits = value & maskFor(ret.bits) };
    }
    const f: *const fn (u64, u64, u64, u64, u64, u64) callconv(.c) u64 = @ptrCast(@alignCast(addr));
    const value = f(regs[0], regs[1], regs[2], regs[3], regs[4], regs[5]);
    return .{ .ty = ret, .bits = if (ret.isPointer()) value else value & maskFor(ret.bits) };
}

fn callFloatAbi(addr: *anyopaque, ret: *const types.Type, regs: *const [8]f64) !interp.Result {
    if (ret.isVoid()) {
        const f: *const fn (f64, f64, f64, f64, f64, f64, f64, f64) callconv(.c) void = @ptrCast(@alignCast(addr));
        f(regs[0], regs[1], regs[2], regs[3], regs[4], regs[5], regs[6], regs[7]);
        return .{ .ty = ret, .bits = 0 };
    }
    if (ret.isFloat()) {
        if (ret.bits != 64 and ret.bits != 32) return error.UnsupportedType;
        const f: *const fn (f64, f64, f64, f64, f64, f64, f64, f64) callconv(.c) f64 = @ptrCast(@alignCast(addr));
        const value = f(regs[0], regs[1], regs[2], regs[3], regs[4], regs[5], regs[6], regs[7]);
        const bits: u64 = if (ret.bits == 32) @as(u32, @bitCast(@as(f32, @floatCast(value)))) else @bitCast(value);
        return .{ .ty = ret, .bits = bits };
    }
    const f: *const fn (f64, f64, f64, f64, f64, f64, f64, f64) callconv(.c) u64 = @ptrCast(@alignCast(addr));
    const value = f(regs[0], regs[1], regs[2], regs[3], regs[4], regs[5], regs[6], regs[7]);
    return .{ .ty = ret, .bits = if (ret.isPointer()) value else value & maskFor(ret.bits) };
}
