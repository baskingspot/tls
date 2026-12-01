//! OS trust-store loading that does not hand unvalidated DER to std.
//!
//! `std.crypto.Certificate.Bundle.rescan` reads a PEM store through
//! `addCertsFromFile`, which decodes each block and passes it straight to
//! `parseCert`. That parser reaches `der.Element.parse`, whose index reads are
//! unchecked in Zig 0.16.0 and 0.17.0, so one truncated certificate in the OS
//! store panics a Debug or ReleaseSafe process and reads out of bounds in
//! ReleaseFast (#177). Nothing outside std can guard `rescan` itself, because
//! `rescan` owns the file walk.
//!
//! This module owns the walk instead and rejects a block whose DER envelope
//! fails `tls.der.validCertificate` before std parses it. A corrupt entry is a
//! load error, not a crash. Linux and macOS are the supported platforms.
//!
//! The PEM-to-`Bundle` decode itself is `tls_nonblocking.anchors`: a
//! caller-driven transport loads anchors from the same bytes, so there is one
//! implementation and a fix to the DER pre-check lands in both. This module adds
//! the filesystem walk on top.
//!
//! It lives beside the transport rather than in `src/`: filling a `Bundle`
//! allocates, and the engine allocates nothing.
//!
//! RFC 7468 §2 (PEM framing).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Certificate = std.crypto.Certificate;
const anchors = @import("tls_nonblocking").anchors;

/// PEM framing, base64, and the DER pre-check, all shared with
/// `tls_nonblocking.anchors`.
pub const Error = anchors.Error;

/// Add every PEM CERTIFICATE block in `pem` to `bundle` and return how many
/// anchors the bundle gained. Nothing touches the filesystem. The ownership and
/// atomicity contract is the one documented on the shared decoder: a failure on
/// a later block leaves the anchors added before it, so drop the bundle rather
/// than truncating `bundle.bytes`. RFC 7468 §2, RFC 5280 §4.1.
pub const addCertsFromPemBytes = anchors.addCertsFromPemBytes;

pub const LoadError = Error ||
    Certificate.Bundle.RescanError ||
    Io.Dir.ReadFileAllocError ||
    Io.Dir.OpenError ||
    Io.Dir.Iterator.Error ||
    error{
        /// `loadSystem` knows where Linux and macOS keep their roots. Anywhere
        /// else, pass `.bundle` or load anchors yourself.
        UnsupportedPlatform,
    };

/// Bundle offsets are u32, so no store can hold more than 4 GiB of DER.
const max_store_bytes = std.math.maxInt(u32);

/// Fill `bundle` with the OS trust store, clearing whatever it held.
///
/// macOS keeps its roots in the keychain database, a binary format std owns;
/// that path still calls `rescan`, and the truncation hazard #177 describes
/// stays std's to fix. The keychain files are OS-owned, so the input a MAC
/// caller controls is not the input that reaches the unchecked parser.
///
/// Every other target reads the PEM files themselves.
pub fn loadSystem(
    bundle: *Certificate.Bundle,
    gpa: Allocator,
    io: Io,
    now: Io.Timestamp,
) LoadError!void {
    bundle.bytes.clearRetainingCapacity();
    bundle.map.clearRetainingCapacity();

    switch (builtin.os.tag) {
        .macos, .maccatalyst => try bundle.rescan(gpa, io, now),
        .linux => try loadLinux(bundle, gpa, io, now.toSeconds()),
        else => return error.UnsupportedPlatform,
    }

    bundle.bytes.shrinkAndFree(gpa, bundle.bytes.items.len);
}

/// A PEM bundle file if the host ships one, otherwise a directory of anchors.
/// Mirrors where `rescan` looks, so a store that loaded before still loads.
fn loadLinux(
    bundle: *Certificate.Bundle,
    gpa: Allocator,
    io: Io,
    now_sec: i64,
) LoadError!void {
    // Stop after the first bundle file that exists: a host has one.
    const cert_files = [_][]const u8{
        "/etc/ssl/certs/ca-certificates.crt", // Debian/Ubuntu/Gentoo
        "/etc/pki/tls/certs/ca-bundle.crt", // Fedora/RHEL 6
        "/etc/ssl/ca-bundle.pem", // openSUSE
        "/etc/pki/tls/cacert.pem", // OpenELEC
        "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", // CentOS/RHEL 7
        "/etc/ssl/cert.pem", // Alpine
    };
    const cert_dirs = [_][]const u8{
        "/etc/ssl/certs", // SLES
        "/etc/pki/tls/certs", // Fedora/RHEL
    };

    scan: {
        for (cert_files) |path| {
            addCertsFromAbsoluteFile(bundle, gpa, io, path, now_sec) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => |e| return e,
            };
            break :scan;
        }
        for (cert_dirs) |path| {
            addCertsFromAbsoluteDir(bundle, gpa, io, path, now_sec) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => |e| return e,
            };
        }
    }
}

fn addCertsFromAbsoluteFile(
    bundle: *Certificate.Bundle,
    gpa: Allocator,
    io: Io,
    absolute_path: []const u8,
    now_sec: i64,
) (Error || Io.Dir.ReadFileAllocError)!void {
    const bytes = try Io.Dir.cwd().readFileAlloc(
        io,
        absolute_path,
        gpa,
        .limited(max_store_bytes),
    );
    defer gpa.free(bytes);
    _ = try addCertsFromPemBytes(bundle, gpa, bytes, now_sec);
}

fn addCertsFromAbsoluteDir(
    bundle: *Certificate.Bundle,
    gpa: Allocator,
    io: Io,
    absolute_path: []const u8,
    now_sec: i64,
) (Error || Io.Dir.OpenError || Io.Dir.Iterator.Error || Io.Dir.ReadFileAllocError)!void {
    const dir = try Io.Dir.openDirAbsolute(io, absolute_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        switch (entry.kind) {
            .file, .sym_link => {},
            else => continue,
        }
        try addCertsFromFile(bundle, gpa, io, dir, entry.name, now_sec);
    }
}

/// Read one PEM file from `dir` and add every anchor in it.
///
/// A file with no CERTIFICATE markers adds nothing and is not an error, so an
/// unrelated file dropped into a trust directory does not break the load.
pub fn addCertsFromFile(
    bundle: *Certificate.Bundle,
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    sub_path: []const u8,
    now_sec: i64,
) (Error || Io.Dir.ReadFileAllocError)!void {
    const bytes = try dir.readFileAlloc(io, sub_path, gpa, .limited(max_store_bytes));
    defer gpa.free(bytes);
    _ = try addCertsFromPemBytes(bundle, gpa, bytes, now_sec);
}
