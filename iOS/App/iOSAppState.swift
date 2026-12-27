import SwiftUI
import Combine
import AVFoundation
import os.log

private let logger = Logger(subsystem: "com.corvin.app", category: "state")

class iOSAppState: ObservableObject {
    let sessionManager = SessionManager()
    let modelManager = ModelManager()
    let historyStore = HistoryStore()

    private var transcriptionEngine: TranscriptionEngine!
    private var ipcServer: IPCServer!
    private var audioCaptureService: AudioCaptureService!
    private var cancellables = Set<AnyCancellable>()
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var ipcWatchdogTimer: DispatchSourceTimer?
    private var keyboardActive = false

    @Published var onboardingCompleted: Bool {
        didSet {
            let defaults: UserDefaults
            #if os(iOS)
            defaults = UserDefaults(suiteName: "group.com.corvinvoice.app") ?? .standard
            #else
            defaults = .standard
            #endif
            defaults.set(onboardingCompleted, forKey: "onboardingCompleted")
        }
    }

    @Published var ipcServerRunning = false
    /// A `corvin://sync-pair` link opened from the camera, waiting for the user's yes.
    @Published var pendingSyncInvite: SyncPairing.Invite?
    /// Non-nil only while the keyboard's wake link is being served, so the
    /// user can watch what is still starting instead of an idle-looking screen.
    @Published var wakeProgress: WakeProgress?

    init() {
        #if os(iOS)
        let defaults = UserDefaults(suiteName: "group.com.corvinvoice.app") ?? .standard
        #else
        let defaults = UserDefaults.standard
        #endif

        defaults.register(defaults: [
            "autoCleanupPeriod": "never",
            "pttLongPressThreshold": 0.5,
        ])

        onboardingCompleted = defaults.bool(forKey: "onboardingCompleted")

        transcriptionEngine = TranscriptionEngine(modelManager: modelManager)
        audioCaptureService = AudioCaptureService()
        audioCaptureService.prepareEngine()

        let transcriptionService = TranscriptionService(engine: transcriptionEngine)
        ipcServer = IPCServer(transcriptionService: transcriptionService, audioCaptureService: audioCaptureService)
        // The keyboard cannot launch us, so its presence signal doubles as a liveness probe:
        // if this ever arrives, the host survived in the background as intended.
        ipcServer.onKeyboardPresenceChanged = { [weak self] active in
            Task { @MainActor in
                BackgroundKeepAliveService.shared.setKeyboardActive(active)
                self?.setKeyboardActive(active)
            }
        }
        ipcServer.start()
        ipcServerRunning = true
        DictionarySync.shared.start()

        // Touch the keep-alive service early: it restores the persisted background mode
        // on launch, so the user never has to find the toggle again.
        Task { @MainActor in
            BackgroundKeepAliveService.shared.onKeyboardBecameActive = { [weak self] in
                self?.ensureModelLoadedInBackground()
            }
            _ = BackgroundKeepAliveService.shared.isEnabled
        }

        // The keyboard's banner, tapped. AppDelegate turns the tap into this
        // notification because it has no route to this object.
        NotificationCenter.default.addObserver(
            forName: .corvinWakeRequested,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleWakeRequest()
        }

        // Warm up model
        if modelManager.activeModel != nil {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.transcriptionEngine.warmup()
            }
        }

        // Keep IPC server alive when app goes to background
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            flog("App: didEnterBackground")
            self?.beginBackgroundKeepAlive()
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            flog("App: willEnterForeground")
            self?.endBackgroundKeepAlive()
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            flog("App: didBecomeActive, modelLoaded=\(self?.transcriptionEngine.isModelLoaded ?? false)")
            // Force restart IPC server - it may be in "zombie" state after background
            self?.ipcServer.forceRestart()
            self?.modelManager.refreshCatalogIfStale()
            // Same for the sync listener; restarting also re-browses, so a Mac
            // change made while the app was suspended arrives now.
            DictionarySync.shared.start()
            // Re-arm both keep-alive layers. Simply opening the app is now enough to
            // recover background mode after another app stole the PiP window.
            Task { @MainActor in
                BackgroundKeepAliveService.shared.revive(reason: "didBecomeActive")
                PiPService.shared.reassertIfNeeded()
            }
            // Reload model if it was evicted from memory
            if self?.transcriptionEngine.isModelLoaded == false && self?.modelManager.activeModel != nil {
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.transcriptionEngine.ensureModelLoaded()
                }
            }
        }

        // On memory warning, unload model to avoid crash — it will be reloaded on didBecomeActive
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            flog("App: didReceiveMemoryWarning, unloading model")
            self?.transcriptionEngine.unloadModel()
        }

        // Subscribe to PiP wake-from-suspension notifications
        // This handles the case when app wakes via PiP but user doesn't open the app
        NotificationCenter.default.addObserver(
            forName: .pipWokeFromSuspension,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            flog("App: received pipWokeFromSuspension notification, modelLoaded=\(self?.transcriptionEngine.isModelLoaded ?? false)")
            self?.ipcServer.forceRestart()
            // Reload model if evicted during suspension
            if self?.transcriptionEngine.isModelLoaded == false && self?.modelManager.activeModel != nil {
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.transcriptionEngine.ensureModelLoaded()
                }
            }
        }

        // Keep the IPC watchdog running for as long as background mode is on.
        // It used to be tied to isPiPActive, which meant the watchdog died exactly when
        // another app stole PiP — the moment it was needed most.
        // Using DispatchQueue.main.async since we're in init() and need to defer MainActor access
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            BackgroundKeepAliveService.shared.$isEnabled
                .receive(on: DispatchQueue.main)
                .sink { [weak self] enabled in
                    if enabled {
                        self?.startIPCWatchdogTimer()
                    } else {
                        self?.stopIPCWatchdogTimer()
                    }
                }
                .store(in: &self.cancellables)
        }
    }

    /// Everything that has to be true before the app is worth returning from:
    /// the listener answers, the keep-alive really holds the process, and the
    /// model is in memory. Returning without the second one is pointless — we
    /// would be suspended on the way out and the keyboard would fail again.
    @MainActor
    private func waitUntilReadyToStepAside(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let listening = ipcServer.isReady
            let holding = BackgroundKeepAliveService.shared.isHoldingProcess
            let modelReady = modelManager.activeModel == nil || transcriptionEngine.isModelLoaded

            wakeProgress?.listening = listening
            wakeProgress?.holdingBackground = holding
            wakeProgress?.modelLoaded = modelReady

            if listening, holding, modelReady { return true }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        flog("App: wake readiness timed out — listening=\(ipcServer.isReady), "
             + "holding=\(BackgroundKeepAliveService.shared.isHoldingProcess), "
             + "modelLoaded=\(transcriptionEngine.isModelLoaded)")
        return false
    }

    // MARK: - Waking from the keyboard

    /// The keyboard could not reach us, the user pressed its button and tapped
    /// the banner. Arm everything the keyboard needs and show them the progress.
    ///
    /// We do not send them back ourselves: knowing which app to return to means
    /// reading the private `_hostBundleID`, and that is not worth a private call
    /// in a shipping build.
    func handleWakeRequest() {
        flog("App: wake requested by the keyboard")

        ipcServer.forceRestart()
        ipcServerRunning = true

        if transcriptionEngine.isModelLoaded == false, modelManager.activeModel != nil {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.transcriptionEngine.ensureModelLoaded()
            }
        }

        Task { @MainActor in
            let wake = WakeProgress()
            wakeProgress = wake

            // Without background mode we are suspended again the moment control
            // goes back, and the keyboard meets the very same error.
            BackgroundKeepAliveService.shared.isEnabled = true
            BackgroundKeepAliveService.shared.revive(reason: "keyboard wake")

            // A fixed pause was wrong: the link launches us from scratch when the
            // app was closed, and a cold start takes far longer than any constant
            // worth hardcoding. Wait for the actual signals instead — and show
            // them, because this is the part the user spends the time on.
            guard await waitUntilReadyToStepAside(timeout: 15) else {
                flog("App: not ready in time, staying in the foreground")
                wakeProgress?.stage = .timedOut
                return
            }

            flog("App: ready for dictation, waiting for the user to switch back")
            wakeProgress?.stage = .ready

            // Nothing left to decide, so nothing to tap: leave the message up
            // long enough to read, then get out of the way. The id check keeps
            // a newer wake that started meanwhile on screen.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard wakeProgress?.id == wake.id else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                wakeProgress = nil
            }
        }
    }

    /// While background mode is on, periodically ensure the IPC server is running.
    ///
    /// The 5s cadence is NOT tunable: `IPCServer.ensureRunning()` treats a gap over 10s
    /// between calls as evidence of suspension and force-restarts the listener. Anything
    /// slower turns that heuristic into a permanent teardown/rebuild loop, which leaves
    /// the socket down ~1s on every tick and makes the keyboard fail to connect.
    private func startIPCWatchdogTimer() {
        stopIPCWatchdogTimer()
        flog("App: starting IPC watchdog timer (5s)")

        let timer = DispatchSource.makeTimerSource(flags: [], queue: .main)
        timer.schedule(deadline: .now() + .seconds(5), repeating: .seconds(5), leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            self?.ipcServer.ensureRunning()
        }
        timer.resume()
        ipcWatchdogTimer = timer
    }

    private func stopIPCWatchdogTimer() {
        guard ipcWatchdogTimer != nil else { return }
        flog("App: stopping IPC watchdog timer")
        ipcWatchdogTimer?.cancel()
        ipcWatchdogTimer = nil
    }

    /// Keyboard opened/closed: keep the model hot while it is on screen.
    @MainActor
    private func setKeyboardActive(_ active: Bool) {
        guard keyboardActive != active else { return }
        keyboardActive = active
        if active {
            ensureModelLoadedInBackground()
        }
    }

    private func ensureModelLoadedInBackground() {
        guard transcriptionEngine.isModelLoaded == false, modelManager.activeModel != nil else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.transcriptionEngine.ensureModelLoaded()
        }
    }

    private func beginBackgroundKeepAlive() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "IPC KeepAlive") { [weak self] in
            self?.endBackgroundKeepAlive()
        }
    }

    private func endBackgroundKeepAlive() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // For in-app PTT test
    func startRecording() {
        guard sessionManager.state == .idle || sessionManager.state != .recording else { return }
        guard modelManager.activeModel != nil else {
            sessionManager.state = .error("error.modelNotLoaded".localized)
            return
        }
        sessionManager.state = .recording
        sessionManager.recordingStartTime = Date()
        _ = audioCaptureService.startCapture()
    }

    func transcribeFile(url: URL) {
        guard sessionManager.state == .idle else { return }
        guard modelManager.activeModel != nil else {
            sessionManager.state = .error("error.modelNotLoaded".localized)
            return
        }

        sessionManager.state = .transcribing

        Task {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }

            do {
                let pcmData = try AudioFileDecoder.decode(url: url)
                let result = try await transcriptionEngine.transcribe(audioData: pcmData)
                await MainActor.run {
                    guard !result.text.isEmpty else {
                        sessionManager.state = .idle
                        return
                    }
                    UIPasteboard.general.string = result.text
                    sessionManager.state = .done(result.text)

                    historyStore.addRecord(
                        text: result.text,
                        duration: 0,
                        modelUsed: modelManager.activeModel?.name ?? "unknown",
                        language: result.language
                    )

                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                        if case .done = self?.sessionManager.state {
                            self?.sessionManager.state = .idle
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    sessionManager.state = .error(error.localizedDescription)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        if case .error = self?.sessionManager.state {
                            self?.sessionManager.state = .idle
                        }
                    }
                }
            }
        }
    }

    func stopRecordingAndTranscribe() {
        guard sessionManager.state == .recording else { return }
        let audioData = audioCaptureService.stopCapture()
        sessionManager.state = .transcribing

        Task {
            do {
                let result = try await transcriptionEngine.transcribe(audioData: audioData)
                await MainActor.run {
                    guard !result.text.isEmpty else {
                        sessionManager.state = .idle
                        return
                    }
                    sessionManager.state = .done(result.text)

                    let duration = sessionManager.recordingStartTime.map {
                        Date().timeIntervalSince($0)
                    } ?? 0

                    historyStore.addRecord(
                        text: result.text,
                        duration: duration,
                        modelUsed: modelManager.activeModel?.name ?? "unknown",
                        language: result.language
                    )

                    #if os(iOS)
                    UIPasteboard.general.string = result.text
                    #endif

                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                        if case .done = self?.sessionManager.state {
                            self?.sessionManager.state = .idle
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    sessionManager.state = .error(error.localizedDescription)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        if case .error = self?.sessionManager.state {
                            self?.sessionManager.state = .idle
                        }
                    }
                }
            }
        }
    }
}
