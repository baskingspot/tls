/*
 * TLS-Anvil client driven through the public C ABI (#256).
 *
 * The Zig harness in anvil_client.zig drives the engine's Zig types; this one
 * sees only include/baskingspot_tls.h and libbaskingspot_tls.a, so a wrong
 * extern struct, a callconv(.c) argument slip, or a buffer decoration that the
 * Zig path cannot observe shows up as a different TLS-Anvil parent report.
 *
 * Same envelope as the Zig harness: read HOST and PORT from the environment,
 * complete a TLS 1.3 handshake, echo application data until close_notify.
 * Record framing is the caller's job, exactly as it would be for any C
 * consumer: the C ABI exposes no RecordBuffer.
 */
#include "baskingspot_tls.h"

#include <errno.h>
#include <netdb.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define RECORD_HEADER_LEN 5
#define CONNECT_ATTEMPTS 50
#define CONNECT_RETRY_NS 20000000L

/* A fixed X25519 keypair, generated once for this harness and public on
 * purpose: TLS-Anvil starts the client per test case, and a conformance client
 * has no secrets to keep. The pair must match, unlike the ClientHello-only
 * example, because this client derives a shared secret from it. */
static const uint8_t test_x25519_pub[32] = {
    0x1c, 0xf7, 0x02, 0x48, 0x0a, 0x66, 0x3b, 0xa1,
    0x48, 0x05, 0x77, 0x0b, 0xb3, 0x8e, 0x10, 0x27,
    0x63, 0x03, 0x23, 0x77, 0x49, 0x39, 0xc2, 0x40,
    0x5f, 0xb2, 0x66, 0x9e, 0xf8, 0x45, 0x13, 0x24,
};
static const uint8_t test_x25519_sec[32] = {
    0x50, 0x31, 0xe3, 0xec, 0x03, 0x5c, 0xf4, 0x29,
    0x85, 0x1c, 0xde, 0x95, 0xff, 0x6f, 0xae, 0x09,
    0x2b, 0xb5, 0x9a, 0x5e, 0x3b, 0x40, 0x60, 0xa1,
    0x52, 0x61, 0xfb, 0xd2, 0x0d, 0x32, 0x18, 0x44,
};

/* Two maximum records: one being processed and the next read. After every
 * complete record is consumed the remainder is memmoved to the front, so the
 * buffer can always hold a full record while more arrives. */
static uint8_t in_buf[2 * BASKINGSPOT_TLS_MAX_RECORD_LEN];
static uint8_t out_buf[BASKINGSPOT_TLS_MAX_RECORD_LEN];

static void report(const char *what) {
    fprintf(stderr, "anvil_client_c: %s\n", what);
}

static int env_flag(const char *name) {
    const char *value = getenv(name);
    if (value == NULL) return 0;
    return strcmp(value, "1") == 0 || strcmp(value, "true") == 0 ||
           strcmp(value, "TRUE") == 0;
}

static void sleep_ns(long ns) {
    struct timespec ts;
    ts.tv_sec = ns / 1000000000L;
    ts.tv_nsec = ns % 1000000000L;
    nanosleep(&ts, NULL);
}

/* TLS-Anvil starts the trigger before its server socket listens, so the first
 * connect may be refused. Retry briefly, as the Zig harness does. */
static int connect_to(const char *host, const char *port) {
    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    for (int attempt = 0; attempt < CONNECT_ATTEMPTS; attempt++) {
        struct addrinfo *addresses = NULL;
        if (getaddrinfo(host, port, &hints, &addresses) != 0) return -1;
        int fd = -1;
        for (struct addrinfo *address = addresses; address != NULL;
             address = address->ai_next) {
            fd = socket(address->ai_family, address->ai_socktype, address->ai_protocol);
            if (fd < 0) continue;
            if (connect(fd, address->ai_addr, address->ai_addrlen) == 0) break;
            close(fd);
            fd = -1;
        }
        freeaddrinfo(addresses);
        if (fd >= 0) return fd;
        sleep_ns(CONNECT_RETRY_NS);
    }
    return -1;
}

static int send_all(int fd, const uint8_t *bytes, size_t len) {
    while (len > 0) {
        ssize_t sent = send(fd, bytes, len, 0);
        if (sent < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        bytes += (size_t)sent;
        len -= (size_t)sent;
    }
    return 0;
}

/* A harness random, not a CSPRNG: it only has to differ per connection. */
static void fill_random(uint8_t random[32]) {
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    uint64_t state = (uint64_t)now.tv_sec * 1000000000ull + (uint64_t)now.tv_nsec;
    state ^= (uint64_t)getpid() << 32;
    for (int i = 0; i < 32; i++) {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        random[i] = (uint8_t)(state >> 24);
    }
}

/* RFC 8446 §6.2: answer a failed call with the alert the engine asked
 * for, and with nothing when the peer's own alert already closed the story. */
static void send_reply_alert(int fd, void *client, baskingspot_tls_alert alert) {
    if (alert == BASKINGSPOT_TLS_ALERT_NONE) return;
    size_t written = 0;
    if (baskingspot_tls_client_send_alert(client, alert, out_buf, sizeof(out_buf),
                                          &written) != BASKINGSPOT_TLS_OK) {
        return;
    }
    if (send_all(fd, out_buf, written) != 0) return;
    baskingspot_tls_client_complete_write(client);
}

static int fail(int fd, void *client, baskingspot_tls_result result,
                baskingspot_tls_alert alert, const char *where) {
    fprintf(stderr, "anvil_client_c: %s failed result=%d alert=%d\n", where,
            (int)result, (int)alert);
    send_reply_alert(fd, client, alert);
    return 1;
}

int main(void) {
    const char *host = getenv("HOST");
    const char *port = getenv("PORT");
    if (host == NULL) host = "127.0.0.1";
    if (port == NULL) port = "4433";

    /* The C ABI has one initializer and it never anchors a chain, so
     * TLS_INSECURE_NO_CHAIN_ANCHOR has nothing to switch here. The hostname
     * flag still matters: a name check is not the chain. */
    const char *host_name = "";
    if (!env_flag("TLS_INSECURE_NO_HOST_NAME")) {
        const char *name = getenv("TLS_HOST_NAME");
        host_name = (name != NULL && name[0] != '\0') ? name : host;
    }

    signal(SIGPIPE, SIG_IGN);

    const size_t size = baskingspot_tls_client_size();
    const size_t align = baskingspot_tls_client_align();
    if (size == 0 || align == 0) {
        report("client_size/client_align returned 0");
        return 1;
    }
    unsigned char *raw = malloc(size + align);
    if (raw == NULL) {
        report("malloc failed for the client handle");
        return 1;
    }
    void *client =
        (void *)(((uintptr_t)raw + align - 1) & ~(uintptr_t)(align - 1));

    uint8_t random[32];
    fill_random(random);
    baskingspot_tls_result result = baskingspot_tls_client_init_insecure(
        client, test_x25519_pub, test_x25519_sec, host_name, random,
        (int64_t)time(NULL));
    if (result != BASKINGSPOT_TLS_OK) {
        fprintf(stderr, "anvil_client_c: init failed result=%d\n", (int)result);
        free(raw);
        return 1;
    }

    int fd = connect_to(host, port);
    if (fd < 0) {
        report("cannot connect to the TLS-Anvil server");
        baskingspot_tls_client_deinit(client);
        free(raw);
        return 1;
    }

    int status = 0;
    size_t written = 0;
    result = baskingspot_tls_client_start(client, out_buf, sizeof(out_buf), &written);
    if (result != BASKINGSPOT_TLS_OK || send_all(fd, out_buf, written) != 0) {
        status = fail(fd, client, result, BASKINGSPOT_TLS_ALERT_NONE, "start");
        goto done;
    }
    baskingspot_tls_client_complete_write(client);

    size_t in_len = 0;
    for (;;) {
        ssize_t n = recv(fd, in_buf + in_len, sizeof(in_buf) - in_len, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            report("recv failed");
            status = 1;
            break;
        }
        /* Bare transport EOF is truncation, not an orderly TLS close: only the
         * peer's close_notify below earns a reciprocal one (RFC 8446 §6.1). */
        if (n == 0) break;
        in_len += (size_t)n;

        size_t pos = 0;
        int closed = 0;
        while (in_len - pos >= RECORD_HEADER_LEN) {
            const size_t body_len = ((size_t)in_buf[pos + 3] << 8) | in_buf[pos + 4];
            const size_t record_len = RECORD_HEADER_LEN + body_len;
            if (record_len > in_len - pos) break;

            baskingspot_tls_event event;
            written = 0;
            result = baskingspot_tls_client_handle_record(
                client, in_buf + pos, record_len, out_buf, sizeof(out_buf), &event);
            pos += record_len;
            if (result != BASKINGSPOT_TLS_OK) {
                status = fail(fd, client, result, event.reply_alert, "handle_record");
                goto done;
            }

            switch (event.type) {
            case BASKINGSPOT_TLS_EVENT_APPLICATION_DATA:
                result = baskingspot_tls_client_send_application_data(
                    client, event.data, event.data_len, out_buf, sizeof(out_buf),
                    &written);
                if (result != BASKINGSPOT_TLS_OK ||
                    send_all(fd, out_buf, written) != 0) {
                    status = fail(fd, client, result, BASKINGSPOT_TLS_ALERT_NONE,
                                  "send_application_data");
                    goto done;
                }
                baskingspot_tls_client_complete_write(client);
                break;
            case BASKINGSPOT_TLS_EVENT_WRITE:
                if (send_all(fd, event.data, event.data_len) != 0) {
                    report("send failed");
                    status = 1;
                    goto done;
                }
                baskingspot_tls_client_complete_write(client);
                break;
            case BASKINGSPOT_TLS_EVENT_CLOSED: {
                /* RFC 8446 6.1: close_notify is bidirectional. */
                result = baskingspot_tls_client_send_alert(
                    client, BASKINGSPOT_TLS_ALERT_CLOSE_NOTIFY, out_buf,
                    sizeof(out_buf), &written);
                if (result == BASKINGSPOT_TLS_OK)
                    (void)send_all(fd, out_buf, written);
                baskingspot_tls_client_complete_write(client);
                closed = 1;
                break;
            }
            case BASKINGSPOT_TLS_EVENT_NONE:
                break;
            }
            if (closed) break;
        }
        if (closed) break;
        memmove(in_buf, in_buf + pos, in_len - pos);
        in_len -= pos;
    }

done:
    close(fd);
    baskingspot_tls_client_deinit(client);
    free(raw);
    return status;
}
