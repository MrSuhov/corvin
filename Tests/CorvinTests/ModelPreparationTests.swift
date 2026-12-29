import Combine
import XCTest
@testable import Corvin

/// A chosen model is loaded and warmed up at once, so the first dictation does
/// not pay for it.
final class ModelPreparationTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("corvin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        UserDefaults.standard.removeObject(forKey: "activeModelId")
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: "activeModelId")
        try? FileManager.default.removeItem(at: directory)
    }

    private func model(_ id: String, family: ModelFamily = .whisper) -> WhisperModel {
        WhisperModel(id: id, name: id, size: "1 MB", ramRequired: "", quality: "", speed: "",
                     downloadURL: URL(string: "https://huggingface.co/x/y/resolve/abc/\(id).bin")!,
                     sha256: "", recommended: false, chipRequirement: nil, tier: .free,
                     family: family, sizeBytes: nil)
    }

    /// Files that are not models: loading fails fast, the attempt is what counts.
    func testChosenModelIsPreparedWithoutADictation() throws {
        let manager = ModelManager(modelsDirectory: directory)
        manager.apply(catalog: [model("a"), model("b")])
        let engine = TranscriptionEngine(modelManager: manager)
        var seen: [String?] = []
        let done = expectation(description: "both prepared")
        let watching = manager.$preparingModelID.dropFirst().removeDuplicates().sink {
            seen.append($0)
            if seen.count == 4 { done.fulfill() }
        }
        defer { watching.cancel() }

        try Data("a".utf8).write(to: directory.appendingPathComponent("ggml-a.bin"))
        try Data("b".utf8).write(to: directory.appendingPathComponent("ggml-b.bin"))
        manager.refreshModelStatus()          // the first downloaded model becomes active
        XCTAssertEqual(manager.activeModel?.id, "a")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            manager.refreshModelStatus()      // same model: nothing to prepare
            manager.setActiveModel(manager.models[1])
        }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(seen, ["a", nil, "b", nil])
        withExtendedLifetime(engine) {}
    }

    /// Real models, by hand: switching between them leaves the new one loaded.
    ///
    ///     CORVIN_GIGAAM_MODEL=….gguf CORVIN_WHISPER_MODEL=….bin CORVIN_CLIP=….wav \
    ///     swift test --filter ModelPreparationTests 2>&1 | grep "field check"
    func testSwitchedModelIsReadyForTheFirstDictation() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let gigaam = env["CORVIN_GIGAAM_MODEL"], let whisper = env["CORVIN_WHISPER_MODEL"],
              let clip = env["CORVIN_CLIP"] else {
            throw XCTSkip("set CORVIN_GIGAAM_MODEL, CORVIN_WHISPER_MODEL and CORVIN_CLIP")
        }
        let manager = ModelManager(modelsDirectory: directory)
        let models = [model("w"), model("g", family: .gigaam)]
        for (model, path) in zip(models, [whisper, gigaam]) {
            try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent(model.fileName),
                                                       withDestinationURL: URL(fileURLWithPath: path))
        }
        manager.apply(catalog: models)
        let engine = TranscriptionEngine(modelManager: manager)
        engine.warmup()
        XCTAssertEqual(engine.preparedModelID, "w")

        let pcm = try AudioFileDecoder.decode(url: URL(fileURLWithPath: clip))
        for target in [1, 0, 1] {
            let id = models[target].id
            let started = Date()
            await MainActor.run { manager.setActiveModel(manager.models[target]) }
            while engine.preparedModelID != id, Date().timeIntervalSince(started) < 60 {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertEqual(engine.preparedModelID, id)
            let prepared = Date()
            let result = try await engine.transcribeTimed(audioData: pcm, options: TranscriptionOptions())
            print("field check \(id): prepared in \(prepared.timeIntervalSince(started)) s, "
                  + "first run \(Date().timeIntervalSince(prepared)) s: \(result.text)")
            XCTAssertFalse(result.text.isEmpty)
        }
    }
}
