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

/// Counts from loading a PEM source or an OS trust store. `unsupported`
/// counts well-formed certificates that tls recognizes as DER but cannot
/// parse because an algorithm, version, or critical extension is unsupported;
/// malformed DER remains an error.
pub const LoadCounts = struct {
    added: u32 = 0,
    unsupported: u32 = 0,
};

/// Caller-supplied trust-store path overrides. The loader never reads the
/// process environment itself: a setuid caller needs a secure getenv, and a
/// no-libc target has no `std.os.environ`. Callers that honor `SSL_CERT_FILE`
/// or `SSL_CERT_DIR` read those variables themselves and pass the values
/// here. `cert_dir` is one directory, not a colon-separated path list.
pub const SystemOptions = struct {
    /// When non-null and non-empty, load only this PEM bundle file.
    cert_file: ?[]const u8 = null,
    /// When non-null and non-empty and `cert_file` is unset, load only this
    /// directory of PEM files.
    cert_dir: ?[]const u8 = null,
};

fn addCounts(total: *LoadCounts, part: LoadCounts) void {
    total.added +|= part.added;
    total.unsupported +|= part.unsupported;
}

/// Build an owned trust store from the host OS trust store without `std.Io`.
/// Discards partial state on failure. Call `bundle.deinit(allocator)` on success.
pub fn loadSystem(
    allocator: Allocator,
    now_sec: i64,
    options: SystemOptions,
) SystemError!Certificate.Bundle {
    var bundle: Certificate.Bundle = .empty;
    errdefer bundle.deinit(allocator);
    const counts = try addSystemCerts(&bundle, allocator, now_sec, options);
    if (counts.added == 0) return error.TrustStoreUnavailable;
    bundle.bytes.shrinkAndFree(allocator, bundle.bytes.items.len);
    return bundle;
}

/// Load the host OS trust store into `bundle` without `std.Io`. Every PEM
/// block passes `tls.der.validCertificate` before tls parses it; well-formed
/// certificates tls cannot support are skipped and counted, while malformed
/// DER is an error.
///
/// - **Linux:** with `options.cert_file` uses that file exclusively, then
///   `options.cert_dir`, then the standard distro PEM bundles, then
///   `/etc/ssl/certs` and `/etc/pki/tls/certs`.
/// - **macOS:** with `options.cert_file` uses that file exclusively, then
///   `options.cert_dir`, then Apple's System Roots PEM bundle at
///   `/etc/ssl/cert.pem` (no `Security.framework` linkage required).
///
/// Unlike `tls_std.trust_store.loadSystem`, this loader never touches the
/// macOS keychain and never reads environment variables; callers pass
/// `SystemOptions` explicitly.
pub fn addSystemCerts(
    bundle: *Certificate.Bundle,
    gpa: Allocator,
    now_sec: i64,
    options: SystemOptions,
) SystemError!LoadCounts {
    switch (builtin.os.tag) {
        .linux, .macos, .maccatalyst => {},
        else => return error.UnsupportedPlatform,
    }

    if (options.cert_file) |file| {
        if (file.len != 0) {
            const counts = addCertsFromFileCounted(
                bundle,
                gpa,
                file,
                now_sec,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileNotFound, error.IoFailed => return error.TrustStoreUnavailable,
                else => |e| return e,
            };
            if (counts.added == 0) return error.TrustStoreUnavailable;
            return counts;
        }
    }

    if (options.cert_dir) |dir_path| {
        if (dir_path.len != 0) {
            const counts = addCertsFromDir(
                bundle,
                gpa,
                dir_path,
                now_sec,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileNotFound, error.IoFailed => return error.TrustStoreUnavailable,
                else => |e| return e,
            };
            if (counts.added == 0) return error.TrustStoreUnavailable;
            return counts;
        }
    }

    if (comptime builtin.os.tag == .macos or builtin.os.tag == .maccatalyst) {
        const counts = addCertsFromFileCounted(
            bundle,
            gpa,
            "/etc/ssl/cert.pem",
            now_sec,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.IoFailed => return error.TrustStoreUnavailable,
            else => |e| return e,
        };
        if (counts.added == 0) return error.TrustStoreUnavailable;
        return counts;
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
        const counts = addCertsFromFileCounted(
            bundle,
            gpa,
            path,
            now_sec,
        ) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.OutOfMemory => return error.OutOfMemory,
            error.IoFailed => return error.TrustStoreUnavailable,
            else => |e| return e,
        };
        if (counts.added > 0) return counts;
    }

    const cert_dirs = [_][]const u8{
        "/etc/ssl/certs", // SLES
        "/etc/pki/tls/certs", // Fedora/RHEL
    };
    var total: LoadCounts = .{};
    for (cert_dirs) |dir_path| {
        const counts = addCertsFromDir(bundle, gpa, dir_path, now_sec) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.OutOfMemory => return error.OutOfMemory,
            error.IoFailed => return error.TrustStoreUnavailable,
            else => |e| return e,
        };
        addCounts(&total, counts);
    }
    if (total.added == 0) return error.TrustStoreUnavailable;
    return total;
}

/// Read one PEM file from `path` via POSIX open/read (no `std.Io`) and add its
/// anchors to `bundle`. Only regular files (after following a symlink) are
/// opened for reading; a FIFO, device, or directory is skipped quickly.
pub fn addCertsFromFile(
    bundle: *Certificate.Bundle,
    gpa: Allocator,
    path: []const u8,
    now_sec: i64,
) FileError!u32 {
    const counts = try addCertsFromFileCounted(bundle, gpa, path, now_sec);
    return counts.added;
}

fn addCertsFromFileCounted(
    bundle: *Certificate.Bundle,
    gpa: Allocator,
    path: []const u8,
    now_sec: i64,
) FileError!LoadCounts {
    const pem = try readFileAt(gpa, posix.AT.FDCWD, path);
    defer gpa.free(pem);
    return addCertsFromPemBytesCounted(bundle, gpa, pem, now_sec);
}

fn addCertsFromDir(
    bundle: *Certificate.Bundle,
    gpa: Allocator,
    dir_path: []const u8,
    now_sec: i64,
) FileError!LoadCounts {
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

        var total: LoadCounts = .{};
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
                addCounts(&total, try addCertsFromPemBytesCounted(bundle, gpa, pem, now_sec));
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

        var total: LoadCounts = .{};
        while (std.c.readdir(dir)) |entry| {
            const name_ptr: [*:0]const u8 = @ptrCast(&entry.name);
            const name = mem.span(name_ptr);
            if (mem.eql(u8, name, ".") or mem.eql(u8, name, "..")) continue;
            const pem = readFileAt(gpa, dir_fd, name) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileNotFound, error.IoFailed => continue,
            };
            defer gpa.free(pem);
            addCounts(&total, try addCertsFromPemBytesCounted(bundle, gpa, pem, now_sec));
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
    // O_NONBLOCK keeps a symlink or DT_UNKNOWN entry pointing at a FIFO from
    // blocking in open(); fstat then rejects anything that is not a regular
    // file. A regular file's reads never return WouldBlock, and a FIFO read
    // that nevertheless does stops immediately instead of spinning.
    const fd = posix.openat(
        dir_fd,
        path,
        .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true },
        0,
    ) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.FileNotFound,
        error.WouldBlock => return error.IoFailed,
        else => return error.IoFailed,
    };
    defer closeFd(fd);
    if (!isRegularFile(fd)) return error.IoFailed;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const n = posix.read(fd, &chunk) catch |err| switch (err) {
            error.WouldBlock => break,
            error.Canceled => continue,
            else => return error.IoFailed,
        };
        if (n == 0) break;
        if (out.items.len + n > max_file_bytes) return error.IoFailed;
        try out.appendSlice(gpa, chunk[0..n]);
    }
    return out.toOwnedSlice(gpa);
}

fn isRegularFile(fd: posix.fd_t) bool {
    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var statx_buf: linux.Statx = undefined;
        const rc = linux.statx(
            fd,
            "",
            linux.AT.EMPTY_PATH,
            .{ .TYPE = true },
            &statx_buf,
        );
        if (linux.errno(rc) != .SUCCESS) return false;
        return linux.S.ISREG(statx_buf.mode);
    }
    if (comptime builtin.link_libc) {
        var stat_buf: std.c.Stat = undefined;
        if (std.c.fstat(fd, &stat_buf) != 0) return false;
        return std.c.S.ISREG(stat_buf.mode);
    }
    return false;
}

fn closeFd(fd: posix.fd_t) void {
    if (comptime builtin.os.tag == .linux) {
        _ = std.os.linux.close(fd);
    } else {
        _ = std.c.close(fd);
    }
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

fn isUnsupportedCertificateError(err: TlsCertificate.ParseError) bool {
    return switch (err) {
        error.CertificateHasUnrecognizedObjectId,
        error.CertificateUnsupportedCriticalExtension,
        error.UnsupportedCertificateVersion,
        => true,
        else => false,
    };
}

/// Add every PEM CERTIFICATE block in `pem` to `bundle` and return how many
/// anchors the bundle gained. Nothing touches the filesystem.
///
/// An expired certificate and a well-formed certificate tls does not support
/// (an unrecognized OID, unsupported version, or unsupported critical
/// extension) are skipped; `addCertsFromPemBytesCounted` reports the latter
/// count. Malformed DER or PEM framing is an error. A zero return means
/// nothing usable was added rather than a parse failure, so a caller that
/// configured one anchor and got zero back should say so loudly.
///
/// When two certificates share a subject name, both stay in `bundle.bytes`
/// and `addCertsFromPemBytesCounted.added` counts both; `bundle.map` keeps
/// one offset per subject as std's map requires, and the tls policy lookup
/// scans every entry so either root can anchor a chain.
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
    return (try addCertsFromPemBytesCounted(bundle, gpa, pem, now_sec)).added;
}

/// Same as `addCertsFromPemBytes`, also reporting how many well-formed but
/// unsupported certificates were skipped.
pub fn addCertsFromPemBytesCounted(
    bundle: *Certificate.Bundle,
    gpa: Allocator,
    pem: []const u8,
    now_sec: i64,
) Error!LoadCounts {
    const begin_marker = "-----BEGIN CERTIFICATE-----";
    const end_marker = "-----END CERTIFICATE-----";
    var counts: LoadCounts = .{};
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
        const cert_bytes = bundle.bytes.items[start..][0..written];
        if (!der.validCertificate(cert_bytes)) {
            bundle.bytes.items.len = start;
            return error.InvalidCertificateDer;
        }
        const parsed = TlsCertificate.parse(.{
            .buffer = cert_bytes,
            .index = 0,
        }) catch |err| {
            bundle.bytes.items.len = start;
            if (isUnsupportedCertificateError(err)) {
                counts.unsupported +|= 1;
                continue;
            }
            return error.InvalidCertificateDer;
        };
        if (now_sec > parsed.validity.not_after) {
            bundle.bytes.items.len = start;
            continue;
        }
        // Insert from tls's parsed subject and validity rather than std's
        // parseCert: std does not know ML-DSA and drops RSASSA-PSS-signed
        // roots as unrecognized.
        const subject_slice: Certificate.der.Element.Slice = .{
            .start = start + parsed.subject_slice.start,
            .end = start + parsed.subject_slice.end,
        };
        const gop = bundle.map.getOrPutContext(gpa, subject_slice, .{ .cb = bundle }) catch |err| {
            bundle.bytes.items.len = start;
            return err;
        };
        if (!gop.found_existing) gop.value_ptr.* = start;
        counts.added +|= 1;
    }
    return counts;
}
