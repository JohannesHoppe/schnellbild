import Foundation

/// GoPro's GPMF telemetry (github.com/gopro/gpmf-parser, README "GPMF Deeper
/// Dive"): key, length, value, big-endian, 32-bit aligned. The length is a
/// type character, a structure size (bytes per sample) and a repeat count
/// (samples); type 0 nests more KLV. Within a stream (`STRM`) the properties
/// before a key apply to it (`SCAL` divides, `TYPE` describes a `?`
/// structure). GPS: `GPS5` (latitude, longitude, altitude, 2D and 3D speed)
/// with `GPSU` (UTC time, "yymmddhhmmss.sss"), `GPSF` (fix: 0 none, 2 or 3)
/// and `GPSP` (dilution of precision × 100); `GPS9` (HERO11 on) carries per
/// sample also days since 2000, seconds since midnight, DOP and fix. `GPSA`
/// (HERO11 on, MAX2) names the altitude's datum: "MSLV", "height above Mean
/// Sea LeVel" (gpmf-parser issue #204, GoPro's maintainer). The
/// Karma drone writes its GPS as `GPRI` in a stream named "GPS RAW", which
/// the README doesn't describe; the stream states its form itself (gpmf-parser's
/// sample `karma.raw`: `TYPE` "JlllSSSSBB", `UNIT` "s", "deg", "deg", "m", …,
/// `SCAL` 1e6, 1e7, 1e7, 1000, …). Name, fields, order and scales are those
/// of MAVLink's `GPS_RAW_INT` (common.xml, its fields in wire order: time_usec,
/// lat, lon, alt in mm "Altitude (MSL)", eph, epv, vel, cog, fix_type,
/// satellites_visible), and the sample's altitude fits sea level (15.3 to
/// 16.6 m along a bluff whose top lies 16 to 18 m above it): the place, the
/// altitude above sea level and the fix (`GPS_FIX_TYPE`: 0 no GPS, 1 no fix,
/// 2 2D, 3 3D, higher better) are read. The time (since the drone started)
/// and eph / epv (HDOP and VDOP in MAVLink, metres in the stream's `UNIT`)
/// are not.
/// Huffman-compressed payloads (`#`) are skipped. A `SCAL` with more than one
/// value and not one per element is an error in gpmf-parser
/// (`GPMF_ScaledData`: `GPMF_ERROR_SCALE_COUNT`): the item gives no samples.
enum GPMF {
    /// One GPS sample.
    struct Fix: Equatable, Sendable {
        var point: GeoPoint
        var altitude: Double?
        /// UTC, when the sample or its payload says.
        var time: Date?
        /// 0 none, 2 two-dimensional, 3 three-dimensional (GPRI: also 1
        /// no fix, 4 and up better than 3D); nil unknown.
        var fix: Int?
        /// Dilution of precision (GPSP / 100, or GPS9's own).
        var dilution: Double?
        /// Its place among its stream's samples in the payload, and their
        /// number: the samples are spread evenly over the payload's time.
        var sample = 0
        var samples = 1
        /// The key of its stream's samples: `GPS5`, whose time is the stream's
        /// `GPSU` (sticky data, which GoPro's maintainer says is timed wrong
        /// in the first payloads of HERO10 and earlier, gpmf-parser issue
        /// #160) and whose altitude is the height above the WGS 84 ellipsoid
        /// (issue #4); `GPS9`, which times each sample itself; or the Karma
        /// drone's `GPRI`, untimed here, its altitude above sea level.
        var stream = "GPS5"
        /// Its stream's `GPSA`, the altitude's datum ("MSLV"); nil none.
        var datum: String?

        /// The altitude is above mean sea level: `GPS9` and `GPRI`, and
        /// `GPS5` where its stream's `GPSA` says "MSLV" (HERO11 on writes it
        /// for both streams); else above the WGS 84 ellipsoid.
        var isAboveSeaLevel: Bool { stream != "GPS5" || datum == "MSLV" }

        /// The time is the payload's `GPSU`, not the sample's own.
        var hasStreamTime: Bool { stream == "GPS5" }

        /// A 2D or 3D lock where the camera says.
        var isLocked: Bool { fix.map { $0 >= 2 } ?? true }

        /// Locked, with a dilution under 5 where it is known (GoPro: "under
        /// 500 is good" for GPSP).
        var isGood: Bool { isLocked && (dilution.map { $0 < 5 } ?? true) }
    }

    struct Item {
        let key: String
        let type: UInt8
        let structSize: Int
        let repeatCount: Int
        /// The data's range (without the padding).
        let data: Range<Int>
    }

    static let deepest = 8
    /// The keys of GPS samples.
    static let gpsKeys: Set<String> = ["GPS5", "GPS9", "GPRI"]
    static let largestItems = 200_000

    /// The KLV items between `range`'s bounds, one level.
    static func items(_ bytes: [UInt8], _ range: Range<Int>) -> [Item] {
        var found: [Item] = []
        var at = range.lowerBound
        let end = min(range.upperBound, bytes.count)
        while at <= end - 8, found.count < largestItems {
            guard let key = bytes.fourCC(at), key != "\0\0\0\0",
                  let type = bytes.u8(at + 4), let size = bytes.u8(at + 5), let repeatCount = bytes.u16(at + 6) else { break }
            let length = Int(size) * Int(repeatCount)
            guard length <= end - at - 8 else { break }
            found.append(Item(key: key, type: type, structSize: Int(size), repeatCount: Int(repeatCount), data: at + 8..<at + 8 + length))
            at += 8 + ((length + 3) & ~3)
        }
        return found
    }

    /// Every GPS sample in one payload (one MP4 sample of the track).
    static func fixes(in bytes: [UInt8]) -> [Fix] {
        var result: [Fix] = []
        collect(bytes, 0..<bytes.count, depth: 0, into: &result)
        return result
    }

    private static func collect(_ bytes: [UInt8], _ range: Range<Int>, depth: Int, into result: inout [Fix]) {
        guard depth < deepest else { return }
        let level = items(bytes, range)
        if level.contains(where: { gpsKeys.contains($0.key) }) {
            result += stream(bytes, level)
        }
        for item in level where item.type == 0 {
            collect(bytes, item.data, depth: depth + 1, into: &result)
        }
    }

    /// One stream's GPS samples, its properties applied in order.
    static func stream(_ bytes: [UInt8], _ level: [Item]) -> [Fix] {
        var scale: [Double] = []
        var structure: [UInt8]?
        var fixState: Int?
        var dilution: Double?
        var utc: Date?
        var datum: String?
        var result: [Fix] = []
        for item in level {
            switch item.key {
            case "SCAL":
                scale = numbers(bytes, item) ?? []
            case "TYPE":
                structure = expandType(Array(bytes[item.data]))
            case "GPSF":
                fixState = numbers(bytes, item)?.first.flatMap(whole)
            case "GPSP":
                dilution = numbers(bytes, item)?.first.flatMap { $0.isFinite ? $0 / 100 : nil }
            case "GPSU":
                utc = gpsTime(Array(bytes[item.data]))
            case "GPSA":
                datum = String(decoding: bytes[item.data].prefix { $0 != 0 }, as: UTF8.self)
            case "GPS5", "GPS9", "GPRI":
                let types: [UInt8]
                if item.type == UInt8(ascii: "?") {
                    guard let structure else { continue }
                    types = structure
                } else {
                    guard let size = typeSize(item.type), size > 0 else { continue }
                    types = Array(repeating: item.type, count: item.structSize / size)
                }
                // GPRI: its time first, then latitude, longitude and altitude
                let first = item.key == "GPRI" ? 1 : 0
                guard types.count >= first + 3, types.reduce(0, { $0 + (typeSize($1) ?? 1_000) }) == item.structSize else { continue }
                // One divisor for all, or one per element (gpmf-parser: else GPMF_ERROR_SCALE_COUNT)
                guard scale.count <= 1 || scale.count == types.count else { continue }
                for sample in 0..<item.repeatCount {
                    let start = item.data.lowerBound + sample * item.structSize
                    guard var values = decode(bytes, at: start, types: types) else { break }
                    var usable = true
                    for i in values.indices {
                        let divisor = scale.isEmpty ? 1 : (scale.count == 1 ? scale[0] : scale[i])
                        guard divisor != 0, divisor.isFinite else { usable = false; break }
                        values[i] /= divisor
                    }
                    let latitude = values[first], longitude = values[first + 1], altitude = values[first + 2]
                    guard usable, let point = GeoPoint(latitude: latitude, longitude: longitude),
                          !(latitude == 0 && longitude == 0) else { continue }
                    let streamTime: Date? = sample == 0 && item.key != "GPRI" ? utc : nil
                    var fix = Fix(point: point, altitude: altitude.isFinite ? altitude : nil,
                                  time: streamTime, fix: fixState, dilution: dilution,
                                  sample: sample, samples: item.repeatCount, stream: item.key, datum: datum)
                    if item.key == "GPS9", values.count >= 9 {
                        let days = values[5], seconds = values[6]
                        if days.isFinite, seconds.isFinite, days > 0, days < 100_000, seconds >= 0, seconds < 86_401 {
                            fix.time = Date(timeIntervalSinceReferenceDate: 0)
                                .addingTimeInterval(-31_622_400 + days * 86_400 + seconds)   // 2000-01-01 UTC
                        }
                        fix.dilution = values[7].isFinite ? values[7] : nil
                        fix.fix = whole(values[8])
                    }
                    if item.key == "GPRI", values.count >= 10 {
                        // GPS_RAW_INT's fix_type, after eph, epv, vel and cog
                        fix.fix = whole(values[8])
                    }
                    result.append(fix)
                }
            default:
                break
            }
        }
        return result
    }

    /// A whole number in Int's range, nil for anything else (NaN, ±∞, 1e300).
    static func whole(_ value: Double) -> Int? {
        guard value.isFinite, abs(value) < 1e15 else { return nil }
        return Int(value.rounded())
    }

    /// Bytes per value of a type character; nil for one not a number here.
    static func typeSize(_ type: UInt8) -> Int? {
        switch Character(Unicode.Scalar(type)) {
        case "b", "B", "c": return 1
        case "s", "S": return 2
        case "l", "L", "f", "q": return 4
        case "d", "j", "J", "Q": return 8
        default: return nil
        }
    }

    /// A `TYPE` string with GPMF's repeat syntax expanded ("l[3]S" → "lllS").
    static func expandType(_ text: [UInt8]) -> [UInt8]? {
        var result: [UInt8] = []
        var i = 0
        while i < text.count, result.count <= 255 {
            let c = text[i]
            if c == 0 { break }
            if c == UInt8(ascii: "[") {
                guard let last = result.last else { return nil }
                var j = i + 1, count = 0
                while j < text.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(text[j]), count < 256 {
                    count = count * 10 + Int(text[j] - UInt8(ascii: "0"))
                    j += 1
                }
                guard j < text.count, text[j] == UInt8(ascii: "]"), count >= 1 else { return nil }
                result += Array(repeating: last, count: min(count - 1, 255))
                i = j + 1
                continue
            }
            result.append(c)
            i += 1
        }
        return result.count <= 255 ? result : nil
    }

    /// The values of a simple item (`SCAL`, `GPSF`, `GPSP`): every sample's
    /// elements in order.
    static func numbers(_ bytes: [UInt8], _ item: Item) -> [Double]? {
        guard let size = typeSize(item.type), size > 0, item.structSize % size == 0 else { return nil }
        let perSample = item.structSize / size
        let count = min(perSample * item.repeatCount, 4_096)
        return decode(bytes, at: item.data.lowerBound, types: Array(repeating: item.type, count: count))
    }

    /// Values of the given types from `at` on; nil when they run past the end.
    static func decode(_ bytes: [UInt8], at start: Int, types: [UInt8]) -> [Double]? {
        var values: [Double] = []
        values.reserveCapacity(types.count)
        var at = start
        for type in types {
            let value: Double
            switch Character(Unicode.Scalar(type)) {
            case "b": guard let v = bytes.u8(at) else { return nil }; value = Double(Int8(bitPattern: v))
            case "B", "c": guard let v = bytes.u8(at) else { return nil }; value = Double(v)
            case "s": guard let v = bytes.u16(at) else { return nil }; value = Double(Int16(bitPattern: v))
            case "S": guard let v = bytes.u16(at) else { return nil }; value = Double(v)
            case "l": guard let v = bytes.u32(at) else { return nil }; value = Double(Int32(bitPattern: v))
            case "L": guard let v = bytes.u32(at) else { return nil }; value = Double(v)
            case "f": guard let v = bytes.u32(at) else { return nil }; value = Double(Float(bitPattern: v))
            case "q": guard let v = bytes.u32(at) else { return nil }; value = Double(Int32(bitPattern: v)) / 65_536
            case "d": guard let v = bytes.u64(at) else { return nil }; value = Double(bitPattern: v)
            case "j": guard let v = bytes.u64(at) else { return nil }; value = Double(Int64(bitPattern: v))
            case "J": guard let v = bytes.u64(at) else { return nil }; value = Double(v)
            case "Q": guard let v = bytes.u64(at) else { return nil }; value = Double(Int64(bitPattern: v)) / 4_294_967_296
            default: return nil
            }
            values.append(value)
            at += typeSize(type) ?? 1
        }
        return values
    }

    /// `GPSU`: "yymmddhhmmss.sss" in UTC, years 2000 to 2099.
    static func gpsTime(_ text: [UInt8]) -> Date? {
        guard text.count >= 12 else { return nil }
        let string = String(decoding: text.prefix(16), as: UTF8.self)
        let pattern = #"^(\d\d)(\d\d)(\d\d)(\d\d)(\d\d)(\d\d(?:\.\d{1,3})?)"#
        guard let match = string.range(of: pattern, options: .regularExpression) else { return nil }
        let digits = String(string[match])
        func int(_ from: Int, _ length: Int) -> Int? {
            let start = digits.index(digits.startIndex, offsetBy: from)
            return Int(digits[start..<digits.index(start, offsetBy: length)])
        }
        guard let year = int(0, 2), let month = int(2, 2), let day = int(4, 2), let hour = int(6, 2), let minute = int(8, 2),
              let seconds = Double(digits.dropFirst(10)), (1...12).contains(month), (1...31).contains(day),
              hour < 24, minute < 60, seconds < 61 else { return nil }
        var components = DateComponents(year: 2000 + year, month: month, day: day, hour: hour, minute: minute, second: 0)
        components.timeZone = TimeZone(identifier: "UTC")
        let calendar = Calendar(identifier: .gregorian)
        // A day the month doesn't have (31 February) is no time, not one rolled into the next month
        guard let base = calendar.date(from: components),
              calendar.dateComponents(in: TimeZone(identifier: "UTC")!, from: base).day == day else { return nil }
        return base.addingTimeInterval(seconds)
    }
}
