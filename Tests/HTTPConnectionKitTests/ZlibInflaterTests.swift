//
//  ZlibInflaterTests.swift
//  HTTPConnectionKit
//

import Foundation
import Testing
@testable import HTTPConnection

@Suite("zlib inflater")
struct ZlibInflaterTests {
    /// 258 MB of zeros. Output stops within one block of the limit instead of reaching that size.
    private static let bomb = FixtureCompressed.deflatedZeros(count: 258 * 1_000_000 + 1)

    @Test func stopsInflatingAtTheSizeLimit() throws {
        let inflater = try ZlibInflater(format: .deflate, ratioLimit: 1_000, maximumSize: 100_000)
        #expect(throws: HTTPConnectionError.responseTooLarge) { try inflater.push(Self.bomb) }
        #expect(inflater.inflatedCount <= 100_000 + 64 * 1024)
    }

    @Test func stopsInflatingAtTheRatioLimit() throws {
        let inflater = try ZlibInflater(format: .deflate, ratioLimit: 2)
        #expect(throws: HTTPConnectionError.decompressionLimit) { try inflater.push(Self.bomb) }
        #expect(inflater.inflatedCount <= Self.bomb.count * 2 + 64 * 1024)
    }

    @Test(arguments: [1, 7, 4_096])
    func chunkBoundariesDoNotChangeTheResult(_ size: Int) throws {
        let count = 258 * 2_000 + 1
        let compressed = FixtureCompressed.deflatedZeros(count: count)
        let inflater = try ZlibInflater(format: .deflate, ratioLimit: 1_000)
        var output = Data()
        for start in stride(from: 0, to: compressed.count, by: size) {
            output.append(try inflater.push(compressed[start..<min(start + size, compressed.count)]))
        }
        try inflater.finish()
        #expect(output == Data(count: count))
    }

    @Test func aBodyOfExactlyTheMaximumSizeIsAccepted() throws {
        let count = 258 * 2_000 + 1
        let inflater = try ZlibInflater(format: .deflate, ratioLimit: 1_000, maximumSize: count)
        #expect(try inflater.push(FixtureCompressed.deflatedZeros(count: count)).count == count)
        try inflater.finish()
    }

    @Test func damagedAndTruncatedDataFail() throws {
        let damaged = try ZlibInflater(format: .gzip, ratioLimit: 100)
        #expect(throws: HTTPConnectionError.invalidRequest) { try damaged.push(Data("not gzip".utf8)) }

        let truncated = try ZlibInflater(format: .gzip, ratioLimit: 100)
        _ = try truncated.push(FixtureCompressed.gzipHello.dropLast(9))
        #expect(throws: HTTPConnectionError.invalidRequest) { try truncated.finish() }
    }

    @Test func anEmptyBodyIsAccepted() throws {
        let inflater = try ZlibInflater(format: .gzip, ratioLimit: 100)
        #expect(try inflater.push(Data()).isEmpty)
        try inflater.finish()
    }
}
