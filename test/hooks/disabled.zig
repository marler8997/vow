//! The test hooks in every app's build: none. Only vow's own tests get
//! enabled.zig instead (configureFrom in build.zig), and vow and sop use a
//! hook only under `if (test_hooks.enabled)`, so here its hooks are never
//! compiled, and one used outside that fails to compile.

pub const enabled = false;
