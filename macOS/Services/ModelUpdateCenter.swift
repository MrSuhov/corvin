import AppKit
import Combine

/// Newer versions of the models the user has downloaded: what the badge and the
/// menu item in the status bar offer, and the update itself.
///
/// Recognition models and the speaker-diarization set are installed by
/// different stores; here they are one list. Nothing is downloaded until the
/// user asks — the files run to gigabytes and the installed ones keep working.
@MainActor
final class ModelUpdateCenter: ObservableObject {

    struct Item: Equatable {
        enum Kind: Equatable {
            case recognition(id: String)
            case diarization
        }
        let kind: Kind
        let name: String
        let sizeBytes: Int64
    }

    @Published private(set) var pending: [Item] = []
    /// 0…1 over everything being updated, nil while idle.
    @Published private(set) var progress: Double?

    private let modelManager: ModelManager
    private let diarizationModels: DiarizationModelStore
    private var cancellables = Set<AnyCancellable>()

    init(modelManager: ModelManager, diarizationModels: DiarizationModelStore) {
        self.modelManager = modelManager
        self.diarizationModels = diarizationModels

        // The diarization entry comes from the same manifest, which the store
        // reads from the cache and only when told to.
        modelManager.catalogRefreshed
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.diarizationModels.refresh() }
            .store(in: &cancellables)

        modelManager.$models.combineLatest(diarizationModels.$updateAvailable)
            .map { [weak diarizationModels] models, diarization in
                Self.items(models: models,
                           diarizationBytes: diarization ? diarizationModels?.currentEntry.sizeBytes : nil)
            }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.pending = $0 }
            .store(in: &cancellables)
    }

    /// - Parameter diarizationBytes: size of the newer diarization set, nil
    ///   when there is none or the user never installed the models.
    nonisolated static func items(models: [WhisperModel], diarizationBytes: Int64?) -> [Item] {
        var items = models.filter { $0.isDownloaded && $0.updateAvailable }.map {
            Item(kind: .recognition(id: $0.id), name: $0.name, sizeBytes: $0.sizeBytes ?? 0)
        }
        if let diarizationBytes {
            items.append(Item(kind: .diarization, name: "models.diarization.title".localized,
                              sizeBytes: diarizationBytes))
        }
        return items
    }

    var isUpdating: Bool { progress != nil }

    static func size(of items: [Item]) -> String {
        ByteCountFormatter.string(fromByteCount: items.reduce(0) { $0 + $1.sizeBytes }, countStyle: .file)
    }

    /// Re-reads the manifest now instead of waiting for the daily check.
    func check() async {
        await modelManager.refreshCatalog()
        diarizationModels.refresh()
    }

    /// Wired to the menu item: the click is the consent, nothing is asked again.
    func updateAll() {
        guard !isUpdating, !pending.isEmpty else { return }
        let items = pending
        progress = 0
        Task {
            let failures = await update(items)
            progress = nil
            if !failures.isEmpty { show(failures) }
        }
    }

    /// One at a time; one failing does not stop the others.
    private func update(_ items: [Item]) async -> [(name: String, reason: String)] {
        let total = max(1, Double(items.reduce(0) { $0 + $1.sizeBytes }))
        var done = 0.0
        var failures: [(name: String, reason: String)] = []
        for item in items {
            let report: (Double) -> Void = { [weak self, done] fraction in
                self?.progress = min(1, (done + fraction * Double(item.sizeBytes)) / total)
            }
            flog("ModelUpdateCenter: updating \(item.name)")
            var reason: String?
            switch item.kind {
            case .recognition(let id): reason = await updateRecognition(id, report: report)
            case .diarization: reason = await updateDiarization(report: report)
            }
            if let reason {
                flog("ModelUpdateCenter: \(item.name) failed: \(reason)")
                failures.append((item.name, reason))
            }
            done += Double(item.sizeBytes)
            report(0)
        }
        return failures
    }

    /// Returns why it failed; nil on success and when the user cancelled it
    /// from the model's card.
    private func updateRecognition(_ id: String, report: @escaping (Double) -> Void) async -> String? {
        guard let model = modelManager.outdatedModels.first(where: { $0.id == id }) else { return nil }
        let result: Result<Void, Error> = await withCheckedContinuation { continuation in
            modelManager.downloadModel(model, progress: report) { continuation.resume(returning: $0) }
        }
        guard case .failure(let error) = result, (error as? URLError)?.code != .cancelled else { return nil }
        return error.localizedDescription
    }

    private func updateDiarization(report: @escaping (Double) -> Void) async -> String? {
        let watching = diarizationModels.$progress.compactMap { $0 }.sink(receiveValue: report)
        defer { watching.cancel() }
        await diarizationModels.install()
        return diarizationModels.error?.text
    }

    /// The menu closed on the click, so a failure has to come to the user.
    private func show(_ failures: [(name: String, reason: String)]) {
        let alert = NSAlert()
        alert.messageText = "update.models.failed".localized
        alert.informativeText = failures.map { "\($0.name): \($0.reason)" }.joined(separator: "\n")
        alert.addButton(withTitle: "common.close".localized)
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
