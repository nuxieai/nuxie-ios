import Foundation
#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
import NuxMachine
#endif

/// Host-supplied or machine-returned Primer runtime value.
public indirect enum NuxValue: Equatable, Hashable, Sendable {
    case bool(Bool)
    case number(Double)
    case string(String)
    case null
    /// Duration in whole milliseconds.
    case durationMilliseconds(Int64)
    /// Instant in whole milliseconds since the Unix epoch.
    case momentMilliseconds(Int64)
    case list([NuxValue])
    case record([String: NuxValue])

    /// Creates a duration value from seconds (rounded to nearest whole millisecond).
    public static func duration(seconds: TimeInterval) throws -> NuxValue {
        guard seconds.isFinite else {
            throw NuxError.invalidValue("Duration seconds must be finite")
        }
        let scaled = (seconds * 1_000.0).rounded()
        guard scaled >= Double(Int64.min), scaled < Double(Int64.max) else {
            throw NuxError.invalidValue("Duration seconds out of Int64 millisecond range")
        }
        return .durationMilliseconds(Int64(scaled))
    }

    /// Creates a moment value from a `Date` (floored to whole Unix epoch milliseconds).
    public static func moment(_ date: Date) throws -> NuxValue {
        let seconds = date.timeIntervalSince1970
        guard seconds.isFinite else {
            throw NuxError.invalidValue("Moment date must be finite")
        }
        let scaled = floor(seconds * 1_000.0)
        guard scaled >= Double(Int64.min), scaled < Double(Int64.max) else {
            throw NuxError.invalidValue("Moment date out of Int64 millisecond range")
        }
        return .momentMilliseconds(Int64(scaled))
    }

    /// Encodes this value into deterministic, RFC 8259 UTF-8 JSON compatible with
    /// `NuxMachineSession.setResourceJSON` (sorted keys, finite numbers only).
    public func toResourceJSON() throws -> String {
        var out = ""
        try appendJSON(into: &out, depth: 0)
        return out
    }

    private static let maxEncodingDepth = 64

    private func appendJSON(into out: inout String, depth: Int) throws {
        guard depth <= Self.maxEncodingDepth else {
            throw NuxError.invalidValue("NuxValue nesting depth exceeds \(Self.maxEncodingDepth)")
        }
        switch self {
        case .bool(let flag):
            out.append(flag ? "true" : "false")
        case .number(let value):
            guard value.isFinite else {
                throw NuxError.invalidValue("Non-finite number cannot be encoded to JSON")
            }
            if value == 0 {
                out.append("0")
            } else {
                out.append(String(value))
            }
        case .string(let text):
            Self.appendEscapedJSONString(text, into: &out)
        case .null:
            out.append("null")
        case .durationMilliseconds(let ms):
            out.append(String(ms))
        case .momentMilliseconds(let ms):
            out.append(String(ms))
        case .list(let items):
            out.append("[")
            for (index, item) in items.enumerated() {
                if index > 0 { out.append(",") }
                try item.appendJSON(into: &out, depth: depth + 1)
            }
            out.append("]")
        case .record(let fields):
            out.append("{")
            let sortedKeys = fields.keys.sorted { lhs, rhs in
                lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
            }
            for (index, key) in sortedKeys.enumerated() {
                if index > 0 { out.append(",") }
                Self.appendEscapedJSONString(key, into: &out)
                out.append(":")
                if let value = fields[key] {
                    try value.appendJSON(into: &out, depth: depth + 1)
                } else {
                    out.append("null")
                }
            }
            out.append("}")
        }
    }

    private static func appendEscapedJSONString(_ text: String, into out: inout String) {
        out.append("\"")
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x22: out.append("\\\"")
            case 0x5C: out.append("\\\\")
            case 0x08: out.append("\\b")
            case 0x0C: out.append("\\f")
            case 0x0A: out.append("\\n")
            case 0x0D: out.append("\\r")
            case 0x09: out.append("\\t")
            case 0x00...0x1F:
                out.append(String(format: "\\u%04x", scalar.value))
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        out.append("\"")
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst) && NUX_MACHINE_ENABLED && canImport(NuxMachine) && (!targetEnvironment(simulator) || arch(arm64) || NUX_MACHINE_SIM_X86_64)
package extension NuxValue {
    init(machineArgument value: NuxMachineArgumentValue) {
        switch value {
        case .bool(let flag):
            self = .bool(flag)
        case .number(let number):
            self = .number(number)
        case .text(let text):
            self = .string(text)
        case .enumeration(let word):
            self = .string(word)
        case .nothing:
            self = .null
        case .duration(let ms):
            self = .durationMilliseconds(ms)
        case .moment(let ms):
            self = .momentMilliseconds(ms)
        case .list(let items):
            self = .list(items.map(NuxValue.init(machineArgument:)))
        case .shape(let fields):
            var dict: [String: NuxValue] = [:]
            dict.reserveCapacity(fields.count)
            for field in fields {
                dict[field.name] = NuxValue(machineArgument: field.value)
            }
            self = .record(dict)
        }
    }

    func toMachineArgument() throws -> NuxMachineArgumentValue {
        switch self {
        case .bool(let flag):
            return .bool(flag)
        case .number(let number):
            guard number.isFinite else {
                throw NuxError.invalidValue("Non-finite number cannot be bridged to NuxMachine")
            }
            return .number(number)
        case .string(let text):
            return .text(text)
        case .null:
            return .nothing
        case .durationMilliseconds(let ms):
            return .duration(ms)
        case .momentMilliseconds(let ms):
            return .moment(ms)
        case .list(let items):
            return .list(try items.map { try $0.toMachineArgument() })
        case .record(let fields):
            let sorted = fields.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            let machineFields = try sorted.map { key -> NuxMachineField in
                let value = fields[key] ?? .null
                return NuxMachineField(name: key, value: try value.toMachineArgument())
            }
            return .shape(machineFields)
        }
    }
}
#endif
