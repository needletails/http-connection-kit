//
//  CertificatePinTests.swift
//  HTTPConnectionKit
//
//  Created by NeedleTails on 12/19/26.
//

import Foundation
import HTTPConnectionKit
import NIOSSL
import Testing

/// Pinned certificates against the local TLS server, whose certificate no system trust store
/// holds. The default checks are left on, so only the pin can let the request through.
@Suite("Pinned certificates", .timeLimit(.minutes(1)))
struct CertificatePinTests {
    typealias Pins = HTTPConnection.Configuration.TLS.PinnedCertificates

    /// Which TLS stack checks the pin. On Apple platforms the address filter moves the
    /// connection from Network.framework to NIOSSL; elsewhere both are NIOSSL.
    enum Stack: CaseIterable, Sendable, CustomTestStringConvertible {
        case platform, nioSSL

        var testDescription: String { self == .platform ? "platform TLS" : "NIOSSL" }
    }

    static let versions: [HTTPVersion] = [.http1_1, .http2]

    /// The SHA-256 of the certificate the local server shows.
    static func serverDigest() throws -> Data {
        Pins.sha256(ofDER: try LocalTLSMaterial.shared.certificateChain[0].toDERBytes())
    }

    static func configuration(pins: Set<Data>, stack: Stack) -> HTTPConnection.Configuration {
        var configuration = HTTPConnection.Configuration()
        configuration.tls.pinnedCertificates = Pins(sha256: pins)
        if stack == .nioSSL {
            configuration.addressFilter = .init { _ in true }
        }
        return configuration
    }

    @Test(arguments: Stack.allCases, versions)
    func thePinnedCertificateIsTrusted(_ stack: Stack, _ version: HTTPVersion) async throws {
        let mode: TLSFixtureServer.Mode = version == .http2 ? .http2 : .http1
        let pins: Set<Data> = [Data(repeating: 7, count: 32), try Self.serverDigest()]
        try await withTLSClient(mode: mode, preferred: version, configuration: Self.configuration(pins: pins, stack: stack)) { client, server in
            let first = try await client.request(method: .get, url: server.url("/echo"), headers: [:], body: nil)
            #expect(first.head.status.code == 200)
            let second = try await client.request(method: .get, url: server.url("/echo"), headers: [:], body: nil)
            #expect(second.head.status.code == 200)
            if version == .http2 {
                // A pinned connection is pooled like any other. (This fixture gets a new
                // connection for each HTTP/1.1 request, pinned or not.)
                #expect(server.accepts.count == 1)
            }
        }
    }

    @Test(arguments: Stack.allCases, versions)
    func anotherCertificateIsRefusedAndNamed(_ stack: Stack, _ version: HTTPVersion) async throws {
        let mode: TLSFixtureServer.Mode = version == .http2 ? .http2 : .http1
        let digest = try Self.serverDigest()
        try await withTLSClient(mode: mode, preferred: version, configuration: Self.configuration(pins: [Data(repeating: 7, count: 32)], stack: stack)) { client, server in
            await #expect(throws: HTTPConnectionError.certificateNotPinned(sha256: digest)) {
                _ = try await client.request(method: .get, url: server.url("/echo"), headers: [:], body: nil)
            }
            // Streamed requests are refused the same way.
            await #expect(throws: HTTPConnectionError.certificateNotPinned(sha256: digest)) {
                _ = try await client.requestStream(method: .get, url: server.url("/echo"))
            }
        }
    }

    /// No pins at all: the first connection learns the certificate, as a device pairs.
    @Test(arguments: Stack.allCases)
    func withNoPinsTheCertificateShownIsReported(_ stack: Stack) async throws {
        let digest = try Self.serverDigest()
        try await withTLSClient(mode: .http2, preferred: .http2, configuration: Self.configuration(pins: [], stack: stack)) { client, server in
            await #expect(throws: HTTPConnectionError.certificateNotPinned(sha256: digest)) {
                _ = try await client.request(method: .get, url: server.url("/echo"), headers: [:], body: nil)
            }
        }
    }

    /// A pin is the only check, even when the others were turned off.
    @Test(arguments: Stack.allCases)
    func aPinStillAppliesWithCertificateChecksOff(_ stack: Stack) async throws {
        let digest = try Self.serverDigest()
        var configuration = Self.configuration(pins: [Data(repeating: 7, count: 32)], stack: stack)
        configuration.tls.certificateVerification = .none
        try await withTLSClient(mode: .http1, preferred: .http1_1, configuration: configuration) { client, server in
            await #expect(throws: HTTPConnectionError.certificateNotPinned(sha256: digest)) {
                _ = try await client.request(method: .get, url: server.url("/echo"), headers: [:], body: nil)
            }
        }
    }

    /// QUIC has no pin check, so a pinned client never tries HTTP/3: here the server answers
    /// only over QUIC and checks are off, so trying it would get past the pin.
    @available(anyAppleOS 27, *)
    @Test func aPinnedClientDoesNotTryHTTP3() async throws {
        var configuration = uncheckedTLSConfiguration()
        configuration.tls.pinnedCertificates = Pins(sha256: [Data(repeating: 7, count: 32)])
        try await withHTTP3Client(configuration: configuration) { client, server in
            await #expect(throws: (any Error).self) {
                _ = try await client.request(method: .get, url: server.url("/echo"), headers: [:], body: nil)
            }
        }
    }

    /// A pinned client capped at HTTP/1.1 waits for its handshake like one that may use HTTP/2,
    /// but still offers only HTTP/1.1: a server that speaks only HTTP/2 never gets it from it.
    @Test(arguments: Stack.allCases)
    func aPinnedClientCappedAtHTTP1NeverSpeaksHTTP2(_ stack: Stack) async throws {
        var configuration = Self.configuration(pins: [try Self.serverDigest()], stack: stack)
        configuration.timeouts.request = .seconds(5)
        try await withTLSClient(mode: .http2, preferred: .http1_1, configuration: configuration) { client, server in
            // Failing is fine (the server cannot answer HTTP/1.1); answering over HTTP/2 is not.
            if let body = try? await client.request(method: .get, url: server.url("/echo"), headers: [:], body: nil).body {
                #expect(FixtureEcho(body).fields["version"] == "1.1")
            }
        }
    }

    /// Pins concern certificates: plain HTTP has none and goes on as before.
    @Test func plainHTTPIsLeftAlone() async throws {
        try await withHTTP1Client(configuration: Self.configuration(pins: [], stack: .platform)) { client, server in
            let response = try await client.request(method: .get, url: server.url("/echo"), headers: [:], body: nil)
            #expect(response.head.status.code == 200)
        }
    }

    @Test func http3CannotBeRequiredWithPins() {
        var configuration = HTTPConnection.Configuration()
        configuration.protocols = .require(.http3)
        configuration.tls.pinnedCertificates = Pins(sha256: [])
        #expect(throws: HTTPConnection.Configuration.ValidationError.unsupportedHTTP3TLSConfiguration) {
            try configuration.validate()
        }
    }

    @Test func theDigestIsTheSHA256OfTheDERBytes() {
        // SHA-256 of "abc" (FIPS 180-2, appendix B.1).
        let expected = Data([
            0xBA, 0x78, 0x16, 0xBF, 0x8F, 0x01, 0xCF, 0xEA, 0x41, 0x41, 0x40, 0xDE, 0x5D, 0xAE, 0x22, 0x23,
            0xB0, 0x03, 0x61, 0xA3, 0x96, 0x17, 0x7A, 0x9C, 0xB4, 0x10, 0xFF, 0x61, 0xF2, 0x00, 0x15, 0xAD,
        ])
        #expect(Pins.sha256(ofDER: Data("abc".utf8)) == expected)
    }
}
