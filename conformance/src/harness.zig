const std = @import("std");
const Io = std.Io;

const fixtures = @import("fixtures");
const tls = @import("tls");

pub const Stream = Io.net.Stream;

const cert_der: []const u8 = &fixtures.server_ecdsa_cert_der;
const scalar: []const u8 = &fixtures.server_ecdsa_scalar;

pub const max_wire_record_len = tls.frame.header_len +
    tls.frame.max_plaintext_len +
    tls.aead.tag_len +
    1;

pub fn testCertDer() []const u8 {
    return cert_der;
}

pub fn testScalar() []const u8 {
    return scalar;
}

pub fn testSigner() !tls.signature.PrivateKey {
    return .fromP256Scalar(scalar[0..32]);
}

pub fn testP521CertChain() []const []const u8 {
    return &.{
        &fixtures.p521_chain_leaf_der,
        &fixtures.p521_chain_intermediate_der,
        &fixtures.p521_chain_root_der,
    };
}

pub fn testP521Signer() !tls.signature.PrivateKey {
    return .fromPemAuto(fixtures.ec_p521_key_pem);
}

pub fn testMldsaCertDer() []const u8 {
    return &fixtures.mldsa65_leaf_mldsa_der;
}

pub fn testMldsaClientCertDer() []const u8 {
    return &fixtures.mldsa65_client_der;
}

pub fn testMldsaSigner() !tls.signature.PrivateKey {
    return .fromPem(.mldsa65, fixtures.mldsa65_leaf_key_pem);
}

pub fn testRsaCertDer() []const u8 {
    return &fixtures.rsa_pss_cert_der;
}

pub fn testRsaSigner() !tls.signature.PrivateKey {
    return .fromPem(.rsa_pss_rsae_sha256, fixtures.rsa_pss_key_pem);
}

pub fn randomBytes(io: Io) tls.Random {
    var bytes: [32]u8 = undefined;
    io.random(&bytes);
    return .init(bytes);
}

pub fn hex(comptime len: usize, comptime encoded: []const u8) [len]u8 {
    var out: [len]u8 = @splat(0);
    _ = std.fmt.hexToBytes(&out, encoded) catch unreachable;
    return out;
}

/// Zig 0.17's direct socket read is `Io.operate`.
fn readOnce(io: Io, stream: Stream, data: [][]u8) !usize {
    const result = try io.operate(.{ .net_read = .{
        .socket_handle = stream.socket.handle,
        .data = data,
    } });
    return (try result.net_read).data_len;
}

fn readAtLeast(io: Io, stream: Stream, buf: []u8, len: usize) !usize {
    var total: usize = 0;
    while (total < len) {
        var data: [1][]u8 = .{buf[total..]};
        const n = try readOnce(io, stream, &data);
        if (n == 0) break;
        total += n;
    }
    return total;
}

pub fn readRecord(io: Io, stream: Stream, buf: []u8) ![]u8 {
    const got_header = try readAtLeast(
        io,
        stream,
        buf[0..tls.frame.header_len],
        tls.frame.header_len,
    );
    if (got_header == 0) return error.EndOfStream;
    if (got_header != tls.frame.header_len) return error.UnexpectedEof;
    const hdr = try tls.frame.parseHeader(buf[0..tls.frame.header_len]);
    const len = hdr.length();
    if (len > tls.frame.max_ciphertext_len) return error.RecordTooLarge;
    const got_payload = try readAtLeast(io, stream, buf[tls.frame.header_len..][0..len], len);
    if (got_payload != len) return error.UnexpectedEof;
    return buf[0 .. tls.frame.header_len + len];
}

pub fn sendBestEffortCloseNotify(
    io: Io,
    hs: *tls.ServerHandshake,
    stream: Stream,
    out: []u8,
) void {
    const alert_record = hs.sendAlert(.close_notify, out) catch return;
    tls.io.writeAll(io, stream, alert_record) catch return;
}

pub fn sendBestEffortAlert(
    io: Io,
    hs: *tls.ServerHandshake,
    stream: Stream,
    err: anyerror,
    out: []u8,
) void {
    const description = tls.alert.alertForError(err) orelse return;
    const alert_record = hs.sendAlert(description, out) catch return;
    tls.io.writeAll(io, stream, alert_record) catch return;
}

pub fn connectWithRetry(io: Io, port: u16) !Stream {
    const addr: Io.net.IpAddress = try .parse("127.0.0.1", port);
    for (0..100) |_| {
        return addr.connect(io, .{ .mode = .stream }) catch {
            const delay: Io.Duration = .fromNanoseconds(20 * std.time.ns_per_ms);
            io.sleep(delay, .awake) catch return error.ServerNeverCameUp;
            continue;
        };
    }
    return error.ServerNeverCameUp;
}
