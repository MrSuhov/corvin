import XCTest
@testable import Corvin

/// Which models get an update offered, and what replacing a file does.
final class ModelUpdateTests: XCTestCase {

    private var directory: URL!
    private let old = Data("old weights".utf8)
    private let new = Data("new weights".utf8)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("corvin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func hash(_ data: Data) throws -> String {
        let file = directory.appendingPathComponent("hash-\(UUID().uuidString)")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try XCTUnwrap(ModelCatalog.sha256(ofFileAt: file))
    }

    private func model(_ id: String, _ data: Data) throws -> WhisperModel {
        WhisperModel(id: id, name: id, size: "1 MB", ramRequired: "", quality: "", speed: "",
                     downloadURL: URL(string: "https://huggingface.co/x/y/resolve/abc/\(id).bin")!,
                     sha256: try hash(data), recommended: false, chipRequirement: nil, tier: .free,
                     sizeBytes: Int64(data.count))
    }

    private func put(_ data: Data, for model: WhisperModel) throws {
        try data.write(to: directory.appendingPathComponent(model.fileName))
    }

    private func staged(_ data: Data) throws -> URL {
        let file = directory.appendingPathComponent(".download-\(UUID().uuidString)")
        try data.write(to: file)
        return file
    }

    private func install(_ data: Data, _ model: WhisperModel, in manager: ModelManager) throws {
        try manager.install(try staged(data), tag: ModelDownloadTag(modelID: model.id, sha256: model.sha256),
                            actualSHA256: try hash(data))
    }

    func testOnlyDownloadedModelsAreOffered() throws {
        let manager = ModelManager(modelsDirectory: directory)
        manager.apply(catalog: [try model("a", old), try model("b", old)])
        try install(old, try model("a", old), in: manager)
        XCTAssertTrue(manager.outdatedModels.isEmpty)

        manager.apply(catalog: [try model("a", new), try model("b", new)])
        XCTAssertEqual(manager.outdatedModels.map(\.id), ["a"])
        XCTAssertEqual(ModelUpdateCenter.items(models: manager.models, diarizationBytes: nil).map(\.name), ["a"])
        XCTAssertEqual(ModelUpdateCenter.items(models: manager.models, diarizationBytes: 5).map(\.sizeBytes),
                       [Int64(new.count), 5])
    }

    func testUpdateReplacesFileAndReportsIt() throws {
        let manager = ModelManager(modelsDirectory: directory)
        manager.apply(catalog: [try model("a", old)])
        var replaced: [String] = []
        let watching = manager.modelFileReplaced.sink { replaced.append($0) }
        defer { watching.cancel() }
        try install(old, try model("a", old), in: manager)
        XCTAssertEqual(replaced, [], "a first download replaces nothing")

        let updated = try model("a", new)
        manager.apply(catalog: [updated])
        try install(new, updated, in: manager)
        XCTAssertEqual(try Data(contentsOf: manager.modelPath(for: updated)), new)
        XCTAssertEqual(replaced, ["a"])
        XCTAssertTrue(manager.outdatedModels.isEmpty)
    }

    func testBadDownloadLeavesTheInstalledFile() throws {
        let manager = ModelManager(modelsDirectory: directory)
        manager.apply(catalog: [try model("a", old)])
        try install(old, try model("a", old), in: manager)
        let updated = try model("a", new)
        manager.apply(catalog: [updated])
        XCTAssertThrowsError(try install(Data("garbage".utf8), updated, in: manager))
        XCTAssertEqual(try Data(contentsOf: manager.modelPath(for: updated)), old)
        XCTAssertEqual(manager.outdatedModels.map(\.id), ["a"])
    }

    /// The catalogue moved on while the previous version was downloading: the
    /// file is fine, it is just already outdated.
    func testDownloadIsCheckedAgainstTheVersionItWasStartedFor() throws {
        let manager = ModelManager(modelsDirectory: directory)
        let started = try model("a", old)
        manager.apply(catalog: [try model("a", new)])
        try install(old, started, in: manager)
        XCTAssertEqual(manager.outdatedModels.map(\.id), ["a"])
    }

    /// A model bundled with the app has no record and, retrained, the same size.
    func testFileWithoutRecordIsHashed() throws {
        XCTAssertEqual(old.count, new.count)
        let current = try model("current", old), outdated = try model("outdated", new)
        try put(old, for: current)
        try put(old, for: outdated)
        let manager = ModelManager(modelsDirectory: directory)
        manager.apply(catalog: [current, outdated])

        let hashed = expectation(for: NSPredicate { _, _ in !manager.outdatedModels.isEmpty }, evaluatedWith: nil)
        wait(for: [hashed], timeout: 5)
        XCTAssertEqual(manager.outdatedModels.map(\.id), ["outdated"])
    }

    func testResumeDataBelongsToOneVersion() throws {
        let manager = ModelManager(modelsDirectory: directory)
        let before = try model("a", old)
        let name = ModelDownloadTag(modelID: "a", sha256: before.sha256).resumeFileName
        try Data("resume".utf8).write(to: directory.appendingPathComponent(name))
        XCTAssertNotNil(manager.loadResumeData(for: before))
        XCTAssertNil(manager.loadResumeData(for: try model("a", new)))
    }

    func testTagSurvivesTaskDescription() {
        for tag in [ModelDownloadTag(modelID: "small.en", sha256: "ABC"), ModelDownloadTag(modelID: "a", sha256: "")] {
            XCTAssertEqual(ModelDownloadTag(taskDescription: tag.taskDescription), tag)
        }
        XCTAssertNil(ModelDownloadTag(taskDescription: nil))
        XCTAssertNil(ModelDownloadTag(taskDescription: "something else entirely"))
    }
}
