const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const igrc_mod = b.createModule(.{
        .root_source_file = b.path("tools/igrc/main.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    const igrc = b.addExecutable(.{
        .name = "igrc",
        .root_module = igrc_mod,
    });

    const gen_run = b.addRunArtifact(igrc);
    gen_run.addArg("--zig");
    const generated_file = gen_run.addOutputFileArg("rules_generated.zig");
    // NOTE: files, not the directory, so that editing a rule runs the generator again.
    const rule_files = [_][]const u8{ "src/opt/rules/float.igr", "src/opt/rules/integer.igr" };
    for (rule_files) |file| gen_run.addFileArg(b.path(file));

    const generated_mod = b.createModule(.{
        .root_source_file = generated_file,
        .target = target,
        .optimize = optimize,
    });

    const igrc_smt_mod = b.createModule(.{
        .root_source_file = b.path("tools/igrc/smt_typed.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });

    const igtgen_mod = b.createModule(.{
        .root_source_file = b.path("tools/igtgen/main.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .link_libc = true,
    });
    igtgen_mod.addImport("igrc_smt", igrc_smt_mod);
    const igtgen = b.addExecutable(.{
        .name = "igtgen",
        .root_module = igtgen_mod,
    });
    const x86_gen_run = b.addRunArtifact(igtgen);
    x86_gen_run.addArg("--zig");
    const x86_generated_file = x86_gen_run.addOutputFileArg("x86_64_gen.zig");
    x86_gen_run.addFileArg(b.path("targets/x86_64/x86_64.igt"));

    const aarch64_gen_run = b.addRunArtifact(igtgen);
    aarch64_gen_run.addArg("--zig");
    const aarch64_generated_file = aarch64_gen_run.addOutputFileArg("aarch64_gen.zig");
    aarch64_gen_run.addFileArg(b.path("targets/aarch64/aarch64.igt"));

    const riscv64_gen_run = b.addRunArtifact(igtgen);
    riscv64_gen_run.addArg("--zig");
    const riscv64_generated_file = riscv64_gen_run.addOutputFileArg("riscv64_gen.zig");
    riscv64_gen_run.addFileArg(b.path("targets/riscv64/riscv64.igt"));

    const x86_gen_mod = b.createModule(.{
        .root_source_file = x86_generated_file,
        .target = target,
        .optimize = optimize,
    });
    const aarch64_gen_mod = b.createModule(.{
        .root_source_file = aarch64_generated_file,
        .target = target,
        .optimize = optimize,
    });
    const riscv64_gen_mod = b.createModule(.{
        .root_source_file = riscv64_generated_file,
        .target = target,
        .optimize = optimize,
    });
    const vec_unit_mod = b.createModule(.{
        .root_source_file = b.path("src/vec/unit.zig"),
        .target = target,
        .optimize = optimize,
    });
    x86_gen_mod.addImport("vec_unit", vec_unit_mod);
    aarch64_gen_mod.addImport("vec_unit", vec_unit_mod);
    riscv64_gen_mod.addImport("vec_unit", vec_unit_mod);

    const buildid = b.addExecutable(.{
        .name = "buildid",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/buildid/main.zig"),
            .target = b.graph.host,
        }),
    });
    const buildid_run = b.addRunArtifact(buildid);
    const buildid_file = buildid_run.addOutputFileArg("build_id.zig");
    _ = buildid_run.addDepFileOutputArg2("build_id.d", .{});
    buildid_run.addDirectoryArg(b.path("src"));
    buildid_run.addDirectoryArg(b.path("targets"));
    buildid_run.addDirectoryArg(b.path("tools"));
    const buildid_mod = b.createModule(.{
        .root_source_file = buildid_file,
        .target = target,
        .optimize = optimize,
    });

    const rule_imports = [_]std.Build.Module.Import{
        .{ .name = "build_id", .module = buildid_mod },
        .{ .name = "rules_generated", .module = generated_mod },
        .{ .name = "x86_64_gen", .module = x86_gen_mod },
        .{ .name = "aarch64_gen", .module = aarch64_gen_mod },
        .{ .name = "riscv64_gen", .module = riscv64_gen_mod },
        .{ .name = "vec_unit", .module = vec_unit_mod },
    };

    const static_mod = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &rule_imports,
    });
    const static_lib = b.addLibrary(.{
        .name = "ingot",
        .linkage = .static,
        .root_module = static_mod,
    });
    static_lib.installHeader(b.path("include/ingot.h"), "ingot.h");
    b.installArtifact(static_lib);

    const shared_mod = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &rule_imports,
    });
    const shared_lib = b.addLibrary(.{
        .name = "ingot",
        .linkage = .dynamic,
        .root_module = shared_mod,
    });
    shared_lib.installHeader(b.path("include/ingot.h"), "ingot.h");
    // NOTE: each artifact compiles the whole compiler again, so a build that needs one can leave out the rest.
    if (b.option(bool, "shared", "Install the shared library (default: true)") orelse true) {
        b.installArtifact(shared_lib);
    }

    const cli_lib_mod = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &rule_imports,
    });
    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "ingot", .module = cli_lib_mod },
        },
    });
    const cli = b.addExecutable(.{
        .name = "ingot",
        .root_module = cli_mod,
    });
    if (b.option(bool, "cli", "Install the command-line tool (default: true)") orelse true) {
        b.installArtifact(cli);
    }

    const test_imports = rule_imports ++ [_]std.Build.Module.Import{
        .{ .name = "igrc_smt", .module = igrc_smt_mod },
    };
    const test_mod = b.createModule(.{
        .root_source_file = b.path("tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &test_imports,
    });
    const unit_tests = b.addTest(.{ .root_module = test_mod });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);

    const verify_run = b.addRunArtifact(igrc);
    verify_run.addArg("--smt");
    for (rule_files) |file| verify_run.addFileArg(b.path(file));
    const verify_step = b.step("verify-rules", "Verify rewrite rules with Z3");
    verify_step.dependOn(&verify_run.step);

    const verify_patterns_run = b.addRunArtifact(igtgen);
    verify_patterns_run.addArg("--smt");
    verify_patterns_run.addFileArg(b.path("targets/x86_64/x86_64.igt"));
    verify_patterns_run.addFileArg(b.path("targets/aarch64/aarch64.igt"));
    verify_patterns_run.addFileArg(b.path("targets/riscv64/riscv64.igt"));
    const verify_patterns_step = b.step("verify-patterns", "Verify isel patterns with Z3");
    verify_patterns_step.dependOn(&verify_patterns_run.step);

    const capi_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    capi_mod.addIncludePath(b.path("include"));
    capi_mod.addCSourceFile(.{
        .file = b.path("tests/capi_test.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra" },
    });
    capi_mod.linkLibrary(static_lib);
    const capi_test = b.addExecutable(.{
        .name = "capi_test",
        .root_module = capi_mod,
    });
    const run_capi_test = b.addRunArtifact(capi_test);
    test_step.dependOn(&run_capi_test.step);

    const capi_compile_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    capi_compile_mod.addIncludePath(b.path("include"));
    capi_compile_mod.addCSourceFile(.{
        .file = b.path("tests/capi_compile_test.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra" },
    });
    capi_compile_mod.linkLibrary(static_lib);
    const capi_compile_test = b.addExecutable(.{
        .name = "capi_compile_test",
        .root_module = capi_compile_mod,
    });
    const run_capi_compile_test = b.addRunArtifact(capi_compile_test);
    test_step.dependOn(&run_capi_compile_test.step);

    const capi_session_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    capi_session_mod.addIncludePath(b.path("include"));
    capi_session_mod.addCSourceFile(.{
        .file = b.path("tests/capi_session_test.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra" },
    });
    capi_session_mod.linkLibrary(static_lib);
    const capi_session_test = b.addExecutable(.{
        .name = "capi_session_test",
        .root_module = capi_session_mod,
    });
    const run_capi_session_test = b.addRunArtifact(capi_session_test);
    test_step.dependOn(&run_capi_session_test.step);

    const cli_cache_check = b.addSystemCommand(&.{
        "sh",
        "-c",
        \\cli="$1"
        \\fixture="$2"
        \\other="$3"
        \\if "$cli" compile --cache 2>/dev/null; then
        \\  echo "missing cache argument accepted" >&2
        \\  exit 1
        \\fi
        \\work=".zig-cache/ingot-cache-test-$$"
        \\rm -rf "$work"
        \\mkdir -p "$work"
        \\trap 'rm -rf "$work"' EXIT
        \\cache="$work/cache"
        \\"$cli" compile -O2 --cache "$cache" "$fixture" -o "$work/a.o"
        \\entry=$(find "$cache" -type f -name '*.igoc')
        \\count=$(find "$cache" -type f -name '*.igoc' | wc -l | tr -d ' ')
        \\test "$count" = "1"
        \\inode_before=$(ls -i "$entry" | cut -d' ' -f1)
        \\"$cli" compile -O2 --cache "$cache" "$fixture" -o "$work/b.o"
        \\cmp "$work/a.o" "$work/b.o"
        \\inode_after=$(ls -i "$entry" | cut -d' ' -f1)
        \\test "$inode_before" = "$inode_after"
        \\count=$(find "$cache" -type f -name '*.igoc' | wc -l | tr -d ' ')
        \\test "$count" = "1"
        \\if find "$cache" -type f ! -name '*.igoc' ! -name '*.igfr' | grep -q .; then
        \\  echo "stray cache temp file" >&2
        \\  exit 1
        \\fi
        \\test "$(find "$cache" -type f -name '*.igfr' | wc -l | tr -d ' ')" -gt 0
        \\"$cli" compile -O1 --cache "$cache" "$fixture" -o "$work/o1.o"
        \\count=$(find "$cache" -type f -name '*.igoc' | wc -l | tr -d ' ')
        \\test "$count" = "2"
        \\"$cli" compile -O2 --no-cet --cache "$cache" "$fixture" -o "$work/nocet.o"
        \\count=$(find "$cache" -type f -name '*.igoc' | wc -l | tr -d ' ')
        \\test "$count" = "3"
        \\"$cli" compile -O2 --target aarch64-linux --cache "$cache" "$fixture" -o "$work/arm.o"
        \\count=$(find "$cache" -type f -name '*.igoc' | wc -l | tr -d ' ')
        \\test "$count" = "4"
        \\"$cli" compile -O2 --format coff --cache "$cache" "$fixture" -o "$work/coff.o"
        \\count=$(find "$cache" -type f -name '*.igoc' | wc -l | tr -d ' ')
        \\test "$count" = "5"
        \\"$cli" compile -O2 --cache "$cache" "$other" -o "$work/other.o"
        \\count=$(find "$cache" -type f -name '*.igoc' | wc -l | tr -d ' ')
        \\test "$count" = "6"
        \\printf 'corrupt' > "$entry"
        \\"$cli" compile -O2 --cache "$cache" "$fixture" -o "$work/c.o"
        \\cmp "$work/a.o" "$work/c.o"
        \\test "$(head -c 4 "$entry")" = "IGOC"
        \\count=$(find "$cache" -type f -name '*.igoc' | wc -l | tr -d ' ')
        \\test "$count" = "6"
        ,
        "sh",
    });
    cli_cache_check.addArtifactArg(cli);
    cli_cache_check.addFileArg(b.path("tests/ir/sum.ig"));
    cli_cache_check.addFileArg(b.path("tests/ir/fact.ig"));
    test_step.dependOn(&cli_cache_check.step);

    const cli_hardening_check = b.addSystemCommand(&.{
        "sh",
        "-c",
        \\cli="$1"
        \\fixture="$2"
        \\work=".zig-cache/ingot-hardening-test-$$"
        \\rm -rf "$work"
        \\mkdir -p "$work"
        \\trap 'rm -rf "$work"' EXIT
        \\"$cli" compile -O1 "$fixture" -o "$work/base.o"
        \\"$cli" compile -O1 --init-locals=zero "$fixture" -o "$work/zero.o"
        \\"$cli" compile -O1 --clear-call-clobbered "$fixture" -o "$work/clear.o"
        \\"$cli" compile -O1 --init-locals=zero --clear-call-clobbered "$fixture" -o "$work/both.o"
        \\if cmp -s "$work/base.o" "$work/zero.o"; then
        \\  echo "init-locals=zero did not change object" >&2
        \\  exit 1
        \\fi
        \\if cmp -s "$work/base.o" "$work/clear.o"; then
        \\  echo "clear-call-clobbered did not change object" >&2
        \\  exit 1
        \\fi
        \\if cmp -s "$work/zero.o" "$work/both.o"; then
        \\  echo "hardening flags collapsed to one object" >&2
        \\  exit 1
        \\fi
        ,
        "sh",
    });
    cli_hardening_check.addArtifactArg(cli);
    cli_hardening_check.addFileArg(b.path("tests/ir/hardening.ig"));
    test_step.dependOn(&cli_hardening_check.step);

    const cli_explain_check = b.addSystemCommand(&.{
        "sh",
        "-c",
        \\cli="$1"
        \\fixture="$2"
        \\vec=$("$cli" explain --why-not vectorized "$fixture" @vecadd:loop.1)
        \\printf '%s\n' "$vec" | grep -q '^# loop.1 in @vecadd was vectorized:'
        \\printf '%s\n' "$vec" | grep -q 'vectorized with v4xi32 (4 lanes), scalar epilogue'
        \\bad=$("$cli" explain --why-not vectorized "$fixture" @badloop:loop.1)
        \\printf '%s\n' "$bad" | grep -q '^# loop.1 in @badloop was not vectorized:'
        \\printf '%s\n' "$bad" | grep -q 'legality: loop body contains a call'
        \\inl=$("$cli" explain --why-not inlined "$fixture" '@caller -> @add1')
        \\printf '%s\n' "$inl" | grep -q '^# @caller -> @add1 was inlined:'
        \\tail=$("$cli" explain --why-not inlined "$fixture" '@tailcaller -> @add1')
        \\printf '%s\n' "$tail" | grep -q '^# @tailcaller -> @add1 was not inlined:'
        \\printf '%s\n' "$tail" | grep -q 'tail call'
        \\none=$("$cli" explain --why-not vectorized -O0 "$fixture")
        \\printf '%s\n' "$none" | grep -q '^# no remarks matched$'
        ,
        "sh",
    });
    cli_explain_check.addArtifactArg(cli);
    cli_explain_check.addFileArg(b.path("tests/ir/explain.ig"));
    test_step.dependOn(&cli_explain_check.step);

    const cli_diff_sum = b.addRunArtifact(cli);
    cli_diff_sum.addArgs(&.{ "diff", "--func", "sum" });
    cli_diff_sum.addFileArg(b.path("tests/ir/sum.ig"));
    cli_diff_sum.addArgs(&.{ "--", "10" });
    test_step.dependOn(&cli_diff_sum.step);

    const cli_diff_fact = b.addRunArtifact(cli);
    cli_diff_fact.addArgs(&.{ "diff", "--func", "fact" });
    cli_diff_fact.addFileArg(b.path("tests/ir/fact.ig"));
    cli_diff_fact.addArgs(&.{ "--", "10" });
    test_step.dependOn(&cli_diff_fact.step);

    const cli_diff_globals = b.addRunArtifact(cli);
    cli_diff_globals.addArgs(&.{ "diff", "--func", "inc" });
    cli_diff_globals.addFileArg(b.path("tests/ir/globals.ig"));
    cli_diff_globals.addArgs(&.{ "--", "5" });
    test_step.dependOn(&cli_diff_globals.step);

    const cli_from_qbe = b.addRunArtifact(cli);
    cli_from_qbe.addArgs(&.{"from-qbe"});
    cli_from_qbe.addFileArg(b.path("tests/qbe/add.ssa"));
    cli_from_qbe.addArg("-o");
    const qbe_ir = cli_from_qbe.addOutputFileArg("add.ig");
    test_step.dependOn(&cli_from_qbe.step);

    const cli_diff_qbe = b.addRunArtifact(cli);
    cli_diff_qbe.addArgs(&.{ "diff", "--func", "add" });
    cli_diff_qbe.addFileArg(qbe_ir);
    cli_diff_qbe.addArgs(&.{ "--", "20", "22" });
    test_step.dependOn(&cli_diff_qbe.step);

    const cli_diff_sum_o1 = b.addRunArtifact(cli);
    cli_diff_sum_o1.addArgs(&.{ "diff", "-O1", "--func", "sum" });
    cli_diff_sum_o1.addFileArg(b.path("tests/ir/sum.ig"));
    cli_diff_sum_o1.addArgs(&.{ "--", "10" });
    test_step.dependOn(&cli_diff_sum_o1.step);

    const cli_run_jit_o1 = b.addRunArtifact(cli);
    cli_run_jit_o1.addArgs(&.{ "run", "--jit", "-O1", "--func", "sum" });
    cli_run_jit_o1.addFileArg(b.path("tests/ir/sum.ig"));
    cli_run_jit_o1.addArgs(&.{ "--", "10" });
    test_step.dependOn(&cli_run_jit_o1.step);

    const cli_compile_o1 = b.addRunArtifact(cli);
    cli_compile_o1.addArgs(&.{ "compile", "-O1" });
    cli_compile_o1.addFileArg(b.path("tests/ir/sum.ig"));
    cli_compile_o1.addArg("-o");
    _ = cli_compile_o1.addOutputFileArg("sum.o");
    test_step.dependOn(&cli_compile_o1.step);

    const cli_compile_debug = b.addRunArtifact(cli);
    cli_compile_debug.addArgs(&.{ "compile", "-g" });
    cli_compile_debug.addFileArg(b.path("tests/ir/sum.ig"));
    cli_compile_debug.addArg("-o");
    const sum_debug_obj = cli_compile_debug.addOutputFileArg("sum_debug.o");
    test_step.dependOn(&cli_compile_debug.step);

    const cli_debug_check = b.addSystemCommand(&.{
        "sh",
        "-c",
        \\obj="$1"
        \\if command -v readelf >/dev/null 2>&1; then
        \\  readelf -S "$obj" | grep -q "\.debug_line"
        \\  readelf -S "$obj" | grep -q "\.eh_frame"
        \\  readelf -S "$obj" | grep -q "\.debug_info"
        \\  readelf -S "$obj" | grep -q "\.debug_abbrev"
        \\  readelf -S "$obj" | grep -q "\.debug_str"
        \\  readelf -S "$obj" | grep -q "\.rela.debug_info"
        \\  readelf --debug-dump=info "$obj" | grep -q "DW_TAG_subprogram"
        \\fi
        ,
        "sh",
    });
    cli_debug_check.addFileArg(sum_debug_obj);
    test_step.dependOn(&cli_debug_check.step);

    const cli_compile_rdi = b.addRunArtifact(cli);
    cli_compile_rdi.addArgs(&.{ "compile", "-g", "--format", "rdi" });
    cli_compile_rdi.addFileArg(b.path("tests/ir/sum.ig"));
    cli_compile_rdi.addArg("-o");
    const sum_rdi = cli_compile_rdi.addOutputFileArg("sum.rdi");
    test_step.dependOn(&cli_compile_rdi.step);

    const cli_rdi_check = b.addSystemCommand(&.{
        "sh",
        "-c",
        \\rdi="$1"
        \\magic=$(od -An -tx1 -N8 "$rdi" | tr -d ' \n')
        \\test "$magic" = "7261646462670000"
        ,
        "sh",
    });
    cli_rdi_check.addFileArg(sum_rdi);
    test_step.dependOn(&cli_rdi_check.step);

    const cli_compile_aarch64 = b.addRunArtifact(cli);
    cli_compile_aarch64.addArgs(&.{ "compile", "--target", "aarch64-linux" });
    cli_compile_aarch64.addFileArg(b.path("tests/ir/sum.ig"));
    cli_compile_aarch64.addArg("-o");
    _ = cli_compile_aarch64.addOutputFileArg("sum_aarch64.o");
    test_step.dependOn(&cli_compile_aarch64.step);

    const cli_compile_riscv64 = b.addRunArtifact(cli);
    cli_compile_riscv64.addArgs(&.{ "compile", "--target", "riscv64-linux" });
    cli_compile_riscv64.addFileArg(b.path("tests/ir/sum.ig"));
    cli_compile_riscv64.addArg("-o");
    _ = cli_compile_riscv64.addOutputFileArg("sum_riscv64.o");
    test_step.dependOn(&cli_compile_riscv64.step);

    const hardening_flags = [_][]const u8{
        "--no-hardening",
        "--no-cet",
        "--no-bti",
        "--no-pac",
        "--no-stack-protector",
        "--no-stack-clash",
    };
    for (hardening_flags, 0..) |flag, index| {
        const run = b.addRunArtifact(cli);
        run.addArgs(&.{ "compile", flag });
        run.addFileArg(b.path("tests/ir/sum.ig"));
        run.addArg("-o");
        _ = run.addOutputFileArg(b.fmt("sum_hardening_{d}.o", .{index}));
        test_step.dependOn(&run.step);
    }

    const cli_compile_coff = b.addRunArtifact(cli);
    cli_compile_coff.addArgs(&.{ "compile", "--format", "coff" });
    cli_compile_coff.addFileArg(b.path("tests/ir/sum.ig"));
    cli_compile_coff.addArg("-o");
    const sum_coff_obj = cli_compile_coff.addOutputFileArg("sum_coff.o");
    test_step.dependOn(&cli_compile_coff.step);

    const cli_compile_windows = b.addRunArtifact(cli);
    cli_compile_windows.addArgs(&.{ "compile", "--target", "x86_64-windows" });
    cli_compile_windows.addFileArg(b.path("tests/ir/globals.ig"));
    cli_compile_windows.addArg("-o");
    _ = cli_compile_windows.addOutputFileArg("globals_windows.o");
    test_step.dependOn(&cli_compile_windows.step);

    const cli_coff_check = b.addSystemCommand(&.{
        "sh",
        "-c",
        \\obj="$1"
        \\magic=$(od -An -tx1 -N2 "$obj" | tr -d ' \n')
        \\test "$magic" = "6486"
        \\if command -v llvm-readobj >/dev/null 2>&1; then
        \\  llvm-readobj --file-headers --sections --symbols --relocations "$obj" >/dev/null
        \\fi
        ,
        "sh",
    });
    cli_coff_check.addFileArg(sum_coff_obj);
    test_step.dependOn(&cli_coff_check.step);

    const cli_compile_arm64_windows = b.addRunArtifact(cli);
    cli_compile_arm64_windows.addArgs(&.{ "compile", "--target", "aarch64-windows" });
    cli_compile_arm64_windows.addFileArg(b.path("tests/ir/globals.ig"));
    cli_compile_arm64_windows.addArg("-o");
    const globals_arm64_windows_obj = cli_compile_arm64_windows.addOutputFileArg("globals_arm64_windows.o");
    test_step.dependOn(&cli_compile_arm64_windows.step);

    const cli_arm64_coff_check = b.addSystemCommand(&.{
        "sh",
        "-c",
        \\obj="$1"
        \\magic=$(od -An -tx1 -N2 "$obj" | tr -d ' \n')
        \\test "$magic" = "64aa"
        \\if command -v llvm-readobj >/dev/null 2>&1; then
        \\  llvm-readobj --file-headers --sections --symbols --relocations "$obj" >/dev/null
        \\  llvm-readobj --file-headers "$obj" | grep -q "IMAGE_FILE_MACHINE_ARM64"
        \\fi
        ,
        "sh",
    });
    cli_arm64_coff_check.addFileArg(globals_arm64_windows_obj);
    test_step.dependOn(&cli_arm64_coff_check.step);

    const fuzz_iterations = b.option(u32, "fuzz-iterations", "Fuzzing iterations per run") orelse 20;
    const fuzz_seed = b.option(u64, "fuzz-seed", "Base seed for generated fuzz cases") orelse 1;
    const igfuzz_mod = b.createModule(.{
        .root_source_file = b.path("tools/igfuzz/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const igfuzz = b.addExecutable(.{
        .name = "igfuzz",
        .root_module = igfuzz_mod,
    });
    b.installArtifact(igfuzz);
    const fuzz_run = b.addRunArtifact(igfuzz);
    fuzz_run.addArg("--ingot");
    fuzz_run.addArtifactArg(cli);
    fuzz_run.addArgs(&.{ "--iterations", b.fmt("{d}", .{fuzz_iterations}) });
    fuzz_run.addArgs(&.{ "--seed", b.fmt("{d}", .{fuzz_seed}) });
    fuzz_run.stdio = .inherit;
    const fuzz_step = b.step("fuzz", "Run differential fuzzing with generated Mid IR");
    fuzz_step.dependOn(&fuzz_run.step);

    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const bench = b.addExecutable(.{
        .name = "bench",
        .root_module = bench_mod,
    });
    const bench_run = b.addRunArtifact(bench);
    bench_run.addArtifactArg2(cli, .{});
    bench_run.addPassthruArgs();
    bench_run.stdio = .inherit;
    const bench_step = b.step("bench", "Benchmark INGOT against gcc and clang, best with -Doptimize=ReleaseFast (-- --scaling for compile time)");
    bench_step.dependOn(&bench_run.step);
}
