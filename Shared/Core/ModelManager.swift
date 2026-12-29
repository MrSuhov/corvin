import Foundation
import Combine
import CryptoKit

enum ChipType: String, Codable {
    case applesilicon
    case intel
}

enum ModelTier: String, Codable {
    case free
    case pro
}

/// Which runtime loads a model. Whisper models are ggml `.bin` files run by
/// whisper.cpp; every other family is a GGUF file run by transcribe.cpp
/// (`CTranscribe`), which reads the architecture from the file itself. So a
/// family is only a name here: one this build has never heard of works as long
/// as the engine is new enough for it (`TranscribeCppRuntime.supports`).
struct ModelFamily: RawRepresentable, Codable, Equatable {
    let rawValue: String
    static let whisper = ModelFamily(rawValue: "whisper")
    static let gigaam = ModelFamily(rawValue: "gigaam")
}

struct WhisperModel: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    let size: String
    let ramRequired: String
    let quality: String
    let speed: String
    let downloadURL: URL
    let sha256: String
    let recommended: Bool
    let chipRequirement: ChipType? // nil = works on both
    let tier: ModelTier
    var family: ModelFamily = .whisper
    /// ISO 639-1 codes the model recognises; nil = multilingual (whisper).
    var languages: [String]? = nil
    /// Exact download size. Only the remote manifest knows it; the compiled-in
    /// catalogue leaves it nil and falls back to the human-readable `size`.
    var sizeBytes: Int64? = nil
    var isDownloaded: Bool = false
    var downloadProgress: Double = 0
    /// True when the manifest advertises a different sha256 than the copy on disk.
    var updateAvailable: Bool = false

    var isPro: Bool { tier == .pro }

    /// Takes a vocabulary as an initial prompt (`TranscriptionEngine.fitPrompt`).
    var supportsPrompt: Bool { family == .whisper }
    /// Can run `WhisperStreamingRecognizer` (realtime dictation).
    var supportsStreaming: Bool { family == .whisper }

    /// "только русский", or "21 язык" when the names would not fit, in the
    /// language the app is shown in; nil for whisper. A badge on the model's
    /// row: otherwise it would look like a drop-in for whisper.
    var languagesLabel: String? {
        guard let languages, !languages.isEmpty else { return nil }
        if languages.count > 3 { return "models.languageCount".localized(with: languages.count) }
        let names = languages.map { LocalizedBundle.locale.localizedString(forLanguageCode: $0) ?? $0 }
        return "models.onlyLanguages".localized(with: names.joined(separator: ", "))
    }

    /// Name on disk in the models directory.
    var fileName: String {
        family == .whisper ? "ggml-\(name).bin" : "\(id).gguf"
    }

    /// The catalogue this build shipped with, for when the manifest cannot be
    /// reached. `Shared/Resources/ModelCatalog.json` is also what the manifest
    /// is generated from, so models are added there and not in code.
    static let all: [WhisperModel] = ModelCatalog.bundledModels()
}

/// What a download task is for. Travels as the task's `taskDescription`, which
/// a background session keeps across launches, so a download is checked against
/// the version it was started for even if the catalogue moved on meanwhile.
struct ModelDownloadTag: Equatable {
    let modelID: String
    /// Empty when the catalogue did not know the hash (compiled-in fallback).
    let sha256: String

    init(modelID: String, sha256: String) {
        self.modelID = modelID
        self.sha256 = sha256.lowercased()
    }

    init?(taskDescription: String?) {
        guard let parts = taskDescription?.split(separator: " ", omittingEmptySubsequences: false),
              parts.count == 2 else { return nil }
        self.init(modelID: String(parts[0]), sha256: String(parts[1]))
    }

    var taskDescription: String { "\(modelID) \(sha256)" }

    /// Resume data continues one exact file, so its name carries the version.
    var resumeFileName: String { ".resume-\(modelID)-\(sha256.prefix(16)).dat" }
}

class ModelManager: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published var models: [WhisperModel] = []
    @Published var activeModel: WhisperModel?
    @Published private(set) var downloadTasks: [String: URLSessionDownloadTask] = [:]
    /// Models present in the manifest that this install has never seen before.
    /// Drives the "new models" badge; cleared once the user opens the model list.
    @Published private(set) var unseenModelIDs: Set<String> = []
    @Published private(set) var catalogSource: ModelCatalog.Source = .bundled

    /// The active model while it is being loaded and warmed up, which on an
    /// iPhone takes seconds. Set by `TranscriptionEngine`, shown in the lists.
    @Published var preparingModelID: String?

    /// The catalogue was re-read and `models` reconciled with it.
    let catalogRefreshed = PassthroughSubject<Void, Never>()
    /// A model's file was replaced by another version; carries the model's id.
    let modelFileReplaced = PassthroughSubject<String, Never>()

    private let modelsDirectory: URL
    private var installedStore: InstalledModelStore!
    private var session: URLSession!
    let chipType: ChipType
    /// Several, because one download can be watched from more than one place:
    /// the menubar's update and the model's card.
    private var progressCallbacks: [String: [(Double) -> Void]] = [:]
    private var completionCallbacks: [String: [(Result<Void, Error>) -> Void]] = [:]
    /// Finished downloads being hashed off the main thread.
    private var verifications = 0
    #if os(iOS)
    private var backgroundEventsDelivered = false
    #endif
    /// Files without an install record being hashed; see `isOutdated`.
    private var hashing: Set<String> = []
    private var resumedIncomplete = false
    private var lastCatalogFetch: Date?
    private var catalogTimer: Timer?

    private static let catalogMaxAge: TimeInterval = 24 * 3600
    /// How often the age is looked at, so a check missed while asleep or
    /// offline is made up within the hour.
    private static let catalogCheckInterval: TimeInterval = 3600

    override convenience init() {
        self.init(modelsDirectory: nil)
    }

    /// - Parameter directory: for tests: models live there and nothing touches
    ///   the network.
    init(modelsDirectory directory: URL?) {
        #if os(iOS)
        chipType = .applesilicon
        #elseif arch(x86_64)
        chipType = .intel
        #else
        chipType = .applesilicon
        #endif

        if let directory {
            modelsDirectory = directory
        } else {
        #if os(iOS)
        if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.corvinvoice.app") {
            modelsDirectory = groupURL.appendingPathComponent("Models", isDirectory: true)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            modelsDirectory = appSupport.appendingPathComponent("Corvin/Models", isDirectory: true)
        }
        #else
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        modelsDirectory = appSupport.appendingPathComponent("Corvin/Models", isDirectory: true)
        #endif
        }
        try? FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)

        super.init()

        // Use background session for iOS to survive app termination
        #if os(iOS)
        let config = URLSessionConfiguration.background(withIdentifier: "com.corvinvoice.ios.modeldownload")
        config.isDiscretionary = false  // Don't delay downloads
        config.sessionSendsLaunchEvents = true  // Wake app when download completes
        #else
        let config = URLSessionConfiguration.default
        #endif
        session = URLSession(configuration: config, delegate: self, delegateQueue: .main)

        installedStore = InstalledModelStore(directory: modelsDirectory)

        models = WhisperModel.all.filter { model in
            model.chipRequirement == nil || model.chipRequirement == chipType
        }

        guard directory == nil else {
            refreshModelStatus()
            return
        }

        removeAbandonedDownloads()
        refreshModelStatus()
        reconnectToExistingTasks()

        // The compiled-in list is shown immediately so the UI never waits on the
        // network; the manifest replaces it a moment later if it is reachable.
        Task { await refreshCatalog() }
        catalogTimer = Timer.scheduledTimer(withTimeInterval: Self.catalogCheckInterval, repeats: true) { [weak self] _ in
            self?.refreshCatalogIfStale()
        }
    }

    // MARK: - Remote catalogue

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Pulls the manifest and reconciles it with what is on disk.
    @MainActor
    func refreshCatalog() async {
        let (fetched, source) = await ModelCatalog.load(cacheDirectory: modelsDirectory, appVersion: appVersion)
        let applicable = fetched.filter { $0.chipRequirement == nil || $0.chipRequirement == chipType }
        guard !applicable.isEmpty else { return }

        let knownIDs = Set(defaults.stringArray(forKey: Self.seenModelsKey) ?? [])
        // On a fresh install everything is "new", which would be noise — adopt the
        // first catalogue silently and only announce what appears after it.
        if knownIDs.isEmpty {
            defaults.set(applicable.map(\.id), forKey: Self.seenModelsKey)
        } else {
            unseenModelIDs = Set(applicable.map(\.id)).subtracting(knownIDs)
            if !unseenModelIDs.isEmpty {
                flog("ModelCatalog: \(unseenModelIDs.count) new models: \(unseenModelIDs.sorted().joined(separator: ", "))")
            }
        }

        catalogSource = source
        if source == .remote { lastCatalogFetch = Date() }
        apply(catalog: applicable)
        if source != .bundled, !resumedIncomplete {
            resumedIncomplete = true
            resumeIncompleteDownloads()
        }
        catalogRefreshed.send()
    }

    /// Once a day while the app runs. Also called on wake (macOS) and when the
    /// app comes to the front (iOS), where timers do not fire on schedule.
    func refreshCatalogIfStale() {
        if let lastCatalogFetch, Date().timeIntervalSince(lastCatalogFetch) < Self.catalogMaxAge { return }
        Task { await refreshCatalog() }
    }

    /// Replaces the list, keeping the progress of downloads under way.
    func apply(catalog: [WhisperModel]) {
        let progress = Dictionary(models.map { ($0.id, $0.downloadProgress) }, uniquingKeysWith: { a, _ in a })
        models = catalog.map { model in
            var model = model
            model.downloadProgress = progress[model.id] ?? 0
            return model
        }
        refreshModelStatus()
    }

    /// Downloaded models the catalogue has another version of. A model that is
    /// not on disk is never here: there is nothing to update.
    var outdatedModels: [WhisperModel] { models.filter { $0.updateAvailable } }

    /// Called when the user opens the model list — stops the badge from nagging.
    func markModelsAsSeen() {
        guard !unseenModelIDs.isEmpty else { return }
        let seen = Set(defaults.stringArray(forKey: Self.seenModelsKey) ?? []).union(models.map(\.id))
        defaults.set(Array(seen), forKey: Self.seenModelsKey)
        unseenModelIDs = []
    }

    private static let seenModelsKey = "seenModelIDs"

    /// Reconnect to any background download tasks that survived app restart
    private func reconnectToExistingTasks() {
        session.getAllTasks { [weak self] tasks in
            guard let self = self else { return }
            flog("reconnectToExistingTasks: found \(tasks.count) existing tasks")
            for case let task as URLSessionDownloadTask in tasks {
                guard let tag = self.tag(of: task) else { continue }
                flog("reconnectToExistingTasks: reconnecting to \(tag.modelID), taskId=\(task.taskIdentifier), state=\(task.state.rawValue)")
                self.downloadTasks[tag.modelID] = task
            }
        }
    }

    /// Tasks started by a build before tags are told by their URL.
    private func tag(of task: URLSessionTask) -> ModelDownloadTag? {
        if let tag = ModelDownloadTag(taskDescription: task.taskDescription) { return tag }
        guard let url = task.originalRequest?.url,
              let model = models.first(where: { $0.downloadURL == url }) else { return nil }
        return ModelDownloadTag(modelID: model.id, sha256: model.sha256)
    }

    private func tag(for model: WhisperModel) -> ModelDownloadTag {
        ModelDownloadTag(modelID: model.id, sha256: model.sha256)
    }

    // MARK: - Resume data persistence

    private func resumeDataPath(for tag: ModelDownloadTag) -> URL {
        modelsDirectory.appendingPathComponent(tag.resumeFileName)
    }

    private func saveResumeData(_ data: Data, for tag: ModelDownloadTag) {
        try? data.write(to: resumeDataPath(for: tag))
    }

    func loadResumeData(for model: WhisperModel) -> Data? {
        try? Data(contentsOf: resumeDataPath(for: tag(for: model)))
    }

    private func clearResumeData(for tag: ModelDownloadTag) {
        try? FileManager.default.removeItem(at: resumeDataPath(for: tag))
    }

    /// Runs once the catalogue is known: resume data belongs to one version of
    /// a file, and data for a version no longer offered is deleted.
    private func resumeIncompleteDownloads() {
        let current = Set(models.map { tag(for: $0).resumeFileName })
        for file in filesInModelsDirectory(prefix: ".resume-") where !current.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
        for model in models where !model.isDownloaded && downloadTasks[model.id] == nil {
            if let resumeData = loadResumeData(for: model) {
                start(session.downloadTask(withResumeData: resumeData), for: model)
            }
        }
    }

    private static let stagedPrefix = ".download-"

    /// Downloads whose verification was cut short by a quit.
    private func removeAbandonedDownloads() {
        for file in filesInModelsDirectory(prefix: Self.stagedPrefix) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func filesInModelsDirectory(prefix: String) -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: modelsDirectory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.lastPathComponent.hasPrefix(prefix) }
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        flog("Download finished for taskId=\(downloadTask.taskIdentifier)")
        guard let tag = tag(of: downloadTask) else {
            flog("Download finished but no model found for taskId=\(downloadTask.taskIdentifier)")
            return
        }

        // The system deletes `location` when this returns, and hashing here
        // would hold the main thread for seconds on a large model — long
        // enough to stall dictation. So keep the file and hash it elsewhere.
        let staged = modelsDirectory.appendingPathComponent(Self.stagedPrefix + UUID().uuidString)
        do {
            try FileManager.default.moveItem(at: location, to: staged)
        } catch {
            flog("Failed to keep the download of \(tag.modelID): \(error)")
            finishDownload(tag.modelID, taskId: downloadTask.taskIdentifier, .failure(error))
            return
        }
        let taskId = downloadTask.taskIdentifier
        verifications += 1
        DispatchQueue.global(qos: .userInitiated).async {
            let actual = ModelCatalog.sha256(ofFileAt: staged)
            DispatchQueue.main.async {
                let result = Result { try self.install(staged, tag: tag, actualSHA256: actual) }
                if case .failure(let error) = result {
                    flog("Model \(tag.modelID): not installed: \(error)")
                    try? FileManager.default.removeItem(at: staged)
                }
                self.finishDownload(tag.modelID, taskId: taskId, result)
                self.verifications -= 1
                self.finishBackgroundEventsIfDone()
            }
        }
    }

    /// Puts a hashed download in place of the model's file. The file already
    /// there stays until the new one has passed the check.
    func install(_ staged: URL, tag: ModelDownloadTag, actualSHA256: String?) throws {
        // The catalogue is fetched over the network, so an unverified download
        // would mean trusting whatever answered the request.
        guard let model = models.first(where: { $0.id == tag.modelID }), let actual = actualSHA256 else {
            throw ModelError.downloadFailed
        }
        let expected = tag.sha256.isEmpty ? model.sha256.lowercased() : tag.sha256
        clearResumeData(for: tag)
        guard expected.isEmpty || actual == expected else {
            flog("Model \(model.id): checksum mismatch, expected \(expected.prefix(12))… got \(actual.prefix(12))…")
            throw ModelError.checksumMismatch
        }

        let destination = modelPath(for: model)
        let replaces = FileManager.default.fileExists(atPath: destination.path)
        if replaces {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: staged)
        } else {
            try FileManager.default.moveItem(at: staged, to: destination)
        }
        installedStore.set(InstalledModelRecord(sha256: actual, sizeBytes: fileSize(destination) ?? 0,
                                                installedAt: Date()),
                           for: model.id)
        refreshModelStatus()
        if activeModel == nil {
            setActiveModel(model)
        }
        flog("Model \(model.id) \(replaces ? "updated" : "downloaded") successfully")
        if replaces { modelFileReplaced.send(model.id) }
    }

    private var lastProgressLog: [String: Date] = [:]

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let modelId = tag(of: downloadTask)?.modelID else { return }
        let p = totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : 0
        if let idx = models.firstIndex(where: { $0.id == modelId }) {
            models[idx].downloadProgress = p
        }
        progressCallbacks[modelId]?.forEach { $0(p) }

        // Log progress every 5 seconds
        let now = Date()
        if lastProgressLog[modelId] == nil || now.timeIntervalSince(lastProgressLog[modelId]!) > 5 {
            lastProgressLog[modelId] = now
            flog("Download progress \(modelId): \(Int(p * 100))% (\(totalBytesWritten)/\(totalBytesExpectedToWrite))")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Without an error `didFinishDownloadingTo` came first and reports the
        // result once the file is verified.
        guard let error else { return }
        guard let tag = tag(of: task) else {
            flog("Task failed but no model found for taskId=\(task.taskIdentifier): \(error.localizedDescription)")
            return
        }
        flog("Download failed for \(tag.modelID): \(error.localizedDescription)")
        if let resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            flog("Saved resume data for \(tag.modelID): \(resumeData.count) bytes")
            saveResumeData(resumeData, for: tag)
        }
        finishDownload(tag.modelID, taskId: task.taskIdentifier, .failure(error))
    }

    private func finishDownload(_ modelId: String, taskId: Int, _ result: Result<Void, Error>) {
        if let current = downloadTasks[modelId], current.taskIdentifier != taskId { return }
        downloadTasks.removeValue(forKey: modelId)
        progressCallbacks.removeValue(forKey: modelId)
        if let idx = models.firstIndex(where: { $0.id == modelId }) {
            models[idx].downloadProgress = 0
        }
        completionCallbacks.removeValue(forKey: modelId)?.forEach { $0(result) }
    }

    /// iOS may suspend the app as soon as it is told the background events are
    /// handled, so that waits for the files being verified.
    private func finishBackgroundEventsIfDone() {
        #if os(iOS)
        guard backgroundEventsDelivered, verifications == 0 else { return }
        backgroundEventsDelivered = false
        BackgroundSessionManager.shared.callCompletionHandlerIfNeeded()
        #endif
    }

    #if os(iOS)
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        flog("urlSessionDidFinishEvents called - all background events processed")
        backgroundEventsDelivered = true
        finishBackgroundEventsIfDone()
    }
    #endif

    var modelsPath: URL { modelsDirectory }

    var isIntel: Bool { chipType == .intel }


    /// The model a new user is told to start with.
    var recommendedModel: WhisperModel? {
        #if os(macOS)
        // Half the size of whisper small and far more accurate in Russian.
        if chipType == .applesilicon, LocalizedBundle.locale.languageCode == "ru",
           let model = models.first(where: { $0.id == "gigaam-v4-q8" }) {
            return model
        }
        #endif
        if chipType == .applesilicon {
            return models.first(where: { $0.recommended })
        } else {
            // Intel: recommend small as the heaviest reasonable model
            return models.first(where: { $0.id == "small" })
        }
    }

    func modelPath(for model: WhisperModel) -> URL {
        modelsDirectory.appendingPathComponent(model.fileName)
    }

    private var defaults: UserDefaults {
        #if os(iOS)
        return UserDefaults(suiteName: "group.com.corvinvoice.app") ?? .standard
        #else
        return .standard
        #endif
    }

    func refreshModelStatus() {
        for i in models.indices {
            let path = modelPath(for: models[i])
            let exists = FileManager.default.fileExists(atPath: path.path)
            models[i].isDownloaded = exists
            models[i].updateAvailable = exists && isOutdated(models[i], at: path)
        }

        if let savedActive = defaults.string(forKey: "activeModelId"),
           let model = models.first(where: { $0.id == savedActive && $0.isDownloaded }) {
            activeModel = model
        } else {
            activeModel = models.first(where: { $0.isDownloaded })
        }
    }

    /// Decides whether the copy on disk differs from what the manifest advertises.
    ///
    /// A file without a record — bundled with the app until 1.5.13, or installed before
    /// records existed — is outdated if its size differs from the manifest. An
    /// equal size proves nothing, since a retrained model has the same one, so
    /// such a file is hashed once in the background and gets its record then.
    private func isOutdated(_ model: WhisperModel, at path: URL) -> Bool {
        guard !model.sha256.isEmpty else { return false }

        if let record = installedStore.record(for: model.id) {
            return record.sha256.lowercased() != model.sha256.lowercased()
        }

        guard let expected = model.sizeBytes, let actual = fileSize(path) else { return false }
        if actual == expected {
            recordHash(of: model.id, at: path, size: actual)
            return false
        }
        flog("Model \(model.id): on-disk size \(actual) != manifest \(expected), offering update")
        return true
    }

    private func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? nil
    }

    private func recordHash(of modelID: String, at path: URL, size: Int64) {
        guard hashing.insert(modelID).inserted else { return }
        DispatchQueue.global(qos: .utility).async {
            let hash = ModelCatalog.sha256(ofFileAt: path)
            DispatchQueue.main.async {
                self.hashing.remove(modelID)
                // Deleted or replaced meanwhile: the hash is of another file.
                guard let hash, self.installedStore.record(for: modelID) == nil,
                      self.fileSize(path) == size else { return }
                flog("Model \(modelID): hashed the copy on disk, \(hash.prefix(12))…")
                self.installedStore.set(InstalledModelRecord(sha256: hash, sizeBytes: size, installedAt: Date()),
                                        for: modelID)
                self.refreshModelStatus()
            }
        }
    }

    func setActiveModel(_ model: WhisperModel) {
        guard model.isDownloaded else { return }
        activeModel = model
        defaults.set(model.id, forKey: "activeModelId")
    }

    func downloadModel(_ model: WhisperModel, progress: @escaping (Double) -> Void, completion: @escaping (Result<Void, Error>) -> Void) {
        flog("downloadModel called for \(model.id), existing task: \(downloadTasks[model.id] != nil)")

        progressCallbacks[model.id, default: []].append(progress)
        completionCallbacks[model.id, default: []].append(completion)
        // Already downloading: this caller now watches it too.
        guard downloadTasks[model.id] == nil else { return }

        if let resumeData = loadResumeData(for: model) {
            flog("downloadModel: resuming \(model.id) from saved data")
            start(session.downloadTask(withResumeData: resumeData), for: model)
        } else {
            flog("downloadModel: starting fresh download for \(model.id)")
            start(session.downloadTask(with: model.downloadURL), for: model)
        }
    }

    private func start(_ task: URLSessionDownloadTask, for model: WhisperModel) {
        task.taskDescription = tag(for: model).taskDescription
        downloadTasks[model.id] = task
        task.resume()
        flog("download started for \(model.id), taskId=\(task.taskIdentifier)")
    }

    /// The task's own failure callback saves the resume data and reports the
    /// cancellation to whoever is waiting.
    func cancelDownload(_ model: WhisperModel) {
        downloadTasks[model.id]?.cancel(byProducingResumeData: { _ in })
    }

    func deleteModel(_ model: WhisperModel) {
        let path = modelPath(for: model)
        try? FileManager.default.removeItem(at: path)
        installedStore.remove(model.id)
        refreshModelStatus()
        if activeModel?.id == model.id {
            activeModel = models.first(where: { $0.isDownloaded })
        }
    }

    enum ModelError: LocalizedError {
        case downloadFailed
        case checksumMismatch
        var errorDescription: String? {
            switch self {
            case .downloadFailed: return "models.error.downloadFailed".localized
            case .checksumMismatch: return "models.error.checksumMismatch".localized
            }
        }
    }
}
