//
//  TLSTransport.swift
//  HTTPConnectionKit
//
//  Created by NeedleTails on 10/5/26.
//

import Foundation
import NIOCore
import NIOHTTP1
import NIOHTTP2
import NIOTLS
import NIOSSL
import NIOHTTPCompression
import Synchronization
#if canImport(Network)
import Network
import Security
#endif

/// Holds the ALPN handlers. Their `Sendable` conformance is unavailable, so they stay inside this box.
///
/// One connect attempt can open several channels: NIO's Happy Eyeballs starts another candidate
/// when the first takes longer than 250 ms, and runs the channel initializer on each. So the
/// slot keeps a handler per channel, and answers for the one that connected.
final class NegotiationSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [ObjectIdentifier: NIOTypedApplicationProtocolNegotiationHandler<HTTPVersion>] = [:]
    private let http1: HTTPVersion
    private let decompressionLimit: NIOHTTPDecompression.DecompressionLimit?
    /// Filled by the HTTP/2 pipeline when ALPN selects `h2`.
    let http2Peer: HTTP2PeerState
    /// Whether `h2` is offered. A pinned connection waits for its handshake here even when only
    /// HTTP/1 is, so a refused certificate is reported before any request is written.
    let offersHTTP2: Bool

    init(
        http1: HTTPVersion,
        decompressionLimit: NIOHTTPDecompression.DecompressionLimit? = nil,
        http2Peer: HTTP2PeerState,
        offersHTTP2: Bool = true
    ) {
        self.http1 = http1
        self.decompressionLimit = decompressionLimit
        self.http2Peer = http2Peer
        self.offersHTTP2 = offersHTTP2
    }

    /// Adds the negotiation handler on the channel's event loop and keeps it after ALPN completes.
    func install(on channel: Channel) -> EventLoopFuture<Void> {
        let http1 = self.http1
        let decompressionLimit = self.decompressionLimit
        let http2Peer = self.http2Peer
        return channel.eventLoop.makeCompletedFuture {
            let handler = HTTPConnection.protocolNegotiationHandler(
                http1: http1,
                decompressionLimit: decompressionLimit,
                http2Peer: http2Peer
            )
            self.lock.lock()
            self.handlers[ObjectIdentifier(channel)] = handler
            self.lock.unlock()
            try channel.pipeline.syncOperations.addHandler(handler)
        }
    }

    /// The protocol ALPN selected on `channel`, the one that connected. Nil if `install` never
    /// ran on it. The handlers of the candidates that lost are dropped here.
    func result(for channel: Channel) -> EventLoopFuture<HTTPVersion>? {
        lock.lock()
        defer { lock.unlock() }
        let handler = handlers[ObjectIdentifier(channel)]
        handlers.removeAll()
        return handler?.protocolNegotiationResult
    }
}

extension HTTPConnection {
    /// Installs HTTP/2 when ALPN selects `h2`, and HTTP/1 for every other result.
    ///
    /// A missing ALPN token is HTTP/1. Servers that do not negotiate still speak HTTP/1.1.
    static func protocolNegotiationHandler(
        http1: HTTPVersion,
        decompressionLimit: NIOHTTPDecompression.DecompressionLimit?,
        http2Peer: HTTP2PeerState
    ) -> NIOTypedApplicationProtocolNegotiationHandler<HTTPVersion> {
        NIOTypedApplicationProtocolNegotiationHandler { result, channel in
            let negotiated: HTTPVersion
            switch result {
            case .negotiated(let name) where name == "h2":
                negotiated = .http2
            default:
                negotiated = http1
            }
            let configured: EventLoopFuture<Void>
            if negotiated == .http2 {
                configured = Self.installHTTP2Handlers(on: channel, enableTLS: true, peerState: http2Peer)
            } else {
                configured = Self.installHTTP1Handlers(on: channel, decompressionLimit: decompressionLimit)
            }
            return configured.map { negotiated }
        }
    }

    /// Adds NIOSSL when this process terminates TLS, then either the ALPN handler or HTTP/1.
    ///
    /// Network.framework terminates TLS outside the pipeline, so `negotiateTLSInPipeline` is false
    /// there and only the application handlers are added.
    static func installTCPHandlers(
        on channel: Channel,
        serverHostname: String,
        enableTLS: Bool,
        negotiateTLSInPipeline: Bool,
        tls: Configuration.TLS,
        negotiation: NegotiationSlot?,
        pinCheck: PinCheck? = nil,
        decompressionLimit: NIOHTTPDecompression.DecompressionLimit? = nil
    ) -> EventLoopFuture<Void> {
        let prepared: EventLoopFuture<Void>
        if negotiateTLSInPipeline && enableTLS {
            let protocols = Self.alpnProtocols(offeringHTTP2: negotiation?.offersHTTP2 ?? false)
            prepared = channel.eventLoop.makeCompletedFuture {
                var configuration = TLSConfiguration.makeClientConfiguration()
                configuration.minimumTLSVersion = tls.minimumVersion.niossl
                configuration.maximumTLSVersion = tls.maximumVersion?.niossl
                configuration.certificateVerification = tls.certificateVerification.niossl
                configuration.applicationProtocols = protocols
                if let trustRoots = tls.trustRoots.certificates {
                    configuration.trustRoots = .certificates(trustRoots)
                }
                if let identity = tls.clientIdentity {
                    configuration.certificateChain = identity.certificateChain
                    configuration.privateKey = identity.privateKey
                }
                if pinCheck != nil {
                    // Not `.none`: BoringSSL never calls the check below then.
                    configuration.certificateVerification = .noHostnameVerification
                }
                let context = try NIOSSLContext(configuration: configuration)
                let handler: NIOSSLClientHandler
                if let pinCheck {
                    // Replaces BoringSSL's own chain and hostname checks.
                    handler = try NIOSSLClientHandler(
                        context: context,
                        serverHostname: Self.sniServerName(serverHostname)
                    ) { certificates, promise in
                        guard let der = try? certificates.first?.toDERBytes(), pinCheck.accepts(der: der) else {
                            promise.succeed(.failed)
                            return
                        }
                        promise.succeed(.certificateVerified)
                    }
                } else {
                    handler = try NIOSSLClientHandler(
                        context: context,
                        serverHostname: Self.sniServerName(serverHostname)
                    )
                }
                try channel.pipeline.syncOperations.addHandler(handler)
            }
        } else {
            prepared = channel.eventLoop.makeSucceededVoidFuture()
        }

        return prepared.flatMap {
            if let negotiation {
                return negotiation.install(on: channel)
            }
            return Self.installHTTP1Handlers(on: channel, decompressionLimit: decompressionLimit)
        }
    }

    /// HTTP/1 client codecs. Used directly when HTTP/2 is not offered, and after ALPN falls back.
    static func installHTTP1Handlers(
        on channel: Channel,
        decompressionLimit: NIOHTTPDecompression.DecompressionLimit? = nil
    ) -> EventLoopFuture<Void> {
        channel.pipeline.addHTTPClientHandlers(
            enableOutboundHeaderValidation: true,
            encoderConfiguration: HTTPRequestEncoder.Configuration(),
            decoderLimitConfiguration: NIOHTTPDecoderLimitConfiguration()
        ).flatMap { _ in
            guard let decompressionLimit else {
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            do {
                try channel.pipeline.syncOperations.addHandler(
                    NIOHTTPResponseDecompressor(limit: decompressionLimit)
                )
                return channel.eventLoop.makeSucceededVoidFuture()
            } catch {
                return channel.eventLoop.makeFailedFuture(error)
            }
        }
    }

    /// Client HTTP/2 pipeline. Inbound streams are translated back to HTTP/1 parts.
    ///
    /// `peerState` is filled from the connection-level SETTINGS and GOAWAY frames so the pool can
    /// tell when this connection is saturated or retiring.
    static func installHTTP2Handlers(
        on channel: Channel,
        enableTLS: Bool,
        peerState: HTTP2PeerState
    ) -> EventLoopFuture<Void> {
        var connection = NIOHTTP2Handler.ConnectionConfiguration()
        connection.initialSettings = [
            HTTP2Setting(parameter: .maxConcurrentStreams, value: 100),
            HTTP2Setting(parameter: .maxHeaderListSize, value: 80 * 1024),
            HTTP2Setting(parameter: .enablePush, value: 0),
            HTTP2Setting(parameter: .initialWindowSize, value: 1_048_576),
            HTTP2Setting(parameter: .maxFrameSize, value: 65_535),
        ]
        connection.targetWindowSize = 1_048_576
        var stream = NIOHTTP2Handler.StreamConfiguration()
        stream.targetWindowSize = 1_048_576
        let httpProtocol: HTTP2FramePayloadToHTTP1ClientCodec.HTTPProtocol = enableTLS ? .https : .http
        return channel.configureHTTP2Pipeline(
            mode: .client,
            connectionConfiguration: connection,
            streamConfiguration: stream,
            inboundStreamInitializer: { streamChannel in
                streamChannel.eventLoop.makeCompletedFuture {
                    try streamChannel.pipeline.syncOperations.addHandler(
                        HTTP2FramePayloadToHTTP1ClientCodec(httpProtocol: httpProtocol)
                    )
                }
            }
        ).flatMapThrowing { _ in
            // Behind NIOHTTP2Handler, which forwards root-stream frames after applying them.
            try channel.pipeline.syncOperations.addHandler(HTTP2PeerStateObserver(state: peerState))
        }
    }

    /// SNI carries a hostname. An IP literal is not a legal server name, and NIOSSL rejects it.
    static func sniServerName(_ host: String) -> String? {
        if (try? SocketAddress(ipAddress: host, port: 0)) != nil {
            return nil
        }
        return host
    }

    /// ALPN tokens for one TCP handshake. HTTP/2 is offered ahead of HTTP/1.1 when the cap allows it.
    static func alpnProtocols(offeringHTTP2: Bool) -> [String] {
        offeringHTTP2 ? ["h2", "http/1.1"] : ["http/1.1"]
    }

    #if canImport(Network)
    /// Network.framework TLS options. ALPN and the certificate policy come from the client configuration.
    static func nwTLSOptions(
        serverHostname: String,
        offeringHTTP2: Bool,
        tls: Configuration.TLS,
        pinCheck: PinCheck? = nil
    ) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let security = options.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, tls.minimumVersion.nw)
        if let maximumVersion = tls.maximumVersion {
            sec_protocol_options_set_max_tls_protocol_version(security, maximumVersion.nw)
        }
        sec_protocol_options_set_tls_server_name(security, serverHostname)
        for alpn in Self.alpnProtocols(offeringHTTP2: offeringHTTP2) {
            alpn.withCString { name in
                sec_protocol_options_add_tls_application_protocol(security, name)
            }
        }
        if let pinCheck {
            // The leaf alone decides: no trust evaluation, so a self-signed certificate works.
            sec_protocol_options_set_verify_block(security, { _, trust, complete in
                let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
                guard let leaf = (SecTrustCopyCertificateChain(secTrust) as? [SecCertificate])?.first else {
                    complete(false)
                    return
                }
                complete(pinCheck.accepts(der: SecCertificateCopyData(leaf) as Data))
            }, DispatchQueue.global())
            return options
        }
        switch tls.certificateVerification {
        case .fullVerification:
            break
        case .noHostnameVerification:
            sec_protocol_options_set_verify_block(security, { _, trust, complete in
                let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
                let policy = SecPolicyCreateSSL(true, nil)
                SecTrustSetPolicies(secTrust, policy)
                complete(SecTrustEvaluateWithError(secTrust, nil))
            }, DispatchQueue.global())
        case .none:
            sec_protocol_options_set_verify_block(security, { _, _, complete in
                complete(true)
            }, DispatchQueue.global())
        }
        return options
    }
    #endif
}

/// Checks a server's leaf certificate against `Configuration.TLS.pinnedCertificates` for one
/// connection attempt, and keeps the SHA-256 of a refused one so the attempt can report it.
final class PinCheck: Sendable {
    let pins: HTTPConnection.Configuration.TLS.PinnedCertificates
    private let refusedDigest = Mutex<Data?>(nil)

    init(_ pins: HTTPConnection.Configuration.TLS.PinnedCertificates) {
        self.pins = pins
    }

    /// Whether the certificate with these DER bytes is pinned. A refused one is remembered.
    func accepts(der: some DataProtocol) -> Bool {
        let digest = HTTPConnection.Configuration.TLS.PinnedCertificates.sha256(ofDER: der)
        if pins.sha256.contains(digest) {
            return true
        }
        refusedDigest.withLock { $0 = digest }
        return false
    }

    /// `error`, or the refusal behind it: a refused certificate fails the handshake with a TLS
    /// error that does not say which certificate it was.
    func explain(_ error: any Error) -> any Error {
        guard let digest = refusedDigest.withLock({ $0 }) else {
            return error
        }
        return HTTPConnectionError.certificateNotPinned(sha256: digest)
    }
}
