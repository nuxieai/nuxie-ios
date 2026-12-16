import Foundation

/// Result of scanning a `/v1/sync` or `/v1/published` response for duplicate JSON
/// keys and catalog nesting depth violations.
package enum CatalogDuplicateKeyScan: Equatable, Sendable {
    /// No duplicate keys or depth violations appeared in the outer response/catalog
    /// envelope. Any malformed `experiences[i]` row (duplicate key or over-depth)
    /// has been replaced with `null` in `sanitizedData` BEFORE JSON decoding so
    /// Foundation's decoder never rejects valid siblings or `/v1/sync` facts/ACKs.
    case valid(sanitizedData: Data)
    /// A duplicate key (or syntax / envelope-depth violation) appeared outside `experiences[]`.
    case envelopeDuplicate
}

/// Strict RFC 8259 duplicate-key, encoding, raw-integer, and depth scanner for raw JSON bytes.
///
/// Foundation's `JSONDecoder` silently keeps the last value when a JSON object
/// repeats a member name (including Unicode-escaped equivalents such as `"a"`
/// vs `"\u0061"`), and `JSONSerialization` coerces `1.0` / `1e0` / booleans to
/// `NSNumber`. Keys are compared by raw decoded UTF-8 bytes (never Unicode
/// canonical equivalence) using uniquely owned frame storage so scanning runs
/// in linear `O(n)` time.
package enum StrictJSONDuplicateKeyChecker {
    private static let catalogDepthLimit = 64
    private static let envelopeDepthLimit = 512
    private static let publishedKeyBytes = Data("published".utf8)
    private static let experiencesKeyBytes = Data("experiences".utf8)
    private static let nullBytes: [UInt8] = [0x6E, 0x75, 0x6C, 0x6C] // "null"

    private enum ObjectState: UInt8 {
        case afterOpen
        case afterKey
        case afterColon
        case afterValue
        case afterComma
    }

    private enum ArrayState: UInt8 {
        case afterOpen
        case afterValue
        case afterComma
    }

    private enum OverflowState: UInt8 {
        case objAfterOpen
        case objAfterKey
        case objAfterColon
        case objAfterValue
        case objAfterComma
        case arrAfterOpen
        case arrAfterValue
        case arrAfterComma
    }

    private final class ObjectFrame {
        var keys: Set<Data> = []
        var state: ObjectState = .afterOpen
        var activeKey: Data?
    }

    private final class ArrayFrame {
        let isExperiencesArray: Bool
        var state: ArrayState = .afterOpen
        init(isExperiencesArray: Bool) {
            self.isExperiencesArray = isExperiencesArray
        }
    }

    private enum Frame {
        case object(ObjectFrame)
        case array(ArrayFrame)
    }

    /// Validates that `data` is strict NUL-free UTF-8 JSON with no duplicate
    /// object keys and returns BOM-free UTF-8 bytes for `JSONDecoder`.
    package static func validatedUTF8JSON(in data: Data) -> Data? {
        switch scan(in: data, isolateExperiencesMode: .none) {
        case .valid(let sanitized):
            return sanitized
        case .envelopeDuplicate:
            return nil
        }
    }

    package static func hasDuplicateKeys(in data: Data) -> Bool {
        validatedUTF8JSON(in: data) == nil
    }

    /// Validates that `data` is strict BOM-free, NUL-free UTF-8 JSON with no
    /// duplicate object keys, and additionally rejects floating-point or
    /// exponential number literals (`1.0`, `1e2`) on integer-typed manifest keys
    /// (`version`, `sizeBytes`, `planFormat`, `engineApi`).
    package static func validatedStrictManifestJSON(in data: Data) -> Data? {
        guard let bytes = validatedUTF8JSON(in: data) else {
            return nil
        }
        // Reject UTF-8 BOM on signed/standalone manifests (`nux-bundle-verify` rejects BOM).
        if data.count >= 3, data[data.startIndex] == 0xEF,
           data[data.index(data.startIndex, offsetBy: 1)] == 0xBB,
           data[data.index(data.startIndex, offsetBy: 2)] == 0xBF {
            return nil
        }
        guard hasStrictIntegerTokensForManifestFields(in: bytes) else {
            return nil
        }
        return bytes
    }

    /// Scans a `/v1/sync` (`insidePublishedObject: true`) or `/v1/published`
    /// (`insidePublishedObject: false`) payload.
    package static func scanCatalog(
        in data: Data,
        insidePublishedObject: Bool
    ) -> CatalogDuplicateKeyScan {
        scan(
            in: data,
            isolateExperiencesMode: insidePublishedObject ? .syncPublished : .rootPublished
        )
    }

    private enum IsolateExperiencesMode {
        case none
        case rootPublished
        case syncPublished
    }

    private struct ScannedString {
        let start: Int
        let end: Int
        let hasEscape: Bool
        let hasLoneSurrogate: Bool
    }

    private static func hexDigitValue(_ byte: UInt8) -> UInt16? {
        switch byte {
        case 0x30...0x39: return UInt16(byte - 0x30)
        case 0x41...0x46: return UInt16(byte - 0x41 + 10)
        case 0x61...0x66: return UInt16(byte - 0x61 + 10)
        default: return nil
        }
    }

    private static func parseHex4(_ bytes: [UInt8], at offset: Int) -> UInt16? {
        guard offset + 4 <= bytes.count,
              let h0 = hexDigitValue(bytes[offset]),
              let h1 = hexDigitValue(bytes[offset + 1]),
              let h2 = hexDigitValue(bytes[offset + 2]),
              let h3 = hexDigitValue(bytes[offset + 3]) else {
            return nil
        }
        return (h0 << 12) | (h1 << 8) | (h2 << 4) | h3
    }

    private static func scanJSONString(
        _ bytes: [UInt8],
        index: inout Int
    ) -> ScannedString? {
        let start = index
        guard start < bytes.count, bytes[start] == 0x22 else { return nil }
        index += 1
        var hasEscape = false
        var hasLoneSurrogate = false
        while index < bytes.count {
            let c = bytes[index]
            if c < 0x20 { return nil }
            if c == 0x22 {
                index += 1
                return ScannedString(
                    start: start,
                    end: index,
                    hasEscape: hasEscape,
                    hasLoneSurrogate: hasLoneSurrogate
                )
            }
            if c == 0x5C { // '\\'
                hasEscape = true
                index += 1
                guard index < bytes.count else { return nil }
                let esc = bytes[index]
                index += 1
                switch esc {
                case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
                    continue
                case 0x75: // 'u'
                    guard let codeUnit = parseHex4(bytes, at: index) else { return nil }
                    index += 4
                    if (0xD800...0xDBFF).contains(codeUnit) {
                        if index + 6 <= bytes.count,
                           bytes[index] == 0x5C,
                           bytes[index + 1] == 0x75,
                           let low = parseHex4(bytes, at: index + 2),
                           (0xDC00...0xDFFF).contains(low) {
                            index += 6
                        } else {
                            hasLoneSurrogate = true
                        }
                    } else if (0xDC00...0xDFFF).contains(codeUnit) {
                        hasLoneSurrogate = true
                    }
                default:
                    return nil
                }
                continue
            }
            index += 1
        }
        return nil
    }

    private static func isJSONDelimiter(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
            || byte == 0x2C || byte == 0x7D || byte == 0x5D
    }

    private static func scanJSONPrimitive(
        _ bytes: [UInt8],
        index: inout Int
    ) -> Bool {
        guard index < bytes.count else { return false }
        let b = bytes[index]
        if b == 0x74 { // "true"
            guard index + 4 <= bytes.count,
                  bytes[index + 1] == 0x72,
                  bytes[index + 2] == 0x75,
                  bytes[index + 3] == 0x65 else { return false }
            index += 4
            return index == bytes.count || isJSONDelimiter(bytes[index])
        }
        if b == 0x66 { // "false"
            guard index + 5 <= bytes.count,
                  bytes[index + 1] == 0x61,
                  bytes[index + 2] == 0x6C,
                  bytes[index + 3] == 0x73,
                  bytes[index + 4] == 0x65 else { return false }
            index += 5
            return index == bytes.count || isJSONDelimiter(bytes[index])
        }
        if b == 0x6E { // "null"
            guard index + 4 <= bytes.count,
                  bytes[index + 1] == 0x75,
                  bytes[index + 2] == 0x6C,
                  bytes[index + 3] == 0x6C else { return false }
            index += 4
            return index == bytes.count || isJSONDelimiter(bytes[index])
        }
        var cursor = index
        if bytes[cursor] == 0x2D { // '-'
            cursor += 1
            guard cursor < bytes.count else { return false }
        }
        let firstDigit = bytes[cursor]
        if firstDigit == 0x30 { // '0'
            cursor += 1
            if cursor < bytes.count, (0x30...0x39).contains(bytes[cursor]) {
                return false
            }
        } else if (0x31...0x39).contains(firstDigit) {
            cursor += 1
            while cursor < bytes.count, (0x30...0x39).contains(bytes[cursor]) {
                cursor += 1
            }
        } else {
            return false
        }
        if cursor < bytes.count, bytes[cursor] == 0x2E { // '.'
            cursor += 1
            let fracStart = cursor
            while cursor < bytes.count, (0x30...0x39).contains(bytes[cursor]) {
                cursor += 1
            }
            guard cursor > fracStart else { return false }
        }
        if cursor < bytes.count, (bytes[cursor] == 0x65 || bytes[cursor] == 0x45) { // 'e' / 'E'
            cursor += 1
            if cursor < bytes.count, (bytes[cursor] == 0x2B || bytes[cursor] == 0x2D) {
                cursor += 1
            }
            let expStart = cursor
            while cursor < bytes.count, (0x30...0x39).contains(bytes[cursor]) {
                cursor += 1
            }
            guard cursor > expStart else { return false }
        }
        index = cursor
        return index == bytes.count || isJSONDelimiter(bytes[index])
    }

    private static let strictPositiveIntegerKeys: Set<Data> = [
        Data("version".utf8),
    ]
    private static let strictNonNegativeIntegerKeys: Set<Data> = [
        Data("sizeBytes".utf8),
        Data("planFormat".utf8),
        Data("engineApi".utf8),
    ]

    private static func decodeKeyBytes(_ bytes: [UInt8], scanned: ScannedString) -> Data? {
        if !scanned.hasEscape {
            return Data(bytes[(scanned.start + 1)..<(scanned.end - 1)])
        }
        var wrapped = Data([0x5B])
        wrapped.append(contentsOf: bytes[scanned.start..<scanned.end])
        wrapped.append(0x5D)
        guard let decodedArr = try? JSONDecoder().decode([String].self, from: wrapped),
              let decodedKey = decodedArr.first else {
            return nil
        }
        return Data(decodedKey.utf8)
    }

    /// Walks already-validated RFC 8259 JSON and ensures that manifest integer
    /// fields use raw integer grammar (`^[1-9][0-9]*$` for `version` at root;
    /// `^(0|[1-9][0-9]*)$` for `sizeBytes`, `planFormat`, `engineApi`), rejecting
    /// float/exponent forms (`1.0`, `1e0`) or booleans/strings where integers are required.
    private static func hasStrictIntegerTokensForManifestFields(in data: Data) -> Bool {
        let bytes = [UInt8](data)
        var index = 0

        enum Container {
            case object(expectingKey: Bool, currentKey: Data?)
            case array
        }
        var stack: [Container] = []

        func manifestIntegerRule(key: Data?) -> Bool? {
            guard let key else { return nil }
            if stack.count == 1, strictPositiveIntegerKeys.contains(key) {
                return true
            }
            if strictNonNegativeIntegerKeys.contains(key) {
                // Only inspect manifest-owned containers (not compiler.version etc.)
                return false
            }
            return nil
        }

        while index < bytes.count {
            let b = bytes[index]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                index += 1
                continue
            }
            if b == 0x7B { // '{'
                stack.append(.object(expectingKey: true, currentKey: nil))
                index += 1
                continue
            }
            if b == 0x7D { // '}'
                if !stack.isEmpty { stack.removeLast() }
                index += 1
                continue
            }
            if b == 0x5B { // '['
                stack.append(.array)
                index += 1
                continue
            }
            if b == 0x5D { // ']'
                if !stack.isEmpty { stack.removeLast() }
                index += 1
                continue
            }
            if b == 0x3A { // ':'
                if case .object(_, let key) = stack.last {
                    stack[stack.count - 1] = .object(expectingKey: false, currentKey: key)
                }
                index += 1
                continue
            }
            if b == 0x2C { // ','
                if case .object = stack.last {
                    stack[stack.count - 1] = .object(expectingKey: true, currentKey: nil)
                }
                index += 1
                continue
            }
            if b == 0x22 { // '"'
                guard let scanned = scanJSONString(bytes, index: &index) else { return false }
                if case .object(true, _) = stack.last {
                    guard let keyBytes = decodeKeyBytes(bytes, scanned: scanned) else { return false }
                    stack[stack.count - 1] = .object(expectingKey: false, currentKey: keyBytes)
                } else if case .object(false, let key) = stack.last,
                          manifestIntegerRule(key: key) != nil {
                    // String token in an integer-only field (e.g. "version": "1")
                    return false
                }
                continue
            }
            let tokenStart = index
            guard scanJSONPrimitive(bytes, index: &index) else { return false }
            let tokenSlice = bytes[tokenStart..<index]
            if case .object(false, let key) = stack.last,
               let positiveOnly = manifestIntegerRule(key: key) {
                // Allow explicit `null` for optional `minRuntime.planFormat` / `minRuntime.engineApi`
                if !positiveOnly,
                   tokenSlice.elementsEqual(nullBytes),
                   key != Data("sizeBytes".utf8) {
                    continue
                }
                if positiveOnly {
                    guard let first = tokenSlice.first,
                          (0x31...0x39).contains(first),
                          tokenSlice.allSatisfy({ (0x30...0x39).contains($0) }) else {
                        return false
                    }
                } else {
                    guard let first = tokenSlice.first else { return false }
                    if first == 0x30 {
                        guard tokenSlice.count == 1 else { return false }
                    } else if (0x31...0x39).contains(first) {
                        guard tokenSlice.allSatisfy({ (0x30...0x39).contains($0) }) else { return false }
                    } else {
                        return false
                    }
                }
            }
        }
        return true
    }

    private static func scan(
        in data: Data,
        isolateExperiencesMode: IsolateExperiencesMode
    ) -> CatalogDuplicateKeyScan {
        let bytes = [UInt8](data)
        guard !bytes.contains(0), String(data: data, encoding: .utf8) != nil else {
            return .envelopeDuplicate
        }
        var index = 0
        var bomOffset = 0
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            index = 3
            bomOffset = 3
        }
        var stack: [Frame] = []
        var overflowStack: [OverflowState] = []
        var rootCompleted = false
        var publishedObjectDepth: Int?
        var experiencesArrayDepth: Int?
        var elementStart: Int?
        var elementEnd = 0
        var elementRejected = false
        var rejectedSpans: [(Int, Int)] = []

        func expectsValue() -> Bool {
            if let top = overflowStack.last {
                return top == .objAfterColon || top == .arrAfterOpen || top == .arrAfterComma
            }
            guard let top = stack.last else {
                return !rootCompleted
            }
            switch top {
            case .object(let obj):
                return obj.state == .afterColon
            case .array(let arr):
                return arr.state == .afterOpen || arr.state == .afterComma
            }
        }

        func markExperiencesElementStartIfAtBoundary(_ offset: Int) {
            if overflowStack.isEmpty,
               let expDepth = experiencesArrayDepth,
               stack.count - 1 == expDepth,
               elementStart == nil {
                elementStart = offset
            }
        }

        func completeValue(at endIndex: Int) -> Bool {
            if !overflowStack.isEmpty {
                let lastIdx = overflowStack.count - 1
                switch overflowStack[lastIdx] {
                case .objAfterColon:
                    overflowStack[lastIdx] = .objAfterValue
                    return true
                case .arrAfterOpen, .arrAfterComma:
                    overflowStack[lastIdx] = .arrAfterValue
                    return true
                default:
                    return false
                }
            }
            guard let top = stack.last else {
                guard !rootCompleted else { return false }
                rootCompleted = true
                return true
            }
            switch top {
            case .object(let obj):
                guard obj.state == .afterColon else { return false }
                obj.state = .afterValue
                return true
            case .array(let arr):
                guard arr.state == .afterOpen || arr.state == .afterComma else { return false }
                arr.state = .afterValue
                if arr.isExperiencesArray {
                    elementEnd = endIndex
                }
                return true
            }
        }

        while index < bytes.count {
            let b = bytes[index]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D {
                index += 1
                continue
            }

            if b == 0x7B { // '{'
                guard expectsValue() else { return .envelopeDuplicate }
                markExperiencesElementStartIfAtBoundary(index)
                if !overflowStack.isEmpty {
                    overflowStack.append(.objAfterOpen)
                    index += 1
                    continue
                }
                let enteringPublishedObject: Bool
                switch isolateExperiencesMode {
                case .none:
                    enteringPublishedObject = false
                case .rootPublished:
                    enteringPublishedObject = stack.isEmpty
                case .syncPublished:
                    if stack.count == 1,
                       case .object(let root) = stack[0],
                       root.activeKey == publishedKeyBytes {
                        enteringPublishedObject = true
                    } else {
                        enteringPublishedObject = false
                    }
                }
                if experiencesArrayDepth != nil, let pubDepth = publishedObjectDepth {
                    if (stack.count - pubDepth) >= catalogDepthLimit {
                        elementRejected = true
                        overflowStack.append(.objAfterOpen)
                        index += 1
                        continue
                    }
                } else if let pubDepth = publishedObjectDepth {
                    guard (stack.count - pubDepth) < catalogDepthLimit else {
                        return .envelopeDuplicate
                    }
                } else if isolateExperiencesMode == .none {
                    guard stack.count < catalogDepthLimit else {
                        return .envelopeDuplicate
                    }
                } else {
                    guard stack.count < envelopeDepthLimit else {
                        return .envelopeDuplicate
                    }
                }
                if enteringPublishedObject {
                    publishedObjectDepth = stack.count
                }
                stack.append(.object(ObjectFrame()))
                index += 1
                continue
            }

            if b == 0x7D { // '}'
                if let top = overflowStack.last {
                    guard top == .objAfterOpen || top == .objAfterValue else {
                        return .envelopeDuplicate
                    }
                    overflowStack.removeLast()
                    index += 1
                    guard completeValue(at: index) else { return .envelopeDuplicate }
                    continue
                }
                guard case .object(let obj) = stack.last,
                      obj.state == .afterOpen || obj.state == .afterValue else {
                    return .envelopeDuplicate
                }
                if publishedObjectDepth == stack.count - 1 {
                    publishedObjectDepth = nil
                }
                stack.removeLast()
                index += 1
                guard completeValue(at: index) else { return .envelopeDuplicate }
                continue
            }

            if b == 0x5B { // '['
                guard expectsValue() else { return .envelopeDuplicate }
                markExperiencesElementStartIfAtBoundary(index)
                if !overflowStack.isEmpty {
                    overflowStack.append(.arrAfterOpen)
                    index += 1
                    continue
                }
                if let pubDepth = publishedObjectDepth, experiencesArrayDepth != nil {
                    if (stack.count - pubDepth) >= catalogDepthLimit {
                        elementRejected = true
                        overflowStack.append(.arrAfterOpen)
                        index += 1
                        continue
                    }
                } else if let pubDepth = publishedObjectDepth {
                    guard (stack.count - pubDepth) < catalogDepthLimit else {
                        return .envelopeDuplicate
                    }
                } else if isolateExperiencesMode == .none {
                    guard stack.count < catalogDepthLimit else {
                        return .envelopeDuplicate
                    }
                } else {
                    guard stack.count < envelopeDepthLimit else {
                        return .envelopeDuplicate
                    }
                }
                let isExperiences: Bool
                switch isolateExperiencesMode {
                case .none:
                    isExperiences = false
                case .rootPublished:
                    if stack.count == 1,
                       case .object(let root) = stack[0],
                       root.activeKey == experiencesKeyBytes {
                        isExperiences = true
                    } else {
                        isExperiences = false
                    }
                case .syncPublished:
                    if stack.count == 2,
                       case .object(let root) = stack[0],
                       root.activeKey == publishedKeyBytes,
                       case .object(let pub) = stack[1],
                       pub.activeKey == experiencesKeyBytes {
                        isExperiences = true
                    } else {
                        isExperiences = false
                    }
                }
                if isExperiences {
                    experiencesArrayDepth = stack.count
                    elementStart = nil
                    elementEnd = 0
                    elementRejected = false
                }
                stack.append(.array(ArrayFrame(isExperiencesArray: isExperiences)))
                index += 1
                continue
            }

            if b == 0x5D { // ']'
                if let top = overflowStack.last {
                    guard top == .arrAfterOpen || top == .arrAfterValue else {
                        return .envelopeDuplicate
                    }
                    overflowStack.removeLast()
                    index += 1
                    guard completeValue(at: index) else { return .envelopeDuplicate }
                    continue
                }
                guard case .array(let arr) = stack.last,
                      arr.state == .afterOpen || arr.state == .afterValue else {
                    return .envelopeDuplicate
                }
                if arr.isExperiencesArray {
                    if elementRejected, let start = elementStart, elementEnd > start {
                        rejectedSpans.append((start, elementEnd))
                    }
                    experiencesArrayDepth = nil
                    elementStart = nil
                    elementEnd = 0
                    elementRejected = false
                }
                stack.removeLast()
                index += 1
                guard completeValue(at: index) else { return .envelopeDuplicate }
                continue
            }

            if b == 0x3A { // ':'
                if !overflowStack.isEmpty {
                    let lastIdx = overflowStack.count - 1
                    guard overflowStack[lastIdx] == .objAfterKey else {
                        return .envelopeDuplicate
                    }
                    overflowStack[lastIdx] = .objAfterColon
                    index += 1
                    continue
                }
                guard case .object(let obj) = stack.last, obj.state == .afterKey else {
                    return .envelopeDuplicate
                }
                obj.state = .afterColon
                index += 1
                continue
            }

            if b == 0x2C { // ','
                if !overflowStack.isEmpty {
                    let lastIdx = overflowStack.count - 1
                    switch overflowStack[lastIdx] {
                    case .objAfterValue:
                        overflowStack[lastIdx] = .objAfterComma
                    case .arrAfterValue:
                        overflowStack[lastIdx] = .arrAfterComma
                    default:
                        return .envelopeDuplicate
                    }
                    index += 1
                    continue
                }
                if case .object(let obj) = stack.last {
                    guard obj.state == .afterValue else { return .envelopeDuplicate }
                    obj.state = .afterComma
                    obj.activeKey = nil
                    index += 1
                    continue
                }
                if case .array(let arr) = stack.last {
                    guard arr.state == .afterValue else { return .envelopeDuplicate }
                    if arr.isExperiencesArray {
                        if elementRejected, let start = elementStart, elementEnd > start {
                            rejectedSpans.append((start, elementEnd))
                        }
                        elementStart = nil
                        elementEnd = 0
                        elementRejected = false
                    }
                    arr.state = .afterComma
                    index += 1
                    continue
                }
                return .envelopeDuplicate
            }

            if b == 0x22 { // '"'
                if !overflowStack.isEmpty {
                    let lastIdx = overflowStack.count - 1
                    let top = overflowStack[lastIdx]
                    if top == .objAfterOpen || top == .objAfterComma {
                        guard scanJSONString(bytes, index: &index) != nil else {
                            return .envelopeDuplicate
                        }
                        overflowStack[lastIdx] = .objAfterKey
                        continue
                    }
                    guard expectsValue() else { return .envelopeDuplicate }
                    guard scanJSONString(bytes, index: &index) != nil else {
                        return .envelopeDuplicate
                    }
                    guard completeValue(at: index) else { return .envelopeDuplicate }
                    continue
                }

                if case .object(let obj) = stack.last,
                   obj.state == .afterOpen || obj.state == .afterComma {
                    guard let scanned = scanJSONString(bytes, index: &index) else {
                        return .envelopeDuplicate
                    }
                    if scanned.hasLoneSurrogate {
                        if experiencesArrayDepth != nil {
                            elementRejected = true
                            obj.activeKey = nil
                            obj.state = .afterKey
                            continue
                        }
                        return .envelopeDuplicate
                    }
                    guard let keyBytes = decodeKeyBytes(bytes, scanned: scanned) else {
                        if experiencesArrayDepth != nil {
                            elementRejected = true
                            obj.activeKey = nil
                            obj.state = .afterKey
                            continue
                        }
                        return .envelopeDuplicate
                    }
                    obj.activeKey = keyBytes
                    obj.state = .afterKey
                    if !obj.keys.insert(keyBytes).inserted {
                        if experiencesArrayDepth != nil {
                            elementRejected = true
                        } else {
                            return .envelopeDuplicate
                        }
                    }
                    continue
                }

                guard expectsValue() else { return .envelopeDuplicate }
                markExperiencesElementStartIfAtBoundary(index)
                guard let scanned = scanJSONString(bytes, index: &index) else {
                    return .envelopeDuplicate
                }
                if scanned.hasLoneSurrogate {
                    if experiencesArrayDepth != nil {
                        elementRejected = true
                    } else {
                        return .envelopeDuplicate
                    }
                }
                guard completeValue(at: index) else { return .envelopeDuplicate }
                continue
            }

            guard expectsValue() else { return .envelopeDuplicate }
            markExperiencesElementStartIfAtBoundary(index)
            guard scanJSONPrimitive(bytes, index: &index) else {
                return .envelopeDuplicate
            }
            guard completeValue(at: index) else { return .envelopeDuplicate }
        }

        guard rootCompleted, stack.isEmpty, overflowStack.isEmpty else {
            return .envelopeDuplicate
        }
        if rejectedSpans.isEmpty {
            return .valid(sanitizedData: bomOffset == 0 ? data : Data(bytes[bomOffset...]))
        }
        var sanitized = Data(capacity: bytes.count - bomOffset)
        var cursor = bomOffset
        for (start, end) in rejectedSpans {
            if start > cursor {
                sanitized.append(contentsOf: bytes[cursor..<start])
            }
            sanitized.append(contentsOf: nullBytes)
            cursor = end
        }
        if cursor < bytes.count {
            sanitized.append(contentsOf: bytes[cursor..<bytes.count])
        }
        return .valid(sanitizedData: sanitized)
    }
}
