/*
 * baskingspot_tls — C ABI for the Sans-I/O TLS 1.3 library.
 *
 * This header defines the client-side C ABI surface (#30). The internal
 * layout of baskingspot_tls_client is opaque: allocate
 * baskingspot_tls_client_size() bytes with alignment
 * baskingspot_tls_client_align(), pass the pointer to
 * baskingspot_tls_client_init_insecure, and do not access the memory
 * directly. Layout is unstable between baskingspot_tls versions; pin a
 * version and recompile on upgrade.
 *
 * Conventions:
 *   - All functions return baskingspot_tls_result (BASKINGSPOT_TLS_OK or an
 *     error).
 *   - Pointer parameters must not be NULL unless explicitly documented.
 *   - event.data and out-parameter pointers are borrowed from
 *     baskingspot_tls-internal or caller buffers; they are valid only until
 *     the next baskingspot_tls call on the same handle or until
 *     baskingspot_tls_client_complete_write is called.
 *   - The client handle is non-copyable. Do not memcpy or assign it; the
 *     internal state contains backend handles and secrets that must not be
 *     duplicated (#30 C ABI security review finding 1).
 *   - baskingspot_tls_client_deinit must be called exactly once per handle.
 *
 * Scope: this is a partial C ABI (#30 PARTIAL). Only client lifecycle shims
 * are exported. Server-side shims, RecordBuffer C ABI, certificate
 * verification, KeyUpdate initiation, PSK/resumption, and dynamic linking
 * are deferred.
 */
#ifndef BASKINGSPOT_TLS_H
#define BASKINGSPOT_TLS_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ── Result enum ─────────────────────────────────────────────── */

typedef enum {
    BASKINGSPOT_TLS_OK = 0,
    BASKINGSPOT_TLS_ERR_NULL_PARAMETER = 1,
    BASKINGSPOT_TLS_ERR_BUFFER_TOO_SHORT = 2,
    BASKINGSPOT_TLS_ERR_PENDING_WRITE = 3,
    BASKINGSPOT_TLS_ERR_NOT_CONNECTED = 4,
    BASKINGSPOT_TLS_ERR_HANDSHAKE_FAILURE = 5,
    BASKINGSPOT_TLS_ERR_PEER_ALERT = 6,
    BASKINGSPOT_TLS_ERR_IDENTITY_ELEMENT = 7,
    BASKINGSPOT_TLS_ERR_INVALID_STATE = 8,
    BASKINGSPOT_TLS_ERR_INTERNAL = 9,
} baskingspot_tls_result;

/* ── Event types ─────────────────────────────────────────────── */

typedef enum {
    BASKINGSPOT_TLS_EVENT_NONE = 0,
    BASKINGSPOT_TLS_EVENT_APPLICATION_DATA = 1,
    BASKINGSPOT_TLS_EVENT_WRITE = 2,
    BASKINGSPOT_TLS_EVENT_CLOSED = 3,
} baskingspot_tls_event_type;

typedef struct {
    baskingspot_tls_event_type type;
    const uint8_t *data;
    size_t data_len;
} baskingspot_tls_event;

/* ── Version ─────────────────────────────────────────────────── */

/* Returns a static C string with the baskingspot_tls version, e.g. "0.1.0". */
const char *baskingspot_tls_version(void);

/* ── Client size / alignment ─────────────────────────────────── */

/* Runtime query for the opaque client handle size. Allocate this many bytes
 * (with alignment baskingspot_tls_client_align) and pass the pointer to
 * baskingspot_tls_client_init_insecure.
 * Layout is unstable; never hard-code the value. */
size_t baskingspot_tls_client_size(void);
size_t baskingspot_tls_client_align(void);

/* ── Client lifecycle ────────────────────────────────────────── */

/* Initialize a client in the caller-provided memory. The buffer must be
 * at least baskingspot_tls_client_size() bytes and aligned to
 * baskingspot_tls_client_align().
 *
 * Parameters:
 *   client      — pointer to the allocated storage (non-NULL)
 *   x25519_pub  — 32-byte X25519 public key (non-NULL)
 *   x25519_sec  — 32-byte X25519 secret key (non-NULL)
 *   host_name   — NUL-terminated server name for SNI; empty string disables
 *                 SNI and hostname verification. Copied into handle-owned
 *                 storage during init: the caller may free or overwrite the
 *                 string as soon as this function returns. Names longer than
 *                 253 bytes are rejected with BASKINGSPOT_TLS_ERR_HANDSHAKE_FAILURE.
 *   random      — 32-byte ClientHello random (non-NULL, must not be all-zero)
 *
 * WARNING: this entry point does not authenticate the server. It explicitly
 * opts into insecure_no_chain_anchor and accepts a certificate without chain
 * validation. A verifying baskingspot_tls_client_init will arrive with #30 trust-anchor
 * plumbing. Do not use this entry point in production.
 */
baskingspot_tls_result baskingspot_tls_client_init_insecure(
    void *client,
    const uint8_t x25519_pub[32],
    const uint8_t x25519_sec[32],
    const char *host_name,
    const uint8_t random[32]
);

/* Secure-zero and tear down the client. Must be called exactly once.
 * Frees backend-owned cipher contexts. After this, the storage may be
 * reused or freed by the caller. */
baskingspot_tls_result baskingspot_tls_client_deinit(void *client);

/* Largest TLS record the engine can emit or accept, in bytes: 5-byte header,
 * up to 2^14 plaintext, and the RFC 8446 §5.2 allowance for expansion and
 * padding (256 bytes). The shipped AEADs expand by 16, so do not "correct"
 * this to 16405. Size any output buffer to this; a ClientHello needs ~1.5 KiB
 * since the default key exchange became X25519MLKEM768, which carries a
 * 1216-byte ML-KEM share. `baskingspot_tls_max_record_len()` returns the same
 * number, and the C ABI example asserts they agree. */
#define BASKINGSPOT_TLS_MAX_RECORD_LEN 16645

size_t baskingspot_tls_max_record_len(void);

/* Begin the handshake: encode a ClientHello record into out.
 * `out` must hold a full record; anything smaller than the encoded hello
 * returns BASKINGSPOT_TLS_ERR_BUFFER_TOO_SHORT. The default policy is
 * post-quantum (RFC 10024 X25519MLKEM768); this ABI exposes no knob to pin
 * classical key exchange.
 * On success, *out_written is the number of bytes written.
 * After writing the bytes to the transport, call
 * baskingspot_tls_client_complete_write. */
baskingspot_tls_result baskingspot_tls_client_start(
    void *client,
    uint8_t *out,
    size_t out_len,
    size_t *out_written
);

/* Feed one complete TLS record to the engine. The record buffer is decrypted
 * in place. The event is filled in with the result:
 *   BASKINGSPOT_TLS_EVENT_APPLICATION_DATA — decrypted app data in
 *                     event.data
 *   BASKINGSPOT_TLS_EVENT_WRITE — a record to send (in event.data); call
 *                     complete_write after
 *   BASKINGSPOT_TLS_EVENT_CLOSED — peer sent close_notify
 *   BASKINGSPOT_TLS_EVENT_NONE — handled internally (e.g. CCS,
 *                     NewSessionTicket, or a KeyUpdate that does not
 *                     require a response)
 *
 * A requested KeyUpdate response is surfaced as BASKINGSPOT_TLS_EVENT_WRITE and must be
 * acknowledged with baskingspot_tls_client_complete_write. NewSessionTicket remains
 * deferred per #30 and is ignored without blocking the connection. */
baskingspot_tls_result baskingspot_tls_client_handle_record(
    void *client,
    uint8_t *record,
    size_t record_len,
    uint8_t *out,
    size_t out_len,
    baskingspot_tls_event *event
);

/* Acknowledge that the bytes from the last start/handle_record/send call
 * were written to the transport. Clears the pending-write latch. */
baskingspot_tls_result baskingspot_tls_client_complete_write(void *client);

/* Encrypt application data into a wire-ready record. On success,
 * *out_written is the number of bytes written. Call complete_write after
 * sending. Only valid when connected. */
baskingspot_tls_result baskingspot_tls_client_send_application_data(
    void *client,
    const uint8_t *plaintext,
    size_t plaintext_len,
    uint8_t *out,
    size_t out_len,
    size_t *out_written
);

/* Returns true if the handshake has completed and application keys are
 * installed. */
bool baskingspot_tls_client_is_connected(void *client);

/* Query the ALPN protocol selected by the server, if any. Sets *out_ptr to
 * a pointer into the client's internal storage and *out_len to the length.
 * The pointer is valid until the next baskingspot_tls call on this handle. Returns
 * BASKINGSPOT_TLS_ERR_NOT_CONNECTED if no ALPN was selected. */
baskingspot_tls_result baskingspot_tls_client_selected_alpn(
    void *client,
    const uint8_t **out_ptr,
    size_t *out_len
);

#ifdef __cplusplus
}
#endif

#endif /* BASKINGSPOT_TLS_H */
