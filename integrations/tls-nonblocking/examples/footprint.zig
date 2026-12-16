//! Connection-slot storage, excluding shared credentials and backend allocations.

const std = @import("std");
const print = std.debug.print;

const transport = @import("tls_nonblocking");
const tls = transport.core;

const ServerSlot = struct {
    server: transport.Server,
    record: [tls.RecordBuffer.min_storage]u8,
    out: [tls.frame.max_wire_record_len]u8,
};

const SmallServerSlot = struct {
    server: transport.Server,
    record: [8192]u8,
    out: [8192]u8,
};

const SmallServerTransientTxSlot = struct {
    server: transport.Server,
    record: [8192]u8,
};

const ClientSlot = struct {
    client: transport.Client,
    record: [tls.RecordBuffer.min_storage]u8,
    out: [tls.frame.max_wire_record_len]u8,
};

pub fn main() void {
    print(
        \\Server: {d} bytes
        \\Server RX record storage: {d} bytes
        \\Server TX record storage: {d} bytes
        \\Server established session: {d} bytes
        \\Server handshake scratch including engine and handshake reassembly: {d} bytes
        \\Server steady-state slot including alignment: {d} bytes
        \\Server 8 KiB RX/TX slot including alignment: {d} bytes
        \\Server 8 KiB RX slot with transient TX scratch: {d} bytes
        \\Server detached idle connection: {d} bytes
        \\Client: {d} bytes
        \\Client RX record storage: {d} bytes
        \\Client TX record storage: {d} bytes
        \\Client established session: {d} bytes
        \\Client handshake engine: {d} bytes
        \\Client handshake scratch including engine and handshake reassembly: {d} bytes
        \\Client slot including alignment: {d} bytes
        \\SocketClient including its buffers: {d} bytes
        \\Excludes credentials, anchors, client-cert storage, and backend allocations.
        \\
    , .{
        @sizeOf(transport.Server),
        tls.RecordBuffer.min_storage,
        tls.frame.max_wire_record_len,
        @sizeOf(tls.EstablishedSession),
        @sizeOf(transport.Server.HandshakeScratch),
        @sizeOf(ServerSlot),
        @sizeOf(SmallServerSlot),
        @sizeOf(SmallServerTransientTxSlot),
        @sizeOf(transport.Server),
        @sizeOf(transport.Client),
        tls.RecordBuffer.min_storage,
        tls.frame.max_wire_record_len,
        @sizeOf(tls.EstablishedClientSession),
        @sizeOf(tls.ClientHandshake),
        @sizeOf(transport.Client.HandshakeScratch),
        @sizeOf(ClientSlot),
        @sizeOf(transport.SocketClient),
    });
}
