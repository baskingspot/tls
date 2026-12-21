//! Trust anchors for a caller-driven transport, loaded from bytes or from the
//! host OS trust store without requiring `std.Io`.
//!
//! The engine's verification code takes a caller-owned
//! `std.crypto.Certificate.Bundle`. That type allocates, so it lives out here
//! rather than in `src/`, next to the transport whose `Options` takes it.

const std = @import("std");
const Certificate = std.crypto.Certificate;
const mem = std.mem;
const Allocator = mem.Allocator;
const posix = std.posix;
const builtin = @import("builtin");

const TlsCertificate = @import("tls").Certificate;
const der = @import("tls").der;

/// PEM bodies wrap at 64 columns, so interior newlines are part of the encoding.
const pem_decoder = std.base64.standard.decoderWithIgnore("\t\n\x0b\x0c\r ");

/// Bundle offsets are u32, so no trust store file can exceed 4 GiB.
const max_file_bytes: usize = 64 * 1024 * 1024;

pub const Error = Certificate.Bundle.ParseCertError || error{
    /// Bundle indices are u32, so the concatenated DER cannot exceed 4 GiB.
    BundleTooBig,
    /// A BEGIN marker with no matching END marker after it.
    MissingEndCertificateMarker,
    /// A certificate body that is not valid base64.
    InvalidPemBase64,
    /// The decoded bytes do not form a complete DER certificate.
    InvalidCertificateDer,
};

pub const BuildError = Error || error{NoTrustAnchors};

pub const FileError = Error || error{
    FileNotFound,
    IoFailed,
};

pub const SystemError = Error || error{
    /// No readable OS trust store was found, or it yielded zero usable anchors.
    TrustStoreUnavailable,
    /// `addSystemCerts` supports Linux and macOS; on other targets pass PEM
    /// bytes directly to `addCertsFromPemBytes`.
    UnsupportedPlatform,
};

/// Build an owned trust store from the host OS trust store without `std.Io`.
/// Discards partial state on failure. Call `bundle.deinit(allocator)` on success.
pub fn loadSystem(
    allocator: Allocator,
    now_sec: i64,
) SystemError!Certificate.Bundle {
    var bundle: Certificate.Bundle = .empty;
    errdefer bundle.deinit(allocator);
    const added = try addSystemCerts(&bundle, allocator, now_sec);
    if (added == 0) return error.TrustStoreUnavailable;
    bundle.bytes.shrinkAndFree(allocator, bundle.bytes.items.len);
    return bundle;
}

/// Load the host OS trust store into `bundle` without `std.Io`, returning the
/// number of usable anchors added. Every PEM block passes `tls.der.validCertificate`
/// before std parses it.
///
/// - **Linux:** honors `SSL_CERT_FILE` exclusively when set and non-empty,
///   then `SSL_CERT_DIR`, then the standard distro PEM bundles, then
///   `/etc/ssl/certs` and `/etc/pki/tls/certs`.
/// - **macOS:** honors `SSL_CERT_FILE` exclusively when set and non-empty,
///   then `SSL_CERT_DIR`, then Apple's System Roots PEM bundle at
///   `/etc/ssl/cert.pem` (no `Security.framework` linkage required).
pub fn addSystemCerts(
    bundle: *Certificate.Bundle,
    gpa: Allocator,
    now_sec: i64,
) SystemError!u32 {
    switch (builtin.os.tag) {
        .linux, .macos, .maccatalyst => {},
        else => return error.UnsupportedPlatform,
    }

    if (getEnv("SSL_CERT_FILE")) |file| {
        if (file.len != 0) {
            const added = addCertsFromFile(bundle, gpa, file, now_sec) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileNotFound, error.IoFailed => return error.TrustStoreUnavailable,
                else => |e| return e,
            };
            if (added == 0) return error.TrustStoreUnavailable;
            return added;
        }
    }

    if (getEnv("SSL_CERT_DIR")) |dir_path| {
        if (dir_path.len != 0) {
            const added = addCertsFromDir(bundle, gpa, dir_path, now_sec) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileNotFound, error.IoFailed => return error.TrustStoreUnavailable,
                else => |e| return e,
            };
            if (added == 0) return error.TrustStoreUnavailable;
            return added;
        }
    }

    if (comptime builtin.os.tag == .macos or builtin.os.tag == .maccatalyst) {
        const added = addCertsFromFile(
            bundle,
            gpa,
            "/etc/ssl/cert.pem",
            now_sec,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.IoFailed => return error.TrustStoreUnavailable,
            else => |e| return e,
        };
        if (added == 0) return error.TrustStoreUnavailable;
        return added;
    }

    const cert_files = [_][]const u8{
        "/etc/ssl/certs/ca-certificates.crt", // Debian/Ubuntu/Gentoo
        "/etc/pki/tls/certs/ca-bundle.crt", // Fedora/RHEL 6
        "/etc/ssl/ca-bundle.pem", // openSUSE
        "/etc/pki/tls/cacert.pem", // OpenELEC
        "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", // CentOS/RHEL 7+
        "/etc/ssl/cert.pem", // Alpine
    };
    for (cert_files) |path| {
        const added = addCertsFromFile(bundle, gpa, path, now_sec) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.OutOfMemory => return error.OutOfMemory,
            error.IoFailed => return error.TrustStoreUnavailable,
            else => |e| return e,
        };
        if (added > 0) return added;
    }

    const cert_dirs = [_][]const u8{
        "/etc/ssl/certs", // SLES
        "/etc/pki/tls/certs", // Fedora/RHEL
    };
    var total: u32 = 0;
    for (cert_dirs) |dir_path| {
        const added = addCertsFromDir(bundle, gpa, dir_path, now_sec) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.OutOfMemory => return error.OutOfMemory,
            error.IoFailed => return error.TrustStoreUnavailable,
            else => |e| return e,
        };
        total +|= added;
    }
    if (total == 0) return error.TrustStoreUnavailable;
    return total;
}

/// Read one PEM file from `path` via POSIX open/read (no `std.Io`) and add its
/// anchors to `bundle`.
pub fn addCertsFromFile(
    bundle: *Certificate.Bundle,
    gpa: Allocator,
    path: []const u8,
    now_sec: i64,
) FileError!u32 {
    const pem = try readFileAt(gpa, posix.AT.FDCWD, path);
    defer gpa.free(pem);
    return addCertsFromPemBytes(bundle, gpa, pem, now_sec);
}

fn addCertsFromDir(
    bundle: *Certificate.Bundle,
    gpa: Allocator,
    dir_path: []const u8,
    now_sec: i64,
) FileError!u32 {
    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const dir_fd = posix.openat(
            posix.AT.FDCWD,
            dir_path,
            .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true },
            0,
        ) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return error.FileNotFound,
            else => return error.IoFailed,
        };
        defer closeFd(dir_fd);

        var total: u32 = 0;
        var dent_buf: [4096]u8 align(@alignOf(linux.dirent64)) = undefined;
        while (true) {
            const rc = linux.getdents64(dir_fd, &dent_buf, dent_buf.len);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.IoFailed,
            }
            if (rc == 0) break;
            var offset: usize = 0;
            while (offset < rc) {
                const entry: *const linux.dirent64 = @ptrCast(@alignCast(&dent_buf[offset]));
                offset += entry.reclen;
                if (entry.type != linux.DT.REG and
                    entry.type != linux.DT.LNK and
                    entry.type != linux.DT.UNKNOWN) continue;
                const name_ptr: [*:0]const u8 = @ptrCast(&entry.name);
                const name = mem.span(name_ptr);
                if (mem.eql(u8, name, ".") or mem.eql(u8, name, "..")) continue;
                const pem = readFileAt(gpa, dir_fd, name) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.FileNotFound, error.IoFailed => continue,
                };
                defer gpa.free(pem);
                total +|= try addCertsFromPemBytes(bundle, gpa, pem, now_sec);
            }
        }
        return total;
    }

    if (comptime builtin.link_libc) {
        const dir_fd = posix.openat(
            posix.AT.FDCWD,
            dir_path,
            .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true },
            0,
        ) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return error.FileNotFound,
            else => return error.IoFailed,
        };
        const dir = std.c.fdopendir(dir_fd) orelse {
            closeFd(dir_fd);
            return error.IoFailed;
        };
        defer _ = std.c.closedir(dir);

        var total: u32 = 0;
        while (std.c.readdir(dir)) |entry| {
            const name_ptr: [*:0]const u8 = @ptrCast(&entry.name);
            const name = mem.span(name_ptr);
            if (mem.eql(u8, name, ".") or mem.eql(u8, name, "..")) continue;
            const pem = readFileAt(gpa, dir_fd, name) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileNotFound, error.IoFailed => continue,
            };
            defer gpa.free(pem);
            total +|= try addCertsFromPemBytes(bundle, gpa, pem, now_sec);
        }
        return total;
    }

    return error.FileNotFound;
}

fn readFileAt(
    gpa: Allocator,
    dir_fd: posix.fd_t,
    path: []const u8,
) error{ OutOfMemory, FileNotFound, IoFailed }![]u8 {
    const fd = posix.openat(
        dir_fd,
        path,
        .{ .ACCMODE = .RDONLY, .CLOEXEC = true },
        0,
    ) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.FileNotFound,
        else => return error.IoFailed,
    };
    defer closeFd(fd);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const n = posix.read(fd, &chunk) catch |err| switch (err) {
            error.WouldBlock, error.Canceled => continue,
            else => return error.IoFailed,
        };
        if (n == 0) break;
        if (out.items.len + n > max_file_bytes) return error.IoFailed;
        try out.appendSlice(gpa, chunk[0..n]);
    }
    return out.toOwnedSlice(gpa);
}

fn closeFd(fd: posix.fd_t) void {
    if (comptime builtin.os.tag == .linux) {
        _ = std.os.linux.close(fd);
    } else {
        _ = std.c.close(fd);
    }
}

fn getEnv(name: [:0]const u8) ?[]const u8 {
    if (comptime builtin.link_libc) {
        const val = std.c.getenv(name.ptr) orelse return null;
        return mem.span(val);
    }
    if (comptime builtin.os.tag == .linux) {
        for (std.os.environ) |entry| {
            const slice = mem.span(entry);
            if (slice.len > name.len and
                slice[name.len] == '=' and
                mem.eql(u8, slice[0..name.len], name))
            {
                return slice[name.len + 1 ..];
            }
        }
    }
    return null;
}

/// Build an owned trust store from every PEM certificate block.
///
/// `addCertsFromPemBytes` can leave valid anchors behind when a later block
/// fails. This constructor discards that partial store, and reports an empty
/// result as `error.NoTrustAnchors`. Call `bundle.deinit(allocator)` on success.
pub fn build(
    allocator: Allocator,
    pem: []const u8,
    now_sec: i64,
) BuildError!Certificate.Bundle {
    var bundle: Certificate.Bundle = .empty;
    errdefer bundle.deinit(allocator);
    const added = try addCertsFromPemBytes(&bundle, allocator, pem, now_sec);
    if (added == 0) return error.NoTrustAnchors;
    return bundle;
}

/// Add every PEM CERTIFICATE block in `pem` to `bundle` and return how many
/// anchors the bundle gained. Nothing touches the filesystem.
///
/// `parseCert` drops a certificate silently when it is expired at `now_sec` or
/// carries an object identifier the parser does not recognize, so a zero return
/// means nothing usable was added rather than a parse failure. A caller that
/// configured one anchor and got zero back should say so loudly instead of
/// debugging the verification failure that follows.
///
/// Not atomic: a failure on a later block leaves the anchors added before it in
/// `bundle`. Do not undo that by truncating `bundle.bytes`, because `Bundle.map`
/// stores offsets into those bytes and a lookup then slices past the end. To
/// discard the set, drop the bundle.
///
/// `pem` is caller-owned and may hold more than one block. `bundle.deinit(gpa)`
/// still owns the bundle's storage.
///
/// RFC 7468 §2 (PEM framing), RFC 5280 §4.1 (certificate structure).
pub fn addCertsFromPemBytes(
    bundle: *Certificate.Bundle,
    gpa: Allocator,
    pem: []const u8,
    now_sec: i64,
) Error!u32 {
    const begin_marker = "-----BEGIN CERTIFICATE-----";
    const end_marker = "-----END CERTIFICATE-----";
    var added: u32 = 0;
    var pos: usize = 0;
    while (mem.findPos(u8, pem, pos, begin_marker)) |begin| {
        const body_start = begin + begin_marker.len;
        const body_end = mem.findPos(u8, pem, body_start, end_marker) orelse
            return error.MissingEndCertificateMarker;
        pos = body_end + end_marker.len;

        const encoded = mem.trim(u8, pem[body_start..body_end], " \t\r\n");
        const start = std.math.cast(u32, bundle.bytes.items.len) orelse
            return error.BundleTooBig;
        const upper = pem_decoder.calcSizeUpperBound(encoded.len);
        _ = std.math.cast(u32, bundle.bytes.items.len + upper) orelse
            return error.BundleTooBig;

        try bundle.bytes.ensureUnusedCapacity(gpa, upper);
        const dest = bundle.bytes.allocatedSlice()[bundle.bytes.items.len..][0..upper];
        const written = pem_decoder.decode(dest, encoded) catch
            // `upper` is calcSizeUpperBound, so NoSpaceLeft cannot happen;
            // every decode failure means the body was not valid base64.
            return error.InvalidPemBase64;
        bundle.bytes.items.len += written;
        if (!der.validCertificate(bundle.bytes.items[start..][0..written])) {
            bundle.bytes.items.len = start;
            return error.InvalidCertificateDer;
        }
        _ = TlsCertificate.parse(.{
            .buffer = bundle.bytes.items,
            .index = start,
        }) catch |err| {
            bundle.bytes.items.len = start;
            if (err == error.CertificateHasUnrecognizedObjectId) continue;
            return error.InvalidCertificateDer;
        };
        bundle.parseCert(gpa, start, now_sec) catch |err| {
            bundle.bytes.items.len = start;
            return err;
        };
        // parseCert truncates back to `start` when it skips an anchor.
        if (bundle.bytes.items.len > start) added += 1;
    }
    return added;
}
