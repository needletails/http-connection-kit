//
//  HTTPRequestPipeline.swift
//  HTTPConnectionKit
//

import Foundation
import HTTPTypes
import NIOCore
import NIOHTTP1
import NIOHTTPTypes
import NIOHTTPCompression

private struct AuthenticationOrigin: Equatable {
    var scheme: String?
    var host: String?
    var port: Int?

    init(_ url: URL) {
        scheme = url.scheme?.lowercased()
        host = url.host?.lowercased()
        if let port = url.port {
            self.port = port
        } else {
            self.port = scheme == "https" ? 443 : scheme == "http" ? 80 : nil
        }
    }
}

extension HTTPConnection {
    func requestPrepared(
        method: HTTPRequest.Method,
        url: URL,
        headers: HTTPFields,
        body: HTTPBody?,
        collect: Bool,
        timeout requestTimeout: Duration? = nil,
        onProgress: (@Sendable (HTTPProgress) -> Void)? = nil
    ) async throws -> RequestResult {
        if let configurationValidationError {
            throw HTTPConnectionError.invalidConfiguration(configurationValidationError)
        }
        guard let timeout = requestTimeout ?? configuration.timeouts.request else {
            return try await requestPreparedWithoutTimeout(
                method: method,
                url: url,
                headers: headers,
                body: body,
                collect: collect,
                onProgress: onProgress
            )
        }
        // Set before the deadline cancels the exchange, so the exchange can tell a timeout from
        // caller cancellation and drain the pooled connection it was using.
        let deadline = CancelFlag()
        return try await withThrowingTaskGroup(of: RequestResult.self) { group in
            group.addTask {
                try await self.requestPreparedWithoutTimeout(
                    method: method,
                    url: url,
                    headers: headers,
                    body: body,
                    collect: collect,
                    onProgress: onProgress,
                    deadline: deadline
                )
            }
            group.addTask {
                let nanoseconds = UInt64(max(timeout.httpConnectionNanoseconds, 0))
                try await Task.sleep(nanoseconds: nanoseconds)
                deadline.cancel()
                throw HTTPConnectionError.timeout
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw HTTPConnectionError.invalidRequest
            }
            return first
        }
    }

    private func requestPreparedWithoutTimeout(
        method: HTTPRequest.Method,
        url: URL,
        headers: HTTPFields,
        body: HTTPBody?,
        collect: Bool,
        onProgress: (@Sendable (HTTPProgress) -> Void)?,
        deadline: CancelFlag? = nil
    ) async throws -> RequestResult {
        if method == .connect {
            throw HTTPConnectionError.unimplemented
        }
        var method = method
        var url = url
        var headers = headers
        var body = body
        var redirectCount = 0
        var challengeRetries = 0
        var authenticationRetried = false
        var digestNonceCount = 1
        var previousSite: String?
        let authenticationOrigin = AuthenticationOrigin(url)

        while true {
            let components = try requestComponents(from: url)
            headers = await preparedHeaders(
                headers,
                url: url,
                method: method,
                previousSite: previousSite
            )
            // Nil once a redirect has left the origin, unless the provider allows the new one. The
            // provider then neither signs this request nor answers its 401.
            let session = await authenticationSession(for: url, startingAt: authenticationOrigin)
            // Kept apart from `headers`, which the next redirect carries on.
            var sentHeaders = headers
            if let session {
                let request = HTTPAuthenticationRequest(method: method, url: url, headers: headers)
                do {
                    sentHeaders = try await session.prepare(request).headers
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as HTTPConnectionError {
                    throw error
                } catch {
                    throw HTTPConnectionError.authenticationFailed(error)
                }
            }
            previousSite = CookieJar.registrableDomain(
                host: url.host?.lowercased() ?? "",
                list: BundledPublicSuffixList()
            )

            let result = try await performSingleExchange(
                method: method,
                components: components,
                headers: sentHeaders,
                body: body,
                collect: collect,
                onProgress: onProgress,
                deadline: deadline
            )

            switch result {
            case .collected(let response):
                let response = Response(head: stripInflatedEncoding(response.head), body: response.body)
                await configuration.cookieJar.store(response: response.head.headerFields, from: url)
                if try await renewCredentialIfNeeded(
                    session: session,
                    response: response,
                    method: method,
                    url: url,
                    headers: sentHeaders,
                    body: body,
                    alreadyRetried: &authenticationRetried
                ) {
                    continue
                }
                if try await applyChallengeAuthenticationIfNeeded(
                    session: session,
                    response: response,
                    method: &method,
                    url: url,
                    headers: &headers,
                    body: body,
                    challengeRetries: &challengeRetries,
                    digestNonceCount: &digestNonceCount
                ) {
                    continue
                }
                if configuration.redirects.follows, let next = try redirectTarget(
                    response: response,
                    current: url,
                    method: &method,
                    body: &body,
                    headers: &headers,
                    redirectCount: &redirectCount
                ) {
                    url = next
                    continue
                }
                return .collected(response)
            case .streaming(var streamed):
                streamed.head = stripInflatedEncoding(streamed.head)
                await configuration.cookieJar.store(response: streamed.head.headerFields, from: url)
                let status = streamed.head.status.code
                let hasAuthenticationHandler = status == 401 && session != nil
                if hasAuthenticationHandler || shouldFollow(status: status) {
                    let collected = try await collectStream(streamed)
                    if try await renewCredentialIfNeeded(
                        session: session,
                        response: collected,
                        method: method,
                        url: url,
                        headers: sentHeaders,
                        body: body,
                        alreadyRetried: &authenticationRetried
                    ) {
                        continue
                    }
                    if try await applyChallengeAuthenticationIfNeeded(
                        session: session,
                        response: collected,
                        method: &method,
                        url: url,
                        headers: &headers,
                        body: body,
                        challengeRetries: &challengeRetries,
                        digestNonceCount: &digestNonceCount
                    ) {
                        continue
                    }
                    if shouldFollow(status: status), let next = try redirectTarget(
                        response: collected,
                        current: url,
                        method: &method,
                        body: &body,
                        headers: &headers,
                        redirectCount: &redirectCount
                    ) {
                        url = next
                        continue
                    }
                    return .collected(collected)
                }
                return .streaming(streamed)
            }
        }
    }

    private func stripInflatedEncoding(_ head: HTTPResponse) -> HTTPResponse {
        guard configuration.decompression.isEnabled, let encoding = head.headerFields[.contentEncoding] else {
            return head
        }
        let remaining = encoding
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.lowercased() != "gzip" && $0.lowercased() != "deflate" }
        var head = head
        if remaining.isEmpty {
            head.headerFields[.contentEncoding] = nil
        } else {
            head.headerFields[.contentEncoding] = remaining.joined(separator: ", ")
        }
        return head
    }

    private func shouldFollow(status: Int) -> Bool {
        configuration.redirects.follows && isRedirect(status)
    }

    private func preparedHeaders(
        _ headers: HTTPFields,
        url: URL,
        method: HTTPRequest.Method,
        previousSite: String?
    ) async -> HTTPFields {
        var headers = headers
        if configuration.decompression.isEnabled, headers[.acceptEncoding] == nil {
            headers[.acceptEncoding] = "deflate, gzip"
        }
        let host = url.host?.lowercased() ?? ""
        let site = CookieJar.registrableDomain(host: host, list: BundledPublicSuffixList())
        let crossSite = previousSite.map { $0 != site } ?? false
        if headers[.cookie] == nil {
            if let cookie = await configuration.cookieJar.cookieHeader(
                for: url,
                method: method,
                crossSite: crossSite
            ) {
                headers[.cookie] = cookie
            }
        }
        return headers
    }

    /// The authentication session allowed to act on this URL.
    private func authenticationSession(
        for url: URL,
        startingAt origin: AuthenticationOrigin
    ) async -> (any HTTPAuthenticationSession)? {
        guard let authenticationSession else {
            return nil
        }
        let allowed = AuthenticationOrigin(url) == origin
            ? await authenticationSession.applies(to: url)
            : await authenticationSession.allowsRedirect(to: url)
        return allowed ? authenticationSession : nil
    }

    /// Returns whether to send the request again. The next attempt applies the renewed credential.
    private func renewCredentialIfNeeded(
        session: (any HTTPAuthenticationSession)?,
        response: Response,
        method: HTTPRequest.Method,
        url: URL,
        headers: HTTPFields,
        body: HTTPBody?,
        alreadyRetried: inout Bool
    ) async throws -> Bool {
        guard !alreadyRetried, response.head.status.code == 401, let session else {
            return false
        }
        let request = HTTPAuthenticationRequest(method: method, url: url, headers: headers)
        let retry: HTTPAuthenticationRequest?
        do {
            retry = try await session.retry(request, after: HTTPAuthenticationResponse(response))
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as HTTPConnectionError {
            throw error
        } catch {
            throw HTTPConnectionError.authenticationFailed(error)
        }
        guard retry != nil else {
            return false
        }
        if body.map(\.isReplayable) == false {
            throw HTTPConnectionError.unreplayableBody
        }
        alreadyRetried = true
        return true
    }

    private func applyChallengeAuthenticationIfNeeded(
        session: (any HTTPAuthenticationSession)?,
        response: Response,
        method: inout HTTPRequest.Method,
        url: URL,
        headers: inout HTTPFields,
        body: HTTPBody?,
        challengeRetries: inout Int,
        digestNonceCount: inout Int
    ) async throws -> Bool {
        let status = response.head.status.code
        guard status == 401 else {
            return false
        }
        guard let session else {
            return false
        }
        let challenges = response.challenges
        guard !challenges.isEmpty else {
            return false
        }
        let digestStale = challenges.contains {
            $0.scheme.lowercased() == "digest" && $0.parameters["stale"]?.lowercased() == "true"
        }
        if challengeRetries >= 2 || (challengeRetries >= 1 && !digestStale) {
            return false
        }
        guard let credentials = await session.credentials(for: challenges, url: url) else {
            return false
        }
        guard let challenge = preferredChallenge(challenges, credentials: credentials) else {
            return false
        }
        if body.map(\.isReplayable) == false {
            throw HTTPConnectionError.unreplayableBody
        }
        let replayedBody: Data?
        if challenge.scheme.lowercased() == "digest", challenge.parameters["qop"]?.contains("auth-int") == true {
            replayedBody = try await body?.collect(upTo: configuration.maximumBufferedBodySize)
        } else {
            replayedBody = nil
        }
        guard let header = ChallengeAuthorization.header(
            challenge: challenge,
            credentials: credentials,
            method: method,
            uri: url.path.isEmpty ? "/" : url.path + (url.query.map { "?\($0)" } ?? ""),
            body: replayedBody,
            nonceCount: digestNonceCount
        ) else {
            return false
        }
        headers[header.name] = header.value
        challengeRetries += 1
        digestNonceCount += 1
        return true
    }

    private func preferredChallenge(
        _ challenges: [HTTPChallenge],
        credentials: HTTPCredentials
    ) -> HTTPChallenge? {
        if credentials.bearerToken != nil {
            return challenges.first { $0.scheme.lowercased() == "bearer" }
        }
        let digests = challenges.filter { $0.scheme.lowercased() == "digest" }
        if let sha = digests.first(where: {
            ($0.parameters["algorithm"] ?? "").uppercased().hasPrefix("SHA-256")
        }) {
            return sha
        }
        if let digest = digests.first {
            return digest
        }
        return challenges.first { $0.scheme.lowercased() == "basic" }
    }

    private func redirectTarget(
        response: Response,
        current: URL,
        method: inout HTTPRequest.Method,
        body: inout HTTPBody?,
        headers: inout HTTPFields,
        redirectCount: inout Int
    ) throws -> URL? {
        let status = response.head.status.code
        guard isRedirect(status) else {
            return nil
        }
        redirectCount += 1
        if redirectCount > configuration.redirects.maximum {
            throw HTTPConnectionError.tooManyRedirects
        }
        guard let location = response.head.headerFields[.location],
              let next = URL(string: location, relativeTo: current)?.absoluteURL
        else {
            throw HTTPConnectionError.invalidRequest
        }
        switch status {
        case 301, 302, 303:
            method = method == .head ? .head : .get
            body = nil
            headers[.contentLength] = nil
            headers[.contentType] = nil
            headers[.contentEncoding] = nil
            headers[.transferEncoding] = nil
        default:
            if body.map(\.isReplayable) == false {
                throw HTTPConnectionError.unreplayableBody
            }
        }
        if AuthenticationOrigin(next) != AuthenticationOrigin(current) {
            headers[.authorization] = nil
            headers[.proxyAuthorization] = nil
        }
        headers[.cookie] = nil
        var withoutHost = HTTPFields()
        for field in headers where field.name.canonicalName != "host" {
            withoutHost.append(field)
        }
        headers = withoutHost
        return next
    }

    private func isRedirect(_ status: Int) -> Bool {
        status == 301 || status == 302 || status == 303 || status == 307 || status == 308
    }

    private func collectStream(_ streamed: StreamingResponse) async throws -> Response {
        let body = try await streamed.body.collect(upTo: configuration.maximumBufferedBodySize)
        var head = streamed.head
        let trailers = await streamed.trailers()
        head.headerFields.append(contentsOf: trailers)
        return Response(head: head, body: body.isEmpty ? nil : body)
    }

    private func performSingleExchange(
        method: HTTPRequest.Method,
        components: RequestComponents,
        headers: HTTPFields,
        body: HTTPBody?,
        collect: Bool,
        onProgress: (@Sendable (HTTPProgress) -> Void)?,
        deadline: CancelFlag?
    ) async throws -> RequestResult {
        let cancelTarget = CancelTarget()
        var context = ExchangeContext(
            method: method,
            components: components,
            headers: headers,
            body: body,
            requestVersion: HTTPVersion(major: version.major >= 2 ? 1 : version.major, minor: version.major >= 2 ? 1 : version.minor),
            expectContinueTimeout: configuration.timeouts.expectContinue,
            onProgress: onProgress,
            usesHTTP1Chunked: false
        )
        return try await withTaskCancellationHandler {
            let connection = try await self.connection(for: components, cancelTarget: cancelTarget)
            if connection.created {
                cancelTarget.set(connection.channel, closesParent: true)
            }
            context.usesHTTP1Chunked = connection.version.major == 1 && connection.version.minor >= 1
            guard connection.version == .http2 || connection.version == .http3 else {
                let request = try await Self.openHTTP1Request(
                    on: connection.channel,
                    cancelTarget: cancelTarget
                )
                return try await self.runHTTP1Exchange(
                    request: request,
                    context: context,
                    requestVersion: connection.version,
                    collect: collect,
                    cancelTarget: cancelTarget
                )
            }

            // Pooled connections count their streams so a deadline drains only this connection
            // and only after its other streams finish. A dead connection goes inactive and is
            // forgotten on its own; a stream reset by the peer leaves the connection healthy.
            // The deadline is the one failure the pool cannot observe from the channel.
            let pooled = ObjectIdentifier(connection.channel)
            streamOpened(on: pooled)
            let result: RequestResult
            do {
                result = try await runMultiplexedExchange(
                    on: connection.channel,
                    version: connection.version,
                    context: context,
                    collect: collect,
                    cancelTarget: cancelTarget
                )
            } catch {
                streamClosed(on: pooled)
                if deadline?.isCancelled == true {
                    drain(pooled)
                }
                throw error
            }
            switch result {
            case .collected:
                streamClosed(on: pooled)
            case .streaming(let streamed):
                guard let lifetime = streamed.lifetime else {
                    streamClosed(on: pooled)
                    break
                }
                // Waits for the pump itself. Holding `lifetime` would keep a dropped response open.
                let pump = lifetime.task
                Task {
                    await pump.value
                    self.streamClosed(on: pooled)
                }
            }
            return result
        } onCancel: {
            cancelTarget.close()
        }
    }

    private func runMultiplexedExchange(
        on channel: Channel,
        version: HTTPVersion,
        context: ExchangeContext,
        collect: Bool,
        cancelTarget: CancelTarget
    ) async throws -> RequestResult {
        if version == .http2 {
            let request = try await Self.openHTTP2Request(
                on: channel,
                enableTLS: context.components.enableTLS,
                cancelTarget: cancelTarget,
                decompressionLimit: decompressionLimit
            )
            return try await runHTTP1Exchange(
                request: request,
                context: context,
                requestVersion: .http1_1,
                collect: collect,
                cancelTarget: cancelTarget
            )
        }
        guard #available(anyAppleOS 27, *) else {
            throw HTTPConnectionError.unimplemented
        }
        let request = try await Self.openHTTP3Request(
            on: channel,
            cancelTarget: cancelTarget
        )
        return try await runHTTP3Exchange(
            request: request,
            context: context,
            collect: collect,
            cancelTarget: cancelTarget
        )
    }

    private var decompressionLimit: NIOHTTPDecompression.DecompressionLimit? {
        configuration.decompression.isEnabled
            ? .ratio(configuration.decompression.ratioLimit)
            : nil
    }

    static func writeOpeningHTTP1(
        _ context: ExchangeContext,
        outbound: NIOAsyncChannelOutboundWriter<HTTPClientRequestPart>,
        mailbox: InboundMailbox<HTTPClientResponsePart>
    ) async throws -> HTTPResponseHead? {
        let expectsContinue = context.headers[HTTPField.Name("expect")!]?.lowercased() == "100-continue"
        if expectsContinue {
            let headers = http1Headers(
                components: context.components,
                headers: context.headers,
                length: context.body?.length,
                chunkUnknown: context.usesHTTP1Chunked
            )
            let head = HTTPRequestHead(
                version: context.requestVersion,
                method: HTTPMethod(rawValue: context.method.rawValue),
                uri: context.components.path,
                headers: headers
            )
            try await outbound.write(.head(head))
            let timeout = UInt64(max(context.expectContinueTimeout.httpConnectionNanoseconds, 1))
            if let part = try await mailbox.next(timeoutNanoseconds: timeout) {
                if case .head(let received) = part, !isInformational(received.status.code) {
                    return received
                }
            } else if await mailbox.isFinished {
                // Closed, not timed out. Nobody is left to read the body.
                try Task.checkCancellation()
                throw HTTPConnectionError.invalidRequest
            }
            try await writeHTTP1Body(context.body, outbound: outbound, progress: context.onProgress)
            try await outbound.write(.end(nil))
            return nil
        }
        try await writeHTTP1Request(context, outbound: outbound)
        return nil
    }

    private func runHTTP1Exchange(
        request: NIOAsyncChannel<HTTPClientResponsePart, HTTPClientRequestPart>,
        context: ExchangeContext,
        requestVersion: HTTPVersion,
        collect: Bool,
        cancelTarget: CancelTarget
    ) async throws -> RequestResult {
        var context = context
        context.requestVersion = requestVersion
        if collect {
            do {
                return try await request.executeThenClose { inbound, outbound in
                    let mailbox = InboundMailbox<HTTPClientResponsePart>()
                    let reader = Task {
                        do {
                            for try await part in inbound {
                                await mailbox.yield(part)
                            }
                            await mailbox.finish()
                        } catch {
                            await mailbox.fail(Self.mapDecompression(error))
                        }
                    }
                    defer { reader.cancel() }
                    let peeked = try await Self.writeOpeningHTTP1(
                        context,
                        outbound: outbound,
                        mailbox: mailbox
                    )
                    let response = try await Self.collectHTTP1(
                        inboundNext: { try await mailbox.next() },
                        firstHead: peeked,
                        progress: context.onProgress,
                        expected: peeked.map { Int64($0.headers["content-length"].first.flatMap(Int64.init) ?? 0) },
                        maximumBodySize: max(configuration.maximumBufferedBodySize, 0)
                    )
                    return RequestResult.collected(response)
                }
            } catch {
                throw Self.mapDecompression(error)
            }
        }

        let mailbox = InboundMailbox<HTTPClientResponsePart>()
        let trailerBox = TrailerBox()
        let box = HTTP1RequestBox(request)
        let capturedContext = context
        let task = Task.detached {
            await pumpHTTP1(box: box, context: capturedContext, mailbox: mailbox)
        }
        let lifetime = StreamLifetime(task: task)
        let head = try await Self.readFinalHTTP1Head(mailbox: mailbox)
        let expected = Self.expectedDownload(head)
        let progress = context.onProgress
        let completed = ProgressCounter()
        let httpBody = HTTPBody.oneShot(lifetime: lifetime) {
            do {
                while let part = try await mailbox.next() {
                    switch part {
                    case .head:
                        continue
                    case .body(let buffer):
                        let data = Data(buffer.readableBytesView)
                        completed.value += Int64(data.count)
                        progress?(HTTPProgress(direction: .download, completed: completed.value, expected: expected))
                        return data
                    case .end(let trailers):
                        var fields = HTTPFields()
                        if let trailers {
                            for trailer in trailers {
                                if let name = HTTPField.Name(trailer.name) {
                                    fields.append(HTTPField(name: name, value: trailer.value))
                                }
                            }
                        }
                        await trailerBox.set(fields)
                        return nil
                    }
                }
                await trailerBox.set(HTTPFields())
                return nil
            } catch {
                throw Self.mapDecompression(error)
            }
        }
        _ = cancelTarget
        return .streaming(
            StreamingResponse(head: head, body: httpBody, trailerBox: trailerBox, lifetime: lifetime)
        )
    }

    static func mapDecompression(_ error: Error) -> Error {
        if let decompression = error as? NIOHTTPDecompression.DecompressionError {
            switch decompression {
            case .limit:
                return HTTPConnectionError.decompressionLimit
            default:
                return error
            }
        }
        return error
    }

    private static func readFinalHTTP1Head(
        mailbox: InboundMailbox<HTTPClientResponsePart>
    ) async throws -> HTTPResponse {
        while let part = try await mailbox.next() {
            if case .head(let received) = part, !isInformational(received.status.code) {
                return try httpResponse(head: received)
            }
        }
        throw HTTPConnectionError.invalidRequest
    }

    @available(anyAppleOS 27, *)
    private func runHTTP3Exchange(
        request: NIOAsyncChannel<HTTPResponsePart, HTTPRequestPart>,
        context: ExchangeContext,
        collect: Bool,
        cancelTarget: CancelTarget
    ) async throws -> RequestResult {
        if collect {
            do {
                return try await request.executeThenClose { inbound, outbound in
                    try await Self.writeHTTP3Request(context, on: request.channel, outbound: outbound)
                    let response = try await Self.collectHTTP3(
                        inbound: inbound,
                        progress: context.onProgress,
                        maximumBodySize: max(configuration.maximumBufferedBodySize, 0)
                    )
                    return RequestResult.collected(try self.inflateIfNeeded(response))
                }
            } catch {
                throw Self.mapDecompression(error)
            }
        }
        let mailbox = InboundMailbox<HTTPResponsePart>()
        let trailerBox = TrailerBox()
        let box = HTTP3RequestBox(request)
        let capturedContext = context
        let bodyAlreadyOnWire = context.body == nil
        if bodyAlreadyOnWire {
            do {
                try await Self.writeEmptyHTTP3Request(on: request.channel, context: context)
            } catch {
                request.channel.close(promise: nil)
                throw error
            }
        }
        let task = Task.detached {
            await pumpHTTP3(
                box: box,
                context: capturedContext,
                mailbox: mailbox,
                writesRequest: !bodyAlreadyOnWire
            )
        }
        let lifetime = StreamLifetime(task: task)
        var head: HTTPResponse?
        while let part = try await mailbox.next() {
            if case .head(let received) = part, !Self.isInformational(UInt(received.status.code)) {
                head = received
                break
            }
        }
        guard var head else {
            throw HTTPConnectionError.invalidRequest
        }
        let encoding = head.headerFields[.contentEncoding]?.lowercased()
        let inflate = configuration.decompression.isEnabled && (encoding == "gzip" || encoding == "deflate")
        if inflate {
            head.headerFields[.contentEncoding] = nil
            head.headerFields[.contentLength] = nil
        }
        let expected = inflate ? nil : Self.expectedDownload(head)
        let progress = context.onProgress
        let completed = ProgressCounter()
        let inflater: ZlibInflater? = inflate
            ? try ZlibInflater(
                format: encoding == "gzip" ? .gzip : .deflate,
                ratioLimit: configuration.decompression.ratioLimit
            )
            : nil
        let httpBody = HTTPBody.oneShot(lifetime: lifetime) {
            do {
                while let part = try await mailbox.next() {
                    switch part {
                    case .head:
                        continue
                    case .body(let buffer):
                        let data = Data(buffer.readableBytesView)
                        if let inflater {
                            let inflated = try inflater.push(data)
                            if inflated.isEmpty {
                                continue
                            }
                            completed.value += Int64(inflated.count)
                            progress?(HTTPProgress(direction: .download, completed: completed.value, expected: expected))
                            return inflated
                        }
                        completed.value += Int64(data.count)
                        progress?(HTTPProgress(direction: .download, completed: completed.value, expected: expected))
                        return data
                    case .end(let trailers):
                        await trailerBox.set(trailers ?? HTTPFields())
                        try inflater?.finish()
                        return nil
                    }
                }
                await trailerBox.set(HTTPFields())
                return nil
            } catch {
                throw Self.mapDecompression(error)
            }
        }
        _ = cancelTarget
        return .streaming(
            StreamingResponse(head: head, body: httpBody, trailerBox: trailerBox, lifetime: lifetime)
        )
    }

    private func inflateIfNeeded(_ response: Response) throws -> Response {
        guard configuration.decompression.isEnabled else {
            return response
        }
        let encoding = response.head.headerFields[.contentEncoding]?.lowercased()
        guard encoding == "gzip" || encoding == "deflate" else {
            return response
        }
        let inflater = try ZlibInflater(
            format: encoding == "gzip" ? .gzip : .deflate,
            ratioLimit: configuration.decompression.ratioLimit,
            maximumSize: max(configuration.maximumBufferedBodySize, 0)
        )
        let data = try inflater.push(response.body ?? Data())
        try inflater.finish()
        var head = response.head
        head.headerFields[.contentEncoding] = nil
        head.headerFields[.contentLength] = String(data.count)
        return Response(head: head, body: data.isEmpty ? nil : data)
    }

    public func resumeDownload(from url: URL, to fileURL: URL) async throws -> HCKResponse {
        let sidecar = URL(fileURLWithPath: fileURL.path + ".http-range")
        let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let existing = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        var headers = HTTPFields()
        if existing > 0 {
            headers[.range] = "bytes=\(existing)-"
            if let validator = try? String(contentsOf: sidecar, encoding: .utf8) {
                let trimmed = validator.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("etag:") {
                    headers[.ifRange] = String(trimmed.dropFirst(5))
                } else if trimmed.hasPrefix("last-modified:") {
                    headers[.ifRange] = String(trimmed.dropFirst(14))
                }
            }
        }
        let response = try await request(method: .get, url: url, headers: headers, body: nil)
        // An error page is not the resource. 416 is also the answer for a complete file.
        guard (200..<300).contains(response.head.status.code) else {
            return response
        }
        let data = response.body ?? Data()
        let replace: Bool
        if response.head.status.code == 206 {
            let range = response.head.headerFields[.contentRange] ?? ""
            replace = !range.contains("bytes \(existing)-")
        } else {
            replace = true
        }
        if replace {
            try data.write(to: fileURL, options: .atomic)
        } else {
            if let handle = FileHandle(forWritingAtPath: fileURL.path) {
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: fileURL)
            }
        }
        var validator = ""
        if let etag = response.head.headerFields[.eTag] {
            validator = "etag:\(etag)"
        } else if let modified = response.head.headerFields[.lastModified] {
            validator = "last-modified:\(modified)"
        }
        if !validator.isEmpty {
            try validator.write(to: sidecar, atomically: true, encoding: .utf8)
        }
        return response
    }
}

func pumpHTTP1(
    box: HTTP1RequestBox,
    context: ExchangeContext,
    mailbox: InboundMailbox<HTTPClientResponsePart>
) async {
    await withTaskCancellationHandler {
        do {
            try await box.request.executeThenClose { inbound, outbound in
                let reader = Task {
                    do {
                        for try await part in inbound {
                            await mailbox.yield(part)
                        }
                        await mailbox.finish()
                    } catch {
                        await mailbox.fail(HTTPConnection.mapDecompression(error))
                    }
                }
                defer { reader.cancel() }
                _ = try await HTTPConnection.writeOpeningHTTP1(context, outbound: outbound, mailbox: mailbox)
                await reader.value
            }
        } catch {
            await mailbox.fail(HTTPConnection.mapDecompression(error))
        }
    } onCancel: {
        // Closing the request channel ends the inbound stream, which is the only way the reader
        // task above can finish while the server is still sending.
        box.request.channel.close(promise: nil)
        Task { await mailbox.fail(CancellationError()) }
    }
}

@available(anyAppleOS 27, *)
func pumpHTTP3(
    box: HTTP3RequestBox,
    context: ExchangeContext,
    mailbox: InboundMailbox<HTTPResponsePart>,
    writesRequest: Bool = true
) async {
    await withTaskCancellationHandler {
        do {
            try await box.request.executeThenClose { inbound, outbound in
                if writesRequest {
                    try await HTTPConnection.writeHTTP3Request(context, on: box.request.channel, outbound: outbound)
                }
                do {
                    for try await part in inbound {
                        await mailbox.yield(part)
                    }
                    await mailbox.finish()
                } catch {
                    await mailbox.fail(HTTPConnection.mapDecompression(error))
                }
            }
        } catch {
            await mailbox.fail(HTTPConnection.mapDecompression(error))
        }
    } onCancel: {
        box.request.channel.close(promise: nil)
        Task { await mailbox.fail(CancellationError()) }
    }
}

enum RequestResult: Sendable {
    case collected(Response)
    case streaming(StreamingResponse)
}
