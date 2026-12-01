"""RFC 8446 §4.2.10 and §4.5 0-RTT server conformance conversations."""

from test_tls13 import close_notify, record, tls13_extensions, tls13_handshake
from tlsfuzzer.expect import (
    ExpectAlert,
    ExpectApplicationData,
    ExpectChangeCipherSpec,
    ExpectClose,
    ExpectEncryptedExtensions,
    ExpectFinished,
    ExpectNewSessionTicket,
    ExpectServerHello,
    gen_srv_ext_handler_psk,
)
from tlsfuzzer.helpers import psk_ext_updater, psk_session_ext_gen
from tlsfuzzer.messages import (
    ApplicationDataGenerator,
    ClientHelloGenerator,
    Command,
    Connect,
    FinishedGenerator,
    RawSocketWriteGenerator,
    ResetHandshakeHashes,
)
from tlsfuzzer.runner import Runner
from tlslite.constants import (
    AlertDescription,
    AlertLevel,
    CipherSuite,
    ContentType,
    ExtensionType,
    PskKeyExchangeMode,
)
from tlslite.extensions import (
    ALPNExtension,
    PskIdentity,
    PskKeyExchangeModesExtension,
    TLSExtension,
)
from tlslite.handshakehelpers import HandshakeHelpers
from tlslite.utils.cryptomath import derive_secret, secureHMAC


class CaptureEarlyTrafficSecret(Command):
    """Capture the ClientHello-bound early secret before the transcript advances."""

    def process(self, state):
        ticket = state.session_tickets[-1]
        identity = PskIdentity().create(ticket.ticket, 0)
        psk = HandshakeHelpers.calc_res_binder_psk(
            identity,
            state.key["resumption master secret"],
            [ticket],
        )
        early_secret = secureHMAC(bytearray(state.prf_size), psk, state.prf_name)
        state.key["client early traffic secret"] = derive_secret(
            early_secret,
            b"c e traffic",
            state.handshake_hashes,
            state.prf_name,
        )


class UseEarlyWriteState(Command):
    """Encrypt the next client message with the captured early traffic keys."""

    def process(self, state):
        secret = state.key["client early traffic secret"]
        state.msg_sock.calcTLS1_3PendingState(state.cipher, secret, secret, None)
        state.msg_sock.changeWriteState()


def _issue_ticket(server, alpn_protocols=None):
    conversation = Connect(server["host"], server["port"])
    extensions = tls13_extensions(alpn_protocols=alpn_protocols)
    extensions[ExtensionType.psk_key_exchange_modes] = PskKeyExchangeModesExtension().create(
        [PskKeyExchangeMode.psk_dhe_ke]
    )
    node = conversation.add_child(
        ClientHelloGenerator(
            [CipherSuite.TLS_AES_128_GCM_SHA256],
            extensions=extensions,
        )
    )
    node = tls13_handshake(node)
    node = node.add_child(ExpectNewSessionTicket())
    node = node.add_child(ApplicationDataGenerator(bytearray(b"ticket connection\n")))
    node = node.add_child(ExpectApplicationData())
    close_notify(node)
    runner = Runner(conversation)
    runner.run()
    assert runner.state.session_tickets
    return runner.state


def _early_extensions(alpn_protocols):
    extensions = tls13_extensions(alpn_protocols=alpn_protocols)
    extensions[ExtensionType.psk_key_exchange_modes] = PskKeyExchangeModesExtension().create(
        [PskKeyExchangeMode.psk_dhe_ke]
    )
    extensions[ExtensionType.early_data] = TLSExtension().create(
        ExtensionType.early_data, bytearray()
    )
    # RFC 8446 §4.2.11 requires pre_shared_key to be the last extension.
    extensions[ExtensionType.pre_shared_key] = psk_session_ext_gen()
    return extensions


def _start_resumption(state, server, ciphers, alpn_protocols=None):
    reset = ResetHandshakeHashes()
    conversation = reset.add_child(Connect(server["host"], server["port"]))
    node = conversation.add_child(
        ClientHelloGenerator(
            ciphers,
            extensions=_early_extensions(alpn_protocols),
            modifiers=[psk_ext_updater()],
        )
    )
    runner = Runner(reset)
    runner.state = state
    return runner, node


def _expect_resumed_flight(node, ee_extensions):
    server_hello_extensions = {
        ExtensionType.supported_versions: None,
        ExtensionType.key_share: None,
        ExtensionType.pre_shared_key: gen_srv_ext_handler_psk(),
    }
    node = node.add_child(ExpectServerHello(extensions=server_hello_extensions))
    ccs = node.add_child(ExpectChangeCipherSpec())
    ee = ccs.add_child(ExpectEncryptedExtensions(extensions=ee_extensions))
    ccs.next_sibling = ee
    return ee.add_child(ExpectFinished())


def _finish_and_echo(node):
    node = node.add_child(FinishedGenerator())
    node = node.add_child(ApplicationDataGenerator(bytearray(b"after early offer\n")))
    node = node.add_child(ExpectApplicationData())
    close_notify(node)


def _expect_early_data(state, extension):
    del state
    assert extension.extType == ExtensionType.early_data
    assert not extension.extData


def _garbage_early_records():
    # Two 17-byte payloads fit a 32-byte budget only individually, never together.
    return record(ContentType.application_data, b"\xa5" * 17) * 2


def test_zero_rtt_decline_skips_garbage_within_budget(start_tls_server):
    """RFC 8446 §4.2.10: declined early records within the budget do not abort 1-RTT."""
    server = start_tls_server(early_data="decline", early_data_skip_limit=64)
    state = _issue_ticket(server)
    runner, node = _start_resumption(state, server, [CipherSuite.TLS_AES_128_GCM_SHA256])
    node = _expect_resumed_flight(node, {})
    node = node.add_child(RawSocketWriteGenerator(data=_garbage_early_records()))
    _finish_and_echo(node)
    runner.run()


def test_zero_rtt_decline_skip_exhaustion_is_bad_record_mac(start_tls_server):
    """RFC 8446 §4.2.10 and §5.2: skipping beyond the budget is bad_record_mac."""
    server = start_tls_server(early_data="decline", early_data_skip_limit=32)
    state = _issue_ticket(server)
    runner, node = _start_resumption(state, server, [CipherSuite.TLS_AES_128_GCM_SHA256])
    node = _expect_resumed_flight(node, {})
    node = node.add_child(RawSocketWriteGenerator(data=_garbage_early_records()))
    alert = node.add_child(ExpectAlert(AlertLevel.fatal, AlertDescription.bad_record_mac))
    alert.add_child(ExpectClose())
    runner.run()


def test_zero_rtt_accept_requires_end_of_early_data(start_tls_server):
    """RFC 8446 §4.5: Finished before EndOfEarlyData is unexpected_message."""
    server = start_tls_server(early_data="accept")
    state = _issue_ticket(server)
    runner, node = _start_resumption(state, server, [CipherSuite.TLS_AES_128_GCM_SHA256])
    node = node.add_child(CaptureEarlyTrafficSecret())
    node = _expect_resumed_flight(node, {ExtensionType.early_data: _expect_early_data})
    # Sending Finished under early keys makes the ordering error observable as
    # a handshake message rather than as a handshake-key authentication error.
    node = node.add_child(UseEarlyWriteState())
    node = node.add_child(FinishedGenerator())
    alert = node.add_child(ExpectAlert(AlertLevel.fatal, AlertDescription.unexpected_message))
    alert.add_child(ExpectClose())
    runner.run()


def test_zero_rtt_alpn_mismatch_is_declined(start_tls_server):
    """RFC 8446 §4.2.10: a changed ALPN declines early data but resumes cleanly."""
    server = start_tls_server(early_data="accept")
    state = _issue_ticket(server, alpn_protocols=[b"h2"])
    runner, node = _start_resumption(
        state,
        server,
        [CipherSuite.TLS_AES_128_GCM_SHA256],
        alpn_protocols=[b"http/1.1"],
    )
    node = _expect_resumed_flight(
        node,
        {ExtensionType.alpn: ALPNExtension().create([b"http/1.1"])},
    )
    _finish_and_echo(node)
    runner.run()


def test_zero_rtt_exact_suite_mismatch_is_declined(start_tls_server):
    """RFC 8446 §4.2.10: equal hashes do not override the exact-suite check."""
    server = start_tls_server(early_data="accept")
    state = _issue_ticket(server)
    runner, node = _start_resumption(state, server, [CipherSuite.TLS_CHACHA20_POLY1305_SHA256])
    node = _expect_resumed_flight(node, {})
    _finish_and_echo(node)
    runner.run()
