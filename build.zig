const std = @import("std");

const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const dvui_dep = b.dependency("dvui", .{ .target = target, .optimize = optimize, .backend = .sdl3 });

    const sqlite = b.dependency("sqlite", .{
        .target = target,
        .optimize = .ReleaseFast,
    });

    //const curl_dep = b.dependency("libcurl", .{ .target = target, .optimize = .ReleaseFast });
    //exe.linkLibrary(curl_dep.artifact("curl"));

    const ffmpeg_dep = b.dependency("ffmpeg", .{ .target = target, .optimize = .ReleaseFast });

    const libxml2_dep = b.dependency("libxml2", .{ .target = target, .optimize = .ReleaseFast });

    const translate_c = b.dependency("translate_c", .{});
    const transc: Translator = .init(translate_c, .{
        .c_source_file = b.path("c.h"),
        .target = target,
        .optimize = optimize,
        .default_init = true,
    });

    transc.addIncludePath(libxml2_dep.artifact("xml").getEmittedIncludeTree());
    transc.addIncludePath(ffmpeg_dep.artifact("ffmpeg").getEmittedIncludeTree());

    const exe = b.addExecutable(.{
        .name = "podcast",
        .root_module = b.createModule(.{
            .root_source_file = b.path("podcast" ++ ".zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "c", .module = transc.mod },
                .{ .name = "dvui", .module = dvui_dep.module("dvui_sdl3") },
            },
        }),
        .use_llvm = true,
    });
    exe.root_module.addImport("sqlite", sqlite.module("sqlite"));
    // links the bundled sqlite3, so leave this out if you link the system one
    exe.root_module.linkLibrary(sqlite.artifact("sqlite"));
    exe.root_module.linkLibrary(ffmpeg_dep.artifact("ffmpeg"));
    exe.root_module.linkLibrary(libxml2_dep.artifact("xml"));

    const compile_step = b.step("compile-" ++ "podcast", "Compile " ++ "podcast");
    compile_step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    b.getInstallStep().dependOn(compile_step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(compile_step);

    const run_step = b.step("podcast", "Run " ++ "podcast");
    run_step.dependOn(&run_cmd.step);
}
