//! Skry's build.

const std = @import("std");

/// Windows doesn't need libc. Left unset so a user can still link it.
fn needsLibc(target: std.Build.ResolvedTarget) ?bool {
    return if (target.result.os.tag == .windows) null else true;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const lang = b.addModule("skry_lang", .{ .root_source_file = b.path("lang/root.zig"), .target = target, .optimize = optimize });
    const dyn = b.addModule("skry_dyn", .{ .root_source_file = b.path("dyn/root.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "skry_lang", .module = lang }} });
    dyn.addAssemblyFile(b.path("dyn/dyn.S"));
    const cli = b.addExecutable(.{ .name = "skry", .root_module = b.createModule(.{
        .root_source_file = b.path("cli/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "skry_lang", .module = lang }},
    }) });
    b.installArtifact(cli);

    // skry_rt
    const zig_skry = skryModule(b, cli);
    const rt_folder = b.path("rt");
    const rt_zig = generate(b, cli, .{ .as = .{ .zig = .{} }, .name = "skryrt.zig", .library = rt_folder });
    const rt_api = b.createModule(.{
        .root_source_file = rt_zig,
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "skry", .module = b.createModule(.{ .root_source_file = zig_skry, .target = target, .optimize = optimize }) }},
    });
    // Its Zig library, then skry_rpc
    const rt_zig_lib = b.addModule("skry_rt_zig", .{ .root_source_file = b.path("rt/zig/root.zig"), .target = target, .optimize = optimize, .imports = &.{
        .{ .name = "api", .module = rt_api },
    } });
    const rpc = b.addModule("skry_rpc", .{ .root_source_file = b.path("rpc/root.zig"), .target = target, .optimize = optimize, .imports = &.{
        .{ .name = "skry_lang", .module = lang },
        .{ .name = "skry_dyn", .module = dyn },
        .{ .name = "skry_rt_zig", .module = rt_zig_lib },
    } });

    const tests = b.step("test", "Run Skry's tests");
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = lang })).step);
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = dyn })).step);
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = rpc })).step);

    // Round trips the C tests' units through JSON
    const round = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/json.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "skry_lang", .module = lang }},
    }) }));
    round.setCwd(b.path("."));
    tests.dependOn(&round.step);

    // C: the headers compile and their calls work
    const types = header(b, cli, "types", false);
    const loaded = header(b, cli, "calls", false);
    const linked = header(b, cli, "calls", true);
    const missing = header(b, cli, "missing", false);
    const located = header(b, cli, "located", false);
    const objects = header(b, cli, "objects", false);
    const games = header(b, cli, "targets", false);
    const stack = header(b, cli, "stack", true);
    const clash = header(b, cli, "clash", false);

    // Zig: the files compile
    const zig_types = zigFile(b, cli, "types", false);
    const zig_objects = zigFile(b, cli, "objects", false);
    const zig_loaded = zigFile(b, cli, "calls", false);
    const zig_linked = zigFile(b, cli, "calls", true);
    const zig_some = generate(b, cli, .{ .as = .{ .zig = .{ .linked = .{ .only = &.{"kernel32.dll"} } } }, .name = "calls.zig", .library = b.path("tests/units/calls") });
    const zig_missing = zigFile(b, cli, "missing", false);
    const zig_stack = zigFile(b, cli, "stack", true);
    const zig_located = zigFile(b, cli, "located", false);
    const zig_targets = zigFile(b, cli, "targets", false);
    const zig_clash = zigFile(b, cli, "clash", false);
    const zig_dyn = zigFile(b, cli, "dyn", false);
    const zig_rpc = zigFile(b, cli, "rpc", false);
    const zig_before = zigFile(b, cli, "before", false);
    const zig_after = zigFile(b, cli, "after", false);

    // Slang: every field is where the unit has it, if there's a slangc
    if (b.findProgram(.{ .names = &.{"slangc"} })) |slangc| {
        const shared = generate(b, cli, .{ .as = .slang, .name = "shaders.gen.slang", .library = b.path("tests/units/shaders") });
        for ([_][2][]const u8{ .{ "dxbc", "ps_5_0" }, .{ "dxil", "ps_6_0" }, .{ "spirv", "ps_6_0" } }) |made| {
            const compile = b.addSystemCommand(&.{slangc});
            compile.addFileArg(b.path("tests/slang/shaders.slang"));
            compile.addArg("-I");
            compile.addDirectoryArg(shared.dirname());
            compile.addArgs(&.{ "-entry", "main", "-target", made[0], "-profile", made[1], "-warnings-as-errors", "all", "-o" });
            _ = compile.addOutputFileArg(b.fmt("shaders.{s}", .{made[0]}));
            compile.addArg("-reflection-json");
            const reflection = compile.addOutputFileArg("shaders.json");
            const checked = b.addRunArtifact(cli);
            checked.addArg("slang");
            _ = checked.addOutputFileArg("shaders.slang");
            checked.addArg("--reflection");
            checked.addFileArg(reflection);
            checked.addDirectoryArg(b.path("tests/units/shaders"));
            tests.dependOn(&checked.step);
        }
    }

    // skry.find's dlopen off Windows
    const rt = b.addModule("skry_rt", .{ .root_source_file = b.path("rt/root.zig"), .target = target, .optimize = optimize, .link_libc = needsLibc(target), .imports = &.{
        .{ .name = "skry_lang", .module = lang },
        .{ .name = "skry_dyn", .module = dyn },
        .{ .name = "api", .module = rt_api },
        .{ .name = "skry_rt_zig", .module = rt_zig_lib },
    } });
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = rt })).step);
    // Bindings for the other languages' tests
    const rt_h = generate(b, cli, .{ .as = .{ .c = .{ .linked = .all } }, .name = "skryrt.h", .library = rt_folder });
    const rt_hpp = generate(b, cli, .{ .as = .{ .cpp = .{ .linked = .all } }, .name = "skryrt.hpp", .library = rt_folder });
    const rt_rs = generate(b, cli, .{ .as = .{ .rust = .{} }, .name = "skryrt.rs", .library = rt_folder });
    const rt_cs = generate(b, cli, .{ .as = .{ .cs = .{} }, .name = "skryrt.cs", .library = rt_folder });
    // A library and one that uses it. `Shapes.Shade` and `Shapes.Tint` are extern: they're reflected from the program's own
    const given_host = b.createModule(.{ .root_source_file = b.path("tests/zig/given.zig"), .target = b.graph.host });
    const shapes = withReflected(b, cli, b.path("tests/libs/shapes"), .{ .types = &.{ .{ "Shapes.Shade", "given.Shade" }, .{ "Shapes.Tint", "given.Tint" } }, .modules = &.{.{ "given", given_host }} });
    const with_shapes: []const Library = b.allocator.dupe(Library, &.{.{ .name = "Shapes", .dir = shapes }}) catch @panic("OOM");
    const drawing = b.path("tests/libs/drawing");
    // Drawing's `.skb` and Shapes', read back as the unit they're from
    const skb_paths = b.addOptions();
    skb_paths.addOptionPath("skb", generate(b, cli, .{ .as = .skb, .name = "drawing", .library = drawing, .libraries = with_shapes }).path(b, "Drawing.skb"));
    skb_paths.addOptionPath("json", generate(b, cli, .{ .as = .json, .name = "drawing.json", .library = drawing, .libraries = with_shapes }));
    tests.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "skb", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/skb.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{ .{ .name = "skry_lang", .module = lang }, .{ .name = "paths", .module = skb_paths.createModule() } },
    }) })).step);
    var libs: [2][2]std.Build.LazyPath = undefined;
    for ([_][]const u8{ "shapes", "drawing" }, [_]std.Build.LazyPath{ shapes, drawing }, 0..) |name, folder, i| {
        libs[0][i] = generate(b, cli, .{ .as = .{ .c = .{} }, .name = b.fmt("{s}.h", .{name}), .library = folder, .libraries = with_shapes });
        libs[1][i] = generate(b, cli, .{ .as = .{ .zig = .{ .types = if (i == 0) &.{ .{ "Shapes.Point", "given.Point" }, .{ "Shapes.Shade", "given.Shade" } } else &.{} } }, .name = b.fmt("{s}.zig", .{name}), .library = folder, .libraries = with_shapes });
    }
    const dyn_h = header(b, cli, "dyn", false);

    // C++
    const skry_hpp = skryHeader(b, cli);
    const hpp = struct {
        fn of(bb: *std.Build, c: *std.Build.Step.Compile, name: []const u8, link: bool) std.Build.LazyPath {
            return generate(bb, c, .{ .as = .{ .cpp = .{ .linked = if (link) .all else .none } }, .name = bb.fmt("{s}.hpp", .{name}), .library = bb.path(bb.fmt("tests/units/{s}", .{name})) });
        }
    };
    var libs_hpp: [2]std.Build.LazyPath = undefined;
    for ([_][]const u8{ "shapes", "drawing" }, [_]std.Build.LazyPath{ shapes, drawing }, &libs_hpp) |name, folder, *out| {
        out.* = generate(b, cli, .{ .as = .{ .cpp = .{} }, .name = b.fmt("{s}.hpp", .{name}), .library = folder, .libraries = with_shapes });
    }
    // Rust
    const skry_rs = skryCrate(b, cli);
    const rs = struct {
        fn of(bb: *std.Build, c: *std.Build.Step.Compile, name: []const u8, link: bool) std.Build.LazyPath {
            return generate(bb, c, .{ .as = .{ .rust = .{ .linked = if (link) .all else .none } }, .name = bb.fmt("{s}.rs", .{name}), .library = bb.path(bb.fmt("tests/units/{s}", .{name})) });
        }
    };
    const rust_units = .{
        .types = rs.of(b, cli, "types", false),
        .loaded = rs.of(b, cli, "calls", false),
        .linked = rs.of(b, cli, "calls", true),
        .missing = rs.of(b, cli, "missing", false),
        .located = rs.of(b, cli, "located", false),
        .objects = rs.of(b, cli, "objects", false),
        .targets = rs.of(b, cli, "targets", false),
        .clash = rs.of(b, cli, "clash", false),
        .shapes = generate(b, cli, .{ .as = .{ .rust = .{} }, .name = "shapes.rs", .library = shapes }),
        .drawing = generate(b, cli, .{ .as = .{ .rust = .{} }, .name = "drawing.rs", .library = drawing, .libraries = with_shapes }),
    };
    // C#
    const skry_cs = skryCs(b, cli);
    const cs = struct {
        fn of(bb: *std.Build, c: *std.Build.Step.Compile, name: []const u8, link: bool) std.Build.LazyPath {
            return generate(bb, c, .{ .as = .{ .cs = .{ .linked = if (link) .all else .none } }, .name = bb.fmt("{s}.cs", .{name}), .library = bb.path(bb.fmt("tests/units/{s}", .{name})) });
        }
    };
    const cs_tests = [_]CsTest{
        .{ .source = "Types", .units = &.{cs.of(b, cli, "types", false)} },
        .{ .source = "Calls", .units = &.{ cs.of(b, cli, "calls", false), cs.of(b, cli, "missing", false) }, .define = "%3BCALLS_LOADED" },
        .{ .source = "Calls", .units = &.{cs.of(b, cli, "calls", true)} },
        .{ .source = "Located", .units = &.{cs.of(b, cli, "located", false)} },
        .{ .source = "Objects", .units = &.{cs.of(b, cli, "objects", false)} },
        .{ .source = "Targets", .units = &.{cs.of(b, cli, "targets", false)} },
        .{ .source = "Clash", .units = &.{cs.of(b, cli, "clash", false)} },
        .{ .source = "Libs", .units = &.{
            generate(b, cli, .{ .as = .{ .cs = .{} }, .name = "shapes.cs", .library = shapes }),
            generate(b, cli, .{ .as = .{ .cs = .{} }, .name = "drawing.cs", .library = drawing, .libraries = with_shapes }),
        } },
    };
    const dotnet = b.findProgram(.{ .names = &.{"dotnet"} });
    const cpp_tests = [_]struct { []const u8, []const u8, []const std.Build.LazyPath, []const []const u8, bool }{
        .{ "cpp-types", "types", &.{hpp.of(b, cli, "types", false)}, &.{}, false },
        .{ "cpp-calls-loaded", "calls", &.{ hpp.of(b, cli, "calls", false), hpp.of(b, cli, "missing", false) }, &.{"-DCALLS_LOADED"}, true },
        .{ "cpp-calls-linked", "calls", &.{hpp.of(b, cli, "calls", true)}, &.{}, true },
        .{ "cpp-located", "located", &.{hpp.of(b, cli, "located", false)}, &.{}, true },
        .{ "cpp-objects", "objects", &.{hpp.of(b, cli, "objects", false)}, &.{}, true },
        .{ "cpp-targets", "targets", &.{hpp.of(b, cli, "targets", false)}, &.{}, true },
        .{ "cpp-stack", "stack", &.{hpp.of(b, cli, "stack", true)}, &.{}, true },
        .{ "cpp-clash", "clash", &.{hpp.of(b, cli, "clash", false)}, &.{}, true },
        .{ "cpp-libs", "libs", &libs_hpp, &.{}, true },
    };
    // The target, plus 32-bit on 64-bit Windows and Linux
    const r = target.result;
    const x86 = r.cpu.arch == .x86_64 and (r.os.tag == .windows or r.os.tag == .linux);
    const on = [_]std.Build.ResolvedTarget{ target, b.resolveTargetQuery(.{ .cpu_arch = .x86, .os_tag = r.os.tag, .abi = r.abi }) };
    for (on[0..if (x86) 2 else 1]) |t| {
        const obj = b.addObject(.{ .name = "types", .root_module = cModule(b, t, optimize, "tests/c/types.c", &.{types}, &.{}) });
        tests.dependOn(&obj.step);
        // Tail arrays are an extension C++ compilers have, and a union may be left out
        const cpp_msvc = t.result.abi == .msvc;
        const as_cpp = b.createModule(.{ .target = t, .optimize = optimize, .link_libc = true, .link_libcpp = !cpp_msvc });
        for ([_]std.Build.LazyPath{ objects, rt_h, types }) |h| as_cpp.addIncludePath(h.dirname());
        const as_cpp_flags: []const []const u8 = &.{ "-std=c++20", "-Wall", "-Wextra", "-pedantic", "-Werror", "-Wno-unused-function", "-Wno-zero-length-array", "-Wno-missing-field-initializers" };
        as_cpp.addCSourceFile(.{ .file = b.path("tests/c/as_cpp.cpp"), .flags = if (cpp_msvc) std.mem.concat(b.allocator, []const u8, &.{ as_cpp_flags, &.{"-Wno-unused-command-line-argument"} }) catch @panic("OOM") else as_cpp_flags });
        tests.dependOn(&b.addObject(.{ .name = "as_cpp", .root_module = as_cpp }).step);
        const windows = t.result.os.tag == .windows;
        const skry_types = b.createModule(.{ .root_source_file = zig_skry, .target = t, .optimize = optimize });
        const with_skry: []const std.Build.Module.Import = &.{.{ .name = "skry", .module = skry_types }};
        // Run it if there's a main, else just compile
        for ([_]struct { []const u8, []const u8, []const struct { []const u8, std.Build.LazyPath }, bool }{
            .{ "types", "types", &.{.{ "unit", zig_types }}, false },
            .{ "objects", "objects", &.{.{ "unit", zig_objects }}, true },
            .{ "calls-loaded", "calls", &.{ .{ "unit", zig_loaded }, .{ "missing", zig_missing } }, true },
            .{ "calls-linked", "calls", &.{ .{ "unit", zig_linked }, .{ "missing", zig_missing } }, true },
            .{ "calls-some-linked", "calls", &.{ .{ "unit", zig_some }, .{ "missing", zig_missing } }, true },
            .{ "stack", "stack", &.{.{ "unit", zig_stack }}, true },
            .{ "located", "located", &.{.{ "unit", zig_located }}, true },
            .{ "targets", "targets", &.{.{ "unit", zig_targets }}, true },
            .{ "clash", "clash", &.{.{ "unit", zig_clash }}, true },
            .{ "libs", "libs", &.{ .{ "shapes", libs[1][0] }, .{ "drawing", libs[1][1] } }, true },
        }) |mode| {
            const name, const source, const units, const has_main = mode;
            const m = b.createModule(.{ .root_source_file = b.path(b.fmt("tests/zig/{s}.zig", .{source})), .target = t, .optimize = optimize, .link_libc = needsLibc(t) });
            var made: [2]*std.Build.Module = undefined;
            for (units, 0..) |unit, i| {
                made[i] = b.createModule(.{ .root_source_file = unit[1], .target = t, .optimize = optimize, .imports = with_skry });
                m.addImport(unit[0], made[i]);
            }
            if (std.mem.eql(u8, name, "libs")) {
                // Drawing imports Shapes
                made[1].addImport("shapes", made[0]);
                const given = b.createModule(.{ .root_source_file = b.path("tests/zig/given.zig"), .target = t, .optimize = optimize });
                made[0].addImport("given", given);
                m.addImport("given", given);
            }
            const zig_name = b.fmt("zig-{s}", .{name});
            if (!has_main) {
                tests.dependOn(&b.addObject(.{ .name = zig_name, .root_module = m }).step);
                continue;
            }
            if (windows) for ([_][]const u8{ "kernel32", "user32", "ntdll" }) |lib| m.linkSystemLibrary(lib, .{});
            // Calls C++ classes built with MSVC's ABI through the traits
            if (windows and std.mem.eql(u8, source, "calls")) {
                const msvc = b.resolveTargetQuery(.{ .cpu_arch = t.result.cpu.arch, .os_tag = .windows, .abi = .msvc });
                const oracle = b.addObject(.{ .name = "oracle", .root_module = b.createModule(.{ .target = msvc, .optimize = optimize }) });
                oracle.root_module.addCSourceFile(.{ .file = b.path("tests/zig/oracle.cpp"), .flags = &.{ "-std=c++17", "-fno-exceptions", "-fno-rtti", "-nostdinc++" } });
                m.addObject(oracle);
            }
            // A library with the exports the generated externs name
            if (std.mem.eql(u8, name, "stack")) {
                const lib = b.createModule(.{ .root_source_file = b.path("tests/zig/stack_lib.zig"), .target = t, .optimize = optimize });
                for (units) |unit| lib.addImport(unit[0], b.createModule(.{ .root_source_file = unit[1], .target = t, .optimize = optimize, .imports = with_skry }));
                const dll = b.addLibrary(.{ .linkage = .dynamic, .name = "stack", .root_module = lib });
                m.linkLibrary(dll);
                // Where `-lstack` finds it
                m.addLibraryPath(if (windows) dll.getEmittedImplib().dirname() else dll.getEmittedBin().dirname());
            }
            const run = b.addRunArtifact(b.addExecutable(.{ .name = zig_name, .root_module = m }));
            run.expectExitCode(0);
            tests.dependOn(&run.step);
        }
        // dyn against Zig's own calls
        const lang_on = b.createModule(.{ .root_source_file = b.path("lang/root.zig"), .target = t, .optimize = optimize });
        const dyn_on = b.createModule(.{ .root_source_file = b.path("dyn/root.zig"), .target = t, .optimize = optimize, .imports = &.{.{ .name = "skry_lang", .module = lang_on }} });
        dyn_on.addAssemblyFile(b.path("dyn/dyn.S"));
        const calls = b.createModule(.{ .root_source_file = b.path("tests/dyn/calls.zig"), .target = t, .optimize = optimize, .imports = &.{
            .{ .name = "skry_dyn", .module = dyn_on },
            .{ .name = "skry_lang", .module = lang_on },
            .{ .name = "unit", .module = b.createModule(.{ .root_source_file = zig_dyn, .target = t, .optimize = optimize, .imports = with_skry }) },
        } });
        calls.addAnonymousImport("dyn.skry", .{ .root_source_file = b.path("tests/units/dyn/dyn.skry") });
        calls.addIncludePath(dyn_h.dirname());
        calls.addCSourceFile(.{ .file = b.path("tests/dyn/oracle.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function" } });
        calls.link_libc = true;
        tests.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "dyn-calls", .root_module = calls })).step);
        // skry_rt, its Zig library, and skry_rpc between two peers
        const api_on = b.createModule(.{ .root_source_file = rt_zig, .target = t, .optimize = optimize, .imports = with_skry });
        const rt_zig_on = b.createModule(.{ .root_source_file = b.path("rt/zig/root.zig"), .target = t, .optimize = optimize, .imports = &.{.{ .name = "api", .module = api_on }} });
        const rt_on = b.createModule(.{ .root_source_file = b.path("rt/root.zig"), .target = t, .optimize = optimize, .link_libc = needsLibc(t), .imports = &.{
            .{ .name = "skry_lang", .module = lang_on },
            .{ .name = "skry_dyn", .module = dyn_on },
            .{ .name = "api", .module = api_on },
            .{ .name = "skry_rt_zig", .module = rt_zig_on },
        } });
        const rt_zig_test = b.createModule(.{ .root_source_file = b.path("tests/rt/zig.zig"), .target = t, .optimize = optimize, .imports = &.{
            .{ .name = "skry_rt", .module = rt_on },
            .{ .name = "skry_rt_zig", .module = rt_zig_on },
        } });
        tests.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "rt-zig", .root_module = rt_zig_test })).step);
        // Old and new versions of a unit calling each other
        const bridge_test = b.createModule(.{ .root_source_file = b.path("tests/rt/bridge.zig"), .target = t, .optimize = optimize, .imports = &.{
            .{ .name = "skry_rt", .module = rt_on },
            .{ .name = "skry_dyn", .module = dyn_on },
            .{ .name = "skry_lang", .module = lang_on },
            .{ .name = "before", .module = b.createModule(.{ .root_source_file = zig_before, .target = t, .optimize = optimize, .imports = with_skry }) },
            .{ .name = "after", .module = b.createModule(.{ .root_source_file = zig_after, .target = t, .optimize = optimize, .imports = with_skry }) },
        } });
        for ([_][]const u8{ "before", "after" }) |name| bridge_test.addAnonymousImport(b.fmt("{s}.skry", .{name}), .{ .root_source_file = b.path(b.fmt("tests/units/{s}/{s}.skry", .{ name, name })) });
        tests.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "rt-bridge", .root_module = bridge_test })).step);
        const rpc_test = b.createModule(.{ .root_source_file = b.path("tests/rpc/rpc.zig"), .target = t, .optimize = optimize, .imports = &.{
            .{ .name = "skry_rpc", .module = b.createModule(.{ .root_source_file = b.path("rpc/root.zig"), .target = t, .optimize = optimize, .imports = &.{
                .{ .name = "skry_lang", .module = lang_on },
                .{ .name = "skry_dyn", .module = dyn_on },
                .{ .name = "skry_rt_zig", .module = rt_zig_on },
            } }) },
            .{ .name = "skry_dyn", .module = dyn_on },
            .{ .name = "skry_lang", .module = lang_on },
            .{ .name = "skry_rt", .module = rt_on },
            .{ .name = "skry_rt_zig", .module = rt_zig_on },
            .{ .name = "unit", .module = b.createModule(.{ .root_source_file = zig_rpc, .target = t, .optimize = optimize, .imports = with_skry }) },
        } });
        rpc_test.addAnonymousImport("rpc.skry", .{ .root_source_file = b.path("tests/units/rpc/rpc.skry") });
        tests.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "rpc", .root_module = rpc_test })).step);
        // skry_rt's library, linked from C and C++
        const rt_lib = b.addLibrary(.{ .linkage = .dynamic, .name = "skry_rt", .root_module = b.createModule(.{ .root_source_file = b.path("rt/root.zig"), .target = t, .optimize = optimize, .link_libc = needsLibc(t), .imports = &.{
            .{ .name = "skry_lang", .module = lang_on },
            .{ .name = "skry_dyn", .module = dyn_on },
            .{ .name = "api", .module = api_on },
            .{ .name = "skry_rt_zig", .module = rt_zig_on },
        } }) });
        for ([_]struct { []const u8, *std.Build.Module }{
            .{ "c-rt", cModule(b, t, optimize, "tests/c/rt.c", &.{rt_h}, &.{}) },
            .{ "cpp-rt", cppModule(b, t, optimize, "tests/cpp/rt.cpp", skry_hpp, &.{ rt_hpp, b.path("rt/cpp/skry_rt.hpp") }, &.{}) },
        }) |rt_test| {
            rt_test[1].linkLibrary(rt_lib);
            const run = b.addRunArtifact(b.addExecutable(.{ .name = rt_test[0], .root_module = rt_test[1] }));
            run.expectExitCode(0);
            tests.dependOn(&run.step);
        }
        for (cpp_tests) |mode| {
            const name, const source, const headers, const flags, const runs = mode;
            const m = cppModule(b, t, optimize, b.fmt("tests/cpp/{s}.cpp", .{source}), skry_hpp, headers, flags);
            if (!runs) {
                tests.dependOn(&b.addObject(.{ .name = name, .root_module = m }).step);
                continue;
            }
            if (windows) for ([_][]const u8{ "kernel32", "user32", "ntdll" }) |lib| m.linkSystemLibrary(lib, .{});
            // With a C file, as they share locators
            if (std.mem.eql(u8, source, "located")) {
                m.addIncludePath(located.dirname());
                m.addCSourceFile(.{ .file = b.path("tests/cpp/located_c.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function" } });
            }
            // Calls C++ classes built with MSVC's ABI
            if (windows and std.mem.eql(u8, source, "calls")) {
                const msvc = b.resolveTargetQuery(.{ .cpu_arch = t.result.cpu.arch, .os_tag = .windows, .abi = .msvc });
                const oracle = b.addObject(.{ .name = "oracle", .root_module = b.createModule(.{ .target = msvc, .optimize = optimize }) });
                oracle.root_module.addCSourceFile(.{ .file = b.path("tests/zig/oracle.cpp"), .flags = &.{ "-std=c++17", "-fno-exceptions", "-fno-rtti", "-nostdinc++" } });
                m.addObject(oracle);
                m.addCMacro("SKRY_ORACLE", "1");
            }
            const run = b.addRunArtifact(b.addExecutable(.{ .name = name, .root_module = m }));
            run.expectExitCode(0);
            tests.dependOn(&run.step);
        }
        // Only if rustc has the target's standard library
        if (rustTarget(b, t)) |triple| {
            const rust: Rust = .{ .b = b, .tests = tests, .triple = triple, .optimize = optimize, .runs = rustLinks(b, triple) };
            const skry_rlib = rust.crate(.{ .name = "skry", .root = skry_rs });
            const unit = struct {
                fn of(rc: Rust, name: []const u8, root: std.Build.LazyPath, v: std.Build.LazyPath) std.Build.LazyPath {
                    return rc.crate(.{ .name = name, .root = root, .deps = &.{.{ "skry", v }} });
                }
            };
            const missing_rlib = unit.of(rust, "missing", rust_units.missing, skry_rlib);
            // The C++ oracle, if the calls test links
            const oracle: []const std.Build.LazyPath = if (windows and rust.runs) blk: {
                const msvc = b.resolveTargetQuery(.{ .cpu_arch = t.result.cpu.arch, .os_tag = .windows, .abi = .msvc });
                const o = b.addObject(.{ .name = "oracle", .root_module = b.createModule(.{ .target = msvc, .optimize = optimize, .sanitize_c = .off }) });
                o.root_module.addCSourceFile(.{ .file = b.path("tests/zig/oracle.cpp"), .flags = &.{ "-std=c++17", "-fno-exceptions", "-fno-rtti", "-nostdinc++" } });
                break :blk b.allocator.dupe(std.Build.LazyPath, &.{o.getEmittedBin()}) catch @panic("OOM");
            } else &.{};
            const with_oracle: []const []const u8 = if (oracle.len > 0) &.{"skry_oracle"} else &.{};
            _ = rust.crate(.{ .name = "types_test", .root = b.path("tests/rust/types.rs"), .deps = &.{ .{ "skry", skry_rlib }, .{ "types", unit.of(rust, "types", rust_units.types, skry_rlib) } } });
            _ = rust.crate(.{ .name = "calls_loaded", .root = b.path("tests/rust/calls.rs"), .main = true, .objects = oracle, .cfgs = if (oracle.len > 0) &.{ "calls_loaded", "skry_oracle" } else &.{"calls_loaded"}, .deps = &.{
                .{ "skry", skry_rlib }, .{ "calls", unit.of(rust, "calls", rust_units.loaded, skry_rlib) }, .{ "missing", missing_rlib },
            } });
            _ = rust.crate(.{ .name = "calls_linked", .root = b.path("tests/rust/calls.rs"), .main = true, .objects = oracle, .cfgs = with_oracle, .deps = &.{
                .{ "skry", skry_rlib }, .{ "calls", unit.of(rust, "calls", rust_units.linked, skry_rlib) },
            } });
            for ([_]struct { []const u8, []const u8, std.Build.LazyPath }{
                .{ "located", "located", rust_units.located },
                .{ "objects", "objects", rust_units.objects },
                .{ "targets", "games", rust_units.targets },
            }) |test_| {
                const name, const crate, const generated = test_;
                _ = rust.crate(.{ .name = b.fmt("{s}_test", .{name}), .root = b.path(b.fmt("tests/rust/{s}.rs", .{name})), .main = true, .deps = &.{
                    .{ "skry", skry_rlib }, .{ crate, unit.of(rust, crate, generated, skry_rlib) },
                } });
            }
            // Name clashes are avoided
            _ = unit.of(rust, "clash", rust_units.clash, skry_rlib);
            // A crate and the one it uses
            const shapes_rlib = unit.of(rust, "shapes", rust_units.shapes, skry_rlib);
            const drawing_rlib = rust.crate(.{ .name = "drawing", .root = rust_units.drawing, .deps = &.{ .{ "skry", skry_rlib }, .{ "shapes", shapes_rlib } } });
            _ = rust.crate(.{ .name = "libs_test", .root = b.path("tests/rust/libs.rs"), .main = true, .deps = &.{ .{ "skry", skry_rlib }, .{ "shapes", shapes_rlib }, .{ "drawing", drawing_rlib } } });
            // skry_rt, with its library's path as the argument
            const rt_rlib = unit.of(rust, "skryrt", rt_rs, skry_rlib);
            const skry_rt_rlib = rust.crate(.{ .name = "skry_rt", .root = b.path("rt/rust/lib.rs"), .deps = &.{ .{ "skry", skry_rlib }, .{ "skryrt", rt_rlib } } });
            _ = rust.crate(.{ .name = "rt_test", .root = b.path("tests/rust/rt.rs"), .main = true, .args = &.{rt_lib.getEmittedBin()}, .deps = &.{
                .{ "skry", skry_rlib }, .{ "skryrt", rt_rlib }, .{ "skry_rt", skry_rt_rlib },
            } });
        }
        // Only if there's dotnet. Run if it can, else just build
        if (dotnet) |exe| {
            const runs = csRuns(b, t);
            // The C++ oracle as a library the calls tests load
            const oracle: ?std.Build.LazyPath = if (windows and runs) blk: {
                const msvc = b.resolveTargetQuery(.{ .cpu_arch = t.result.cpu.arch, .os_tag = .windows, .abi = .msvc });
                const dll = b.addLibrary(.{ .linkage = .dynamic, .name = "oracle", .root_module = b.createModule(.{ .target = msvc, .optimize = optimize, .sanitize_c = .off }) });
                dll.root_module.addCSourceFile(.{ .file = b.path("tests/zig/oracle.cpp"), .flags = &.{ "-std=c++17", "-fno-exceptions", "-fno-rtti", "-DSKRY_ORACLE_DLL" } });
                dll.entry = .disabled;
                break :blk dll.getEmittedBin();
            } else null;
            for (cs_tests) |c| csTest(b, tests, exe, t, optimize, runs, skry_cs, c, if (std.mem.eql(u8, c.source, "Calls")) oracle else null);
            csTest(b, tests, exe, t, optimize, runs, skry_cs, .{ .source = "Rt", .units = &.{ rt_cs, b.path("rt/cs/SkryRt.cs") } }, rt_lib.getEmittedBin());
        }
        for ([_]struct { []const u8, []const u8, []const std.Build.LazyPath, []const []const u8 }{
            .{ "calls-loaded", "tests/c/calls.c", &.{ loaded, missing }, &.{"-DCALLS_LOADED"} },
            .{ "calls-linked", "tests/c/calls.c", &.{ linked, missing }, &.{} },
            .{ "located", "tests/c/located.c", &.{located}, &.{} },
            .{ "objects", "tests/c/objects.c", &.{objects}, &.{} },
            .{ "targets", "tests/c/targets.c", &.{games}, &.{} },
            .{ "stack", "tests/c/stack.c", &.{stack}, &.{} },
            .{ "clash", "tests/c/clash.c", &.{clash}, &.{} },
            .{ "libs", "tests/c/libs.c", &libs[0], &.{} },
        }) |mode| {
            const name, const source, const headers, const flags = mode;
            const m = cModule(b, t, optimize, source, headers, flags);
            if (windows) for ([_][]const u8{ "kernel32", "user32", "ntdll" }) |lib| m.linkSystemLibrary(lib, .{});
            const run = b.addRunArtifact(b.addExecutable(.{ .name = name, .root_module = m }));
            run.expectExitCode(0);
            tests.dependOn(&run.step);
        }
    }
}

/// Skry's parser, for builds that read `.skry` themselves.
pub const syntax = struct {
    pub const parse = @import("lang/syntax/parse.zig").parse;
    pub const Ast = @import("lang/syntax/Ast.zig");
};

/// What `generate` makes.
pub const Generate = struct {
    as: union(enum) {
        json,

        /// A folder with the library's `.skb`, and in `deps` the `.skb` of each library it uses.
        skb,
        hash,
        c: struct { prefix: []const u8 = "", linked: Linked = .none },
        zig: struct {
            linked: Linked = .none,

            /// Your own types to use instead, like `lib_math.Vec2` for `Math.Vec2`.
            types: []const struct { []const u8, []const u8 } = &.{},
        },
        cpp: struct { linked: Linked = .none },
        rust: struct { linked: Linked = .none },
        cs: struct { linked: Linked = .none },
        slang,
    },

    /// The output file, like `win32.h`.
    name: []const u8,

    /// The library's folder, with its `skry.json`.
    library: std.Build.LazyPath,

    /// The libraries it uses that its `skry.json` lists without a path.
    libraries: []const Library = &.{},
    defines: []const []const u8 = &.{},
};

/// Which libraries to link. The rest load on first call.
pub const Linked = union(enum) {
    none,
    all,

    /// Only these, like `kernel32.dll`.
    only: []const []const u8,
};

pub const Library = struct { name: []const u8, dir: std.Build.LazyPath };

/// Runs `skry` as a build step. `skry` has to be built for the host.
pub fn generate(b: *std.Build, skry: *std.Build.Step.Compile, g: Generate) std.Build.LazyPath {
    const run = b.addRunArtifact(skry);
    run.addArg(@tagName(g.as));
    const out = if (g.as == .skb) run.addOutputDirectoryArg(g.name) else run.addOutputFileArg(g.name);
    // So a change to any file it reads runs it again
    run.addArg("--depfile");
    _ = run.addDepFileOutputArg2(b.fmt("{s}.d", .{g.name}), .{});
    switch (g.as) {
        .json, .skb, .hash, .slang => {},
        inline else => |options| switch (options.linked) {
            .none => {},
            .all => run.addArg("--linked"),
            .only => |names| run.addArg(b.fmt("--linked={s}", .{std.mem.join(b.allocator, ",", names) catch @panic("OOM")})),
        },
    }
    if (g.as == .zig) for (g.as.zig.types) |t| run.addArgs(&.{ "--type", b.fmt("{s}={s}", .{ t[0], t[1] }) });
    if (g.as == .c and g.as.c.prefix.len > 0) run.addArgs(&.{ "--prefix", g.as.c.prefix });
    for (g.defines) |d| run.addArgs(&.{ "-D", d });
    var tracked: std.hash_map.String(void) = .empty;
    for (g.libraries) |l| {
        run.addArg("--library");
        run.addDirectoryArg2(l.dir, .{ .prefix = b.fmt("{s}=", .{l.name}) });
        track(b, run, l.dir, g.libraries, &tracked);
    }
    run.addDirectoryArg2(g.library, .{});
    track(b, run, g.library, g.libraries, &tracked);
    return out;
}

/// What `reflect` writes as Skry.
pub const Reflect = struct {
    /// Each Skry name and the Zig type it's given by, like `Wraith.PixelFormat` and `texzel.dxgi.Format`.
    types: []const struct { []const u8, []const u8 },

    /// The modules those types are in, made for the host, by the names they use.
    modules: []const struct { []const u8, *std.Build.Module } = &.{},

    /// The output file.
    name: []const u8 = "reflected.skry",
};

/// Writes a program's own Zig types as Skry, built with `r.modules` and run on the host.
pub fn reflect(b: *std.Build, skry: *std.Build.Step.Compile, r: Reflect) std.Build.LazyPath {
    const gen = b.addRunArtifact(skry);
    gen.addArgs(&.{ "zig", "reflect" });
    const source = gen.addOutputFileArg("reflect.zig");
    for (r.types) |t| gen.addArgs(&.{ "--type", b.fmt("{s}={s}", .{ t[0], t[1] }) });
    const m = b.createModule(.{ .root_source_file = source, .target = b.graph.host });
    for (r.modules) |x| m.addImport(x[0], x[1]);
    const run = b.addRunArtifact(b.addExecutable(.{ .name = "skry-reflect", .root_module = m }));
    return run.addOutputFileArg(r.name);
}

/// A copy of library `folder` with `reflect`'s file in it, to fill its extern declarations.
pub fn withReflected(b: *std.Build, skry: *std.Build.Step.Compile, folder: std.Build.LazyPath, r: Reflect) std.Build.LazyPath {
    const out = b.addWriteFiles();
    _ = out.addCopyDirectory(folder, "", .{});
    _ = out.addCopyFile(reflect(b, skry, r), r.name);
    return out.getDirectory();
}

/// Opens a library's folder, or null if the build makes it.
fn openFolder(b: *std.Build, folder: std.Build.LazyPath) ?std.Io.Dir {
    const io = b.graph.io;
    const root: std.Build.Cache.Path, const sub = switch (folder) {
        .src_path => |p| .{ p.owner.package.root, p.sub_path },
        .dependency => |d| .{ d.dependency.package.root, d.sub_path },
        .cwd_relative => |p| return std.Io.Dir.cwd().openDir(io, p, .{ .iterate = true }) catch null,
        else => return null,
    };
    const path = if (root.sub_path.len == 0) sub else b.pathJoin(&.{ root.sub_path, sub });
    return root.root_dir.handle.openDir(io, path, .{ .iterate = true }) catch null;
}

/// Tracks every file in a library's folder, so new files run `skry` again too.
fn track(b: *std.Build, run: *std.Build.Step.Run, folder: std.Build.LazyPath, given: []const Library, tracked: *std.hash_map.String(void)) void {
    const io = b.graph.io;
    var dir = openFolder(b, folder) orelse return;
    defer dir.close(io);
    const key = dir.realPathFileAlloc(io, ".", b.allocator) catch return;
    if ((tracked.getOrPut(b.allocator, key) catch @panic("OOM")).found_existing) return;
    trackFiles(b, run, folder, dir);
    // Libraries it uses by path
    const manifest = folder.path(b, "skry.json");
    b.dependOnFileContents(manifest);
    const text = dir.readFileAlloc(io, "skry.json", b.allocator, .limited(1 << 20)) catch return;
    const m = std.json.parseFromSliceLeaky(@import("lang/library.zig").Manifest, b.allocator, text, .{ .ignore_unknown_fields = true }) catch return;
    for (m.libraries.map.values()) |dep| if (dep.path) |p| track(b, run, folder.path(b, p), given, tracked);
}

fn trackFiles(b: *std.Build, run: *std.Build.Step.Run, folder: std.Build.LazyPath, dir: std.Io.Dir) void {
    const io = b.graph.io;
    b.dependOnDirectoryMetadata(folder);
    var it = dir.iterate();
    while (it.next(io) catch return) |e| switch (e.kind) {
        .file => if (std.mem.endsWith(u8, e.name, ".skry") or std.mem.eql(u8, e.name, "skry.json")) run.addFileInput(folder.path(b, e.name)),
        .directory => {
            var inner = dir.openDir(io, e.name, .{ .iterate = true }) catch continue;
            defer inner.close(io);
            // A folder with its own `skry.json` is another library
            if (inner.access(io, "skry.json", .{})) |_| continue else |_| {}
            trackFiles(b, run, folder.path(b, e.name), inner);
        },
        else => {},
    };
}

/// skry_rt's modules for Zig. Make one set per binary.
pub const Runtime = struct { api: *std.Build.Module, rt: *std.Build.Module, zig: *std.Build.Module, rpc: *std.Build.Module };

/// `dep` is built for the target, `skry` for the host, and `types` is your `skry` module.
pub fn runtime(b: *std.Build, dep: *std.Build.Dependency, skry: *std.Build.Step.Compile, types: *std.Build.Module) Runtime {
    const target = types.resolved_target.?;
    const optimize = types.optimize.?;
    const rt_zig = generate(b, skry, .{ .as = .{ .zig = .{} }, .name = "skryrt.zig", .library = dep.path("rt") });
    const api = b.createModule(.{ .root_source_file = rt_zig, .target = target, .optimize = optimize, .imports = &.{.{ .name = "skry", .module = types }} });
    const lang = dep.module("skry_lang");
    const dyn = dep.module("skry_dyn");
    const zig = b.createModule(.{ .root_source_file = dep.path("rt/zig/root.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "api", .module = api }} });
    return .{
        .api = api,
        .rt = b.createModule(.{ .root_source_file = dep.path("rt/root.zig"), .target = target, .optimize = optimize, .link_libc = needsLibc(target), .imports = &.{
            .{ .name = "skry_lang", .module = lang },
            .{ .name = "skry_dyn", .module = dyn },
            .{ .name = "api", .module = api },
            .{ .name = "skry_rt_zig", .module = zig },
        } }),
        .zig = zig,
        .rpc = b.createModule(.{ .root_source_file = dep.path("rpc/root.zig"), .target = target, .optimize = optimize, .imports = &.{
            .{ .name = "skry_lang", .module = lang },
            .{ .name = "skry_dyn", .module = dyn },
            .{ .name = "skry_rt_zig", .module = zig },
        } }),
    };
}

/// `SkryRt` as a library your unit can use. Its outputs are named `skryrt`.
pub fn runtimeLibrary(dep: *std.Build.Dependency) Library {
    return .{ .name = "SkryRt", .dir = dep.path("rt") };
}

/// Skry's own types for Zig, imported as `skry`.
pub fn skryModule(b: *std.Build, skry: *std.Build.Step.Compile) std.Build.LazyPath {
    const run = b.addRunArtifact(skry);
    run.addArg("zig");
    const out = run.addOutputFileArg("skry.zig");
    run.addArg("--skry");
    return out;
}

/// Skry's own types for C++, `skry.hpp`.
pub fn skryHeader(b: *std.Build, skry: *std.Build.Step.Compile) std.Build.LazyPath {
    const run = b.addRunArtifact(skry);
    run.addArg("cpp");
    const out = run.addOutputFileArg("skry.hpp");
    run.addArg("--skry");
    return out;
}

/// Skry's own types for Rust, the `skry` crate.
pub fn skryCrate(b: *std.Build, skry: *std.Build.Step.Compile) std.Build.LazyPath {
    const run = b.addRunArtifact(skry);
    run.addArg("rust");
    const out = run.addOutputFileArg("skry.rs");
    run.addArg("--skry");
    return out;
}

/// Skry's own types for C#, `Skry.cs`.
pub fn skryCs(b: *std.Build, skry: *std.Build.Step.Compile) std.Build.LazyPath {
    const run = b.addRunArtifact(skry);
    run.addArg("cs");
    const out = run.addOutputFileArg("Skry.cs");
    run.addArg("--skry");
    return out;
}

/// One C# test.
const CsTest = struct {
    source: []const u8,
    units: []const std.Build.LazyPath,

    /// More of `DefineConstants`, each after `%3B`.
    define: []const u8 = "",
};

/// Whether dotnet can run `t` here.
fn csRuns(b: *std.Build, t: std.Build.ResolvedTarget) bool {
    const host = b.graph.host.result;
    const r = t.result;
    if (r.os.tag != host.os.tag) return false;
    if (r.cpu.arch == host.cpu.arch) return true;
    if (host.os.tag != .windows or host.cpu.arch != .x86_64 or r.cpu.arch != .x86) return false;
    return dotnetX86(b) != null;
}

/// Where 32-bit .NET is on x64 Windows, if installed.
fn dotnetX86(b: *std.Build) ?[]const u8 {
    const programs = b.graph.environ_map.get("ProgramFiles(x86)") orelse return null;
    const root = b.pathJoin(&.{ programs, "dotnet" });
    std.Io.Dir.cwd().access(b.graph.io, b.pathJoin(&.{ root, "dotnet.exe" }), .{}) catch return null;
    return root;
}

/// Runs or builds a C# test's project.
fn csTest(b: *std.Build, tests: *std.Build.Step, dotnet: []const u8, t: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, runs: bool, skry_cs: std.Build.LazyPath, c: CsTest, arg: ?std.Build.LazyPath) void {
    const r = t.result;
    const os = switch (r.os.tag) {
        .windows => "WINDOWS",
        .linux => "LINUX",
        .macos => "MACOS",
        else => return,
    };
    const arch: []const u8, const platform: []const u8 = switch (r.cpu.arch) {
        .x86 => .{ "X86", "x86" },
        .x86_64 => .{ "X64", "x64" },
        .aarch64 => .{ "ARM64", "arm64" },
        else => return,
    };
    const files = b.addWriteFiles();
    _ = files.addCopyFile(b.path("tests/cs/Test.csproj"), "Test.csproj");
    _ = files.addCopyFile(b.path(b.fmt("tests/cs/{s}.cs", .{c.source})), b.fmt("{s}.cs", .{c.source}));
    _ = files.addCopyFile(skry_cs, "Skry.cs");
    for (c.units, 0..) |unit, i| _ = files.addCopyFile(unit, b.fmt("unit{d}.g.cs", .{i}));
    const run = b.addSystemCommand(if (runs) &.{ dotnet, "run", "--project" } else &.{ dotnet, "build" });
    run.addDirectoryArg(files.getDirectory());
    run.addArgs(&.{ "-v:q", "-tl:off" });
    run.addArgs(&.{ b.fmt("-p:DefineConstants=SKRY_{s}%3BSKRY_{s}{s}", .{ os, arch, c.define }), b.fmt("-p:PlatformTarget={s}", .{platform}) });
    if (optimize != .debug) run.addArgs(&.{ "-c", "Release" });
    // A host for another platform may not be there
    if (!runs) run.addArgs(&.{ "-p:UseAppHost=false", "-clp:NoSummary" });
    _ = run.addPrefixedOutputDirectoryArg("--artifacts-path=", "artifacts");
    if (runs) if (arg) |a| {
        run.addArg("--");
        run.addFileArg(a);
    };
    run.setName(b.fmt("cs {s}{s} {s}", .{ c.source, if (c.define.len > 0) " loaded" else "", platform }));
    run.setEnvironmentVariable("DOTNET_NOLOGO", "1");
    run.setEnvironmentVariable("DOTNET_CLI_TELEMETRY_OPTOUT", "1");
    // So a 32-bit program finds 32-bit .NET, whatever DOTNET_ROOT says
    if (runs and r.cpu.arch == .x86 and b.graph.host.result.cpu.arch == .x86_64) if (dotnetX86(b)) |root| run.setEnvironmentVariable("DOTNET_ROOT(x86)", root);
    // dotnet writes errors to stdout
    run.stdio = .inherit;
    tests.dependOn(&run.step);
}

/// Rust's name for `t`, if rustc has its standard library.
fn rustTarget(b: *std.Build, t: std.Build.ResolvedTarget) ?[]const u8 {
    const r = t.result;
    const arch = switch (r.cpu.arch) {
        .x86_64 => "x86_64",
        .x86 => "i686",
        .aarch64 => "aarch64",
        else => return null,
    };
    const rest = switch (r.os.tag) {
        .windows => if (r.abi == .msvc) "pc-windows-msvc" else if (r.cpu.arch == .aarch64) "pc-windows-gnullvm" else "pc-windows-gnu",
        .linux => "unknown-linux-gnu",
        .macos => "apple-darwin",
        else => return null,
    };
    const triple = b.fmt("{s}-{s}", .{ arch, rest });
    var code: u8 = 0;
    const out = b.runAllowFail(&.{ "rustc", "--print", "target-libdir", "--target", triple }, &code, .ignore) catch return null;
    std.Io.Dir.cwd().access(b.graph.io, std.mem.trim(u8, out, " \r\n"), .{}) catch return null;
    return triple;
}

/// Whether rustc can link and run `triple` here.
fn rustLinks(b: *std.Build, triple: []const u8) bool {
    var code: u8 = 0;
    const out = b.runAllowFail(&.{ "rustc", "-vV" }, &code, .ignore) catch return false;
    var lines = std.mem.tokenizeAny(u8, out, "\r\n");
    const host = while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "host: ")) break line[6..];
    } else return false;
    if (std.mem.eql(u8, host, triple)) return true;
    const Pair = struct { []const u8, []const u8 };
    for ([_]Pair{ .{ "x86_64-pc-windows-msvc", "i686-pc-windows-msvc" }, .{ "x86_64-unknown-linux-gnu", "i686-unknown-linux-gnu" }, .{ "aarch64-apple-darwin", "x86_64-apple-darwin" } }) |pair| {
        if (std.mem.eql(u8, host, pair[0]) and std.mem.eql(u8, triple, pair[1])) return true;
    }
    return false;
}

/// Rust's tests for one target.
const Rust = struct {
    b: *std.Build,
    tests: *std.Build.Step,
    triple: []const u8,
    optimize: std.builtin.OptimizeMode,

    /// Whether programs can link and run here.
    runs: bool,

    const Crate = struct {
        name: []const u8,
        root: std.Build.LazyPath,

        /// Dependencies, by name.
        deps: []const struct { []const u8, std.Build.LazyPath } = &.{},

        /// A program. Only checked if it can't link.
        main: bool = false,
        cfgs: []const []const u8 = &.{},

        /// Objects to link.
        objects: []const std.Build.LazyPath = &.{},

        /// Files to pass to the program.
        args: []const std.Build.LazyPath = &.{},
    };

    /// Builds a crate and gives its library's path.
    fn crate(r: Rust, c: Crate) std.Build.LazyPath {
        const b = r.b;
        const program = c.main and r.runs;
        const run = b.addSystemCommand(&.{ "rustc", "--edition", "2024", "--crate-type", if (c.main) "bin" else "rlib", "--crate-name", c.name, "--target", r.triple, "-D", "warnings" });
        if (r.optimize != .debug) run.addArgs(&.{ "-C", "opt-level=3" });
        if (c.main) run.addArgs(&.{ "--check-cfg", "cfg(calls_loaded, skry_oracle)" });
        if (c.main and !r.runs) run.addArg("--emit=metadata");
        if (program) for (c.objects) |o| run.addPrefixedFileArg("-Clink-arg=", o);
        for (c.cfgs) |cfg| run.addArgs(&.{ "--cfg", cfg });
        for (c.deps) |dep| {
            run.addArg("--extern");
            run.addPrefixedFileArg(b.fmt("{s}=", .{dep[0]}), dep[1]);
            run.addPrefixedDirectoryArg("-Ldependency=", dep[1].dirname());
        }
        run.addFileArg(c.root);
        run.addArg("-o");
        const file = if (program) b.fmt("{s}.exe", .{c.name}) else if (c.main) b.fmt("{s}.rmeta", .{c.name}) else b.fmt("lib{s}.rlib", .{c.name});
        const out = run.addOutputFileArg(file);
        if (!program) {
            r.tests.dependOn(&run.step);
            return out;
        }
        const exe = std.Build.Step.Run.create(b, b.fmt("run {s}", .{c.name}));
        exe.addFileArg(out);
        for (c.args) |a| exe.addFileArg(a);
        exe.expectExitCode(0);
        r.tests.dependOn(&exe.step);
        return out;
    }
};

/// A test's Zig file.
fn zigFile(b: *std.Build, cli: *std.Build.Step.Compile, name: []const u8, linked: bool) std.Build.LazyPath {
    return generate(b, cli, .{
        .as = .{ .zig = .{ .linked = if (linked) .all else .none } },
        .name = b.fmt("{s}.zig", .{name}),
        .library = b.path(b.fmt("tests/units/{s}", .{name})),
    });
}

/// A test's C header.
fn header(b: *std.Build, cli: *std.Build.Step.Compile, name: []const u8, linked: bool) std.Build.LazyPath {
    return generate(b, cli, .{
        .as = .{ .c = .{ .linked = if (linked) .all else .none } },
        .name = b.fmt("{s}.h", .{name}),
        .library = b.path(b.fmt("tests/units/{s}", .{name})),
    });
}

fn cppModule(b: *std.Build, t: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, source: []const u8, skry_hpp: std.Build.LazyPath, headers: []const std.Build.LazyPath, flags: []const []const u8) *std.Build.Module {
    // MSVC's C++ library comes with its C one
    const msvc = t.result.abi == .msvc;
    const m = b.createModule(.{ .target = t, .optimize = optimize, .link_libc = true, .link_libcpp = !msvc });
    m.addIncludePath(skry_hpp.dirname());
    for (headers) |h| m.addIncludePath(h.dirname());
    const base: []const []const u8 = &.{ "-std=c++23", "-Wall", "-Wextra", "-Werror" };
    // Zig passes `-nostdinc++` there, as it has no libc++
    const extra: []const []const u8 = if (msvc) &.{"-Wno-unused-command-line-argument"} else &.{};
    m.addCSourceFile(.{ .file = b.path(source), .flags = std.mem.concat(b.allocator, []const u8, &.{ base, extra, flags }) catch @panic("OOM") });
    return m;
}

fn cModule(b: *std.Build, t: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, source: []const u8, headers: []const std.Build.LazyPath, flags: []const []const u8) *std.Build.Module {
    const m = b.createModule(.{ .target = t, .optimize = optimize, .link_libc = true });
    for (headers) |h| m.addIncludePath(h.dirname());
    const base: []const []const u8 = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function" };
    m.addCSourceFile(.{ .file = b.path(source), .flags = std.mem.concat(b.allocator, []const u8, &.{ base, flags }) catch @panic("OOM") });
    return m;
}
