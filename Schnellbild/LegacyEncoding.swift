import Foundation

/// A Windows code page a ZIP entry's name is read in: through
/// CoreFoundation's encoding for it, or, for CP720, which CoreFoundation
/// has no encoding for, through `CP720`.
struct LegacyEncoding: Equatable, Sendable {
    /// The Windows code page number (54936 where GB 18030 stands for 936).
    let page: UInt32
    private let encoding: String.Encoding?

    /// nil for a code page neither CoreFoundation nor the app decodes.
    init?(windowsCodePage page: UInt32) {
        self.page = page
        if page == CP720.page {
            encoding = nil
            return
        }
        let cf = CFStringConvertWindowsCodepageToEncoding(page)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    /// The name in this code page; nil when the bytes aren't valid in it.
    func decode(_ bytes: Data) -> String? {
        guard let encoding else { return CP720.decode(bytes) }
        return String(data: bytes, encoding: encoding)
    }
}

/// IBM/Microsoft code page 720, "Arabic - Transparent ASMO" (DOS-720), the
/// OEM code page Windows gives Arabic, Persian, Urdu and the other
/// languages written in Arabic script. Bytes below 0x80 are ASCII; the
/// table holds 0x80 … 0xFF, the MBTABLE of Microsoft's `CodpageFiles/720.txt`
/// ("Windows Supported Code Page Data Files.zip", SHA-256 5074e6dd…b125a),
/// which Wine's `nls/c_720.nls` and ICU's `windows-720-2000.ucm` give
/// byte for byte the same. Every byte has its own character, so distinct
/// names stay distinct.
enum CP720 {
    static let page: UInt32 = 720

    /// 0x80 … 0xFF, eight bytes a row.
    static let rows: [String] = [
        "\u{0080}\u{0081}\u{00E9}\u{00E2}\u{0084}\u{00E0}\u{0086}\u{00E7}",
        "\u{00EA}\u{00EB}\u{00E8}\u{00EF}\u{00EE}\u{008D}\u{008E}\u{008F}",
        "\u{0090}\u{0651}\u{0652}\u{00F4}\u{00A4}\u{0640}\u{00FB}\u{00F9}",
        "\u{0621}\u{0622}\u{0623}\u{0624}\u{00A3}\u{0625}\u{0626}\u{0627}",
        "\u{0628}\u{0629}\u{062A}\u{062B}\u{062C}\u{062D}\u{062E}\u{062F}",
        "\u{0630}\u{0631}\u{0632}\u{0633}\u{0634}\u{0635}\u{00AB}\u{00BB}",
        "\u{2591}\u{2592}\u{2593}\u{2502}\u{2524}\u{2561}\u{2562}\u{2556}",
        "\u{2555}\u{2563}\u{2551}\u{2557}\u{255D}\u{255C}\u{255B}\u{2510}",
        "\u{2514}\u{2534}\u{252C}\u{251C}\u{2500}\u{253C}\u{255E}\u{255F}",
        "\u{255A}\u{2554}\u{2569}\u{2566}\u{2560}\u{2550}\u{256C}\u{2567}",
        "\u{2568}\u{2564}\u{2565}\u{2559}\u{2558}\u{2552}\u{2553}\u{256B}",
        "\u{256A}\u{2518}\u{250C}\u{2588}\u{2584}\u{258C}\u{2590}\u{2580}",
        "\u{0636}\u{0637}\u{0638}\u{0639}\u{063A}\u{0641}\u{00B5}\u{0642}",
        "\u{0643}\u{0644}\u{0645}\u{0646}\u{0647}\u{0648}\u{0649}\u{064A}",
        "\u{2261}\u{064B}\u{064C}\u{064D}\u{064E}\u{064F}\u{0650}\u{2248}",
        "\u{00B0}\u{2219}\u{00B7}\u{221A}\u{207F}\u{00B2}\u{25A0}\u{00A0}",
    ]

    /// The characters of 0x80 … 0xFF in order (128).
    static let high: [Unicode.Scalar] = rows.flatMap { Array($0.unicodeScalars) }

    /// Every byte decodes, so this never fails.
    static func decode(_ bytes: Data) -> String {
        var scalars = String.UnicodeScalarView()
        for byte in bytes {
            scalars.append(byte < 0x80 ? Unicode.Scalar(byte) : high[Int(byte) - 0x80])
        }
        return String(scalars)
    }
}
