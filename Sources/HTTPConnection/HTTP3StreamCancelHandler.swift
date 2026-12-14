//
//  HTTP3StreamCancelHandler.swift
//  HTTPConnectionKit
//

import NIOCore
import NIOQUICHelpers

/// Cancels an HTTP/3 request stream that is closed before the exchange is complete.
///
/// Closing a QUIC stream channel ends both directions as if they were complete. The server then takes
/// a partial upload for the whole one, and `NIOHTTP3` takes a partial response for a malformed one and
/// closes the connection, with every other stream on it. This aborts the open directions instead,
/// as RFC 9114 section 4.1.1 asks. It must be the first handler of the stream.
final class HTTP3StreamCancelHandler: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer

    /// H3_REQUEST_CANCELLED
    private static let code = QUICApplicationErrorCode(0x010c)!

    private var inputClosed = false
    private var outputClosed = false
    private var closed = false

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event as? ChannelEvent == .inputClosed {
            // QUIC also reports the end of the input when this side stops it.
            guard !closed else { return }
            inputClosed = true
        }
        context.fireUserInboundEventTriggered(event)
    }

    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
        if mode == .output {
            outputClosed = true
        } else if mode == .all, !closed {
            closed = true
            if !outputClosed {
                context.triggerUserOutboundEvent(QUICResetStreamEvent(code: Self.code), promise: nil)
            }
            if !inputClosed {
                context.triggerUserOutboundEvent(QUICStopSendingEvent(code: Self.code), promise: nil)
            }
        }
        context.close(mode: mode, promise: promise)
    }
}
