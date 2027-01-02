import Foundation

/// Reads UTF-8 JSON text (RFC 8259) into `JSONValue` in one pass over the bytes.
///
/// `JSONSerialization` builds an `NSDictionary` tree that then has to be walked and copied into
/// `JSONValue`, and every string it returns stays a bridged `NSString`, which makes each later
/// `hasPrefix`, comparison and dictionary lookup on an entity id take the slow Objective-C path.
/// Parsing straight into native Swift values removes both costs.
///
/// Differences from `JSONSerialization` on input that is not plain UTF-8 JSON:
/// - UTF-16 text is rejected. Home Assistant and Xiaomi only send UTF-8.
/// - A trailing comma is rejected. macOS 14 rejects it too; only the newer system parser reads it.
/// - A number outside `Double` range is rejected whatever its sign, so no infinity enters the app.
/// - A number with more than 17 significant digits is rounded to the nearest `Double`. The system
///   parser goes through `NSDecimalNumber` there: it can be one unit in the last place off, and
///   rejects such a number outright once its exponent passes 127.
/// - A string keeps a leading U+FEFF. The system parser drops it.
/// - Nesting stops at `maximumDepth` rather than the system parser's 512.
struct JSONValueParser {
    struct Failure: Error, Equatable {
        /// Byte offset the parser stopped at.
        var offset: Int
    }

    /// Nested arrays and objects past this depth are rejected, so a hostile payload cannot overflow
    /// the stack. Each level was measured at about 220 bytes of stack in a release build and 2.3 KB
    /// in a debug build, and the threads this runs on have 512 KB. Home Assistant and Xiaomi
    /// payloads nest about ten deep.
    static let maximumDepth = 128

    private let start: UnsafePointer<UInt8>
    private let end: UnsafePointer<UInt8>
    private var cursor: UnsafePointer<UInt8>
    /// Members of the objects being read. An object takes its own members off the top when it
    /// closes, so its dictionary is allocated once at its final size.
    private var members: [(String, JSONValue)] = []
    private var elements: [JSONValue] = []
    /// Bytes of a string that contains an escape, with the escapes already replaced.
    private var unescaped: [UInt8] = []

    static func parse(_ data: Data) throws(Failure) -> JSONValue {
        let outcome: Result<JSONValue, Failure> = data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress, !raw.isEmpty else {
                return .failure(Failure(offset: 0))
            }
            var parser = JSONValueParser(start: base, count: raw.count)
            do throws(Failure) {
                return .success(try parser.parseDocument())
            } catch {
                return .failure(error)
            }
        }
        return try outcome.get()
    }

    private init(start: UnsafePointer<UInt8>, count: Int) {
        self.start = start
        self.end = start + count
        self.cursor = start
        // Deeper than a Home Assistant state event nests, so a live event never regrows it.
        members.reserveCapacity(16)
    }

    private func failure() -> Failure {
        Failure(offset: cursor - start)
    }

    private mutating func parseDocument() throws(Failure) -> JSONValue {
        if end - cursor >= 3, cursor[0] == 0xEF, cursor[1] == 0xBB, cursor[2] == 0xBF {
            cursor += 3
        }
        skipWhitespace()
        let value = try parseValue(depth: 0)
        skipWhitespace()
        guard cursor == end else { throw failure() }
        return value
    }

    @inline(__always)
    private mutating func skipWhitespace() {
        while cursor < end {
            let byte = cursor.pointee
            guard byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 else { return }
            cursor += 1
        }
    }

    private mutating func parseValue(depth: Int) throws(Failure) -> JSONValue {
        guard cursor < end else { throw failure() }
        switch cursor.pointee {
        case 0x22:
            cursor += 1
            return .string(try parseString())
        case 0x7B:
            return try parseObject(depth: depth)
        case 0x5B:
            return try parseArray(depth: depth)
        case 0x2D, 0x30...0x39:
            return .number(try parseNumber())
        case 0x74:
            try expectLiteral(0x74, 0x72, 0x75, 0x65)
            return .bool(true)
        case 0x66:
            guard end - cursor >= 5, cursor[4] == 0x65 else { throw failure() }
            try expectLiteral(0x66, 0x61, 0x6C, 0x73)
            cursor += 1
            return .bool(false)
        case 0x6E:
            try expectLiteral(0x6E, 0x75, 0x6C, 0x6C)
            return .null
        default:
            throw failure()
        }
    }

    @inline(__always)
    private mutating func expectLiteral(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) throws(Failure) {
        guard end - cursor >= 4, cursor[0] == a, cursor[1] == b, cursor[2] == c, cursor[3] == d else {
            throw failure()
        }
        cursor += 4
    }

    private mutating func parseObject(depth: Int) throws(Failure) -> JSONValue {
        guard depth < Self.maximumDepth else { throw failure() }
        cursor += 1
        skipWhitespace()
        guard cursor < end else { throw failure() }
        if cursor.pointee == 0x7D {
            cursor += 1
            return .object([:])
        }
        let mark = members.count
        while true {
            guard cursor < end, cursor.pointee == 0x22 else { throw failure() }
            cursor += 1
            let key = try parseString()
            skipWhitespace()
            guard cursor < end, cursor.pointee == 0x3A else { throw failure() }
            cursor += 1
            skipWhitespace()
            let value = try parseValue(depth: depth + 1)
            members.append((key, value))
            skipWhitespace()
            guard cursor < end else { throw failure() }
            let byte = cursor.pointee
            cursor += 1
            if byte == 0x7D { break }
            guard byte == 0x2C else {
                cursor -= 1
                throw failure()
            }
            skipWhitespace()
        }
        // `Dictionary(minimumCapacity:)` is not inlinable, so each call looks the storage class up in
        // the runtime's generic metadata cache, which cost a quarter of a small message. This
        // initializer is specialized here, and the drain moves each member out without a copy.
        let object = withUnsafeMutablePointer(to: &members) { stack in
            // Drained from the top, so the member written first arrives last and is the one kept,
            // as `JSONSerialization` decides a repeated key.
            Dictionary(MemberDrain(stack: stack, mark: mark), uniquingKeysWith: { _, earlier in earlier })
        }
        return .object(object)
    }

    private mutating func parseArray(depth: Int) throws(Failure) -> JSONValue {
        guard depth < Self.maximumDepth else { throw failure() }
        cursor += 1
        skipWhitespace()
        guard cursor < end else { throw failure() }
        if cursor.pointee == 0x5D {
            cursor += 1
            return .array([])
        }
        let mark = elements.count
        while true {
            elements.append(try parseValue(depth: depth + 1))
            skipWhitespace()
            guard cursor < end else { throw failure() }
            let byte = cursor.pointee
            cursor += 1
            if byte == 0x5D { break }
            guard byte == 0x2C else {
                cursor -= 1
                throw failure()
            }
            skipWhitespace()
        }
        let array = Array(elements[mark...])
        elements.removeSubrange(mark...)
        return .array(array)
    }

    /// Hands an object's members to its dictionary, last one first.
    private struct MemberDrain: Sequence, IteratorProtocol {
        let stack: UnsafeMutablePointer<[(String, JSONValue)]>
        let mark: Int

        var underestimatedCount: Int { stack.pointee.count - mark }

        mutating func next() -> (String, JSONValue)? {
            stack.pointee.count > mark ? stack.pointee.removeLast() : nil
        }
    }

    // MARK: - Strings

    private static let lowBits: UInt64 = 0x0101_0101_0101_0101
    private static let highBits: UInt64 = 0x8080_8080_8080_8080

    /// Reads the string whose opening quote is just behind `cursor`.
    private mutating func parseString() throws(Failure) -> String {
        let first = cursor
        var nonASCII: UInt64 = 0
        // Eight bytes at a time until a word holds a quote, a backslash or a control character.
        while end - cursor >= 8 {
            let word = UInt64(littleEndian: UnsafeRawPointer(cursor).loadUnaligned(as: UInt64.self))
            let quote = word ^ 0x2222_2222_2222_2222
            let backslash = word ^ 0x5C5C_5C5C_5C5C_5C5C
            let stops = ((quote &- Self.lowBits) & ~quote)
                | ((backslash &- Self.lowBits) & ~backslash)
                | ((word &- 0x2020_2020_2020_2020) & ~word)
            guard stops & Self.highBits == 0 else { break }
            nonASCII |= word
            cursor += 8
        }
        while cursor < end {
            let byte = cursor.pointee
            if byte == 0x22 {
                let text = try makeString(
                    UnsafeBufferPointer(start: first, count: cursor - first),
                    validating: nonASCII & Self.highBits != 0
                )
                cursor += 1
                return text
            }
            if byte == 0x5C {
                return try parseEscapedString(from: first, nonASCII: nonASCII & Self.highBits != 0)
            }
            guard byte >= 0x20 else { throw failure() }
            nonASCII |= UInt64(byte)
            cursor += 1
        }
        throw failure()
    }

    /// `validating` is set when the input held bytes above ASCII, which may not be UTF-8.
    @inline(__always)
    private func makeString(_ bytes: UnsafeBufferPointer<UInt8>, validating: Bool) throws(Failure) -> String {
        // `String(decoding:)` replaces a malformed sequence instead of rejecting the text, and
        // `String(bytes:encoding:)` drops a leading U+FEFF, so the check is done here.
        if validating, !Self.isWellFormedUTF8(bytes) { throw failure() }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Whether `bytes` is well-formed UTF-8: no overlong form, no surrogate, nothing past U+10FFFF.
    static func isWellFormedUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = bytes.count
        var index = 0
        while index < count {
            let lead = bytes[index]
            if lead < 0x80 {
                index += 1
                continue
            }
            let length: Int
            // The second byte's range is what excludes overlong forms, surrogates and > U+10FFFF.
            var lowest: UInt8 = 0x80
            var highest: UInt8 = 0xBF
            switch lead {
            case 0xC2...0xDF: length = 2
            case 0xE0: length = 3; lowest = 0xA0
            case 0xED: length = 3; highest = 0x9F
            case 0xE1...0xEF: length = 3
            case 0xF0: length = 4; lowest = 0x90
            case 0xF4: length = 4; highest = 0x8F
            case 0xF1...0xF3: length = 4
            default: return false
            }
            guard count - index >= length else { return false }
            let second = bytes[index + 1]
            guard second >= lowest, second <= highest else { return false }
            if length >= 3, bytes[index + 2] & 0xC0 != 0x80 { return false }
            if length == 4, bytes[index + 3] & 0xC0 != 0x80 { return false }
            index += length
        }
        return true
    }

    /// Finishes a string that has a backslash at `cursor`; `first` is its first byte.
    private mutating func parseEscapedString(from first: UnsafePointer<UInt8>, nonASCII: Bool) throws(Failure) -> String {
        var nonASCII = nonASCII
        unescaped.removeAll(keepingCapacity: true)
        unescaped.append(contentsOf: UnsafeBufferPointer(start: first, count: cursor - first))
        while cursor < end {
            let byte = cursor.pointee
            cursor += 1
            if byte == 0x22 {
                let validating = nonASCII
                return try unescaped.withUnsafeBufferPointer { bytes throws(Failure) in
                    try makeString(bytes, validating: validating)
                }
            }
            guard byte == 0x5C else {
                guard byte >= 0x20 else {
                    cursor -= 1
                    throw failure()
                }
                if byte >= 0x80 { nonASCII = true }
                unescaped.append(byte)
                continue
            }
            guard cursor < end else { throw failure() }
            let escape = cursor.pointee
            cursor += 1
            switch escape {
            case 0x22, 0x5C, 0x2F: unescaped.append(escape)
            case 0x62: unescaped.append(0x08)
            case 0x66: unescaped.append(0x0C)
            case 0x6E: unescaped.append(0x0A)
            case 0x72: unescaped.append(0x0D)
            case 0x74: unescaped.append(0x09)
            case 0x75:
                let scalar = try parseEscapedScalar()
                // The bytes written here are valid UTF-8 by construction, so only raw input
                // bytes above ASCII send the result through validation.
                Self.appendUTF8(scalar, to: &unescaped)
            default:
                cursor -= 1
                throw failure()
            }
        }
        throw failure()
    }

    /// Reads the four hex digits after `\u`, and the low half when they are a high surrogate.
    private mutating func parseEscapedScalar() throws(Failure) -> UInt32 {
        let unit = try parseHexUnit()
        if unit >= 0xDC00, unit <= 0xDFFF { throw failure() }
        guard unit >= 0xD800, unit <= 0xDBFF else { return unit }
        guard end - cursor >= 2, cursor[0] == 0x5C, cursor[1] == 0x75 else { throw failure() }
        cursor += 2
        let low = try parseHexUnit()
        guard low >= 0xDC00, low <= 0xDFFF else { throw failure() }
        return 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00)
    }

    private mutating func parseHexUnit() throws(Failure) -> UInt32 {
        guard end - cursor >= 4 else { throw failure() }
        var unit: UInt32 = 0
        for offset in 0..<4 {
            let byte = cursor[offset]
            let digit: UInt8
            switch byte {
            case 0x30...0x39: digit = byte - 0x30
            case 0x41...0x46: digit = byte - 0x41 + 10
            case 0x61...0x66: digit = byte - 0x61 + 10
            default: throw failure()
            }
            unit = unit << 4 | UInt32(digit)
        }
        cursor += 4
        return unit
    }

    private static func appendUTF8(_ scalar: UInt32, to bytes: inout [UInt8]) {
        switch scalar {
        case ..<0x80:
            bytes.append(UInt8(truncatingIfNeeded: scalar))
        case ..<0x800:
            bytes.append(0xC0 | UInt8(truncatingIfNeeded: scalar >> 6))
            bytes.append(0x80 | UInt8(truncatingIfNeeded: scalar & 0x3F))
        case ..<0x10000:
            bytes.append(0xE0 | UInt8(truncatingIfNeeded: scalar >> 12))
            bytes.append(0x80 | UInt8(truncatingIfNeeded: (scalar >> 6) & 0x3F))
            bytes.append(0x80 | UInt8(truncatingIfNeeded: scalar & 0x3F))
        default:
            bytes.append(0xF0 | UInt8(truncatingIfNeeded: scalar >> 18))
            bytes.append(0x80 | UInt8(truncatingIfNeeded: (scalar >> 12) & 0x3F))
            bytes.append(0x80 | UInt8(truncatingIfNeeded: (scalar >> 6) & 0x3F))
            bytes.append(0x80 | UInt8(truncatingIfNeeded: scalar & 0x3F))
        }
    }

    // MARK: - Numbers

    /// Powers of ten a `Double` holds exactly.
    private static let exactPowersOfTen: [Double] = [
        1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
        1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
    ]

    /// Powers of ten that fit 64 bits.
    private static let wordPowersOfTen: [UInt64] = [
        1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000, 100_000_000, 1_000_000_000,
        10_000_000_000, 100_000_000_000, 1_000_000_000_000, 10_000_000_000_000,
        100_000_000_000_000, 1_000_000_000_000_000, 10_000_000_000_000_000,
        100_000_000_000_000_000, 1_000_000_000_000_000_000, 10_000_000_000_000_000_000,
    ]

    private mutating func parseNumber() throws(Failure) -> Double {
        let first = cursor
        let negative = cursor.pointee == 0x2D
        if negative { cursor += 1 }
        guard cursor < end else { throw failure() }

        var mantissa: UInt64 = 0
        var mantissaDigits = 0
        /// Set once a digit no longer fits `mantissa`; the text then goes to the full conversion.
        var truncated = false
        var exponent = 0
        var isInteger = true

        var byte = cursor.pointee
        if byte == 0x30 {
            // A digit straight after a leading zero is left where it is: every caller accepts only
            // a separator or the end of the text after a value, so `01` is rejected there.
            cursor += 1
        } else {
            guard byte &- 0x30 < 10 else { throw failure() }
            repeat {
                if mantissaDigits < 19 {
                    mantissa = mantissa &* 10 &+ UInt64(byte &- 0x30)
                    mantissaDigits += 1
                } else {
                    truncated = true
                }
                cursor += 1
                guard cursor < end else { break }
                byte = cursor.pointee
            } while byte &- 0x30 < 10
        }

        if cursor < end, cursor.pointee == 0x2E {
            isInteger = false
            cursor += 1
            guard cursor < end, cursor.pointee &- 0x30 < 10 else { throw failure() }
            repeat {
                if mantissaDigits < 19 {
                    mantissa = mantissa &* 10 &+ UInt64(cursor.pointee &- 0x30)
                    // Zeros before the first significant digit take no room in the mantissa.
                    if mantissa != 0 { mantissaDigits += 1 }
                    exponent -= 1
                } else {
                    truncated = true
                }
                cursor += 1
            } while cursor < end && cursor.pointee &- 0x30 < 10
        }

        if cursor < end, cursor.pointee | 0x20 == 0x65 {
            isInteger = false
            cursor += 1
            guard cursor < end else { throw failure() }
            let negativeExponent = cursor.pointee == 0x2D
            if negativeExponent || cursor.pointee == 0x2B { cursor += 1 }
            guard cursor < end, cursor.pointee &- 0x30 < 10 else { throw failure() }
            var written = 0
            repeat {
                // Past this the value is already zero or out of range; only the digits remain to skip.
                if written < 100_000 { written = written * 10 + Int(cursor.pointee &- 0x30) }
                cursor += 1
            } while cursor < end && cursor.pointee &- 0x30 < 10
            exponent += negativeExponent ? -written : written
        }

        if !truncated {
            if isInteger {
                // `-0` is the integer zero, which has no sign.
                let value = Double(mantissa)
                return negative && mantissa != 0 ? -value : value
            }
            // Both operands are exact, so one IEEE multiply or divide rounds correctly.
            if mantissa <= 1 << 53, exponent >= -22, exponent <= 22 {
                let value = exponent < 0
                    ? Double(mantissa) / Self.exactPowersOfTen[-exponent]
                    : Double(mantissa) * Self.exactPowersOfTen[exponent]
                return negative ? -value : value
            }
            // A mantissa past what a `Double` holds exactly, over a power of ten that fits a word:
            // every timestamp Home Assistant sends. The first 63 or 64 bits of the quotient, plus
            // whether anything is left over, are all that rounding to 53 bits needs.
            if exponent < 0, exponent >= -19 {
                let divisor = Self.wordPowersOfTen[-exponent]
                let shift = 63 + mantissa.leadingZeroBitCount - divisor.leadingZeroBitCount
                let high = shift >= 64 ? mantissa << (shift - 64) : (mantissa >> 1) >> (63 - shift)
                let low = shift >= 64 ? 0 : mantissa << shift
                let (quotient, remainder) = divisor.dividingFullWidth((high, low))
                // The leftover only matters as a tie-breaker, so it is folded into the lowest bit.
                let value = Double(quotient | (remainder == 0 ? 0 : 1))
                    * Double(sign: .plus, exponent: -shift, significand: 1)
                return negative ? -value : value
            }
        }
        let text = String(decoding: UnsafeBufferPointer(start: first, count: cursor - first), as: UTF8.self)
        guard let value = Double(text), value.isFinite else { throw failure() }
        return value
    }
}
