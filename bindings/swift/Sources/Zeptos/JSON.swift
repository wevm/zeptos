/// A JSON value that keeps the order of an object's keys, as JavaScript objects do. The engine's
/// commands, events, and the scenario transcripts compare by their bytes, so a value written here
/// reads as `JSON.stringify` writes it: keys in insertion order, numbers in JavaScript's form, and
/// strings escaped as JavaScript escapes them.
/// `Codable` stores ordinary JSON objects. Keyed decoders expose no insertion order, so decoding
/// sorts keys. Use `parse` and `text` when a protocol compares bytes.
public enum JSON: Sendable, Equatable, Codable {
  case null
  case bool(Bool)
  case number(Double)
  case string(String)
  case array([JSON])
  case object([(String, JSON)])

  public init(from decoder: Decoder) throws {
    let c = try decoder.singleValueContainer()
    if c.decodeNil() { self = .null }
    else if let v = try? c.decode(Bool.self) { self = .bool(v) }
    else if let v = try? c.decode(Double.self) { self = .number(v) }
    else if let v = try? c.decode(String.self) { self = .string(v) }
    else if let v = try? c.decode([JSON].self) { self = .array(v) }
    else {
      let object = try c.decode([String: JSON].self)
      self = .object(object.sorted { $0.key < $1.key }.map { ($0.key, $0.value) })
    }
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.singleValueContainer()
    switch self {
    case .null: try c.encodeNil()
    case .bool(let v): try c.encode(v)
    case .number(let v): try c.encode(v)
    case .string(let v): try c.encode(v)
    case .array(let v): try c.encode(v)
    case .object(let entries):
      var object: [String: JSON] = [:]
      for (key, value) in entries {
        guard object.updateValue(value, forKey: key) == nil else {
          throw EncodingError.invalidValue(
            self, .init(codingPath: encoder.codingPath, debugDescription: "Duplicate object key"))
        }
      }
      try c.encode(object)
    }
  }

  public static func == (lhs: JSON, rhs: JSON) -> Bool {
    switch (lhs, rhs) {
    case (.null, .null): return true
    case let (.bool(a), .bool(b)): return a == b
    case let (.number(a), .number(b)): return a == b
    case let (.string(a), .string(b)): return JSON.same(a, b)
    case let (.array(a), .array(b)): return a == b
    case let (.object(a), .object(b)):
      guard a.count == b.count else { return false }
      for (x, y) in zip(a, b) where !JSON.same(x.0, y.0) || x.1 != y.1 { return false }
      return true
    default: return false
    }
  }

  /// The value of `key` in an object, or nil.
  public subscript(key: String) -> JSON? {
    guard case let .object(entries) = self else { return nil }
    return entries.first { JSON.same($0.0, key) }?.1
  }

  /// Whether two strings hold the same code points. Swift's `==` also equates canonically
  /// equivalent strings, such as "\u{E9}" and "e\u{301}", which JavaScript keeps apart.
  static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

  /// The element at `index` of an array, or nil.
  public subscript(index: Int) -> JSON? {
    guard case let .array(items) = self, index >= 0, index < items.count else { return nil }
    return items[index]
  }

  /// The string, or nil for another kind.
  public var string: String? {
    if case let .string(value) = self { return value }
    return nil
  }

  /// The number, or nil for another kind.
  public var number: Double? {
    if case let .number(value) = self { return value }
    return nil
  }

  /// The number as an integer, or nil for another kind.
  public var int: Int? { number.flatMap { Int(exactly: $0.rounded(.towardZero)) } }

  /// The boolean, or nil for another kind.
  public var bool: Bool? {
    if case let .bool(value) = self { return value }
    return nil
  }

  /// The array, or nil for another kind.
  public var array: [JSON]? {
    if case let .array(value) = self { return value }
    return nil
  }

  /// The object's entries in order, or nil for another kind.
  public var entries: [(String, JSON)]? {
    if case let .object(value) = self { return value }
    return nil
  }

  /// An object of the entries whose value is not nil, in order.
  public static func object(_ entries: [(String, JSON?)]) -> JSON {
    .object(entries.compactMap { entry in entry.1.map { (entry.0, $0) } })
  }

  /// The value as compact JSON text, as `JSON.stringify(value)` writes it.
  public var text: String {
    var out = ""
    write(to: &out, indent: nil, depth: 0)
    return out
  }

  /// The value as JSON text indented by `indent` spaces, as `JSON.stringify(value, null, indent)`
  /// writes it.
  public func text(indent: Int) -> String {
    var out = ""
    write(to: &out, indent: indent, depth: 0)
    return out
  }

  private func write(to out: inout String, indent: Int?, depth: Int) {
    switch self {
    case .null: out += "null"
    case let .bool(value): out += value ? "true" : "false"
    case let .number(value): out += JSON.format(value)
    case let .string(value): JSON.quote(value, into: &out)
    case let .array(items):
      if items.isEmpty {
        out += "[]"
        return
      }
      out += "["
      for (index, item) in items.enumerated() {
        if index > 0 { out += "," }
        JSON.newline(&out, indent: indent, depth: depth + 1)
        item.write(to: &out, indent: indent, depth: depth + 1)
      }
      JSON.newline(&out, indent: indent, depth: depth)
      out += "]"
    case let .object(entries):
      if entries.isEmpty {
        out += "{}"
        return
      }
      out += "{"
      for (index, entry) in entries.enumerated() {
        if index > 0 { out += "," }
        JSON.newline(&out, indent: indent, depth: depth + 1)
        JSON.quote(entry.0, into: &out)
        out += indent == nil ? ":" : ": "
        entry.1.write(to: &out, indent: indent, depth: depth + 1)
      }
      JSON.newline(&out, indent: indent, depth: depth)
      out += "}"
    }
  }

  private static func newline(_ out: inout String, indent: Int?, depth: Int) {
    guard let indent else { return }
    out += "\n"
    out += String(repeating: " ", count: indent * depth)
  }

  /// `text` quoted as `JSON.stringify` quotes it.
  static func quote(_ text: String, into out: inout String) {
    out += "\""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\"": out += "\\\""
      case "\\": out += "\\\\"
      case "\u{08}": out += "\\b"
      case "\u{0C}": out += "\\f"
      case "\n": out += "\\n"
      case "\r": out += "\\r"
      case "\t": out += "\\t"
      default:
        if scalar.value < 0x20 {
          let hex = String(scalar.value, radix: 16)
          out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
        } else {
          out.unicodeScalars.append(scalar)
        }
      }
    }
    out += "\""
  }

  /// `value` as JavaScript's `Number.prototype.toString` writes it (ECMA-262, Number::toString).
  static func format(_ value: Double) -> String {
    if value.isNaN || value.isInfinite { return "null" }
    if value == 0 { return "0" }
    if value == value.rounded(), abs(value) < 9e15 { return String(Int64(value)) }
    // Swift's description holds the shortest digits that round-trip, as JavaScript's does.
    var text = "\(abs(value))"
    var exponent = 0
    if let e = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
      exponent = Int(text[text.index(after: e)...]) ?? 0
      text = String(text[..<e])
    }
    let point = text.firstIndex(of: ".")
    let whole = point.map { String(text[..<$0]) } ?? text
    let fraction = point.map { String(text[text.index(after: $0)...]) } ?? ""
    var digits = whole + fraction
    var n = whole.count + exponent
    while digits.hasPrefix("0"), digits.count > 1 {
      digits.removeFirst()
      n -= 1
    }
    while digits.hasSuffix("0"), digits.count > 1 { digits.removeLast() }
    let k = digits.count
    let sign = value < 0 ? "-" : ""
    if k <= n, n <= 21 { return sign + digits + String(repeating: "0", count: n - k) }
    if 0 < n, n <= 21 {
      let cut = digits.index(digits.startIndex, offsetBy: n)
      return sign + digits[..<cut] + "." + digits[cut...]
    }
    if -6 < n, n <= 0 { return sign + "0." + String(repeating: "0", count: -n) + digits }
    let first = String(digits.prefix(1))
    let rest = digits.count > 1 ? "." + digits.dropFirst() : ""
    return sign + first + rest + "e" + (n - 1 >= 0 ? "+" : "-") + String(abs(n - 1))
  }

  /// Parses JSON text. Throws `JSON.ParseError` for text that is not one JSON value.
  public static func parse(_ text: String) throws -> JSON {
    try parse(Array(text.utf8))
  }

  /// Parses JSON bytes. Throws `JSON.ParseError` for bytes that are not one JSON value.
  public static func parse<Bytes: Collection<UInt8>>(_ bytes: Bytes) throws -> JSON {
    var parser = Parser(bytes: Array(bytes))
    parser.skip()
    let value = try parser.value(depth: 0)
    parser.skip()
    guard parser.at == parser.bytes.count else { throw ParseError(offset: parser.at) }
    return value
  }

  /// JSON text that does not parse, and the byte offset where it stops.
  public struct ParseError: Error, Sendable {
    /// The byte offset of the first byte that does not fit.
    public let offset: Int
  }

  private struct Parser {
    let bytes: [UInt8]
    var at = 0

    mutating func skip() {
      while at < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[at]) { at += 1 }
    }

    mutating func value(depth: Int) throws -> JSON {
      // A nesting bound keeps a hostile document from exhausting the stack.
      guard depth < 512, at < bytes.count else { throw ParseError(offset: at) }
      switch bytes[at] {
      case UInt8(ascii: "{"):
        at += 1
        var entries: [(String, JSON)] = []
        skip()
        if at < bytes.count, bytes[at] == UInt8(ascii: "}") {
          at += 1
          return .object(entries)
        }
        while true {
          skip()
          guard at < bytes.count, bytes[at] == UInt8(ascii: "\"") else {
            throw ParseError(offset: at)
          }
          let key = try string()
          skip()
          guard at < bytes.count, bytes[at] == UInt8(ascii: ":") else {
            throw ParseError(offset: at)
          }
          at += 1
          skip()
          let item = try value(depth: depth + 1)
          // A repeated key keeps its first position and takes the last value, as JSON.parse does.
          if let index = entries.firstIndex(where: { JSON.same($0.0, key) }) {
            entries[index].1 = item
          } else {
            entries.append((key, item))
          }
          skip()
          guard at < bytes.count else { throw ParseError(offset: at) }
          if bytes[at] == UInt8(ascii: ",") {
            at += 1
            continue
          }
          guard bytes[at] == UInt8(ascii: "}") else { throw ParseError(offset: at) }
          at += 1
          return .object(entries)
        }
      case UInt8(ascii: "["):
        at += 1
        var items: [JSON] = []
        skip()
        if at < bytes.count, bytes[at] == UInt8(ascii: "]") {
          at += 1
          return .array(items)
        }
        while true {
          skip()
          items.append(try value(depth: depth + 1))
          skip()
          guard at < bytes.count else { throw ParseError(offset: at) }
          if bytes[at] == UInt8(ascii: ",") {
            at += 1
            continue
          }
          guard bytes[at] == UInt8(ascii: "]") else { throw ParseError(offset: at) }
          at += 1
          return .array(items)
        }
      case UInt8(ascii: "\""):
        return .string(try string())
      case UInt8(ascii: "t"):
        try literal("true")
        return .bool(true)
      case UInt8(ascii: "f"):
        try literal("false")
        return .bool(false)
      case UInt8(ascii: "n"):
        try literal("null")
        return .null
      default:
        return .number(try number())
      }
    }

    mutating func literal(_ word: String) throws {
      let expected = Array(word.utf8)
      guard at + expected.count <= bytes.count,
        Array(bytes[at..<at + expected.count]) == expected
      else { throw ParseError(offset: at) }
      at += expected.count
    }

    mutating func number() throws -> Double {
      let start = at
      if at < bytes.count, bytes[at] == UInt8(ascii: "-") { at += 1 }
      let digits = at
      while at < bytes.count, (0x30...0x39).contains(bytes[at]) { at += 1 }
      guard at > digits else { throw ParseError(offset: start) }
      if at < bytes.count, bytes[at] == UInt8(ascii: ".") {
        at += 1
        let fraction = at
        while at < bytes.count, (0x30...0x39).contains(bytes[at]) { at += 1 }
        guard at > fraction else { throw ParseError(offset: at) }
      }
      if at < bytes.count, bytes[at] == UInt8(ascii: "e") || bytes[at] == UInt8(ascii: "E") {
        at += 1
        if at < bytes.count, bytes[at] == UInt8(ascii: "+") || bytes[at] == UInt8(ascii: "-") {
          at += 1
        }
        let power = at
        while at < bytes.count, (0x30...0x39).contains(bytes[at]) { at += 1 }
        guard at > power else { throw ParseError(offset: at) }
      }
      guard let value = Double(String(decoding: bytes[start..<at], as: UTF8.self)) else {
        throw ParseError(offset: start)
      }
      return value
    }

    mutating func hex4() throws -> UInt32 {
      guard at + 4 <= bytes.count,
        let value = UInt32(String(decoding: bytes[at..<at + 4], as: UTF8.self), radix: 16)
      else { throw ParseError(offset: at) }
      at += 4
      return value
    }

    mutating func string() throws -> String {
      at += 1
      var out: [UInt8] = []
      while true {
        guard at < bytes.count else { throw ParseError(offset: at) }
        let byte = bytes[at]
        if byte == UInt8(ascii: "\"") {
          at += 1
          return String(decoding: out, as: UTF8.self)
        }
        if byte != UInt8(ascii: "\\") {
          guard byte >= 0x20 else { throw ParseError(offset: at) }
          out.append(byte)
          at += 1
          continue
        }
        at += 1
        guard at < bytes.count else { throw ParseError(offset: at) }
        let escape = bytes[at]
        at += 1
        switch escape {
        case UInt8(ascii: "\""): out.append(0x22)
        case UInt8(ascii: "\\"): out.append(0x5C)
        case UInt8(ascii: "/"): out.append(0x2F)
        case UInt8(ascii: "b"): out.append(0x08)
        case UInt8(ascii: "f"): out.append(0x0C)
        case UInt8(ascii: "n"): out.append(0x0A)
        case UInt8(ascii: "r"): out.append(0x0D)
        case UInt8(ascii: "t"): out.append(0x09)
        case UInt8(ascii: "u"):
          var code = try hex4()
          // A surrogate pair joins into one scalar, and a lone surrogate reads as U+FFFD.
          if (0xD800...0xDBFF).contains(code), at + 6 <= bytes.count,
            bytes[at] == UInt8(ascii: "\\"), bytes[at + 1] == UInt8(ascii: "u")
          {
            let saved = at
            at += 2
            let low = try hex4()
            if (0xDC00...0xDFFF).contains(low) {
              code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
            } else {
              at = saved
            }
          }
          let scalar = Unicode.Scalar(code) ?? "\u{FFFD}"
          out.append(contentsOf: Array(String(Character(scalar)).utf8))
        default: throw ParseError(offset: at - 1)
        }
      }
    }
  }
}

extension JSON: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
  ExpressibleByFloatLiteral, ExpressibleByArrayLiteral
{
  public init(stringLiteral value: String) { self = .string(value) }
  public init(integerLiteral value: Int) { self = .number(Double(value)) }
  public init(booleanLiteral value: Bool) { self = .bool(value) }
  public init(floatLiteral value: Double) { self = .number(value) }
  public init(arrayLiteral elements: JSON...) { self = .array(elements) }
}
