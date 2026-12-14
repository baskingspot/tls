const std = @import("std");

const options = @import("consumer_options");
const integration = @import("integration");
const tls = @import("tls");

comptime {
    _ = tls.RecordBuffer;
    if (std.mem.eql(u8, options.mode, "core")) {
        _ = integration.ClientHandshake;
    } else if (std.mem.eql(u8, options.mode, "nonblocking")) {
        _ = integration.Server;
        _ = integration.Server.init;
        _ = integration.Server.next;
        _ = integration.Server.write;
    } else {
        _ = integration.Client;
    }
}

pub fn main() void {}
