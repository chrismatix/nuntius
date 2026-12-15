import AppKit
import Carbon
import SwiftUI
import os

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?

    private let hotkeyManager = HotkeyManager()
    private let audioCapture = AudioCaptureService()
    private let coordinator = TranscriptionCoordinator.shared
    private let networkMonitor = NetworkMonitor.shared
    private let outputManager = OutputManager()
    private let snippetStore = SnippetStore.shared
    private var overlayWindow: OverlayWindow { OverlayWindow.shared }
    private let downloadOverlay = DownloadOverlayWindow()

    private let logger = Logger(subsystem: "com.chrismatix.nuntius", category: "AppDelegate")

    private var modelLoadTask: Task<Void, Never>?
    private var isModelLoadInProgress = false
    private var modelLoadID = UUID()

    private enum DictationState {
        case idle
        case recording
        case transcribing
    }

    private var dictationState: DictationState = .idle

    /// Unique ID for the current dictation session.
    /// Changed on each startDictation/cancelDictation so that stale transcription
    /// tasks (from a previous session) detect the mismatch and skip UI updates.
    private var dictationID = UUID()

    private var transcriptionTask: Task<Void, Never>?

    /// startDictation() reaches `.recording` asynchronously, so a short tap can
    /// release the key before then. Without these the release is dropped by the
    /// state guard and recording never stops.
    private var isStartingDictation = false
    private var stopRequestedWhileStarting = false

    private var modelState: WhisperService.State = .notReady

    private var downloadStatesByModelId: [String: ModelDownloadState] = [:]
    private var activeDownloadModelId: String?

    private enum NonDictationUIState {
        case ready
        case downloading(ModelDownloadState)
        case loadingModel
        case error
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMenuBar()
        setupHotkey()
        setupNotifications()

        // Hide dock icon (menu bar app only)
        NSApp.setActivationPolicy(.accessory)

        // Start network monitoring
        networkMonitor.startMonitoring()

        // Keep UI in sync with local model state, even for lazy fallback loads
        // that happen while OpenAI is the selected service.
        coordinator.setWhisperStateCallback { [weak self] state in
            Task { @MainActor in
                self?.handleModelState(state)
            }
        }

        modelLoadTask = Task { [weak self] in
            guard let self else { return }
            await loadLocalModelIfSelected()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        modelLoadTask?.cancel()
        cancelDictation()
        audioCapture.shutDown()
        networkMonitor.stopMonitoring()
        NotificationCenter.default.removeObserver(self)
    }

    private func setupNotifications() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(reconcileLocalModel),
            name: Constants.Notifications.modelDidChange,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(reconcileLocalModel),
            name: Constants.Notifications.transcriptionServiceDidChange,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleModelDownloadState(_:)),
            name: Constants.Notifications.modelDownloadStateDidChange,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(retryUnsentRecording),
            name: Constants.Notifications.retryUnsentRecording,
            object: nil
        )
    }

    /// Reconciles the in-memory local model with the current settings.
    /// Triggered when the selected model or the transcription service changes:
    /// loads the local model when it's the selected service, and unloads it
    /// (to free memory) when OpenAI is selected.
    @objc private func reconcileLocalModel() {
        modelLoadTask?.cancel()
        cancelDictation()
        modelLoadTask = Task { [weak self] in
            guard let self else { return }
            await coordinator.unloadLocalModel()
            if Task.isCancelled { return }
            if coordinator.selectedService == .local {
                await loadModel()
            } else {
                // OpenAI selected: keep the local model unloaded; it will load
                // lazily if a transcription needs to fall back to it.
                syncNonDictationUI()
            }
        }
    }

    /// Loads the local model only when it's the selected transcription service.
    private func loadLocalModelIfSelected() async {
        guard coordinator.selectedService == .local else {
            syncNonDictationUI()
            return
        }
        await loadModel()
    }

    private func loadModel() async {
        guard !Task.isCancelled else { return }
        let currentLoadID = UUID()
        modelLoadID = currentLoadID
        isModelLoadInProgress = true
        defer {
            if modelLoadID == currentLoadID {
                isModelLoadInProgress = false
            }
        }

        do {
            try await coordinator.ensureLocalModelLoaded()
        } catch is CancellationError {
            return
        } catch {
            logger.error("Failed to load model: \(error.localizedDescription)")
            modelState = .error(error.localizedDescription)
            syncNonDictationUI()
            showModelLoadError(error)
        }
    }

    private func showModelLoadError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Failed to Load Model"
        alert.informativeText = "The transcription model could not be loaded: \(error.localizedDescription)\n\nDictation is unavailable until a model loads successfully. Please check your internet connection and try restarting the app."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Retry")
        alert.addButton(withTitle: "OK")

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            modelLoadTask?.cancel()
            modelLoadTask = Task { [weak self] in
                guard let self else { return }
                await self.loadModel()
            }
        }
    }

    private func handleModelState(_ state: WhisperService.State) {
        modelState = state

        switch state {
        case .notReady, .loading, .ready:
            syncNonDictationUI()
        case .error(let message):
            logger.error("Model error: \(message)")
            syncNonDictationUI()
        }
    }

    private enum AppState {
        case downloading
        case ready
        case recording
        case transcribing
        case error
    }

    private func updateStatusIcon(state: AppState) {
        let iconName: String
        switch state {
        case .downloading:
            iconName = "arrow.down.circle"
        case .ready:
            iconName = "waveform"
        case .recording:
            iconName = "waveform.circle.fill"
        case .transcribing:
            iconName = "ellipsis.circle"
        case .error:
            iconName = "exclamationmark.triangle"
        }

        guard let button = statusItem?.button else {
            logger.error("Status item button unavailable when trying to update icon")
            return
        }

        button.image = NSImage(systemSymbolName: iconName, accessibilityDescription: "Nuntius")
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Nuntius")
            button.action = #selector(togglePopover)
            button.target = self
        }

        popover = NSPopover()
        popover?.contentSize = NSSize(width: 280, height: 200)
        popover?.behavior = .transient
        popover?.contentViewController = NSHostingController(rootView: MenuBarView())
    }

    private func setupHotkey() {
        // Default: Option + Space (0x31 = space, optionKey = 0x0800)
        hotkeyManager.register(keyCode: 0x31, modifiers: UInt32(Carbon.optionKey))

        hotkeyManager.onKeyDown = { [weak self] in
            Task { @MainActor in
                self?.handleHotkeyDown()
            }
        }

        hotkeyManager.onKeyUp = { [weak self] in
            Task { @MainActor in
                self?.handleHotkeyUp()
            }
        }

        hotkeyManager.onRegistrationFailure = { [weak self] status in
            Task { @MainActor in
                self?.logger.error("Hotkey registration failed with status: \(status)")
                NotificationService.shared.showError(
                    title: "Hotkey Registration Failed",
                    message: "Could not register the global hotkey (⌥ Space). It may be in use by another application.",
                    critical: false
                )
            }
        }
    }

    private var recordingMode: String {
        UserDefaults.standard.string(forKey: "recordingMode") ?? "pushToTalk"
    }

    private func handleHotkeyDown() {
        logger.info("Hotkey down in state \(String(describing: self.dictationState), privacy: .public)")
        guard coordinator.isReady else { return }

        let isTapToToggle = recordingMode == "tapToToggle"

        switch dictationState {
        case .idle:
            startDictation()
        case .recording:
            // In tap-to-toggle mode, tapping again stops recording
            if isTapToToggle {
                stopDictationAndTranscribe()
            }
        case .transcribing:
            // Let the previous clip finish: a stray press with no release once
            // arrived 0.8s after a real one and discarded the whole clip.
            startDictation()
        }
    }

    private func handleHotkeyUp() {
        logger.info("Hotkey up in state \(String(describing: self.dictationState), privacy: .public)")
        // In tap-to-toggle mode, releasing the key does nothing
        let isTapToToggle = recordingMode == "tapToToggle"
        guard !isTapToToggle else { return }

        if dictationState == .recording {
            stopDictationAndTranscribe()
        } else if isStartingDictation {
            stopRequestedWhileStarting = true
        }
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button, let popover else { return }

        if popover.isShown {
            popover.performClose(nil)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func startDictation() {
        guard coordinator.isReady else {
            // Service not ready yet, ignore
            return
        }

        dictationID = UUID()
        let currentID = dictationID
        isStartingDictation = true
        stopRequestedWhileStarting = false

        // The popover holds key focus; leaving it up survives the whole dictation
        // and swallows the paste target.
        popover?.performClose(nil)

        audioCapture.onAudioLevel = { [weak self] level in
            self?.overlayWindow.updateLevel(level)
        }

        audioCapture.onConversionError = { [weak self] error in
            Task { @MainActor in
                self?.logger.error("Audio conversion error: \(error.localizedDescription)")
                NotificationService.shared.showError(
                    title: "Audio Processing Error",
                    message: "Failed to process audio: \(error.localizedDescription)",
                    critical: false
                )
            }
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.audioCapture.ensureMicrophoneAccess()
                guard self.dictationID == currentID else { return }

                // Start audio capture BEFORE showing overlay to avoid missing the
                // first 1-2 seconds while the audio engine initializes
                try self.audioCapture.startCapture()
                self.dictationState = .recording
                self.updateStatusIcon(state: .recording)

                // Show overlay only after recording has actually started
                self.overlayWindow.show()
                self.downloadOverlay.hide()
                self.isStartingDictation = false

                // The key was released before the engine came up; honour it now.
                if self.stopRequestedWhileStarting {
                    self.stopRequestedWhileStarting = false
                    self.stopDictationAndTranscribe()
                }
            } catch {
                self.isStartingDictation = false
                self.stopRequestedWhileStarting = false
                self.logger.error("Failed to start audio capture: \(error.localizedDescription)")
                self.dictationState = .idle
                self.overlayWindow.hide()
                self.updateStatusIcon(state: .error)
                NotificationService.shared.showError(
                    title: "Audio Capture Failed",
                    message: "Could not access the microphone. Please check your system permissions.",
                    critical: false
                )
            }
        }
    }

    private func stopDictationAndTranscribe() {
        audioCapture.stopCapture()

        let samples = audioCapture.currentSamples()
        guard !samples.isEmpty else {
            finishDictation(dictationID: dictationID)
            return
        }

        saveRecordingIfNeeded(samples: samples, dictationID: dictationID)
        coordinator.unsentRecording = samples
        transcribe(samples: samples)
    }

    @objc private func retryUnsentRecording() {
        guard dictationState == .idle, let samples = coordinator.unsentRecording else { return }
        popover?.performClose(nil)
        dictationID = UUID()
        transcribe(samples: samples)
    }

    private func transcribe(samples: [Float]) {
        dictationState = .transcribing
        updateStatusIcon(state: .transcribing)
        overlayWindow.showProcessing()

        let currentID = dictationID
        transcriptionTask = Task { [weak self] in
            guard let self else { return }
            await self.transcribeAndOutput(samples: samples, dictationID: currentID)
        }
    }

    private func transcribeAndOutput(samples: [Float], dictationID: UUID) async {
        do {
            try Task.checkCancellation()

            let text = try await coordinator.transcribe(samples: samples)

            try Task.checkCancellation()
            coordinator.unsentRecording = nil

            // Save transcript if enabled
            saveTranscriptIfNeeded(text, dictationID: dictationID)

            if !text.isEmpty {
                if let expanded = snippetStore.expandTextIfNeeded(text) {
                    outputManager.output(expanded)
                } else {
                    outputManager.output(.plain(text))
                }
            } else {
                NotificationService.shared.showWarning(
                    title: "No Speech Detected",
                    message: "Could not detect any speech in the recording. Try speaking louder or closer to the microphone."
                )
            }
        } catch is CancellationError {
            // cancellation is ok
        } catch {
            logger.error("Transcription failed: \(error.localizedDescription)")
            finishDictation(dictationID: dictationID)

            let alert = NSAlert()
            alert.messageText = "Transcription Failed"
            alert.informativeText = "\(error.localizedDescription)\n\nThe recording is kept. Retry it here or from the menu bar."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Retry")
            alert.addButton(withTitle: "Later")
            if alert.runModal() == .alertFirstButtonReturn {
                retryUnsentRecording()
            }
            return
        }

        finishDictation(dictationID: dictationID)
    }

    private func finishDictation(dictationID: UUID) {
        guard self.dictationID == dictationID else { return }
        transcriptionTask = nil
        dictationState = .idle
        overlayWindow.hide()
        syncNonDictationUI()
    }

    private func cancelDictation() {
        dictationID = UUID()
        transcriptionTask?.cancel()
        transcriptionTask = nil
        dictationState = .idle
        audioCapture.stopCapture()
        overlayWindow.hide()
        syncNonDictationUI()
    }

    private func saveRecordingIfNeeded(samples: [Float], dictationID: UUID) {
        guard UserDefaults.standard.bool(forKey: "saveRecordingsEnabled") else { return }

        let samplesCopy = samples
        let idSuffix = String(dictationID.uuidString.prefix(8))
        let folderURL = getRecordingsFolder()

        DispatchQueue.global(qos: .utility).async {
            let logger = Logger(subsystem: "com.chrismatix.nuntius", category: "RecordingSave")

            // Create directory if needed
            do {
                try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            } catch {
                logger.error("Failed to create recordings folder: \(error.localizedDescription)")
                return
            }

            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            let timestamp = formatter.string(from: Date())

            let filename = "Recording-\(timestamp)-\(idSuffix).wav"
            let fileURL = folderURL.appendingPathComponent(filename)

            guard let wavData = AudioWAVEncoder.encode(samples: samplesCopy, sampleRate: 16000) else {
                logger.error("Failed to encode WAV data for recording")
                return
            }

            do {
                try wavData.write(to: fileURL, options: .atomic)
                logger.info("Saved recording to: \(fileURL.lastPathComponent)")
            } catch {
                logger.error("Failed to save recording: \(error.localizedDescription)")
            }
        }
    }

    private func saveTranscriptIfNeeded(_ text: String, dictationID: UUID) {
        guard UserDefaults.standard.bool(forKey: "saveTranscriptsEnabled") else { return }
        guard !text.isEmpty else { return }

        let idSuffix = String(dictationID.uuidString.prefix(8))
        let folderURL = getRecordingsFolder()

        DispatchQueue.global(qos: .utility).async {
            let logger = Logger(subsystem: "com.chrismatix.nuntius", category: "TranscriptSave")

            // Create directory if needed
            do {
                try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            } catch {
                logger.error("Failed to create transcripts folder: \(error.localizedDescription)")
                return
            }

            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            let timestamp = formatter.string(from: Date())

            let filename = "Transcript-\(timestamp)-\(idSuffix).txt"
            let fileURL = folderURL.appendingPathComponent(filename)

            do {
                try text.write(to: fileURL, atomically: true, encoding: .utf8)
                logger.info("Saved transcript to: \(fileURL.lastPathComponent)")
            } catch {
                logger.error("Failed to save transcript: \(error.localizedDescription)")
            }
        }
    }

    private func getRecordingsFolder() -> URL {
        let storedPath = UserDefaults.standard.string(forKey: "recordingsFolder") ?? ""

        if !storedPath.isEmpty {
            return URL(fileURLWithPath: storedPath)
        }

        // Default to Documents/nuntius
        if let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            return documentsURL.appendingPathComponent("nuntius")
        }

        // Fallback to home directory
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/nuntius")
    }

    @objc private func handleModelDownloadState(_ notification: Notification) {
        guard let state = notification.object as? ModelDownloadState else { return }

        updateDownloadTracking(with: state)
        syncNonDictationUI(forceLoading: shouldForceLoading(for: state))
    }

    private func updateDownloadTracking(with state: ModelDownloadState) {
        switch state.phase {
        case .started, .progress:
            downloadStatesByModelId[state.modelId] = state
            activeDownloadModelId = state.modelId
        case .finished, .failed:
            downloadStatesByModelId[state.modelId] = nil
            if activeDownloadModelId == state.modelId {
                activeDownloadModelId = downloadStatesByModelId.keys.first
            }
        }
    }

    private var selectedModelId: String? {
        UserDefaults.standard.string(forKey: "selectedModel")
    }

    private func shouldForceLoading(for state: ModelDownloadState) -> Bool {
        state.phase == .finished
            && isModelLoadInProgress
            && state.modelId == selectedModelId
    }

    private func currentDownloadForUI() -> ModelDownloadState? {
        if let selectedModelId,
           let state = downloadStatesByModelId[selectedModelId] {
            return state
        }
        if let activeDownloadModelId,
           let state = downloadStatesByModelId[activeDownloadModelId] {
            return state
        }
        return downloadStatesByModelId.values.first
    }

    private func syncNonDictationUI(forceLoading: Bool = false) {
        guard dictationState == .idle else {
            downloadOverlay.hide()
            return
        }

        applyNonDictationUI(resolveNonDictationUI(forceLoading: forceLoading))
    }

    private func resolveNonDictationUI(forceLoading: Bool) -> NonDictationUIState {
        switch (forceLoading, modelState, isModelLoadInProgress, currentDownloadForUI()) {
        case (_, .error, _, _):
            return .error
        case (true, _, _, _):
            return .loadingModel
        case (_, .loading, true, _):
            return .loadingModel
        case (_, _, _, let download?):
            return .downloading(download)
        case (_, .ready, _, _), (_, .notReady, _, _):
            return .ready
        case (_, .loading, _, _):
            return .loadingModel
        }
    }

    private func applyNonDictationUI(_ state: NonDictationUIState) {
        switch state {
        case .ready:
            downloadOverlay.hide()
            updateStatusIcon(state: .ready)
        case .downloading(let download):
            downloadOverlay.show()
            downloadOverlay.updateProgress(download.progress, status: download.status)
            updateStatusIcon(state: .downloading)
        case .loadingModel:
            downloadOverlay.show()
            downloadOverlay.updateProgress(0, status: "Loading model...", indeterminate: true)
            updateStatusIcon(state: .downloading)
        case .error:
            downloadOverlay.hide()
            updateStatusIcon(state: .error)
        }
    }
}
