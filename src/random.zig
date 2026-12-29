//! RFC 8446 §4.1.2 — ClientHello random bytes.

const stdx = @import("stdx");

pub const Random = stdx.mem.Array(32);
