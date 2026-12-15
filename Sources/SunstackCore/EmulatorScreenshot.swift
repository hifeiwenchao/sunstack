import CEmulatorPreview
import Foundation

/// The emulator reports sensor orientation. The Android input viewport reports the orientation apps use.
enum EmulatorScreenshot {
    static func capture(port: Int, token: String, viewport: Viewport) async throws -> PreviewFrame {
        try Task.checkCancellation()
        var data = Data(count: viewport.width * viewport.height * 4 + 65_536)
        let length = data.withUnsafeMutableBytes { bytes in
            sunstack_capture(Int32(port), token, bytes.baseAddress, bytes.count)
        }
        guard length > 0 else { throw invalid }
        data.count = length
        return try decode(data, matching: viewport)
    }

    struct Viewport: Equatable {
        let width: Int
        let height: Int

        init?(output: String) {
            let lines = output.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix("Viewport INTERNAL: displayId=0,") }
            guard let line = lines.first, lines.allSatisfy({ $0 == line }),
                  line.contains("orientation=0,"), line.hasSuffix("isActive=[1]"),
                  let logical = Self.frame("logicalFrame=[", in: line),
                  Self.frame("physicalFrame=[", in: line) == logical,
                  logical.count == 4, logical[0] == 0, logical[1] == 0,
                  Self.frame("deviceSize=[", in: line) == Array(logical.suffix(2)),
                  (1...8192).contains(logical[2]), (1...8192).contains(logical[3]) else { return nil }
            width = logical[2]
            height = logical[3]
        }

        private static func frame(_ field: String, in line: String) -> [Int]? {
            guard let start = line.range(of: field), let end = line[start.upperBound...].firstIndex(of: "]") else { return nil }
            let pieces = line[start.upperBound..<end].split(separator: ",", omittingEmptySubsequences: false)
            let values = pieces.compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            return values.count == pieces.count ? values : nil
        }
    }

    private static let invalid = SunstackError("模拟器直连画面不匹配安卓显示状态。")
    static func decode(_ data: Data, matching viewport: Viewport) throws -> PreviewFrame {
        guard data.count >= 5, data[0] == 0,
              data.withUnsafeBytes({ UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self)) }) == data.count - 5 else {
            throw invalid
        }
        var message = Fields(data, range: 5..<data.count)
        var format: Range<Int>?
        var pixels: Range<Int>?
        while let field = try message.next() {
            switch (field.number, field.value) {
            case (1, .bytes(let range)): format = range
            case (4, .bytes(let range)): pixels = range
            default: break
            }
        }
        guard let format, let pixels, pixels.count == viewport.width * viewport.height * 4 else { throw invalid }
        var imageFormat = Fields(data, range: format)
        var rgba = false
        var width: UInt64?
        var height: UInt64?
        while let field = try imageFormat.next() {
            switch (field.number, field.value) {
            case (1, .integer(let value)): rgba = value == 1
            case (2, .bytes(let range)):
                var rotation = Fields(data, range: range)
                while let angle = try rotation.next() {
                    if angle.number == 1 {
                        guard case .integer(0) = angle.value else { throw invalid }
                    }
                }
            case (3, .integer(let value)): width = value
            case (4, .integer(let value)): height = value
            default: break
            }
        }
        guard rgba, width == UInt64(viewport.width), height == UInt64(viewport.height),
              let frame = ScreenCaptureMethod.rgbaFrame(data, pixels: pixels, width: viewport.width,
                                                        height: viewport.height, colorSpaceID: 1) else { throw invalid }
        return frame
    }

    private struct Fields {
        enum Value {
            case integer(UInt64), bytes(Range<Int>), fixed
        }
        let data: Data
        let end: Int
        private var cursor: Int

        init(_ data: Data, range: Range<Int>) {
            self.data = data
            cursor = range.lowerBound
            end = range.upperBound
        }

        mutating func next() throws -> (number: UInt64, value: Value)? {
            guard cursor < end else { return nil }
            let key = try varint()
            guard key >> 3 != 0 else { throw invalid }
            let value: Value
            switch key & 7 {
            case 0: value = .integer(try varint())
            case 1: _ = try take(8); value = .fixed
            case 2: value = .bytes(try take(varint()))
            case 5: _ = try take(4); value = .fixed
            default: throw invalid
            }
            return (key >> 3, value)
        }

        private mutating func take(_ count: UInt64) throws -> Range<Int> {
            guard count <= UInt64(end - cursor) else { throw invalid }
            let start = cursor
            cursor += Int(count)
            return start..<cursor
        }

        private mutating func varint() throws -> UInt64 {
            var result: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard cursor < end else { throw invalid }
                let byte = data[cursor]
                cursor += 1
                guard shift < 63 || byte <= 1 else { throw invalid }
                result |= UInt64(byte & 127) << shift
                if byte < 128 { return result }
            }
            throw invalid
        }
    }
}
