//! The functions sop needs from libc, so it links. Its soname is
//! placeholders.libc, which Gpu.init replaces with the system libc's, so
//! these are never called.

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

export fn pthread_key_create(key: *c_uint, destructor: *const fn (?*anyopaque) callconv(.c) void) c_int {
    _ = key;
    _ = destructor;
    @trap();
}

export fn pthread_setspecific(key: c_uint, value: ?*const anyopaque) c_int {
    _ = key;
    _ = value;
    @trap();
}

export fn pthread_once(once: *c_int, init: *const fn () callconv(.c) void) c_int {
    _ = once;
    _ = init;
    @trap();
}
