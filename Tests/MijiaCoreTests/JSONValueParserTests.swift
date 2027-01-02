import Foundation
import Testing
@testable import MijiaCore

/// `JSONValueParser` took over from `JSONSerialization` on the Home Assistant socket. These hold it
/// to what the system parser reads, and to the differences its own comment lists.
@Suite("JSON value parser")
struct JSONValueParserTests {
    private static let seed: UInt64 = FuzzSupport.baseSeed ^ 0x0000_0000_7501_BA5E

    private static func parse(_ text: String) -> JSONValue? {
        try? JSONValueParser.parse(Data(text.utf8))
    }

    // The parser it took over from is Apple's; Foundation on Linux has another, with its own quirks.
    #if canImport(Darwin)
    /// What `JSONSerialization` reads, converted the way the app converted it before.
    private static func systemValue(_ data: Data) -> JSONValue? {
        guard let raw = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        return bridged(raw)
    }

    private static func bridged(_ raw: Any) -> JSONValue {
        if raw is NSNull { return .null }
        if let string = raw as? String { return .string(string) }
        if let number = raw as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? .bool(number.boolValue) : .number(number.doubleValue)
        }
        if let object = raw as? [String: Any] { return .object(object.mapValues(bridged)) }
        if let array = raw as? [Any] { return .array(array.map(bridged)) }
        return .null
    }
    #endif

    /// `==` calls 0.0 and -0.0 equal, and two strings equal when they only normalize alike.
    private static func identical(_ lhs: JSONValue?, _ rhs: JSONValue?) -> Bool {
        switch (lhs, rhs) {
        case (.number(let a)?, .number(let b)?): return a.bitPattern == b.bitPattern
        case (.string(let a)?, .string(let b)?): return Array(a.utf8) == Array(b.utf8)
        case (.bool(let a)?, .bool(let b)?): return a == b
        case (.null?, .null?): return true
        case (.array(let a)?, .array(let b)?): return a.count == b.count && zip(a, b).allSatisfy { identical($0, $1) }
        case (.object(let a)?, .object(let b)?):
            return a.count == b.count && a.allSatisfy { key, value in
                b.keys.contains { Array($0.utf8) == Array(key.utf8) } && identical(value, b[key])
            }
        default: return false
        }
    }

    // MARK: Accepted text

    @Test("Reads every form of value")
    func valueForms() {
        let cases: [(String, JSONValue)] = [
            (#" { "a" : [ 1 , 2.5 , -3e2 , true , false , null , "x" ] , "b" : { } , "c" : [ ] } "#,
             .object(["a": .array([.number(1), .number(2.5), .number(-300), .bool(true), .bool(false), .null, .string("x")]),
                      "b": .object([:]), "c": .array([])])),
            ("\n\t\r [[[]],[{}]]", .array([.array([.array([])]), .array([.object([:])])])),
            ("\u{FEFF}{\"id\":4}", .object(["id": .number(4)])),
            ("null", .null),
            ("true", .bool(true)),
            ("false", .bool(false)),
            ("\"\"", .string("")),
            // Escapes, including a pair of surrogates and an escaped solidus.
            (#""\"\\\/\b\f\n\r\t\u00e9\u5BA2\uD83D\uDE42""#, .string("\"\\/\u{8}\u{C}\n\r\t\u{E9}\u{5BA2}\u{1F642}")),
            // Raw text of one to four bytes a character, and the two characters JavaScript cannot hold raw.
            ("\"é客厅吸顶灯🙂\u{7F}\u{2028}\u{2029}\"", .string("é客厅吸顶灯🙂\u{7F}\u{2028}\u{2029}")),
            (#""\u0000""#, .string("\u{0}")),
        ]
        for (text, expected) in cases {
            #expect(Self.identical(Self.parse(text), expected), "input=\(text.debugDescription)")
        }
    }

    @Test("A string ends at its quote wherever the quote falls in an eight-byte word")
    func stringLengths() {
        // The scan reads eight bytes at a time, so every length and every escape position is tried.
        for length in 0...40 {
            let plain = String((0..<length).map { Character(UnicodeScalar(UInt8(0x61 + $0 % 26))) })
            #expect(Self.identical(Self.parse("\"\(plain)\""), .string(plain)), "length=\(length)")
            #expect(Self.identical(Self.parse("[\"\(plain)\\n\",\"\(plain)é\"]"), .array([.string(plain + "\n"), .string(plain + "é")])), "length=\(length)")
            #expect(Self.parse("\"\(plain)\u{1}\"") == nil, "a raw control character after \(length) bytes")
            #expect(Self.parse("\"\(plain)") == nil, "no closing quote after \(length) bytes")
        }
    }

    @Test("A repeated key keeps its first value, as the system parser does")
    func repeatedKey() {
        let text = #"{"a":1,"b":2,"a":3,"b":{"a":4}}"#
        #expect(Self.parse(text) == .object(["a": .number(1), "b": .number(2)]))
        #if canImport(Darwin)
        #expect(Self.systemValue(Data(text.utf8)) == Self.parse(text))
        #endif
    }

    @Test("A string keeps a leading U+FEFF, raw or escaped")
    func leadingByteOrderMarkInString() {
        #expect(Self.identical(Self.parse("\"\u{FEFF}a\""), .string("\u{FEFF}a")))
        #expect(Self.identical(Self.parse(#"["\uFEFFa"]"#), .array([.string("\u{FEFF}a")])))
        #expect(Self.identical(Self.parse("{\"\u{FEFF}k\":\"\\ufeff\"}"), .object(["\u{FEFF}k": .string("\u{FEFF}")])))
    }

    #if canImport(Darwin)
    @Test("Every recorded payload reads exactly as the system parser reads it")
    func recordedPayloads() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures")
        let enumerator = try #require(FileManager.default.enumerator(at: fixtures, includingPropertiesForKeys: nil))
        var compared = 0
        for case let url as URL in enumerator where url.pathExtension == "json" {
            let data = try Data(contentsOf: url)
            let expected = try #require(Self.systemValue(data), "\(url.lastPathComponent) is not JSON")
            #expect(Self.identical(try? JSONValue.decode(from: data), expected), "\(url.lastPathComponent)")
            if case .object(let object) = expected {
                #expect(JSONValue.decodeObject(from: data) == object, "\(url.lastPathComponent)")
            } else {
                #expect(JSONValue.decodeObject(from: data) == nil, "\(url.lastPathComponent)")
            }
            compared += 1
        }
        #expect(compared > 0)
    }
    #endif

    // MARK: Rejected text

    @Test("Rejects text that is not JSON")
    func rejectsMalformedText() {
        let malformed = [
            "", " ", "{", "}", "[", "]", "[1", "[1,", "{\"a\"", "{\"a\":", "{\"a\":1", "{\"a\":1,",
            // A trailing comma, which the newer system parser reads.
            "[1,]", "{\"a\":1,}", "[,1]", "[1,,2]", "{,}",
            "[1 2]", "{\"a\" 1}", "{\"a\":1 \"b\":2}", "{a:1}", "{1:1}", "{\"a\"}", "[\"a\":1]", "[1}", "{\"a\":1]",
            "1 2", "[]]", "{}{}", "null null", "[] x",
            "'a'", "tru", "truE", "nul", "nulll", "fals", "falsE", "True", "NaN", "Infinity", "-Infinity", "undefined",
            "01", "-01", "1.", ".5", "-.5", "-", "+1", "1e", "1e+", "1e-", "1.e1", "0x10", "1_000", "--1", "1.2.3", "1e1.5",
            // Outside `Double` range, whatever the sign. The system parser reads the second as -infinity.
            "1e400", "-1e400", "[123456789012345678901234567890e300]",
            "\"abc", "\"abc\\\"", "\"\\x\"", "\"\\u12\"", "\"\\u12G4\"", "\"\\U0041\"", "\"\\\"",
            // Half a surrogate pair, in either order or followed by something else.
            "\"\\ud800\"", "\"\\udc00\"", "\"\\ud800\\u0041\"", "\"\\ud800\\ud800\"", "\"\\ud83d x\"",
            // Raw control characters, and a form feed used as whitespace.
            "\"\u{1}\"", "\"a\nb\"", "\"\t\"", "[1\u{C}]", "\u{B}1",
        ]
        for text in malformed {
            #expect(Self.parse(text) == nil, "input=\(text.debugDescription)")
            #expect(JSONValue.decodeObject(from: Data(text.utf8)) == nil, "input=\(text.debugDescription)")
        }
    }

    @Test("Rejects a string whose bytes are not UTF-8", arguments: [
        "ff", "80", "c0 80", "c1 bf", "c2", "c2 41", "e0 80 80", "e0 9f bf", "e4 b8", "e4 b8 41",
        // UTF-16 surrogates written as UTF-8, and a scalar past U+10FFFF.
        "ed a0 80", "ed bf bf", "f0 80 80 80", "f0 8f bf bf", "f4 90 80 80", "f5 80 80 80", "f0 9f 99", "f8 88 80 80 80",
    ])
    func rejectsMalformedUTF8(_ hex: String) throws {
        let bytes = try hex.split(separator: " ").map { try #require(UInt8($0, radix: 16)) }
        let quote: UInt8 = 0x22
        #expect((try? JSONValueParser.parse(Data([quote] + bytes + [quote]))) == nil)
        // The same bytes after an escape, which takes the slower string path.
        #expect((try? JSONValueParser.parse(Data([quote, 0x5C, 0x6E] + bytes + [quote]))) == nil)
        #expect((try? JSONValueParser.parse(Data([0x7B, quote] + bytes + [quote, 0x3A, 0x31, 0x7D]))) == nil)
    }

    @Test("UTF-16 text is rejected rather than guessed at")
    func rejectsUTF16() throws {
        for encoding in [String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian, .utf32] {
            let data = try #require("{\"a\":1}".data(using: encoding))
            #expect((try? JSONValueParser.parse(data)) == nil, "encoding=\(encoding)")
        }
    }

    @Test("Nesting past the limit is rejected, however deep the text goes")
    func nestingLimit() {
        let limit = JSONValueParser.maximumDepth
        func arrays(_ depth: Int) -> String { String(repeating: "[", count: depth) + String(repeating: "]", count: depth) }
        func objects(_ depth: Int) -> String { String(repeating: "{\"a\":", count: depth) + "1" + String(repeating: "}", count: depth) }
        #expect(Self.parse(arrays(limit)) != nil)
        #expect(Self.parse(objects(limit)) != nil)
        #expect(Self.parse(arrays(limit + 1)) == nil)
        #expect(Self.parse(objects(limit + 1)) == nil)
        // Never closed, so only the limit stops the descent.
        #expect(Self.parse(String(repeating: "[", count: 200_000)) == nil)
        #expect(Self.parse(String(repeating: "{\"a\":[", count: 100_000)) == nil)
    }

    // MARK: Numbers

    @Test("Numbers are the nearest Double")
    func numberRounding() {
        let cases: [(String, Double)] = [
            ("0", 0), ("-0", 0), ("-0.0", -0.0), ("0e5", 0), ("-0e-5", -0.0), ("7", 7), ("-42", -42),
            ("1E2", 100), ("1e+2", 100), ("1.5e-3", 0.0015), ("0.1", 0.1), ("2.50", 2.5), ("1e22", 1e22), ("1e23", 1e23),
            ("0.000001", 0.000001), ("123456789012345678", 123_456_789_012_345_680), ("18446744073709551615", 18_446_744_073_709_551_616),
            // Home Assistant timestamps: seventeen significant digits, past what a Double holds exactly.
            ("1767226600.0003209", 1_767_226_600.0003209), ("1735689600.1234567", 1_735_689_600.1234567),
            ("0.30000000000000004", 0.30000000000000004), ("21.700000000000003", 21.700000000000003),
            // Exactly between two doubles: the even one wins. One digit more and it no longer is.
            ("9007199254740993", 9_007_199_254_740_992), ("9007199254740993.0", 9_007_199_254_740_992),
            ("9007199254740995.0", 9_007_199_254_740_996), ("9007199254740993.0000001", 9_007_199_254_740_994),
            ("900719925474099.3", 900_719_925_474_099.3), ("1.7976931348623157e308", .greatestFiniteMagnitude),
            ("5e-324", 5e-324), ("2.2250738585072011e-308", 2.2250738585072011e-308), ("1e-400", 0),
            ("123456789012345678901234567890", 1.2345678901234568e29),
            ("0." + String(repeating: "0", count: 30) + "12345678901234567890", 1.2345678901234568e-31),
            ("1e00002", 100), ("3.141592653589793238462643383279", .pi),
        ]
        for (text, expected) in cases {
            #expect(Self.identical(Self.parse(text), .number(expected)), "input=\(text)")
        }
    }

    @Test("Generated numbers agree with the standard library's conversion")
    func numberFuzz() {
        let seed = Self.seed ^ 0x01
        for iteration in 0..<20_000 {
            var rng = SeededFuzzGenerator(seed: FuzzSupport.iterationSeed(seed, iteration))
            var digits: String
            switch iteration % 6 {
            case 0: digits = String(rng.next())
            case 1: digits = String(rng.next() >> UInt64(rng.int(in: 0...11)))
            case 2:
                let nearLimit: UInt64 = (1 << 53) - 32 + UInt64(rng.int(in: 0...63))
                digits = String(nearLimit)
            case 3:
                // An odd integer past 2^53 sits exactly between two doubles.
                let half: UInt64 = (rng.next() >> 11) | (1 << 52)
                let odd: UInt64 = half * 2 + 1
                digits = String(odd) + String(repeating: "0", count: rng.int(in: 0...2))
            case 4: digits = String(1_767_225_600 + rng.int(in: 0...99_999_999)) + String(rng.int(in: 0...9_999_999))
            default: digits = String(rng.int(in: 0...999_999_999_999_999_999))
            }
            let point = rng.int(in: 0...digits.count)
            var text = point == 0 ? "0." + digits : String(digits.prefix(point))
            if point > 0, point < digits.count { text += "." + String(digits.dropFirst(point)) }
            if text.hasPrefix("0"), !text.hasPrefix("0."), text.count > 1 { text = "1" + text }
            let isInteger = !text.contains(".")
            if rng.int(in: 0...4) == 0 { text += "e\(rng.int(in: -22...22))" }
            if rng.int(in: 0...1) == 0 { text = "-" + text }
            guard let expected = Double(text), expected.isFinite else { continue }
            // `-0` is an integer, which has no sign; with a fraction or an exponent it keeps it.
            let wanted = expected == 0 && isInteger && !text.contains("e") ? 0 : expected
            if !Self.identical(Self.parse(text), .number(wanted)) {
                Issue.record("seed=\(seed) iteration=\(iteration) input=\(text) parsed=\(String(describing: Self.parse(text))) expected=\(wanted)")
                return
            }
        }
    }

    // MARK: Generated documents

    private static let words = [
        "", "a", "entity_id", "friendly_name", "客厅吸顶灯", "🙂", "é", "\u{0}", "\"", "\\", "/", "\u{8}\u{C}\n\r\t",
        "\u{7F}", "\u{2028}", "unit_of_measurement_long_key", "𝄞 clef", "\u{FFFD}", "\u{FEFF}",
    ]

    /// `systemExact` leaves out numbers and U+FEFF, where the system parser is the one that is off.
    private static func randomString(_ rng: inout SeededFuzzGenerator, systemExact: Bool) -> String {
        let choices = systemExact ? words.count - 1 : words.count
        return (0..<rng.int(in: 0...4)).map { _ in words[rng.int(in: 0...(choices - 1))] }.joined()
    }

    private static func randomValue(_ rng: inout SeededFuzzGenerator, depth: Int, systemExact: Bool) -> JSONValue {
        switch rng.int(in: 0...(depth >= 4 ? 4 : 8)) {
        case 0: return .null
        case 1: return .bool(rng.int(in: 0...1) == 0)
        case 2, 3:
            guard !systemExact else { return .string(randomString(&rng, systemExact: true)) }
            switch rng.int(in: 0...4) {
            case 0: return .number(Double(rng.int(in: -1000...1000)))
            case 1: return .number(Double(rng.int(in: -100_000...100_000)) / 100)
            case 2:
                let value = Double(bitPattern: rng.next())
                return .number(value.isFinite ? value : 0)
            case 3: return .number(1_767_225_600 + Double(rng.int(in: 0...999_999_999)) / 1_000_000)
            default: return .number(Double(Int64(bitPattern: rng.next())))
            }
        case 4: return .string(randomString(&rng, systemExact: systemExact))
        case 5, 6: return .array((0..<rng.int(in: 0...4)).map { _ in randomValue(&rng, depth: depth + 1, systemExact: systemExact) })
        default:
            var object: [String: JSONValue] = [:]
            for _ in 0..<rng.int(in: 0...5) {
                object[randomString(&rng, systemExact: systemExact)] = randomValue(&rng, depth: depth + 1, systemExact: systemExact)
            }
            return .object(object)
        }
    }

    private static func write(_ string: String, _ rng: inout SeededFuzzGenerator, into text: inout String) {
        text += "\""
        for scalar in string.unicodeScalars {
            let style = rng.int(in: 0...5)
            switch scalar {
            case "\"": text += "\\\""
            case "\\": text += "\\\\"
            case "\u{8}" where style != 1: text += "\\b"
            case "\u{C}" where style != 1: text += "\\f"
            case "\n" where style != 1: text += "\\n"
            case "\r" where style != 1: text += "\\r"
            case "\t" where style != 1: text += "\\t"
            case "/" where style == 0: text += "\\/"
            case _ where scalar.value < 0x20 || style == 1:
                let format = rng.int(in: 0...1) == 0 ? "\\u%04X" : "\\u%04x"
                for unit in String(scalar).utf16 { text += String(format: format, unit) }
            default: text.unicodeScalars.append(scalar)
            }
        }
        text += "\""
    }

    /// JSON text for `value`, with whitespace and escapes chosen by `rng`.
    private static func write(_ value: JSONValue, _ rng: inout SeededFuzzGenerator, into text: inout String) {
        func space(_ rng: inout SeededFuzzGenerator) -> String { ["", "", "", "", " ", "\n", "\t\r "][rng.int(in: 0...6)] }
        text += space(&rng)
        switch value {
        case .null: text += "null"
        case .bool(let flag): text += flag ? "true" : "false"
        case .number(let number):
            // Swift prints an integer as "3.0"; Home Assistant writes "3".
            if number == number.rounded(), abs(number) < 1e15, number.bitPattern != (-0.0).bitPattern {
                text += "\(Int64(number))" + (rng.int(in: 0...3) == 0 ? "E+0" : "")
            } else {
                text += "\(number)"
            }
        case .string(let string): write(string, &rng, into: &text)
        case .array(let array):
            text += "["
            for (index, element) in array.enumerated() {
                if index > 0 { text += "," }
                write(element, &rng, into: &text)
            }
            text += space(&rng) + "]"
        case .object(let object):
            text += "{"
            for (index, member) in object.enumerated() {
                if index > 0 { text += "," }
                text += space(&rng)
                write(member.key, &rng, into: &text)
                text += space(&rng) + ":"
                write(member.value, &rng, into: &text)
            }
            text += space(&rng) + "}"
        }
        text += space(&rng)
    }

    @Test("A generated document reads back as the value it was written from")
    func roundTrip() {
        let seed = Self.seed ^ 0x02
        for iteration in 0..<3_000 {
            var rng = SeededFuzzGenerator(seed: FuzzSupport.iterationSeed(seed, iteration))
            let value = Self.randomValue(&rng, depth: 0, systemExact: false)
            var text = ""
            Self.write(value, &rng, into: &text)
            if !Self.identical(Self.parse(text), value) {
                Issue.record("seed=\(seed) iteration=\(iteration) input=\(FuzzSupport.hex(Data(text.utf8))) parsed=\(String(describing: Self.parse(text)))")
                return
            }
        }
    }

    #if canImport(Darwin)
    @Test("A damaged document is never read as something the system parser reads differently")
    func damagedDocuments() {
        let seed = Self.seed ^ 0x03
        var bothRead = 0
        for iteration in 0..<6_000 {
            var rng = SeededFuzzGenerator(seed: FuzzSupport.iterationSeed(seed, iteration))
            var text = ""
            Self.write(Self.randomValue(&rng, depth: 0, systemExact: true), &rng, into: &text)
            var damaged = Data(text.utf8)
            for _ in 0..<rng.int(in: 1...2) {
                if rng.int(in: 0...1) == 0, !damaged.isEmpty {
                    // One byte swapped for JSON punctuation gets much further than random bytes do.
                    damaged[rng.int(in: 0...(damaged.count - 1))] = Array("{}[],:\"\\tfn u".utf8)[rng.int(in: 0...12)]
                } else {
                    damaged = FuzzSupport.mutate(damaged, rng: &rng)
                }
            }
            guard let parsed = try? JSONValueParser.parse(damaged) else { continue }
            // Stricter than the system parser is allowed; reading what it rejects, or reading it differently, is not.
            let expected = Self.systemValue(damaged)
            if expected != nil { bothRead += 1 }
            if !Self.identical(parsed, expected) {
                Issue.record("seed=\(seed) iteration=\(iteration) input=\(FuzzSupport.hex(damaged)) parsed=\(parsed) system=\(String(describing: expected))")
                return
            }
        }
        // Enough damaged documents must still be JSON for the comparison to mean something.
        #expect(bothRead > 400)
    }
    #endif

    @Test("The UTF-8 check agrees with the standard library's decoder")
    func utf8WellFormedness() {
        let seed = Self.seed ^ 0x04
        let leads: [UInt8] = [0x41, 0x7F, 0x80, 0xBF, 0xC0, 0xC2, 0xDF, 0xE0, 0xE1, 0xEC, 0xED, 0xEE, 0xEF, 0xF0, 0xF1, 0xF3, 0xF4, 0xF5, 0xFF]
        let tails: [UInt8] = [0x7F, 0x80, 0x8F, 0x90, 0x9F, 0xA0, 0xBF, 0xC0]
        var wellFormed = 0
        for iteration in 0..<40_000 {
            var rng = SeededFuzzGenerator(seed: FuzzSupport.iterationSeed(seed, iteration))
            // Lead and continuation bytes at the edges of each range, so valid sequences come up often.
            let bytes = (0..<rng.int(in: 0...6)).map { index -> UInt8 in
                index == 0 || rng.int(in: 0...3) == 0 ? leads[rng.int(in: 0...(leads.count - 1))] : tails[rng.int(in: 0...(tails.count - 1))]
            }
            var decoder = UTF8()
            var iterator = bytes.makeIterator()
            var expected = true
            decoding: while true {
                switch decoder.decode(&iterator) {
                case .scalarValue: continue
                case .emptyInput: break decoding
                case .error:
                    expected = false
                    break decoding
                }
            }
            if expected { wellFormed += 1 }
            let actual = bytes.withUnsafeBufferPointer { JSONValueParser.isWellFormedUTF8($0) }
            if actual != expected {
                Issue.record("seed=\(seed) iteration=\(iteration) input=\(FuzzSupport.hex(Data(bytes))) checked=\(actual) expected=\(expected)")
                return
            }
        }
        #expect(wellFormed > 6_000)
    }
}
