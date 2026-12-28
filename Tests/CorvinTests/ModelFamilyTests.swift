import XCTest
@testable import Corvin

/// Non-whisper models in the catalogue: which build sees them, where they
/// live on disk, and how their words are timed.
final class ModelFamilyTests: XCTestCase {

    private func entry(_ id: String, family: String? = nil, languages: [String]? = nil,
                       minAppVersion: String? = nil, engine: String? = nil) -> [String: Any] {
        var e: [String: Any] = [
            "id": id, "name": id, "size": "1 MB", "ramRequired": "~1 MB", "quality": "q", "speed": "s",
            "downloadURL": "https://huggingface.co/x/y/resolve/abc/\(id).bin",
            "sha256": String(repeating: "0", count: 64), "recommended": false, "tier": "free",
        ]
        if let family { e["family"] = family }
        if let languages { e["languages"] = languages }
        if let minAppVersion { e["minAppVersion"] = minAppVersion }
        if let engine { e["engine"] = engine }
        return e
    }

    private func decode(_ entries: [[String: Any]], appVersion: String = "1.5.4") throws -> [WhisperModel]? {
        let data = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "models": entries])
        return ModelCatalog.decode(data, appVersion: appVersion)
    }

    func testEntryWithoutFamilyIsWhisper() throws {
        let model = try XCTUnwrap(try decode([entry("small")])?.first)
        XCTAssertEqual(model.family, .whisper)
        XCTAssertNil(model.languages)
        XCTAssertTrue(model.supportsPrompt)
        XCTAssertTrue(model.supportsStreaming)
    }

    func testGigaAMEntryCarriesFamilyAndLanguage() throws {
        let model = try XCTUnwrap(try decode([entry("gigaam-v3-q8", family: "gigaam", languages: ["ru"])])?.first)
        XCTAssertEqual(model.family, .gigaam)
        XCTAssertEqual(model.languages, ["ru"])
        XCTAssertFalse(model.supportsPrompt)
        XCTAssertFalse(model.supportsStreaming)
    }

    /// An older build would take a GGUF for a whisper model; the manifest
    /// hides it with minAppVersion.
    func testGigaAMHiddenFromOlderApp() throws {
        let models = try decode([entry("small"), entry("gigaam-v3-q8", family: "gigaam", minAppVersion: "1.5.4")],
                                appVersion: "1.5.3")
        XCTAssertEqual(models?.map(\.id), ["small"])
    }

    func testLanguageOfModelThatDoesNotReportIt() {
        XCTAssertEqual(SpokenLanguage.guess(from: "", among: []), "")
        XCTAssertEqual(SpokenLanguage.guess(from: "Hello", among: ["ru"]), "ru")
        XCTAssertEqual(SpokenLanguage.guess(from: "Ask not what your country can do for you.", among: ["ru", "en"]), "en")
        XCTAssertEqual(SpokenLanguage.guess(from: "Давай созвонимся завтра утром.", among: ["ru", "en"]), "ru")
    }

    /// The test bundle has no strings, so the keys are what tells them apart.
    func testLanguagesLabel() throws {
        func label(_ id: String) -> String? { WhisperModel.all.first { $0.id == id }?.languagesLabel }
        XCTAssertNil(label("small"))
        XCTAssertTrue(try XCTUnwrap(label("gigaam-v4-q8")).hasPrefix("models.onlyLanguages"))
        XCTAssertTrue(try XCTUnwrap(label("gigaam-multilingual-v2-q8")).hasPrefix("models.languageCount"))
    }

    /// A model of a family this build has never heard of needs a new engine at
    /// most, never a new app.
    func testAnyFamilyTheEngineIsNewEnoughFor() throws {
        let current = try XCTUnwrap(TranscribeCppRuntime.version)
        let models = try decode([
            entry("small"),
            entry("now", family: "parakeet", minAppVersion: "99.0", engine: current),
            entry("older", family: "gigaam", engine: "0.2.4"),
            entry("newer", family: "gigaam", engine: "99.0.0"),
            entry("no-engine", family: "parakeet"),
        ])
        XCTAssertEqual(models?.map(\.id), ["small", "now", "older"])
        XCTAssertEqual(models?[1].fileName, "now.gguf")
        XCTAssertEqual(models?[1].supportsPrompt, false)
    }

    func testBundledCatalogue() {
        XCTAssertGreaterThan(WhisperModel.all.count, 20)
        XCTAssertEqual(WhisperModel.all.filter(\.recommended).map(\.id), ["small"])
        XCTAssertTrue(WhisperModel.all.contains { $0.id == "gigaam-v4-q8" })
    }

    func testFileNamesByFamily() {
        let whisper = WhisperModel.all.first { $0.id == "small" }
        XCTAssertEqual(whisper?.fileName, "ggml-small.bin")
        let gigaam = WhisperModel.all.first { $0.family == .gigaam }
        XCTAssertEqual(gigaam?.fileName, "\(gigaam?.id ?? "").gguf")
    }

    /// Parakeet's rows open a word with a plain space.
    func testWordsAssembledFromSpacedTokens() {
        let words = TranscribeCppWords.words(from: [
            (" На", 80, 160), ("чиная", 160, 400), (" с", 480, 560), (" 19", 640, 720), ("88", 720, 900), (".", 900, 960),
        ])
        XCTAssertEqual(words.map(\.text), ["Начиная", "с", "1988."])
        XCTAssertEqual(words[2].start, 0.64, accuracy: 0.001)
    }

    /// Token rows as GigaAM returns them for "Такой чек на $75 000."
    func testWordsAssembledFromTokens() {
        let mark = TranscribeCppWords.wordMark
        let tokens: [(text: String, startMs: Int64, endMs: Int64)] = [
            ("\(mark)Так", 120, 160), ("ой", 240, 280),
            (mark, 320, 360), ("че", 400, 440), ("к", 520, 560),
            ("\(mark)на", 880, 920),
            (mark, 1040, 1080), ("$", 1120, 1160), ("7", 1200, 1240), ("5", 1640, 1680),
            ("\(mark)000", 1920, 1960), (".", 2800, 2840),
        ]
        let words = TranscribeCppWords.words(from: tokens)
        XCTAssertEqual(words.map(\.text), ["Такой", "чек", "на", "$75", "000."])
        XCTAssertEqual(words[1].start, 0.4, accuracy: 0.001)
        XCTAssertEqual(words[1].end, 0.56, accuracy: 0.001)
        XCTAssertEqual(words.last?.end ?? 0, 2.84, accuracy: 0.001)
    }
}
