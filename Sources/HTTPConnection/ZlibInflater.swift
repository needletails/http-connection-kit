//
//  ZlibInflater.swift
//  HTTPConnectionKit
//

import Foundation
#if os(Linux)
import CHTTPConnectionZlib
#else
import zlib
#endif

/// Inflates gzip or zlib deflate one chunk at a time.
///
/// The limits are checked after every output block. A small body that inflates to gigabytes fails
/// at the limit instead of after all of it is in memory.
final class ZlibInflater: @unchecked Sendable {
    enum Format: Sendable {
        case gzip
        case deflate
    }

    private static let blockSize = 64 * 1024

    /// zlib keeps the address of its stream, so the stream cannot be a stored property.
    private let stream: UnsafeMutablePointer<z_stream>
    private let ratioLimit: Int
    private let maximumSize: Int
    private var compressedCount = 0
    private(set) var inflatedCount = 0
    private var reachedEnd = false

    init(format: Format, ratioLimit: Int, maximumSize: Int = .max) throws {
        stream = .allocate(capacity: 1)
        stream.initialize(to: z_stream())
        self.ratioLimit = max(ratioLimit, 1)
        self.maximumSize = maximumSize
        let windowBits = format == .gzip ? MAX_WBITS + 16 : MAX_WBITS
        guard inflateInit2_(stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw HTTPConnectionError.invalidRequest
        }
    }

    deinit {
        inflateEnd(stream)
        stream.deinitialize(count: 1)
        stream.deallocate()
    }

    func push(_ data: Data) throws -> Data {
        guard !data.isEmpty, !reachedEnd else { return Data() }
        compressedCount += data.count
        var output = Data()
        var block = [UInt8](repeating: 0, count: Self.blockSize)
        try data.withUnsafeBytes { input in
            stream.pointee.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            stream.pointee.avail_in = UInt32(clamping: input.count)
            defer {
                stream.pointee.next_in = nil
                stream.pointee.avail_in = 0
            }
            var written = 0
            repeat {
                let status = block.withUnsafeMutableBufferPointer { space in
                    stream.pointee.next_out = space.baseAddress
                    stream.pointee.avail_out = UInt32(space.count)
                    return inflate(stream, Z_NO_FLUSH)
                }
                // Z_BUF_ERROR means there was nothing left to do in this chunk.
                guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else {
                    throw HTTPConnectionError.invalidRequest
                }
                written = block.count - Int(stream.pointee.avail_out)
                inflatedCount += written
                guard inflatedCount <= compressedCount * ratioLimit else {
                    throw HTTPConnectionError.decompressionLimit
                }
                guard inflatedCount <= maximumSize else {
                    throw HTTPConnectionError.responseTooLarge
                }
                output.append(contentsOf: block[..<written])
                reachedEnd = status == Z_STREAM_END
            } while !reachedEnd && written == block.count
        }
        return output
    }

    /// Fails when the body stopped before its compressed data did.
    func finish() throws {
        guard reachedEnd || compressedCount == 0 else {
            throw HTTPConnectionError.invalidRequest
        }
    }
}
