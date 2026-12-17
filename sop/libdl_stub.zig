//! Defines the libdl functions that sop calls, and libc's __libc_start_main,
//! so that sop links. On glibc, libdl.so.2 loads libc.so.6, which has
//! __libc_start_main. Gpu.init replaces this library's soname,
//! placeholders.libdl, with the system's, so these functions never run.

export fn dlopen(path: ?[*:0]const u8, flags: c_int) ?*anyopaque {
    _ = path;
    _ = flags;
    @trap();
}

export fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque {
    _ = handle;
    _ = name;
    @trap();
}

export fn dlerror() ?[*:0]const u8 {
    @trap();
}

export fn __libc_start_main(
    main: *const fn (c_int, [*]const [*:0]const u8) callconv(.c) c_int,
    argc: c_int,
    argv: [*]const [*:0]const u8,
    init: ?*const anyopaque,
    fini: ?*const anyopaque,
    rtld_fini: ?*const anyopaque,
    stack_end: ?*anyopaque,
) c_int {
    _ = main;
    _ = argc;
    _ = argv;
    _ = init;
    _ = fini;
    _ = rtld_fini;
    _ = stack_end;
    @trap();
}
