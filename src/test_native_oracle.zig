//! Native differential tests whose oracle is libcrypto. Built only with
//! `-Dnative-oracle`; the native library and main test binary stay
//! libcrypto-free.
test {
    _ = @import("test/x509_chain_differential_fuzz.zig");
}
