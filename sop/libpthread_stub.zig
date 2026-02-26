//! Defines the libpthread functions that sop calls, so that sop links.
//! Gpu.init replaces this library's soname, placeholders.libpthread, with the
//! system's, so these functions never run.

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
