//
//  HTTP3FixtureServer.swift
//  HTTPConnectionKit
//
//  Created by NeedleTails on 10/5/26.
//

import Foundation
import HTTPConnection
import HTTPTypes
import Logging
import NIOCore
import NIOHTTPTypes
import NIOPosix
@_spi(PackageInternal) import NIOHTTP3
import NIOQUIC

/// HTTP/3 server on a UDP socket. TCP is not listening, so a client that prefers HTTP/3 can only succeed on QUIC.
@available(anyAppleOS 27, *)
final class HTTP3FixtureServer {
    let port: Int
    let accepts: AcceptCounter
    let gates: FixtureGates
    private let channel: any Channel

    var hold: HoldGate { gates.hold }

    static func bind() async throws -> HTTP3FixtureServer {
        let material = LocalTLSMaterial.shared
        var mutableConfiguration = QUICConfiguration.forServer(
            serverName: "127.0.0.1",
            authenticationConfiguration: .x509Certificates(
                certificateChainFilePath: material.certificatePath,
                privateKeyFilePath: material.keyPath
            ),
            applicationProtocols: ["h3"]
        )
        mutableConfiguration.maxIdleTimeout = .seconds(30)
        mutableConfiguration.initialMaxData = 16_777_216
        mutableConfiguration.initialMaxStreamDataBidiLocal = 1_048_576
        mutableConfiguration.initialMaxStreamDataBidiRemote = 1_048_576
        mutableConfiguration.initialMaxStreamDataUni = 1_048_576
        mutableConfiguration.initialMaxStreamsBidi = 100
        mutableConfiguration.initialMaxStreamsUni = 8
        let configuration = mutableConfiguration
        let authenticator = try Authenticator(
            certificateFilePath: material.certificatePath,
            privateKeyFilePath: material.keyPath
        )
        var mutableLogger = Logger(label: "http-connection-kit.http3-fixture")
        mutableLogger.logLevel = .error
        let logger = mutableLogger
        let accepts = AcceptCounter()
        let gates = FixtureGates()

        #if canImport(Network)
        let group = MultiThreadedEventLoopGroup.singleton
        #else
        let group = HTTP3EventLoop.shared
        #endif
        let channel = try await DatagramBootstrap(group: group)
            .channelOption(.socketOption(.so_reuseaddr), value: 1)
            .channelOption(.recvAllocator, value: FixedSizeRecvByteBufferAllocator(capacity: 65_535))
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let handler = QUICHandler(
                        channel: channel,
                        quicConfiguration: configuration,
                        asyncVerifier: nil,
                        authenticator: authenticator,
                        logger: logger,
                        inboundConnectionInitializer: { connection, streamCreator in
                            accepts.increment()
                            return connection.eventLoop.makeCompletedFuture {
                                let http3 = HTTP3ConnectionHandler<QUICStreamCreator, HTTP3ClosureInboundStreamInitializer>.server(
                                    eventLoop: connection.eventLoop,
                                    configuration: .defaults,
                                    settings: .init(maximumFieldSectionSize: 80 * 1024),
                                    streamCreator: streamCreator,
                                    logger: logger,
                                    inboundRequestStreamInitializer: HTTP3ClosureInboundStreamInitializer { parameters in
                                        parameters.channel.eventLoop.makeCompletedFuture {
                                            let stream = try NIOAsyncChannel<HTTPRequestPart, HTTPResponsePart>(
                                                wrappingChannelSynchronously: parameters.channel,
                                                configuration: .init(isOutboundHalfClosureEnabled: true)
                                            )
                                            Task {
                                                try? await HTTP3FixtureResponder.respond(on: stream, gates: gates)
                                            }
                                        }
                                    }
                                )
                                try connection.pipeline.syncOperations.addHandler(http3)
                            }
                        },
                        inboundStreamInitializer: { stream in
                            guard let parent = stream.parent else {
                                return stream.eventLoop.makeFailedFuture(FixtureServerError.missingParent)
                            }
                            return parent.pipeline.handler(
                                type: HTTP3ConnectionHandler<QUICStreamCreator, HTTP3ClosureInboundStreamInitializer>.self
                            ).flatMap { handler in
                                handler.inboundStreamReceived(stream)
                            }
                        },
                        noMoreConnections: {}
                    )
                    try channel.pipeline.syncOperations.addHandler(handler)
                }
            }
            .bind(to: try loopbackSocketAddress())
            .get()
        guard let port = channel.localAddress?.port else {
            throw FixtureServerError.missingPort
        }
        return HTTP3FixtureServer(port: port, accepts: accepts, gates: gates, channel: channel)
    }

    private init(port: Int, accepts: AcceptCounter, gates: FixtureGates, channel: any Channel) {
        self.port = port
        self.accepts = accepts
        self.gates = gates
        self.channel = channel
    }

    func url(_ path: String) -> URL {
        URL(string: "https://127.0.0.1:\(port)\(path)")!
    }

    func stop() async {
        try? await channel.close().get()
    }
}

@available(anyAppleOS 27, *)
enum HTTP3FixtureResponder {
    static func respond(
        on stream: NIOAsyncChannel<HTTPRequestPart, HTTPResponsePart>,
        gates: FixtureGates
    ) async throws {
        try await stream.executeThenClose { inbound, outbound in
            var method = ""
            var uri = "/"
            var scheme: String?
            var authority: String?
            var headers: [(String, String)] = []
            var body = ByteBuffer()
            var sawHead = false
            var signaledUpload = false

            for try await part in inbound {
                switch part {
                case .head(let request):
                    sawHead = true
                    method = request.method.rawValue
                    uri = request.path ?? "/"
                    scheme = request.scheme
                    authority = request.authority
                    headers = request.headerFields.map { ($0.name.canonicalName, $0.value) }
                    if fixturePath(uri) == "/hold" {
                        await gates.hold.signal()
                    }
                    if fixturePath(uri) == "/expect-reject" {
                        var fields = HTTPFields()
                        fields[HTTPField.Name("x-server")!] = "fixture"
                        try await outbound.write(.head(HTTPResponse(status: .init(code: 403), headerFields: fields)))
                        try await outbound.write(.end(nil))
                        return
                    }
                    if fixturePath(uri) == "/expect-accept" {
                        try await outbound.write(.head(HTTPResponse(status: .init(code: 100))))
                    }
                case .body(var buffer):
                    if fixturePath(uri) == "/upload-gate", !signaledUpload {
                        signaledUpload = true
                        await gates.upload.signal()
                    }
                    body.writeBuffer(&buffer)
                case .end:
                    break
                }
            }
            guard sawHead else {
                return
            }
            gates.completed.increment()

            let plan = fixturePlan(
                method: method,
                uri: uri,
                version: nil,
                scheme: scheme,
                authority: authority,
                headers: headers,
                body: body
            )
            switch plan {
            case .hold:
                return
            case .drip:
                var fields = HTTPFields()
                fields[HTTPField.Name("x-server")!] = "fixture"
                fields[.contentType] = "application/octet-stream"
                fields[.contentLength] = "10"
                try await outbound.write(.head(HTTPResponse(status: .init(code: 200), headerFields: fields)))
                try await outbound.write(.body(fixtureDripFirst()))
                await gates.drip.signal()
                await gates.dripRelease.wait()
                try await outbound.write(.body(fixtureDripRest()))
                try await outbound.write(.end(nil))
            case .multipartPause:
                let parts = fixtureMultipartPauseParts()
                var fields = HTTPFields()
                fields[HTTPField.Name("x-server")!] = "fixture"
                fields[.contentType] = "multipart/form-data; boundary=pause-boundary"
                fields[.contentLength] = String(parts.first.readableBytes + parts.rest.readableBytes)
                try await outbound.write(.head(HTTPResponse(status: .init(code: 200), headerFields: fields)))
                try await outbound.write(.body(parts.first))
                await gates.multipart.signal()
                await gates.multipartRelease.wait()
                try await outbound.write(.body(parts.rest))
                try await outbound.write(.end(nil))
            case .response(let response):
                if response.informational {
                    try await outbound.write(.head(HTTPResponse(status: .init(code: 100))))
                }
                var fields = HTTPFields()
                for (name, value) in response.headers {
                    if let fieldName = HTTPField.Name(name) {
                        fields[fieldName] = value
                    }
                }
                let head = HTTPResponse(
                    status: .init(code: response.status),
                    headerFields: fields
                )
                try await outbound.write(.head(head))
                if let payload = response.body, payload.readableBytes > 0 {
                    try await outbound.write(.body(payload))
                }
                if response.trailers.isEmpty {
                    try await outbound.write(.end(nil))
                } else {
                    var trailers = HTTPFields()
                    for (name, value) in response.trailers {
                        if let fieldName = HTTPField.Name(name) {
                            trailers[fieldName] = value
                        }
                    }
                    try await outbound.write(.end(trailers))
                }
            }
        }
    }
}
