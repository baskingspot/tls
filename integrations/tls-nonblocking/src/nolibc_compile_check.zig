//! Compile-time check that `anchors.loadSystem` and `anchors.addSystemCerts`
//! analyze without libc on Linux. The executable is compiled, not run, as part
//! of the integration test step.

const std = @import("std");

const anchors = @import("tls_nonblocking").anchors;

comptime {
    _ = anchors.loadSystem;
    _ = anchors.addSystemCerts;
}

pub fn main() void {
    var bundle = anchors.loadSystem(std.heap.page_allocator, 0, .{}) catch return;
    bundle.deinit(std.heap.page_allocator);
}
