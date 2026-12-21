import Foundation

struct TOMLValue: Equatable {
    var range: Range<Int>
    var string: String?
}

struct TOMLStatement: Equatable {
    enum Kind: Equatable {
        case table([String], isArray: Bool)
        case pair([String], TOMLValue)
    }

    var kind: Kind
    var lines: Range<Int>
}

struct TOMLFailure: Error, Equatable {
    var line: Int
}

struct TOMLScanner {
    static let byteOrderMark: [UInt8] = [0xEF, 0xBB, 0xBF]

    private let bytes: [UInt8]
    private var index: Int

    init(bytes: [UInt8]) {
        self.bytes = bytes
        index = bytes.starts(with: Self.byteOrderMark) ? Self.byteOrderMark.count : 0
    }

    private var next: UInt8? { index < bytes.count ? bytes[index] : nil }

    private var failure: TOMLFailure {
        TOMLFailure(line: bytes[..<min(index, bytes.count)].count { $0 == 0x0A } + 1)
    }

    private func starts(with text: String) -> Bool {
        bytes[index...].starts(with: text.utf8)
    }

    private mutating func consume(_ character: Character) -> Bool {
        guard next == character.asciiValue else { return false }
        index += 1
        return true
    }

    private mutating func expect(_ character: Character) throws(TOMLFailure) {
        guard consume(character) else { throw failure }
    }

    mutating func statements() throws(TOMLFailure) -> [TOMLStatement] {
        var found: [TOMLStatement] = []
        while index < bytes.count {
            let start = index
            skipSpaces()
            if next == nil || next == UInt8(ascii: "#") || next == 0x0A || next == 0x0D {
                try finishLine()
                continue
            }
            let kind: TOMLStatement.Kind
            if consume("[") {
                let isArray = consume("[")
                let path = try key()
                try expect("]")
                if isArray { try expect("]") }
                kind = .table(path, isArray: isArray)
            } else {
                let name = try key()
                try expect("=")
                skipSpaces()
                kind = .pair(name, try value(depth: 0))
            }
            try finishLine()
            found.append(TOMLStatement(kind: kind, lines: start..<index))
        }
        return found
    }

    private mutating func skipSpaces() {
        while next == 0x20 || next == 0x09 { index += 1 }
    }

    private mutating func skipComment() {
        guard next == UInt8(ascii: "#") else { return }
        while let byte = next, byte != 0x0A, byte != 0x0D { index += 1 }
    }

    private mutating func skipTrivia() {
        while true {
            skipSpaces()
            skipComment()
            guard next == 0x0A || next == 0x0D else { return }
            index += 1
        }
    }

    private mutating func finishLine() throws(TOMLFailure) {
        skipSpaces()
        skipComment()
        guard next != nil else { return }
        if starts(with: "\r\n") {
            index += 2
        } else {
            try expect("\n")
        }
    }

    private mutating func key() throws(TOMLFailure) -> [String] {
        var parts: [String] = []
        repeat {
            skipSpaces()
            if next == UInt8(ascii: "\"") || next == UInt8(ascii: "'") {
                guard !starts(with: "\"\"\""), !starts(with: "'''") else { throw failure }
                parts.append(try string())
            } else {
                let start = index
                while let byte = next, Self.isBareKey(byte) { index += 1 }
                guard index > start else { throw failure }
                parts.append(String(decoding: bytes[start..<index], as: UTF8.self))
            }
            skipSpaces()
        } while consume(".")
        return parts
    }

    private mutating func value(depth: Int) throws(TOMLFailure) -> TOMLValue {
        guard depth < 64 else { throw failure }
        let start = index
        var text: String?
        if next == UInt8(ascii: "\"") || next == UInt8(ascii: "'") {
            text = try string()
        } else if consume("[") {
            while true {
                skipTrivia()
                if consume("]") { break }
                _ = try value(depth: depth + 1)
                skipTrivia()
                if consume(",") { continue }
                try expect("]")
                break
            }
        } else if consume("{") {
            while true {
                skipTrivia()
                if consume("}") { break }
                _ = try key()
                try expect("=")
                skipSpaces()
                _ = try value(depth: depth + 1)
                skipTrivia()
                if consume(",") { continue }
                try expect("}")
                break
            }
        } else {
            while let byte = next, Self.isBareValue(byte) { index += 1 }
            var end = index
            while end > start, bytes[end - 1] == 0x20 { end -= 1 }
            guard end > start else { throw failure }
            return TOMLValue(range: start..<end)
        }
        return TOMLValue(range: start..<index, string: text)
    }

    private mutating func string() throws(TOMLFailure) -> String {
        let quote = bytes[index]
        let isBasic = quote == UInt8(ascii: "\"")
        let multiline = bytes[index...].starts(with: [quote, quote, quote])
        index += multiline ? 3 : 1
        if multiline, starts(with: "\r\n") { index += 2 } else if multiline, next == 0x0A { index += 1 }
        var content: [UInt8] = []
        while let byte = next {
            if byte == quote {
                if !multiline {
                    index += 1
                    return String(decoding: content, as: UTF8.self)
                }
                var run = 0
                while next == quote, run < 6 {
                    index += 1
                    run += 1
                }
                guard run < 6 else { throw failure }
                if run >= 3 {
                    content += Array(repeating: quote, count: run - 3)
                    return String(decoding: content, as: UTF8.self)
                }
                content += Array(repeating: quote, count: run)
            } else if isBasic, byte == UInt8(ascii: "\\") {
                index += 1
                content += try escape(multiline: multiline)
            } else {
                if !multiline, byte == 0x0A || byte == 0x0D { throw failure }
                content.append(byte)
                index += 1
            }
        }
        throw failure
    }

    private mutating func escape(multiline: Bool) throws(TOMLFailure) -> [UInt8] {
        guard let byte = next else { throw failure }
        if multiline, byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
            while next == 0x20 || next == 0x09 || next == 0x0A || next == 0x0D { index += 1 }
            return []
        }
        index += 1
        switch byte {
        case UInt8(ascii: "b"): return [0x08]
        case UInt8(ascii: "t"): return [0x09]
        case UInt8(ascii: "n"): return [0x0A]
        case UInt8(ascii: "f"): return [0x0C]
        case UInt8(ascii: "r"): return [0x0D]
        case UInt8(ascii: "e"): return [0x1B]
        case UInt8(ascii: "\""), UInt8(ascii: "\\"): return [byte]
        case UInt8(ascii: "x"), UInt8(ascii: "u"), UInt8(ascii: "U"):
            let length = byte == UInt8(ascii: "x") ? 2 : byte == UInt8(ascii: "u") ? 4 : 8
            guard index + length <= bytes.count,
                  let code = UInt32(String(decoding: bytes[index..<(index + length)], as: UTF8.self), radix: 16),
                  let scalar = Unicode.Scalar(code) else { throw failure }
            index += length
            return Array(String(scalar).utf8)
        default:
            throw failure
        }
    }

    private static func isBareKey(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), UInt8(ascii: "-"):
            return true
        default:
            return false
        }
    }

    private static func isBareValue(_ byte: UInt8) -> Bool {
        isBareKey(byte) || byte == UInt8(ascii: "+") || byte == UInt8(ascii: ".") || byte == UInt8(ascii: ":")
            || byte == UInt8(ascii: " ")
    }
}
