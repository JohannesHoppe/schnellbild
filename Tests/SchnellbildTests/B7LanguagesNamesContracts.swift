import XCTest
import UniformTypeIdentifiers
@testable import OfflineMap
@testable import Schnellbild
import VLCFrames

/// The rows of docs/mapping/B7-languages-names.md, each checked through the app's own
/// code for every variant it names (see Contract).
enum B7Contracts {
    static let rows: [Contract] = plurals + trackLanguages + codePages + volumes + downloads + store + map

    // MARK: Sources and helpers

    static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    static let localization = repository.appendingPathComponent("Resources/Localization")

    static let languages = ["en", "de", "fr", "es", "it", "pt-BR", "nl", "pl", "sv", "da", "nb", "fi", "cs", "tr",
                            "ru", "uk", "ja", "ko", "zh-Hans", "zh-Hant"]

    /// CLDR 49 `plurals.xml`, cardinal: per language each category whole
    /// numbers fall in, with numbers from its `@integer` samples.
    static let cldrWholeNumbers: [String: [String: [Int]]] = {
        let oneOther: [String: [Int]] = ["one": [1], "other": [0, 2, 16, 100, 1000]]
        let frPt: [String: [Int]] = ["one": [0, 1], "many": [1_000_000], "other": [2, 17, 100, 1000]]
        let itEs: [String: [Int]] = ["one": [1], "many": [1_000_000], "other": [0, 2, 16, 100, 1000]]
        let ruUk: [String: [Int]] = ["one": [1, 21, 101], "few": [2, 4, 22, 102], "many": [0, 5, 11, 14, 19, 100]]
        let otherOnly: [String: [Int]] = ["other": [0, 1, 2, 15, 100]]
        return ["en": oneOther, "de": oneOther, "fi": oneOther, "nl": oneOther, "sv": oneOther, "da": oneOther,
                "nb": oneOther, "tr": oneOther, "fr": frPt, "pt-BR": frPt, "it": itEs, "es": itEs,
                "cs": ["one": [1], "few": [2, 3, 4], "other": [0, 5, 19, 100]],
                "pl": ["one": [1], "few": [2, 4, 22, 24, 102], "many": [0, 5, 12, 19, 100, 1000]],
                "ru": ruUk, "uk": ruUk, "ja": otherOnly, "ko": otherOnly, "zh-Hans": otherOnly, "zh-Hant": otherOnly]
    }()

    /// Every category CLDR 49 names for the language (also those only
    /// decimals fall in: Czech "many", Polish, Russian, Ukrainian "other").
    static func cldrCategories(_ language: String) -> Set<String> {
        var categories = Set(cldrWholeNumbers[language]!.keys)
        if ["cs", "pl", "ru", "uk"].contains(language) { categories.formUnion(language == "cs" ? ["many"] : ["other"]) }
        return categories
    }

    /// The language's `Localizable.stringsdict`: key → category → format.
    static func stringsdict(_ language: String) throws -> [String: [String: String]] {
        let url = localization.appendingPathComponent("\(language).lproj/Localizable.stringsdict")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        guard let table = plist as? [String: [String: Any]] else { throw ContractViolation(description: "\(url.path) unreadable") }
        return table.mapValues { entry in
            ((entry["count"] as? [String: Any]) ?? [:]).compactMapValues { $0 as? String }.filter { !$0.key.hasPrefix("NS") }
        }
    }

    /// What the app shows for `n` of the key in the language: the string
    /// macOS picks from the language's stringsdict by its plural rules.
    static func shown(_ key: String, _ n: Int, _ language: String) throws -> String {
        guard #available(macOS 15.4, *) else { throw ContractViolation(description: "picking a localization needs macOS 15.4") }
        guard let bundle = Bundle(path: localization.path) else { throw ContractViolation(description: "no bundle") }
        let format = bundle.localizedString(forKey: key, value: nil, table: nil, localizations: [Locale.Language(identifier: language)])
        return String(format: format, locale: Locale(identifier: language), n)
    }

    /// The category whose text the app shows for `n`.
    static func category(of n: Int, _ key: String, _ language: String, in table: [String: [String: String]]) throws -> Set<String> {
        let text = try shown(key, n, language)
        return Set(table[key, default: [:]].filter { String(format: $0.value, locale: Locale(identifier: language), n) == text }.keys)
    }

    /// A folder of files for one check, removed afterwards.
    static func withFolder<T>(_ names: [String], _ body: (URL) throws -> T) throws -> T {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("b7_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in names { try Data(count: 1).write(to: folder.appendingPathComponent(name)) }
        return try body(folder)
    }

    static func fixture(_ name: String) throws -> Data {
        guard let url = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Archives") else {
            throw ContractViolation(description: "missing fixture \(name)")
        }
        return try Data(contentsOf: url)
    }

    static func windows(_ page: UInt32) -> LegacyEncoding {
        LegacyEncoding(windowsCodePage: page)!
    }

    static func plist(_ name: String) throws -> [String: Any] {
        let url = repository.appendingPathComponent("Resources/\(name)")
        guard let info = NSDictionary(contentsOf: url) as? [String: Any] else { throw ContractViolation(description: "\(name) unreadable") }
        return info
    }

    // MARK: 1. Plural categories (CLDR)

    static let plurals: [Contract] = makePlurals()

    private static func makePlurals() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B7-01", variants: languages) { language in
            let table = try stringsdict(language)
            for key in table.keys.sorted() {
                for (category, numbers) in cldrWholeNumbers[language]! {
                    for n in numbers {
                        try expect(try Self.category(of: n, key, language, in: table).contains(category), true,
                                   "\(language) \(key): \(n) is \(category)")
                    }
                }
            }
        })
        rows.append(Contract("B7-02", variants: languages) { language in
            for (key, categories) in try stringsdict(language) {
                try expect(Set(categories.keys), cldrCategories(language), "\(language) \(key): the categories")
            }
        })
        rows.append(Contract("B7-03") { _ in
            let test = try String(contentsOf: repository.appendingPathComponent("Tests/SchnellbildTests/LocalizationTests.swift"), encoding: .utf8)
            for line in [#""cs": ["one", "few", "other"], "pl": ["one", "few", "many", "other"],"#,
                         #""ru": ["one", "few", "many", "other"], "uk": ["one", "few", "many", "other"],"#,
                         #""es": ["one", "many", "other"], "fr": ["one", "many", "other"], "it": ["one", "many", "other"],"#,
                         #""pt-BR": ["one", "many", "other"],"#,
                         #""ja": ["other"], "ko": ["other"], "zh-Hans": ["other"], "zh-Hant": ["other"],"#,
                         #"let allowed: [String: Set<String>] = ["cs": ["one", "few", "many", "other"]]"#,
                         #"let want = needed[language] ?? ["one", "other"]"#] {
                try expect(test.contains(line), "LocalizationTests holds \(line)")
            }
        })
        rows.append(Contract("B7-05", variants: ["fr", "es", "it", "pt-BR", "pl", "cs", "ru", "uk"]) { language in
            let zero = ["fr": "one", "pt-BR": "one", "es": "other", "it": "other", "cs": "other", "pl": "many", "ru": "many", "uk": "many"]
            let table = try stringsdict(language)
            for key in table.keys {
                try expect(try category(of: 0, key, language, in: table).contains(zero[language]!), true, "\(language) \(key): 0")
            }
        })
        rows.append(Contract("B7-06", variants: ["es", "fr", "it", "pt-BR"]) { language in
            for (key, categories) in try stringsdict(language) {
                try expect(categories["many"], categories["other"], "\(language) \(key): many reads as other")
            }
        })
        return rows
    }

    // MARK: 2. ISO 639-2 → ISO 639-1

    /// The Library of Congress's ISO 639-2 list (ISO-639-2_utf-8.txt, read
    /// 2026-12-08): every bibliographic and terminology code with its ISO
    /// 639-1 code.
    static let locCoded = """
    aar:aa abk:ab afr:af aka:ak alb:sq sqi:sq amh:am ara:ar arg:an arm:hy hye:hy asm:as ava:av ave:ae aym:ay aze:az bak:ba \
    bam:bm baq:eu eus:eu bel:be ben:bn bis:bi bos:bs bre:br bul:bg bur:my mya:my cat:ca cha:ch che:ce chi:zh zho:zh chu:cu \
    chv:cv cor:kw cos:co cre:cr cze:cs ces:cs dan:da div:dv dut:nl nld:nl dzo:dz eng:en epo:eo est:et ewe:ee fao:fo fij:fj \
    fin:fi fre:fr fra:fr fry:fy ful:ff geo:ka kat:ka ger:de deu:de gla:gd gle:ga glg:gl glv:gv gre:el ell:el grn:gn guj:gu \
    hat:ht hau:ha heb:he her:hz hin:hi hmo:ho hrv:hr hun:hu ibo:ig ice:is isl:is ido:io iii:ii iku:iu ile:ie ina:ia ind:id \
    ipk:ik ita:it jav:jv jpn:ja kal:kl kan:kn kas:ks kau:kr kaz:kk khm:km kik:ki kin:rw kir:ky kom:kv kon:kg kor:ko kua:kj \
    kur:ku lao:lo lat:la lav:lv lim:li lin:ln lit:lt ltz:lb lub:lu lug:lg mac:mk mkd:mk mah:mh mal:ml mao:mi mri:mi mar:mr \
    may:ms msa:ms mlg:mg mlt:mt mon:mn nau:na nav:nv nbl:nr nde:nd ndo:ng nep:ne nno:nn nob:nb nor:no nya:ny oci:oc oji:oj \
    ori:or orm:om oss:os pan:pa per:fa fas:fa pli:pi pol:pl por:pt pus:ps que:qu roh:rm rum:ro ron:ro run:rn rus:ru sag:sg \
    san:sa sin:si slo:sk slk:sk slv:sl sme:se smo:sm sna:sn snd:sd som:so sot:st spa:es srd:sc srp:sr ssw:ss sun:su swa:sw \
    swe:sv tah:ty tam:ta tat:tt tel:te tgk:tg tgl:tl tha:th tib:bo bod:bo tir:ti ton:to tsn:tn tso:ts tuk:tk tur:tr twi:tw \
    uig:ug ukr:uk urd:ur uzb:uz ven:ve vie:vi vol:vo wel:cy cym:cy wln:wa wol:wo xho:xh yid:yi yor:yo zha:za zul:zu
    """
    static let locBibliographic = ["alb", "arm", "baq", "bur", "chi", "cze", "dut", "fre", "geo", "ger", "gre", "ice", "mac",
                                   "mao", "may", "per", "rum", "slo", "tib", "wel"]

    static let trackLanguages: [Contract] = makeTrackLanguages()

    private static func makeTrackLanguages() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B7-07", variants: locBibliographic) { code in
            let pairs = Dictionary(uniqueKeysWithValues: locCoded.split(separator: " ").map { pair in
                let parts = pair.split(separator: ":")
                return (String(parts[0]), String(parts[1]))
            })
            try expect(MediaTrack.languageCode(code), pairs[code], code)
        })
        rows.append(Contract("B7-08", variants: ["B codes", "T codes", "tags"]) { variant in
            let pairs = locCoded.split(separator: " ").map { $0.split(separator: ":").map(String.init) }
            switch variant {
            case "tags":
                for (tag, code) in [("en-US", "en"), ("pt-BR", "pt"), ("zh-Hant", "zh"), ("zh_CN", "zh"), (" eng ", "en")] {
                    try expect(MediaTrack.languageCode(tag), code, tag)
                }
            default:
                // B codes: the first of a pair the list gives twice; T codes the rest
                let bibliographic = Set(locBibliographic)
                let codes = pairs.filter { (variant == "B codes") == bibliographic.contains($0[0]) }
                try expect(codes.count, variant == "B codes" ? 20 : 183, "the list's \(variant)")
                for pair in codes { try expect(MediaTrack.languageCode(pair[0]), pair[1], pair[0]) }
            }
        })
        rows.append(Contract("B7-09") { _ in
            try expect(MediaTrack.languageCode("und"), nil, "und")
            try expect(MediaTrack.languageCode("UND"), nil, "UND")
        })
        rows.append(Contract("B7-10", variants: ["mul", "zxx", "mis", "qaa-qtz"]) { variant in
            let codes = variant == "qaa-qtz" ? ["qaa", "qab", "qmz", "qtz"] : [variant]
            for code in codes { try expect(MediaTrack.languageCode(code), nil, "\(code) names no language") }
            if variant == "qaa-qtz" { try expect(MediaTrack.languageCode("qua"), "qua", "qua lies past qtz") }
            try expect(MediaTrack(id: 1, name: "x", language: codes[0]).language, nil, "a track tagged \(codes[0])")
        })
        rows.append(Contract("B7-11", variants: ["no 639-1 code", "iw", "in", "ji"]) { variant in
            switch variant {
            case "iw": try expect(MediaTrack.languageCode("iw"), "he", "iw")
            case "in": try expect(MediaTrack.languageCode("in"), "id", "in")
            case "ji": try expect(MediaTrack.languageCode("ji"), "yi", "ji")
            default:
                // The list's codes without an ISO 639-1 code: themselves
                // (those that name no language: B7-09, B7-10)
                for code in locUncoded.split(separator: " ").map(String.init) where !["mis", "mul", "und", "zxx", "qaa-qtz"].contains(code) {
                    try expect(MediaTrack.languageCode(code), code, code)
                }
            }
        })
        rows.append(Contract("B7-12") { _ in
            // Foundation's part on the Mac the tests run on (macOS 15, 26 and 27 alike)
            for (code, alpha2) in [("eng", "en"), ("deu", "de"), ("jpn", "ja"), ("nob", "nb"), ("heb", "he")] {
                try expect(MediaTrack.languageCode(code), alpha2, code)
            }
        })
        return rows
    }

    /// The Library of Congress's ISO 639-2 codes without an ISO 639-1 code.
    static let locUncoded = """
    ace ach ada ady afa afh ain akk ale alg alt ang anp apa arc arn arp art arw ast ath aus awa bad bai bal ban bas bat bej bem \
    ber bho bih bik bin bla bnt bra btk bua bug byn cad cai car cau ceb cel chb chg chk chm chn cho chp chr chy cmc cnr cop cpe \
    cpf cpp crh crp csb cus dak dar day del den dgr din doi dra dsb dua dum dyu efi egy eka elx enm ewo fan fat fil fiu fon \
    frm fro frr frs fur gaa gay gba gem gez gil gmh goh gon gor got grb grc gsw gwi hai haw hil him hit hmn hsb hup iba ijo ilo \
    inc ine inh ira iro jbo jpr jrb kaa kab kac kam kar kaw kbd kha khi kho kmb kok kos kpe krc krl kro kru kum kut lad lah \
    lam lez lol loz lua lui lun luo lus mad mag mai mak man map mas mdf mdr men mga mic min mis mkh mnc mni mno moh mos mul \
    mun mus mwl mwr myn myv nah nai nap nds new nia nic niu nog non nqo nso nub nwc nym nyn nyo nzi osa ota oto paa pag pal \
    pam pap pau peo phi phn pon pra pro qaa-qtz raj rap rar roa rom rup sad sah sai sal sam sas sat scn sco sel sem sga sgn \
    shn sid sio sit sla sma smi smj smn sms snk sog son srn srr ssa suk sus sux syc syr tai tem ter tet tig tiv tkl tlh tli \
    tmh tog tpi tsi tum tup tut tvl tyv udm uga umb und vai vot wak wal war was wen xal yao yap ypk zap zbl zen zgh znd zun \
    zxx zza
    """

    // MARK: 3. ZIP name code pages

    /// Microsoft's OEM code page per language (.NET's `IcuLocaleData.cs`,
    /// `NameIndexToNumericData`; Wine's `make_unicode` the same), with the
    /// bytes of a name that only that code page reads as given.
    static let codePages: [Contract] = makeCodePages()

    private static func makeCodePages() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B7-13", variants: ["en-US", "en-GB", "de", "fr", "es", "it", "pt-BR", "nl", "pl", "sv", "da", "nb", "fi", "cs", "tr",
                                     "ru", "uk", "ja", "ko", "zh-Hans", "zh-Hant"]) { tag in
            let oem: [String: UInt32] = ["en-US": 437, "en-GB": 850, "pl": 852, "cs": 852, "tr": 857, "ru": 866, "uk": 866,
                                         "ja": 932, "ko": 949, "zh-Hans": 54936, "zh-Hant": 950]
            let page = oem[tag] ?? 850
            let encodings = LibArchiveReader.legacyEncodings(for: tag)
            try expect(encodings.first, windows(page), "\(tag): OEM code page \(page)")
            // A name only this code page reads so: CP950's ETEN box drawing,
            // CP437's cent sign where CP850 has ø
            if tag == "zh-Hant" {
                // (CoreFoundation marks the ETEN character with U+F87F, Apple's private variant selector)
                let name = LibArchiveReader.legacyName(Data([0xF9, 0xF9, 0xA4, 0x40]), encodings: encodings)
                try expect(String(String.UnicodeScalarView(name.unicodeScalars.filter { !(0xF870...0xF8FF).contains($0.value) })), "═一", "CP950")
            }
            if tag == "en-US" { try expect(LibArchiveReader.legacyName(Data([0x9B, 0x31]), encodings: encodings), "¢1", "CP437") }
            if tag == "en-GB" { try expect(LibArchiveReader.legacyName(Data([0x9B, 0x31]), encodings: encodings), "ø1", "CP850") }
        })
        rows.append(Contract("B7-14", variants: ["el", "hu", "sk", "sl", "hr", "ro", "be", "bg"]) { tag in
            let page: UInt32 = tag == "el" ? 737 : ["be", "bg"].contains(tag) ? 866 : 852
            try expect(LibArchiveReader.legacyEncodings(for: tag).first, windows(page), "\(tag): \(page)")
        })
        rows.append(Contract("B7-15", variants: ["sr-Latn", "sr-Cyrl", "bs", "sq", "mk", "ky", "tt", "mn", "az", "uz", "he", "et", "lt", "lv",
                                     "th", "vi"]) { tag in
            let pages: [String: UInt32] = ["sr-Latn": 852, "bs": 852, "sq": 852, "sr-Cyrl": 855, "mk": 866, "ky": 866, "tt": 866,
                                           "mn": 866, "az": 857, "uz": 857, "he": 862, "et": 775, "lt": 775, "lv": 775,
                                           "th": 874, "vi": 1258]
            try expect(LibArchiveReader.legacyEncodings(for: tag).first, windows(pages[tag]!), "\(tag): \(pages[tag]!)")
            // Serbian as macOS names it ("sr" is Cyrillic there; Windows' "sr" is Latin)
            if tag == "sr-Cyrl" { try expect(LibArchiveReader.oemCodePage(for: "sr"), 855, "sr") }
        })
        rows.append(Contract("B7-44", variants: ["ar", "fa", "prs", "ur", "ug", "sd", "ckb", "ku-Arab", "pa-Arab", "tzm-Arab"]) { tag in
            // Windows: CP720, which CoreFoundation has no encoding for: the app's own table
            try expect(CFStringConvertWindowsCodepageToEncoding(720), kCFStringEncodingInvalidId, "CP720 in CoreFoundation")
            let encodings = LibArchiveReader.legacyEncodings(for: tag)
            try expect(encodings, [windows(720), windows(437)], "\(tag): CP720, then CP437")
            // A ZIP from an Arabic Windows: "صورة.jpg" in CP720 (CP437 reads "¡φ⌐í.jpg"), read by the app's reader
            let name = Data([0xAD, 0xED, 0xA9, 0xA1, 0x2E, 0x6A, 0x70, 0x67])
            let zip = CraftedArchiveTests.zip([(name, Data("picture".utf8))])
            let paths: [String] = try withFolder([]) { folder in
                let url = folder.appendingPathComponent("arabic.zip")
                try zip.write(to: url)
                var paths: [String] = []
                let reader = LibArchiveReader(volumes: [url], format: .zip, encodings: encodings)
                _ = try reader.walk(password: nil, listOnly: true) { item in
                    paths.append(item.path)
                    return .skip
                }
                return paths
            }
            try expect(paths, ["صورة.jpg"], "\(tag): the entry's name")
            // Microsoft's CodpageFiles/720.txt MBTABLE: every byte its own character
            let high = Data((0x80...0xFF).map { UInt8($0) })
            let decoded = Array(LibArchiveReader.legacyName(high, encodings: encodings).unicodeScalars)
            try expect(decoded.count, 128, "128 characters")
            try expect(Set(decoded).count, 128, "distinct names stay distinct")
            let samples: [(Int, UInt32)] = [(0x80, 0x0080), (0x82, 0x00E9), (0x91, 0x0651), (0x95, 0x0640), (0x9C, 0x00A3),
                                            (0xAE, 0x00AB), (0xB0, 0x2591), (0xE6, 0x00B5), (0xF0, 0x2261), (0xFF, 0x00A0)]
            for (byte, scalar) in samples {
                try expect(decoded[byte - 0x80].value, scalar, String(format: "0x%02X", byte))
            }
            // The same languages in other scripts keep their own code page
            if tag == "ckb" { try expect(LibArchiveReader.legacyEncodings(for: "ku"), [windows(437)], "ku (Kurmanji, Latin)") }
            if tag == "sd" { try expect(LibArchiveReader.legacyEncodings(for: "sd-Deva"), [windows(437)], "sd-Deva") }
            if tag == "pa-Arab" { try expect(LibArchiveReader.oemCodePage(for: "pa-PK"), 720, "pa-PK (Aran)") }
        })
        rows.append(Contract("B7-16") { _ in
            // CP437 last for every language, alone where Windows gives none or 437
            for tag in ["de", "ja", "zh-Hant", "ru", "vi", "hi", "ka", "en-US", "en-DE"] {
                try expect(LibArchiveReader.legacyEncodings(for: tag).last, windows(437), "\(tag): CP437 last")
            }
            try expect(LibArchiveReader.legacyEncodings(for: "hi"), [windows(437)], "hi: no OEM code page")
            // CP437 reads every byte, so distinct names stay distinct
            let all = Data((0x20...0xFF).map { UInt8($0) })
            try expect(windows(437).decode(all) != nil, "CP437 reads every byte")
        })
        rows.append(Contract("B7-17") { _ in
            try expect(LibArchiveReader.legacyEncodings, LibArchiveReader.legacyEncodings(for: Locale.preferredLanguages.first ?? "en"),
                       "the system's first language decides")
        })
        rows.append(Contract("B7-18", variants: ["7-Zip"]) { _ in
            // 7-Zip writes the system's OEM code page (ZipHandlerOut.cpp: CP_OEMCP): "Müller" from a German Windows
            try expect(LibArchiveReader.legacyName(Data([0x4D, 0x81, 0x6C, 0x6C, 0x65, 0x72]), encodings: LibArchiveReader.legacyEncodings(for: "de")),
                       "Müller", "CP850")
        })
        rows.append(Contract("B7-45", variants: ["Info-ZIP"]) { _ in
            // Info-ZIP's writer not looked up: names without the UTF-8 flag read as for 7-Zip
            try expect(LibArchiveReader.legacyName(Data([0x4D, 0x94, 0x6C, 0x6C, 0x65, 0x72]), encodings: LibArchiveReader.legacyEncodings(for: "de")),
                       "Möller", "CP850")
            try expect(LibArchiveReader.legacyName(Data("Übersicht".utf8)), "Übersicht", "valid UTF-8 first")
        })
        return rows
    }

    // MARK: 4. Archive volume names

    static let volumes: [Contract] = makeVolumes()

    private static func makeVolumes() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B7-19", variants: ["RAR old style"]) { _ in
            let names = ["x.rar"] + (0..<100).map { String(format: "x.r%02d", $0) } + ["x.s00", "x.s01"]
            try withFolder(names) { folder in
                try expect(ArchiveName.allFiles(of: folder.appendingPathComponent("x.rar")).map(\.lastPathComponent), names, "the set")
            }
            try expect(ArchiveName.oldStyleRarPart("s00"), 100, "s00")
            try expect(ArchiveName.firstVolumeNames(of: "x.r42"), ["x.rar"], "x.r42")
        })
        rows.append(Contract("B7-20", variants: ["RAR old style", "split ZIP"]) { variant in
            if variant == "RAR old style" {
                // .y99 → .z00 … .z99 → .{00 (NextVolumeName increments the letter)
                let names = ["x.rar"] + (0..<902).compactMap(ArchiveName.oldStyleRarExtension).map { "x.\($0)" }
                try expect(names.contains("x.z00") && names.contains("x.{00") && names.last == "x.{01", "the names go on past y99")
                try withFolder(names) { folder in
                    try expect(ArchiveName.allFiles(of: folder.appendingPathComponent("x.rar")).count, names.count, "the set")
                }
                try expect(ArchiveName.oldStyleRarExtension(1299), "~99", "the last")
                try expect(ArchiveName.firstVolumeNames(of: "x.z00"), ["x.rar"], "x.z00")
                try expect(ArchiveName.firstVolumeNames(of: "x.z05").contains("x.rar"), "x.z05 belongs to x.rar")
            } else {
                try withFolder(["x.z01", "x.z02", "x.zip"]) { folder in
                    try expect(ArchiveName.volumes(of: folder.appendingPathComponent("x.zip")).map(\.lastPathComponent),
                               ["x.z01", "x.z02", "x.zip"], "the split ZIP")
                }
                try expect(ArchiveName.firstVolumeNames(of: "x.z01").contains("x.zip"), "x.z01 belongs to x.zip")
            }
        })
        rows.append(Contract("B7-21", variants: ["RAR new style"]) { _ in
            // The width kept (part0001 … part0003), widened only past all nines (part9 → part10)
            let wide = (1...3).map { String(format: "x.part%04d.rar", $0) }
            try withFolder(wide) { folder in
                try expect(ArchiveName.allFiles(of: folder.appendingPathComponent(wide[0])).map(\.lastPathComponent), wide, "4 digits")
            }
            let narrow = (1...11).map { "y.part\($0).rar" }
            try withFolder(narrow) { folder in
                try expect(ArchiveName.allFiles(of: folder.appendingPathComponent(narrow[0])).map(\.lastPathComponent), narrow, "part9 → part10")
            }
            try expect(ArchiveName.firstVolumeNames(of: "x.part0002.rar").first, "x.part0001.rar", "VolNameToFirstName")
            try expect(ArchiveName.firstVolumeNames(of: "x.part10.rar"), ["x.part01.rar", "x.part1.rar"], "part10's first")
            try expect(ArchiveName.format(of: "x.part0001.rar"), .rar, "the first volume")
            try expect(ArchiveName.format(of: "x.part0002.rar"), nil, "a later one")
        })
        rows.append(Contract("B7-22", variants: ["RAR old style", "RAR new style"]) { variant in
            // UnRAR decides by the headers: arcread.cpp (MHD_VOLUME, MHD_FIRSTVOLUME; RAR 5's MHFL_VOLNUMBER), archive.cpp (SplitBefore)
            let (first, later) = variant == "RAR new style" ? ("rar5-vols.part1.rar", "rar5-vols.part2.rar") : ("rar3-old.rar", "rar3-old.r00")
            try expect(ArchiveStore.format(in: try fixture(first).prefix(512)), .rar, "\(first): an archive")
            try expect(ArchiveStore.format(in: try fixture(later).prefix(512)), nil, "\(later): a later volume")
            try expect(ArchiveStore.format(in: try fixture(later).prefix(6)), .rar, "six bytes don't say")
            // Named like a later volume: its own archive opens, a later volume stays another file
            try withFolder([]) { folder in
                let alone = folder.appendingPathComponent("Holiday.part2.rar")
                let stray = folder.appendingPathComponent("Other.part3.rar")
                try fixture(variant == "RAR new style" ? "rar5-solid.rar" : "rar3-solid.rar").write(to: alone)
                try fixture(later).write(to: stray)
                for url in [alone, stray] {
                    try expect(ContentSniffer.isUnknown(url.lastPathComponent), "\(url.lastPathComponent) is read")
                    ContentSniffer.shared.content(of: url)
                }
                try expect(ArchiveName.format(ofFile: alone), .rar, "an archive of its own")
                try expect(ArchiveName.format(ofFile: stray), nil, "a later volume")
                try expect(ArchiveName.allFiles(of: alone), [alone], "opened alone")
            }
        })
        rows.append(Contract("B7-23", variants: ["split ZIP"]) { _ in
            try withFolder(["s.z01", "s.z02", "s.z03", "s.zip"]) { folder in
                try expect(ArchiveName.volumes(of: folder.appendingPathComponent("s.zip")).map(\.lastPathComponent),
                           ["s.z01", "s.z02", "s.z03", "s.zip"], "z01 … zip last")
            }
        })
        rows.append(Contract("B7-24", variants: ["7z / byte split"]) { _ in
            // 7-Zip: name + "." + number padded to three digits (MultiOutStream.cpp), wider past 999
            try withFolder(["a.7z.001", "a.7z.002", "a.7z.003"]) { folder in
                try expect(ArchiveName.volumes(of: folder.appendingPathComponent("a.7z.001")).map(\.lastPathComponent),
                           ["a.7z.001", "a.7z.002", "a.7z.003"], "the volumes")
            }
            try expect(ArchiveName.format(of: "a.7z.001"), .sevenZip, ".7z.001")
            try expect(ArchiveName.format(of: "a.zip.001"), .zip, ".zip.001")
            try expect(ArchiveName.firstVolumeNames(of: "a.7z.002"), ["a.7z.001"], ".002")
            try expect(ArchiveName.firstVolumeNames(of: "a.7z.1000"), ["a.7z.001"], ".1000")
        })
        rows.append(Contract("B7-25", variants: ["RAR old style", "split ZIP", "7z / byte split"]) { variant in
            let lists: [[String]] = try ["Info.plist", "ExportedTypes.plist"].map { name in
                let types = try plist(name)["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
                let volume = types.first { $0["CFBundleTypeName"] as? String == "Archive volume" }
                return volume?["CFBundleTypeExtensions"] as? [String] ?? []
            }
            try expect(lists[0], lists[1], "Info.plist and ExportedTypes.plist declare the same")
            let declared = Set(lists[0])
            let names: [String]
            switch variant {
            case "RAR old style": names = (0..<(ArchiveName.oldStyleLetters.count * 100)).compactMap(ArchiveName.oldStyleRarExtension)
            case "split ZIP": names = (1...99).map { String(format: "z%02d", $0) }
            default: names = (2...999).map { String(format: "%03d", $0) }
            }
            for ext in names {
                try expect(declared.contains(ext), "\(ext) is a related item")
                try expect(!ArchiveName.firstVolumeNames(of: "x." + ext).isEmpty, "\(ext) is a later volume")
            }
        })
        rows.append(Contract("B7-26", variants: ["RAR old style", "RAR new style", "split ZIP", "7z / byte split"]) { variant in
            let (first, rest): (String, [String])
            switch variant {
            case "RAR old style": (first, rest) = ("MOVIE.RAR", ["MOVIE.R00", "movie.r01"])
            case "RAR new style": (first, rest) = ("MOVIE.PART1.RAR", ["MOVIE.PART2.RAR", "movie.part3.rar"])
            case "split ZIP": (first, rest) = ("MOVIE.ZIP", ["MOVIE.Z01", "movie.z02"])
            default: (first, rest) = ("MOVIE.7Z.001", ["MOVIE.7Z.002", "movie.7z.003"])
            }
            try withFolder([first] + rest) { folder in
                let found = ArchiveName.allFiles(of: folder.appendingPathComponent(first)).map(\.lastPathComponent)
                try expect(Set(found), Set([first] + rest), "found ignoring case")
            }
        })
        return rows
    }

    // MARK: 5. Download endings

    static let downloads: [Contract] = makeDownloads()

    private static func makeDownloads() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B7-27", variants: ["Firefox"]) { _ in
            // contentAreaUtils.js: file.path + ".part"; nsExternalHelperAppService.cpp: random name + extension + ".part"
            try expect(DownloadName.finalName(of: "Holiday.jpg.part"), "Holiday.jpg", ".part")
            try expect(DownloadName.finalName(of: "a1b2c3d4.mp4.part"), "a1b2c3d4.mp4", "a clicked download")
        })
        rows.append(Contract("B7-28", variants: ["Chromium"]) { _ in
            try expect(DownloadName.finalName(of: "Holiday.mp4.crdownload"), "Holiday.mp4", ".crdownload")
        })
        rows.append(Contract("B7-29", variants: ["Transmission"]) { _ in
            try expect(DownloadName.finalName(of: "Holiday.mkv.part"), "Holiday.mkv", ".part")
        })
        rows.append(Contract("B7-30", variants: ["qBittorrent"]) { _ in
            try expect(DownloadName.finalName(of: "Holiday.mkv.!qB"), "Holiday.mkv", ".!qB")
        })
        rows.append(Contract("B7-31", variants: ["Opera"]) { _ in
            try expect(DownloadName.finalName(of: "Holiday.mp4.opdownload"), "Holiday.mp4", ".opdownload")
        })
        rows.append(Contract("B7-32", variants: ["µTorrent", "BitTorrent"]) { variant in
            let ending = variant == "µTorrent" ? "!ut" : "!bt"
            try expect(DownloadName.finalName(of: "Holiday.mkv." + ending), "Holiday.mkv", ending)
        })
        rows.append(Contract("B7-33", variants: ["JDownloader"]) { _ in
            // DownloadLinkDownloadable.getFileOutputPart: getFileOutput() + ".part"
            try expect(DownloadName.finalName(of: "Holiday.mp4.part"), "Holiday.mp4", ".part")
            try expect(DownloadName.finalName(of: "Holiday.mp4.part.part"), "Holiday.mp4", "every ending")
        })
        rows.append(Contract("B7-34", variants: ["Safari"]) { _ in
            try expect(DownloadName.finalName(of: "Holiday.mov.download"), "Holiday.mov", ".download")
            // The download type the thumbnail extension takes names the same endings as the app
            for name in ["Info.plist", "ExportedTypes.plist"] {
                let types = try plist(name)["UTImportedTypeDeclarations"] as? [[String: Any]] ?? []
                let download = types.first { $0["UTTypeIdentifier"] as? String == "art.haushoppe.schnellbild.download-in-progress" }
                let tags = download?["UTTypeTagSpecification"] as? [String: Any]
                let endings = (tags?["public.filename-extension"] as? [String] ?? []).map { $0.lowercased() }
                try expect(Set(endings), Set(DownloadName.suffixes), "\(name): the download type's endings")
            }
        })
        rows.append(Contract("B7-35", variants: [".partial"]) { _ in
            try expect(DownloadName.finalName(of: "Holiday.jpg.partial"), "Holiday.jpg", ".partial")
        })
        return rows
    }

    // MARK: 6. App Store screenshots

    static let store: [Contract] = makeStore()

    private static func makeStore() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B7-39") { _ in
            // The script itself, compiled and run on a metadata folder with a
            // locale app.json gives no screenshot language: it fails before
            // anything is sent
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("b7_\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            // The script's folder layout, made in the temporary folder: the name is
            // built so CIPathsTests doesn't take it for the repository's AppStore
            // folder, which this check doesn't read
            let metadata = folder.appendingPathComponent("App" + "Store").appendingPathComponent("metadata")
            for locale in ["de-DE", "en-US", "xx"] {
                try FileManager.default.createDirectory(at: metadata.appendingPathComponent(locale), withIntermediateDirectories: true)
                try Data("Schnellbild".utf8).write(to: metadata.appendingPathComponent("\(locale)/name.txt"))
            }
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("Resources"), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: repository.appendingPathComponent("Resources/Info.plist"),
                                             to: folder.appendingPathComponent("Resources/Info.plist"))
            let binary = folder.appendingPathComponent("appstore_connect")
            let compile = Process()
            compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            compile.arguments = ["swiftc", "-o", binary.path, repository.appendingPathComponent("Scripts/appstore_connect.swift").path]
            try compile.run()
            compile.waitUntilExit()
            try expect(compile.terminationStatus, 0, "the script compiles")
            func run(_ languages: [String: String]) throws -> (Int32, String) {
                let app: [String: Any] = ["screenshots": ["shots": ["grid"], "languages": languages]]
                try JSONSerialization.data(withJSONObject: app).write(to: metadata.appendingPathComponent("app.json"))
                let script = Process()
                script.executableURL = binary
                script.arguments = ["metadata"]
                script.currentDirectoryURL = folder
                script.environment = ["ASC_KEY_ID": "x", "ASC_ISSUER_ID": "x", "ASC_KEY_PATH": folder.appendingPathComponent("missing.p8").path]
                let errors = Pipe()
                script.standardError = errors
                script.standardOutput = FileHandle.nullDevice
                try script.run()
                let text = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                script.waitUntilExit()
                return (script.terminationStatus, text)
            }
            let (status, message) = try run(["de-DE": "de", "en-US": "en"])
            try expect(status, 1, "a locale without a screenshot language fails")
            try expect(message.contains("screenshots.languages has no language for xx"), "it names the locale: \(message)")
            // Every locale with one: the script goes on (to the API key, missing here)
            let (_, next) = try run(["de-DE": "de", "en-US": "en", "xx": "en"])
            try expect(next.contains("can't read the key at ASC_KEY_PATH"), "with every locale it goes on: \(next)")
        })
        return rows
    }

    // MARK: 7. Map label languages

    static let mapVariants = ["16 others", "pt-BR", "nb", "zh-Hans", "zh-Hant"]

    static func mapLanguages(_ variant: String) -> [String] {
        variant == "16 others" ? MapLanguages.supported.filter { !["pt-BR", "nb", "zh-Hans", "zh-Hant"].contains($0) } : [variant]
    }

    static let map: [Contract] = makeMap()

    private static func makeMap() -> [Contract] {
        var rows: [Contract] = []
        rows.append(Contract("B7-42", variants: mapVariants) { variant in
            let tags: [String: [String]] = ["pt-BR": ["pt-BR", "pt-PT", "pt"], "nb": ["nb", "nn", "no", "nb-NO"],
                                            "zh-Hans": ["zh-Hans", "zh-CN", "zh-SG", "zh"], "zh-Hant": ["zh-Hant", "zh-TW", "zh-HK", "zh-MO"]]
            let cases = variant == "16 others" ? mapLanguages(variant).map { ($0, $0) } : tags[variant]!.map { ($0, variant) }
            for (tag, code) in cases {
                try expect(MapLanguages.code(for: tag), code, tag)
                // the language macOS shows the app in for that tag: the same
                let shown = Bundle.preferredLocalizations(from: languages, forPreferences: [tag]).first
                try expect(shown, code, "\(tag): the app's language")
            }
        })
        rows.append(Contract("B7-43", variants: mapVariants) { variant in
            let sample: [String: String] = ["ru": "Москва", "uk": "Київ", "ja": "とうきょう東京", "ko": "서울", "zh-Hans": "北京", "zh-Hant": "臺北"]
            for language in mapLanguages(variant) {
                let text = sample[language] ?? "München"
                try expect(MapLanguages.writes(language, text), true, "\(language) writes \(text)")
                try expect(MapLanguages.writes(language, language == "ko" ? "北京" : "서울"), false, "\(language) not another script")
            }
        })
        return rows
    }
}

final class B7LanguagesNamesContractTests: XCTestCase {
    func testEveryRowHolds() async {
        await holdContracts(B7Contracts.rows)
    }
}
