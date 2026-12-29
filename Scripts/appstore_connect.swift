// Puts the App Store texts (AppStore/metadata) and screenshots into App Store Connect through its API, for the version in Resources/Info.plist,
// with --build picks the uploaded build for that version, and with --submit sends
// the version to App Review (once App Privacy is answered in App Store Connect,
// which the API can't set). With --withdraw an older version still waiting for its
// review is taken back first: App Store Connect prepares one version at a time, and
// the new one takes its place. `prices` handles the Mac App Store price per country.
//
//   swift Scripts/appstore_connect.swift metadata [--build] [--submit] [--withdraw]
//   swift Scripts/appstore_connect.swift check [<metadata folder>]   # the texts against Apple's limits, offline
//   swift Scripts/appstore_connect.swift prices list <out.json>   # what Apple offers per country
//   swift Scripts/appstore_connect.swift prices apply             # sets AppStore/metadata/prices.json
//
// `metadata` puts nothing into App Store Connect while a text breaks one of
// Apple's limits (`storeLimits`, as `check` reports them).
//
// `prices list` writes, for every country, its currency, the price Apple derives
// from the base price by exchange rate (`equalized`) and every price point up to
// it, so a price that fits the country's purchasing power can be picked for
// AppStore/metadata/prices.json. `prices apply` makes the price schedule: the base
// country with its price, every listed country with its own price; the rest
// follow the base by exchange rate (Apple's equalization).
//
// Needs ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH (the API key's .p8; a key with
// the role App Manager or Admin). Optional ASC_REVIEW_CONTACT, a JSON object with
// firstName, lastName, phone, email, for the review contact fields a version has empty.
// Run by appstore.yml (-f metadata=true) and appstore-prices.yml (prices).
import Foundation
import CryptoKit

// MARK: - Setup

let env = ProcessInfo.processInfo.environment
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}
func say(_ message: String) { print(message); fflush(stdout) }

let arguments = CommandLine.arguments
let pricesMode = arguments.count >= 3 && arguments[1] == "prices" ? arguments[2] : nil
let checkOnly = arguments.count >= 2 && arguments[1] == "check"
guard arguments.count >= 2 && arguments[1] == "metadata" || checkOnly && arguments.count <= 3
        || pricesMode == "list" && arguments.count == 4 || pricesMode == "apply" else {
    fail("usage: swift Scripts/appstore_connect.swift metadata [--build] [--submit] [--withdraw] | check [<metadata folder>] | prices list <out.json> | prices apply")
}
let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let metadata = checkOnly && arguments.count == 3 ? URL(fileURLWithPath: arguments[2])
    : root.appendingPathComponent("AppStore/metadata")

// MARK: - Apple's limits

/// The limits App Store Connect sets for each text (Apple's "Platform version
/// information" and "App information" in the App Store Connect Help): the
/// name 2 to 30 characters, the subtitle 30, the promotional text 170, the
/// description and What's New 4000; the keywords 100 bytes (UTF-8, commas
/// included), each keyword "greater than two characters".
let storeLimits: [(field: String, least: Int, most: Int)] = [
    ("name", 2, 30), ("subtitle", 0, 30), ("promotional_text", 0, 170),
    ("description", 0, 4000), ("release_notes", 0, 4000),
]
let keywordBytes = 100
let keywordLeast = 3

/// Every text of every locale (a folder of `folder` with a name.txt) that
/// breaks one of Apple's limits, as "<locale>/<file>: what".
func limitProblems(in folder: URL) -> [String] {
    let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
        .filter { FileManager.default.fileExists(atPath: folder.appendingPathComponent("\($0)/name.txt").path) }.sorted()
    var problems: [String] = []
    func read(_ locale: String, _ field: String) -> String? {
        (try? String(contentsOf: folder.appendingPathComponent("\(locale)/\(field).txt"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    for locale in names {
        for limit in storeLimits {
            guard let value = read(locale, limit.field) else { continue }
            if value.count < limit.least || value.count > limit.most {
                problems.append("\(locale)/\(limit.field).txt: \(value.count) characters, Apple takes \(limit.least) to \(limit.most)")
            }
        }
        guard let keywords = read(locale, "keywords") else { continue }
        if keywords.utf8.count > keywordBytes {
            problems.append("\(locale)/keywords.txt: \(keywords.utf8.count) bytes, Apple takes \(keywordBytes)")
        }
        for keyword in keywords.split(separator: ",", omittingEmptySubsequences: false)
        where keyword.trimmingCharacters(in: .whitespaces).count < keywordLeast {
            problems.append("\(locale)/keywords.txt: the keyword \"\(keyword)\" has fewer than \(keywordLeast) characters")
        }
    }
    return problems
}

if checkOnly || arguments[1] == "metadata" {
    let problems = limitProblems(in: metadata)
    for problem in problems { FileHandle.standardError.write(Data("error: \(problem)\n".utf8)) }
    if !problems.isEmpty { fail("\(problems.count) texts break App Store Connect's limits") }
    if checkOnly { say("Every text within App Store Connect's limits"); exit(0) }
}

let pickBuild = CommandLine.arguments.contains("--build")
let submit = CommandLine.arguments.contains("--submit")
let withdraw = CommandLine.arguments.contains("--withdraw")
guard let keyID = env["ASC_KEY_ID"], let issuer = env["ASC_ISSUER_ID"], let keyPath = env["ASC_KEY_PATH"] else {
    fail("ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH are needed")
}

func readJSON(_ url: URL) -> [String: Any] {
    guard let data = try? Data(contentsOf: url),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { fail("can't read \(url.path)") }
    return object
}
let app = readJSON(metadata.appendingPathComponent("app.json"))
func setting(_ key: String) -> String {
    guard let value = app[key] as? String else { fail("app.json has no \(key)") }
    return value
}
guard let info = NSDictionary(contentsOf: root.appendingPathComponent("Resources/Info.plist")),
      let versionString = info["CFBundleShortVersionString"] as? String,
      let buildNumber = info["CFBundleVersion"] as? String else { fail("can't read Resources/Info.plist") }

func text(_ locale: String, _ field: String) -> String? {
    let url = metadata.appendingPathComponent("\(locale)/\(field).txt")
    guard let value = try? String(contentsOf: url, encoding: .utf8) else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}
/// A URL of one language (`<locale>/<field>.txt`), else the one in app.json.
func link(_ locale: String, _ field: String, _ key: String) -> String { text(locale, field) ?? setting(key) }
// Every folder with a name.txt is a locale (de-DE, ja, zh-Hans …)
let locales = ((try? FileManager.default.contentsOfDirectory(atPath: metadata.path)) ?? [])
    .filter { FileManager.default.fileExists(atPath: metadata.appendingPathComponent("\($0)/name.txt").path) }.sorted()
// Each locale's screenshots are those of one of the app's languages (app.json's
// screenshots.languages); a locale without one fails before anything is sent,
// rather than going to the Store without screenshots
if pricesMode == nil, let languages = (app["screenshots"] as? [String: Any])?["languages"] as? [String: String] {
    let missing = locales.filter { languages[$0] == nil }
    if !missing.isEmpty { fail("app.json's screenshots.languages has no language for \(missing.joined(separator: ", "))") }
}

// MARK: - API

let privateKey: P256.Signing.PrivateKey = {
    guard let pem = try? String(contentsOfFile: keyPath, encoding: .utf8),
          let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) else { fail("can't read the key at ASC_KEY_PATH") }
    return key
}()

func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}
// A token for at most 20 minutes, made again before it runs out.
var token = ""
var tokenMade = Date.distantPast
func bearer() throws -> String {
    if Date().timeIntervalSince(tokenMade) < 15 * 60 { return token }
    let now = Int(Date().timeIntervalSince1970)
    let header = try JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": keyID, "typ": "JWT"])
    let claims = try JSONSerialization.data(withJSONObject: ["iss": issuer, "iat": now, "exp": now + 1200, "aud": "appstoreconnect-v1"])
    let input = base64URL(header) + "." + base64URL(claims)
    let signature = try privateKey.signature(for: Data(input.utf8))
    token = input + "." + base64URL(signature.rawRepresentation)
    tokenMade = Date()
    return token
}

typealias JSON = [String: Any]
let apiHost = "api.appstoreconnect.apple.com"

/// Sends a request (with `body`: uploads it), again after a pause when App Store Connect
/// is busy (429) or fails on its side (5xx), or the connection fails: four tries in all,
/// so one hiccup doesn't end a run halfway (a locale's screenshots deleted, the new ones
/// not all there yet). A POST is sent again only after 429: one that failed later may
/// have made its item already.
func send(_ request: URLRequest, body: Data? = nil) async throws -> (Data, Int) {
    let method = request.httpMethod ?? "GET"
    let repeatable = method != "POST"
    for attempt in 1... {
        var pause = Double(5 * attempt)
        do {
            let (data, response): (Data, URLResponse)
            if let body {
                (data, response) = try await URLSession.shared.upload(for: request, from: body)
            } else {
                (data, response) = try await URLSession.shared.data(for: request)
            }
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            let busy = status == 429 || (repeatable && (500..<600).contains(status))
            if !busy || attempt == 4 { return (data, status) }
            pause = Double(http?.value(forHTTPHeaderField: "Retry-After") ?? "") ?? pause
            say("  \(method) \(request.url?.path ?? "") → \(status), again in \(Int(pause)) s")
        } catch let error as URLError where repeatable && attempt < 4 {
            say("  \(method) \(request.url?.path ?? ""): \(error.localizedDescription), again in \(Int(pause)) s")
        }
        try await Task.sleep(nanoseconds: UInt64(min(pause, 60) * 1_000_000_000))
    }
    fatalError("unreachable")
}

@discardableResult
func api(_ method: String, _ path: String, _ body: JSON? = nil, missingOK: Bool = false) async throws -> JSON {
    // The token goes to App Store Connect's API only: a full URL (a page's links.next)
    // with another scheme or host is refused
    let url: URL
    if path.hasPrefix("/") {
        guard let made = URL(string: "https://\(apiHost)" + path) else { fail("bad API path \(path)") }
        url = made
    } else {
        guard let given = URL(string: path), given.scheme == "https", given.host == apiHost,
              given.user == nil, given.port == nil else { fail("refusing to send the API token to \(path)") }
        url = given
    }
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.setValue("Bearer \(try bearer())", forHTTPHeaderField: "Authorization")
    if let body {
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
    }
    let (data, status) = try await send(request)
    let object = (try? JSONSerialization.jsonObject(with: data) as? JSON) ?? [:]
    if missingOK && status == 404 { return [:] }
    guard (200..<300).contains(status) else {
        // A refused submission names its reasons in meta.associatedErrors (per resource).
        let errors = (object["errors"] as? [JSON] ?? []).flatMap { error -> [String] in
            let associated = ((error["meta"] as? JSON)?["associatedErrors"] as? [String: [JSON]] ?? [:])
                .flatMap { resource, list in list.map { "    \(resource): \($0["code"] ?? "") \($0["detail"] ?? "")" } }
            return ["\(error["title"] ?? ""): \(error["detail"] ?? "")"] + associated.sorted()
        }
        let hint = status == 403 ? " (the API key's role may be too low: App Manager or Admin is needed)" : ""
        fail("\(method) \(url.path) → \(status)\(hint)\n  " + (errors.isEmpty ? String(decoding: data, as: UTF8.self) : errors.joined(separator: "\n  ")))
    }
    return object
}

func items(_ object: JSON) -> [JSON] { object["data"] as? [JSON] ?? [] }
func id(_ item: JSON) -> String { item["id"] as? String ?? "" }
func attributes(_ item: JSON) -> JSON { item["attributes"] as? JSON ?? [:] }
func relation(_ type: String, _ id: String) -> JSON { ["data": ["type": type, "id": id]] }
func query(_ path: String, _ parameters: [String: String]) -> String {
    var components = URLComponents()
    components.queryItems = parameters.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
    return path + "?" + (components.percentEncodedQuery ?? "")
}

/// Sets the attributes of an item, or makes it (with the relationship) if there is none.
/// `creating` adds attributes only a new item gets (its locale, platform).
@discardableResult
func upsert(_ type: String, existing: JSON?, attributes values: JSON, creating: JSON = [:], create relationships: JSON) async throws -> JSON {
    if let existing {
        let current = attributes(existing)
        let changed = values.filter { key, value in "\(current[key] ?? "")" != "\(value)" }
        if changed.isEmpty { return existing }
        let result = try await api("PATCH", "/v1/\(type)/\(id(existing))",
                                   ["data": ["type": type, "id": id(existing), "attributes": changed]])
        return result["data"] as? JSON ?? existing
    }
    let result = try await api("POST", "/v1/\(type)",
                               ["data": ["type": type, "attributes": values.merging(creating) { a, _ in a }, "relationships": relationships]])
    return result["data"] as? JSON ?? [:]
}

// MARK: - Prices

/// Every page of a list.
func all(_ path: String) async throws -> (data: [JSON], included: [JSON]) {
    var next: String? = path
    var data: [JSON] = [], included: [JSON] = []
    while let page = next {
        let object = try await api("GET", page)
        data += items(object)
        included += object["included"] as? [JSON] ?? []
        next = (object["links"] as? JSON)?["next"] as? String
    }
    return (data, included)
}
/// The country of a price point: its relationship, else the territory coded in its
/// id (base64 of a JSON object whose "t" is the territory).
func territory(of point: JSON) -> String? {
    if let related = ((point["relationships"] as? JSON)?["territory"] as? JSON).flatMap({ ($0["data"] as? JSON)?["id"] as? String }) {
        return related
    }
    var coded = id(point).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    coded += String(repeating: "=", count: (4 - coded.count % 4) % 4)
    guard let data = Data(base64Encoded: coded),
          let object = try? JSONSerialization.jsonObject(with: data) as? JSON else { return nil }
    return object["t"] as? String
}
func points(in territory: String, appID: String) async throws -> [JSON] {
    try await all("/v1/apps/\(appID)/appPricePoints?filter%5Bterritory%5D=\(territory)&include=territory&limit=200").data
}
func price(_ point: JSON) -> Decimal { Decimal(string: attributes(point)["customerPrice"] as? String ?? "") ?? -1 }

func prices(_ mode: String, appID: String) async throws {
    let prices = readJSON(metadata.appendingPathComponent("prices.json"))
    guard let base = prices["base"] as? JSON, let baseTerritory = base["territory"] as? String,
          let basePrice = base["price"] as? String else { fail("prices.json needs base.territory and base.price") }
    let basePoints = try await points(in: baseTerritory, appID: appID)
    guard let basePoint = basePoints.first(where: { price($0) == Decimal(string: basePrice) }),
          let basePointID = basePoint["id"] as? String else { fail("\(baseTerritory) has no price point \(basePrice)") }

    if mode == "list" {
        // Apple's price in every other country for the base price, then each country's points up to it
        let equalized = try await all("/v3/appPricePoints/\(basePointID)/equalizations?include=territory&limit=200")
        // Every country's currency, the base country's included (the equalizations leave it out)
        let currencies = Dictionary(try await all("/v1/territories?limit=200").data
            .map { (id($0), attributes($0)["currency"] as? String ?? "") }, uniquingKeysWith: { a, _ in a })
        guard let baseCurrency = currencies[baseTerritory], !baseCurrency.isEmpty else { fail("App Store Connect names no currency for \(baseTerritory)") }
        var out: [String: JSON] = [baseTerritory: ["currency": baseCurrency, "equalized": basePrice, "points": [basePrice]]]
        for point in equalized.data {
            guard let country = territory(of: point) else { fail("price point \(id(point)) names no country") }
            let limit = price(point)
            let available = try await points(in: country, appID: appID).map(price).filter { $0 > 0 && $0 <= limit }.sorted()
            out[country] = ["currency": currencies[country] ?? "", "equalized": "\(limit)", "points": available.map { "\($0)" }]
            say("\(country) \(currencies[country] ?? "") \(limit): \(available.count) points up to it")
        }
        let data = try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: arguments[3]))
        say("\(out.count) countries written to \(arguments[3])")
    } else {
        // The schedule: the base price, and each listed country's own price
        let own = prices["territories"] as? [String: String] ?? [:]
        var manual: [(local: String, point: String)] = [("${base}", basePointID)]
        for (country, wanted) in own.sorted(by: { $0.key < $1.key }) {
            guard let point = try await points(in: country, appID: appID).first(where: { price($0) == Decimal(string: wanted) }),
                  let pointID = point["id"] as? String else { fail("\(country) has no price point \(wanted)") }
            manual.append(("${\(country)}", pointID))
        }
        let body: JSON = [
            "data": ["type": "appPriceSchedules", "relationships": [
                "app": relation("apps", appID),
                "baseTerritory": relation("territories", baseTerritory),
                "manualPrices": ["data": manual.map { ["type": "appPrices", "id": $0.local] }]]],
            "included": manual.map { ["type": "appPrices", "id": $0.local, "attributes": ["startDate": NSNull()],
                                      "relationships": ["appPricePoint": relation("appPricePoints", $0.point)]] }]
        try await api("POST", "/v1/appPriceSchedules", body)
        say("Price schedule set: \(baseTerritory) \(basePrice), \(own.count) countries with their own price, the rest by exchange rate")
    }
}

// MARK: - Run

// READY_FOR_REVIEW: the version sits in a review submission not sent yet, and can still be edited
let editableStates: Set<String> = ["PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED", "INVALID_BINARY"]

let bundleID = setting("bundleId")
guard let appID = items(try await api("GET", query("/v1/apps", ["filter[bundleId]": bundleID]))).first.map(id) else {
    fail("no app with the bundle ID \(bundleID) in App Store Connect")
}
if let pricesMode {
    try await prices(pricesMode, appID: appID)
    exit(0)
}
say("App \(bundleID) (\(appID)), version \(versionString) (\(buildNumber))")
let primaryLocale = attributes(try await api("GET", "/v1/apps/\(appID)")["data"] as? JSON ?? [:])["primaryLocale"] as? String ?? ""
say("Primary language: \(primaryLocale)")

// The version: the one being prepared gets this version string, or a new one is made.
func readVersions() async throws -> [JSON] {
    items(try await api("GET", query("/v1/apps/\(appID)/appStoreVersions", ["filter[platform]": "MAC_OS", "limit": "50"])))
}
var versions = try await readVersions()
func state(_ version: JSON) -> String { attributes(version)["appStoreState"] as? String ?? attributes(version)["appVersionState"] as? String ?? "" }
// Everything that could stop the run later is asked before the first change.
// A version Apple is reviewing, or that waits to be released, leaves no room for a new one.
let busy = versions.first { ["IN_REVIEW", "ACCEPTED", "PENDING_DEVELOPER_RELEASE", "PENDING_APPLE_RELEASE", "PROCESSING_FOR_APP_STORE",
                             "PROCESSING_FOR_DISTRIBUTION"].contains(state($0)) }
if let busy {
    fail("version \(attributes(busy)["versionString"] as? String ?? "") is \(state(busy)): nothing changed; run this again without upload once it is in the Store (or was taken back in App Store Connect)")
}
if submit {
    let unresolved = items(try await api("GET", query("/v1/reviewSubmissions", [
        "filter[app]": appID, "filter[platform]": "MAC_OS", "filter[state]": "UNRESOLVED_ISSUES",
    ])))
    guard unresolved.isEmpty else {
        fail("App Review has open questions on an earlier submission: nothing changed; answer or remove that submission in App Store Connect, then run this again without upload")
    }
}
/// The uploaded build, once Apple has processed it: waited for before an older
/// version is taken back, which would leave nothing in the review if it failed.
var processedBuild: JSON?
if pickBuild {
    say("Waiting for build \(buildNumber) of \(versionString) …")
    for _ in 0..<60 {
        let build = items(try await api("GET", query("/v1/builds", [
            "filter[app]": appID, "filter[version]": buildNumber, "filter[preReleaseVersion.version]": versionString,
        ]))).first
        let processing = build.map { attributes($0)["processingState"] as? String ?? "" } ?? ""
        if processing == "VALID" { processedBuild = build; break }
        guard !["INVALID", "FAILED"].contains(processing) else { fail("App Store Connect refused build \(buildNumber) (\(processing)): nothing changed") }
        try await Task.sleep(nanoseconds: 60_000_000_000)
    }
    guard processedBuild != nil else { fail("build \(buildNumber) isn't processed after an hour: nothing changed; run this again without upload later") }
}
if withdraw, let waiting = versions.first(where: { state($0) == "WAITING_FOR_REVIEW" }) {
    let old = attributes(waiting)["versionString"] as? String ?? ""
    guard old != versionString else { fail("\(old) itself waits for its review; raise the version first (Scripts/release.sh)") }
    let waitingSubmissions = items(try await api("GET", query("/v1/reviewSubmissions", [
        "filter[app]": appID, "filter[platform]": "MAC_OS", "filter[state]": "WAITING_FOR_REVIEW",
    ])))
    guard waitingSubmissions.count == 1 else { fail("\(waitingSubmissions.count) submissions wait for review, not one; take \(old) back in App Store Connect") }
    let submissionID = id(waitingSubmissions[0])
    try await api("PATCH", "/v1/reviewSubmissions/\(submissionID)",
                  ["data": ["type": "reviewSubmissions", "id": submissionID, "attributes": ["canceled": true]]])
    // Editable once App Store Connect has carried it out
    for _ in 0..<30 {
        versions = try await readVersions()
        if versions.contains(where: { id($0) == id(waiting) && editableStates.contains(state($0)) }) { break }
        try await Task.sleep(nanoseconds: 10_000_000_000)
    }
    guard versions.contains(where: { id($0) == id(waiting) && editableStates.contains(state($0)) }) else {
        fail("\(old) was taken back, but App Store Connect doesn't let it be edited yet; run this again later")
    }
    say("Version \(old) taken back from the review; \(versionString) takes its place")
}
let firstInStore = versions.allSatisfy { editableStates.contains(state($0)) }
let version = try await upsert("appStoreVersions",
    existing: versions.first { editableStates.contains(state($0)) },
    attributes: ["versionString": versionString, "copyright": setting("copyright")],
    creating: ["platform": "MAC_OS"],
    create: ["app": relation("apps", appID)])
let versionID = id(version)
say("Version \(versionString): \(state(version).isEmpty ? "made" : state(version))\(firstInStore ? ", the first in the Store (no What's New)" : "")")

// Name, subtitle, privacy policy, categories (the app's information being prepared).
let infos = items(try await api("GET", "/v1/apps/\(appID)/appInfos"))
guard let appInfo = infos.first(where: { editableStates.contains(state($0)) }) ?? infos.first else { fail("the app has no app information") }
try await api("PATCH", "/v1/appInfos/\(id(appInfo))", ["data": ["type": "appInfos", "id": id(appInfo), "relationships": [
    "primaryCategory": relation("appCategories", setting("primaryCategory")),
    "secondaryCategory": relation("appCategories", setting("secondaryCategory")),
]]])
let infoLocalizations = items(try await api("GET", "/v1/appInfos/\(id(appInfo))/appInfoLocalizations"))
for locale in locales {
    var values: JSON = ["privacyPolicyUrl": link(locale, "privacy_url", "privacyPolicyUrl")]
    if let name = text(locale, "name") { values["name"] = name }
    if let subtitle = text(locale, "subtitle") { values["subtitle"] = subtitle }
    try await upsert("appInfoLocalizations",
        existing: infoLocalizations.first { attributes($0)["locale"] as? String == locale },
        attributes: values, creating: ["locale": locale],
        create: ["appInfo": relation("appInfos", id(appInfo))])
    say("  \(locale): name, subtitle, privacy policy")
}

// What App Store Connect shows now for name and subtitle, read back.
for localization in items(try await api("GET", "/v1/appInfos/\(id(appInfo))/appInfoLocalizations")) {
    let values = attributes(localization)
    say("    \(values["locale"] ?? ""): \(values["name"] ?? "-") / \(values["subtitle"] ?? "-")")
}

// The age rating: every question App Store Connect asks is answered in app.json
// (ageRating, null where a question stays unanswered); a question it has that
// app.json leaves out stops the run.
var unanswered: [String] = []
if let answers = app["ageRating"] as? JSON {
    let declaration = try await api("GET", "/v1/appInfos/\(id(appInfo))/ageRatingDeclaration")
    guard let item = declaration["data"] as? JSON else { fail("the app information has no age rating declaration") }
    let current = attributes(item)
    unanswered = current.keys.filter { answers[$0] == nil }.sorted()
    let values = answers.filter { key, value in current.keys.contains(key) && !(value is NSNull) }
    for key in answers.keys.sorted() where !current.keys.contains(key) { say("  age rating: App Store Connect has no question \(key)") }
    try await upsert("ageRatingDeclarations", existing: item, attributes: values, create: [:])
    say("Age rating answered (\(values.count) questions)")
}

// Content rights: whether the app shows, plays or contains content of others.
if let rights = app["contentRights"] as? String {
    let current = attributes(try await api("GET", "/v1/apps/\(appID)")["data"] as? JSON ?? [:])
    if current["contentRightsDeclaration"] as? String != rights {
        try await api("PATCH", "/v1/apps/\(appID)", ["data": ["type": "apps", "id": appID, "attributes": ["contentRightsDeclaration": rights]]])
    }
    say("Content rights: \(rights)")
}

// The accessibility URL: the link on the product page to what the app does for
// accessibility (App Store Connect's App Accessibility; the API's `apps`
// attribute `accessibilityUrl`, one for every language).
if let accessibility = app["accessibilityUrl"] as? String {
    let current = attributes(try await api("GET", "/v1/apps/\(appID)")["data"] as? JSON ?? [:])
    if current["accessibilityUrl"] as? String != accessibility {
        try await api("PATCH", "/v1/apps/\(appID)", ["data": ["type": "apps", "id": appID, "attributes": ["accessibilityUrl": accessibility]]])
    }
    say("Accessibility URL: \(accessibility)")
}

let territories: [String] = items(try await api("GET", query("/v1/territories", ["limit": "200"]))).map(id)

// The license agreement (app.json eula, a Markdown file), for every territory.
if let eulaPath = app["eula"] as? String {
    guard let markdown = try? String(contentsOf: root.appendingPathComponent(eulaPath), encoding: .utf8) else { fail("can't read \(eulaPath)") }
    let agreement = markdown
        .replacingOccurrences(of: #"(?m)^#+ +"#, with: "", options: .regularExpression)
        .replacingOccurrences(of: #"<(https?://[^>]+)>"#, with: "$1", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let all: JSON = ["data": territories.map { ["type": "territories", "id": $0] }]
    let existing = try await api("GET", "/v1/apps/\(appID)/endUserLicenseAgreement", missingOK: true)["data"] as? JSON
    if let existing {
        try await api("PATCH", "/v1/endUserLicenseAgreements/\(id(existing))", ["data": ["type": "endUserLicenseAgreements", "id": id(existing),
            "attributes": ["agreementText": agreement], "relationships": ["territories": all]]])
    } else {
        try await api("POST", "/v1/endUserLicenseAgreements", ["data": ["type": "endUserLicenseAgreements",
            "attributes": ["agreementText": agreement], "relationships": ["app": relation("apps", appID), "territories": all]]])
    }
    say("License agreement from \(eulaPath), for \(territories.count) territories")
}

// Where the app is sold: everywhere but app.json's unavailableTerritories, new territories included.
if let excluded = app["unavailableTerritories"] as? [String] {
    let availability = try await api("GET", "/v1/apps/\(appID)/appAvailabilityV2", missingOK: true)["data"] as? JSON
    if let availability {
        // The API can't change availableInNewTerritories of an existing availability
        guard attributes(availability)["availableInNewTerritories"] as? Bool == true else {
            fail("the app isn't made available in new territories: turn that on in App Store Connect (Pricing and Availability)")
        }
        let list = try await api("GET", query("/v2/appAvailabilities/\(id(availability))/territoryAvailabilities", ["include": "territory", "limit": "200"]))
        var changed = 0
        for entry in items(list) {
            let territory = ((entry["relationships"] as? JSON)?["territory"] as? JSON)?["data"] as? JSON
            let wanted = !excluded.contains(territory.map(id) ?? "")
            if attributes(entry)["available"] as? Bool != wanted {
                try await api("PATCH", "/v1/territoryAvailabilities/\(id(entry))", ["data": ["type": "territoryAvailabilities", "id": id(entry), "attributes": ["available": wanted]]])
                changed += 1
            }
        }
        say("Availability: all but \(excluded.joined(separator: ", ")) (\(changed) changed)")
    } else {
        let local = territories.enumerated().map { index, territory in (id: "${t\(index)}", territory: territory) }
        try await api("POST", "/v2/appAvailabilities", [
            "data": ["type": "appAvailabilities", "attributes": ["availableInNewTerritories": true], "relationships": [
                "app": relation("apps", appID),
                "territoryAvailabilities": ["data": local.map { ["type": "territoryAvailabilities", "id": $0.id] }],
            ]],
            "included": local.map { ["type": "territoryAvailabilities", "id": $0.id, "attributes": ["available": !excluded.contains($0.territory)],
                                     "relationships": ["territory": relation("territories", $0.territory)]] },
        ])
        say("Availability: all but \(excluded.joined(separator: ", ")), made")
    }
}

// Description, keywords, promotional text, URLs, What's New; then the screenshots.
let versionLocalizations = items(try await api("GET", "/v1/appStoreVersions/\(versionID)/appStoreVersionLocalizations"))
// Screenshots: app.json names the motifs and, per Store locale, the language of the
// light originals build/screenshots/<lang>/<motif>-light[-<lang>].png
// (Scripts/fetch_screenshots.sh); the PNGs App Store Connect takes are made from
// them here (Scripts/make_store_screenshots.swift), once per language, in a
// temporary folder. They show in app.json's order, the first one first; "a+b" is
// one picture of two windows.
let screenshotPlan = app["screenshots"] as? [String: Any] ?? [:]
let storeShots = screenshotPlan["shots"] as? [String] ?? []
let shotLanguages = screenshotPlan["languages"] as? [String: String] ?? [:]
let storeShotsFolder = FileManager.default.temporaryDirectory.appendingPathComponent("schnellbild-store-\(ProcessInfo.processInfo.processIdentifier)")
var madeStoreShots: [String: URL] = [:]
// The app preview: app.json's "preview" names the video (H.264, 1920 × 1080, 15 to 30 s,
// stereo AAC: Apple's App Preview specifications for the Mac) and the frame shown
// before it plays; the same video for every locale.
let previewPlan = app["preview"] as? [String: String] ?? [:]
let previewFile = previewPlan["file"].map { root.appendingPathComponent($0) }
if let previewFile, !FileManager.default.fileExists(atPath: previewFile.path) { fail("\(previewFile.path) is missing") }

func storeScreenshots(_ language: String) throws -> URL {
    if let folder = madeStoreShots[language] { return folder }
    let folder = storeShotsFolder.appendingPathComponent(language)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let originals = storeShots.map { $0.split(separator: "+").map { root.appendingPathComponent("build/screenshots/\(language)/\($0)-light\(language == "en" ? "" : "-\(language)").png").path } }
    for original in originals.joined() where !FileManager.default.fileExists(atPath: original) { fail("\(original) is missing (Scripts/fetch_screenshots.sh)") }
    let make = Process()
    make.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    make.arguments = ["swift", root.appendingPathComponent("Scripts/make_store_screenshots.swift").path, folder.path] + originals.map { $0.joined(separator: "+") }
    make.standardOutput = FileHandle.nullDevice
    try make.run()
    make.waitUntilExit()
    guard make.terminationStatus == 0 else { fail("make_store_screenshots.swift failed for \(language)") }
    madeStoreShots[language] = folder
    return folder
}

for locale in locales {
    let existing = versionLocalizations.first { attributes($0)["locale"] as? String == locale }
    var values: JSON = ["supportUrl": link(locale, "support_url", "supportUrl"), "marketingUrl": link(locale, "marketing_url", "marketingUrl")]
    for (field, key) in [("description", "description"), ("keywords", "keywords"), ("promotional_text", "promotionalText")] {
        if let value = text(locale, field) { values[key] = value }
    }
    if !firstInStore, let notes = text(locale, "release_notes") { values["whatsNew"] = notes }
    let localization = try await upsert("appStoreVersionLocalizations", existing: existing, attributes: values,
                                        creating: ["locale": locale], create: ["appStoreVersion": relation("appStoreVersions", versionID)])
    say("  \(locale): description, keywords, promotional text, URLs\(values["whatsNew"] == nil ? "" : ", What's New")")
    if let language = shotLanguages[locale] {
        try await screenshots(for: id(localization), from: try storeScreenshots(language), locale: locale)
    }
    if let preview = previewFile {
        try await appPreview(for: id(localization), file: preview, locale: locale)
    } else {
        try await removeAppPreviews(of: id(localization), locale: locale)
    }
}

/// Makes the Mac screenshots of a localization those in the folder, in name order;
/// only if they differ (by checksum), so an unchanged set isn't uploaded again.
func screenshots(for localizationID: String, from folder: URL, locale: String) async throws {
    let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.pathExtension.lowercased() == "png" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    guard !files.isEmpty else { say("  \(locale): no screenshots in \(folder.path)"); return }
    let local = try files.map { try Data(contentsOf: $0) }
    let checksums = local.map(md5)

    let sets = items(try await api("GET", "/v1/appStoreVersionLocalizations/\(localizationID)/appScreenshotSets"))
    var set = sets.first { attributes($0)["screenshotDisplayType"] as? String == "APP_DESKTOP" } ?? [:]
    if set.isEmpty {
        set = try await upsert("appScreenshotSets", existing: nil, attributes: ["screenshotDisplayType": "APP_DESKTOP"],
                               create: ["appStoreVersionLocalization": relation("appStoreVersionLocalizations", localizationID)])
    }
    let current = items(try await api("GET", "/v1/appScreenshotSets/\(id(set))/appScreenshots"))
    if current.map({ attributes($0)["sourceFileChecksum"] as? String ?? "" }) == checksums, !current.contains(where: failedProcessing) {
        say("  \(locale): \(files.count) screenshots, unchanged"); return
    }
    // A set holds at most ten screenshots, so the old ones go before the new ones come
    // (each request tried again on a hiccup, send); a run that fails between leaves the
    // set short until the next run, and nothing is submitted
    // 404: gone already (a DELETE sent again after a hiccup whose first try took effect)
    for shot in current { try await api("DELETE", "/v1/appScreenshots/\(id(shot))", missingOK: true) }
    for (index, file) in files.enumerated() {
        try await upload("appScreenshots", file: file, data: local[index], checksum: checksums[index],
                         into: ["appScreenshotSet": relation("appScreenshotSets", id(set))])
    }
    say("  \(locale): \(files.count) screenshots uploaded")
}

func md5(_ data: Data) -> String { Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined() }

/// Reserves an asset (a screenshot or a preview) in its set, sends its parts as
/// App Store Connect's upload operations say, then marks it uploaded with its checksum.
func upload(_ type: String, file: URL, data: Data, checksum: String, attributes extra: JSON = [:], into set: JSON) async throws {
    var values: JSON = ["fileName": file.lastPathComponent, "fileSize": data.count]
    values.merge(extra) { $1 }
    let reservation = try await upsert(type, existing: nil, attributes: values, create: set)
    for operation in attributes(reservation)["uploadOperations"] as? [JSON] ?? [] {
        guard let urlString = operation["url"] as? String, let url = URL(string: urlString),
              let offset = operation["offset"] as? Int, let length = operation["length"] as? Int else { fail("unexpected upload operation") }
        var request = URLRequest(url: url)
        request.httpMethod = operation["method"] as? String ?? "PUT"
        for header in operation["requestHeaders"] as? [JSON] ?? [] {
            if let name = header["name"] as? String, let value = header["value"] as? String { request.setValue(value, forHTTPHeaderField: name) }
        }
        let (_, status) = try await send(request, body: data.subdata(in: offset..<(offset + length)))
        guard (200..<300).contains(status) else { fail("upload of \(file.lastPathComponent) failed (\(status))") }
    }
    try await api("PATCH", "/v1/\(type)/\(id(reservation))", ["data": ["type": type, "id": id(reservation),
        "attributes": ["uploaded": true, "sourceFileChecksum": checksum]]])
    // App Store Connect processes the file after the upload: one it refuses stops the
    // run; one still processing after the wait is looked at again by the next run,
    // which uploads it again if it failed (failedProcessing)
    for _ in 0..<(type == "appPreviews" ? 20 : 12) {
        let asset = try await api("GET", "/v1/\(type)/\(id(reservation))")["data"] as? JSON ?? [:]
        if failedProcessing(asset) {
            let errors = ((attributes(asset)["assetDeliveryState"] as? JSON)?["errors"] as? [JSON] ?? []).map { "\($0["code"] ?? ""): \($0["description"] ?? "")" }
            fail("App Store Connect couldn't process \(file.lastPathComponent): \(errors.joined(separator: "; "))")
        }
        if deliveryState(asset) == "COMPLETE" { return }
        try await Task.sleep(nanoseconds: 15_000_000_000)
    }
    say("  \(file.lastPathComponent): still processing in App Store Connect, the next run checks it")
}

/// The processing state of an uploaded screenshot or preview (assetDeliveryState.state).
func deliveryState(_ asset: JSON) -> String { (attributes(asset)["assetDeliveryState"] as? JSON)?["state"] as? String ?? "" }
func failedProcessing(_ asset: JSON) -> Bool { deliveryState(asset) == "FAILED" }

/// Without a "preview" in app.json the Store shows none (a video would stand before
/// the first screenshot): a new version takes over the last one's.
func removeAppPreviews(of localizationID: String, locale: String) async throws {
    for set in items(try await api("GET", "/v1/appStoreVersionLocalizations/\(localizationID)/appPreviewSets")) {
        for preview in items(try await api("GET", "/v1/appPreviewSets/\(id(set))/appPreviews")) {
            try await api("DELETE", "/v1/appPreviews/\(id(preview))", missingOK: true)
            say("  \(locale): app preview removed")
        }
    }
}

/// Makes the Mac app preview of a localization the video given, only if it differs
/// (by checksum) or its poster frame changed.
func appPreview(for localizationID: String, file: URL, locale: String) async throws {
    let data = try Data(contentsOf: file)
    let checksum = md5(data)
    let frame = previewPlan["frame"] ?? "00:00:05:00"
    let sets = items(try await api("GET", "/v1/appStoreVersionLocalizations/\(localizationID)/appPreviewSets"))
    var set = sets.first { attributes($0)["previewType"] as? String == "DESKTOP" } ?? [:]
    if set.isEmpty {
        set = try await upsert("appPreviewSets", existing: nil, attributes: ["previewType": "DESKTOP"],
                               create: ["appStoreVersionLocalization": relation("appStoreVersionLocalizations", localizationID)])
    }
    let current = items(try await api("GET", "/v1/appPreviewSets/\(id(set))/appPreviews"))
    if current.count == 1, attributes(current[0])["sourceFileChecksum"] as? String == checksum, !failedProcessing(current[0]) {
        if attributes(current[0])["previewFrameTimeCode"] as? String != frame {
            try await api("PATCH", "/v1/appPreviews/\(id(current[0]))", ["data": ["type": "appPreviews", "id": id(current[0]),
                "attributes": ["previewFrameTimeCode": frame]]])
            say("  \(locale): app preview, poster frame set"); return
        }
        say("  \(locale): app preview, unchanged"); return
    }
    for preview in current { try await api("DELETE", "/v1/appPreviews/\(id(preview))", missingOK: true) }
    try await upload("appPreviews", file: file, data: data, checksum: checksum,
                     attributes: ["mimeType": "video/mp4", "previewFrameTimeCode": frame],
                     into: ["appPreviewSet": relation("appPreviewSets", id(set))])
    say("  \(locale): app preview uploaded")
}

// Notes for the review (and the contact's fields the version has none of yet).
if let notes = try? String(contentsOf: metadata.appendingPathComponent("review_notes.txt"), encoding: .utf8) {
    // A version without review details: 404 (a missing to-one resource) or no data
    let detail = try await api("GET", "/v1/appStoreVersions/\(versionID)/appStoreReviewDetail", missingOK: true)
    var values: JSON = ["notes": notes.trimmingCharacters(in: .whitespacesAndNewlines), "demoAccountRequired": false]
    let existing = detail["data"] as? JSON
    let current = existing.map(attributes) ?? [:]
    let contactFields = [("contactFirstName", "firstName"), ("contactLastName", "lastName"), ("contactPhone", "phone"), ("contactEmail", "email")]
    func missing(_ key: String) -> Bool { ((current[key] as? String) ?? "").isEmpty }
    // An empty ASC_REVIEW_CONTACT (appstore.yml without the secret) is no contact
    let contact = (env["ASC_REVIEW_CONTACT"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    if !contact.isEmpty && contactFields.contains(where: { missing($0.0) }) {
        guard let fields = (try? JSONSerialization.jsonObject(with: Data(contact.utf8))) as? [String: String] else {
            fail("ASC_REVIEW_CONTACT isn't a JSON object of firstName, lastName, phone, email")
        }
        for (key, field) in contactFields where missing(key) { values[key] = fields[field] }
    }
    try await upsert("appStoreReviewDetails", existing: existing, attributes: values,
                     create: ["appStoreVersion": relation("appStoreVersions", versionID)])
    let noContact = contactFields.contains { missing($0.0) && ((values[$0.0] as? String) ?? "").isEmpty }
    say("Review notes set\(noContact ? " (enter the review contact once in App Store Connect)" : "")")
}

// The build: waits until Apple has processed the upload, then picks it.
if let build = processedBuild {
    try await api("PATCH", "/v1/appStoreVersions/\(versionID)/relationships/build", relation("builds", id(build)))
    say("Build \(buildNumber) picked for \(versionString)")
    if attributes(build)["usesNonExemptEncryption"] == nil || attributes(build)["usesNonExemptEncryption"] is NSNull {
        say("Note: the build's export compliance (encryption) is still to be answered in App Store Connect")
    }
}
if !unanswered.isEmpty {
    fail("age rating questions app.json doesn't answer (add them to ageRating): " + unanswered.joined(separator: ", "))
}
// The submission: an open review submission of the app (or a new one) gets the
// version as its item and is sent. Apple refuses it while App Privacy isn't answered.
if submit {
    let open = items(try await api("GET", query("/v1/reviewSubmissions", [
        "filter[app]": appID, "filter[platform]": "MAC_OS", "filter[state]": "READY_FOR_REVIEW",
    ]))).first
    var submissionID = open.map(id) ?? ""
    if submissionID.isEmpty {
        submissionID = id(try await upsert("reviewSubmissions", existing: nil, attributes: ["platform": "MAC_OS"],
                                           create: ["app": relation("apps", appID)]))
    }
    let included = try await api("GET", query("/v1/reviewSubmissions/\(submissionID)/items", ["include": "appStoreVersion"]))
    let hasVersion = items(included).contains { item in
        (((item["relationships"] as? JSON)?["appStoreVersion"] as? JSON)?["data"] as? JSON).map(id) == versionID
    }
    if !hasVersion {
        try await api("POST", "/v1/reviewSubmissionItems", ["data": ["type": "reviewSubmissionItems", "relationships": [
            "reviewSubmission": relation("reviewSubmissions", submissionID),
            "appStoreVersion": relation("appStoreVersions", versionID),
        ]]])
    }
    try await api("PATCH", "/v1/reviewSubmissions/\(submissionID)",
                  ["data": ["type": "reviewSubmissions", "id": submissionID, "attributes": ["submitted": true]]])
    say("Version \(versionString) submitted for review")
} else {
    say("Done. In App Store Connect: App Privacy (\"Data Not Collected\") once; then submit (appstore.yml -f submit=true, or the button).")
}
