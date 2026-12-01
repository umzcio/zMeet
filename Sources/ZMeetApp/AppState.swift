import Foundation
import SwiftUI
import AppKit
import AVFoundation
import ZMeetCore

@MainActor
final class AppState: ObservableObject {
    // Recording and processing are concurrently valid (a background re-process
    // can run while a new meeting is being recorded), so `.processing` was removed
    // from `Phase` — `isProcessing` (derived from `processing`, a ProcessingRegistry)
    // is the sole processing signal now.
    enum Phase: Equatable {
        case idle
        case recording(since: Date)
    }

    @Published private(set) var phase: Phase = .idle
    /// Which meetings are processing (admitted vs. still UI-visible) and which
    /// are publishing to the vault. See ProcessingRegistry for the semantics —
    /// notably that a meeting's UI spinner clears at notes-ready while admission
    /// (guarding a duplicate process(id:)) is held until the background publish
    /// finishes. One @Published struct, so mutations publish automatically.
    @Published private(set) var processing = ProcessingRegistry()
    /// Whether a meeting is live right now (window and/or audio signal). Drives the
    /// menu's "Record" row and the menu-bar badge for the WHOLE meeting — unlike the
    /// banner, it survives the banner being dismissed or timing out.
    @Published private(set) var meetingTracker = DetectedMeetingTracker()
    var detectedMeeting: DetectedMeeting? { meetingTracker.current }
    /// Human-readable stage per processing session id ("Transcribing…",
    /// "Summarizing…"), for the menu status row and the Library header capsule.
    /// Set during `produceNotes`/`process`; cleared exactly where `processing`
    /// transitions past the UI-visible lifecycle (notes-ready / endProcess) so
    /// the two can't drift apart. A missing entry just falls back to "Processing…".
    @Published private(set) var processingStages: [String: String] = [:]
    /// Progress of a "publish all to Obsidian" backfill, while one is running (nil
    /// otherwise). Drives the Settings button label + disabled state.
    @Published private(set) var obsidianBackfill: BackfillProgress?
    struct BackfillProgress: Equatable { var done: Int; var total: Int }
    /// Outcome of the most recent backfill (e.g. "All 5 meetings are already in the
    /// vault."), shown in Settings until the next run. nil = no run this session.
    @Published private(set) var obsidianBackfillMessage: String?
    /// Providers with a key stored in the Keychain. Kept in sync on save/clear so
    /// the Settings UI observes it without a per-render Keychain read.
    @Published private(set) var savedKeys: Set<AIProvider> = []
    @Published private(set) var recent: [MeetingSession] = []
    /// Every meeting, newest first — backs the Library window.
    @Published private(set) var allSessions: [MeetingSession] = []
    /// Currently-selected meeting in the Library window (nil = newest).
    @Published var librarySelectedID: String?
    /// Which in-app dialog (if any) is open in the Library window. Held here so the
    /// window can intercept Esc and dismiss the dialog instead of closing.
    @Published var libraryDialog: LibraryDialog?

    enum LibraryDialog: Equatable { case rename, delete, deleteAudio }
    @Published var showLibraryActions = false
    @Published var libraryContextSession: MeetingSession?
    /// The Library search field's text. Held here (not view-local @State) so the
    /// window controller's Esc handler can clear it before falling through to
    /// closing the window — see LibraryWindowController.onEsc.
    @Published var libraryQuery = ""
    @Published var settingsMenu: SettingsMenuKind?
    /// Whether the Settings "Free up space?" confirm dialog is open. Held here
    /// (not view-local @State) so SettingsWindowController's Esc handler can
    /// dismiss it before falling through to closing the window.
    @Published var settingsConfirmFreeUp = false

    enum SettingsMenuKind: Hashable { case retention, quality, microphone, micGain, captureMode, obsidianVault, aiProvider, aiModel }
    @Published var draftTitle: String = ""
    /// A user-facing notice for the menu: feedback kind drives icon + color.
    struct UserNotice: Equatable {
        enum Kind { case info, warning, error }
        var kind: Kind
        var message: String
    }
    @Published private(set) var notice: UserNotice?
    @Published private(set) var micGranted: Bool = false
    @Published private(set) var screenGranted: Bool = false
    @Published private(set) var speechGranted: Bool = false

    private let store = ConfigStore()
    // Keys saved under the old bundle ID are copied to the new service on first
    // read (macOS may ask once to allow it).
    private let secretStore: SecretStore = MigratingSecretStore(
        primary: KeychainSecretStore(),
        legacy: KeychainSecretStore(service: LegacyIdentityMigration.legacyBundleID))
    private var recorder: MeetingRecorder
    @Published private(set) var config: ZMeetConfig
    private var manager: SessionManager
    private let detector = MeetingDetector()
    private let meetingPopup = MeetingPopupController()
    private let outcomePopup = OutcomePopupController()
    private let modeChoicePopup = ModeChoicePopupController()
    private let onboarding = OnboardingWindowController()
    private let settingsWindow = SettingsWindowController()
    private let libraryWindow = LibraryWindowController()
    let updater = UpdaterController()
    private var dismissedMeetingKeys: Set<String> = []
    /// Meeting ids whose publish was dropped because one was already in flight
    /// (see `publishToObsidianIfEnabled`) — drained once that in-flight publish
    /// finishes so a rename that raced it still converges the vault.
    private var pendingRepublishIDs: Set<String> = []
    /// True when the current recording was started from a detected meeting, so it
    /// can be auto-stopped when that meeting ends.
    private var recordingFromDetection = false
    /// The in-flight `manager.stop()` task, if any. `startRecording` awaits it
    /// before starting a new session, so a Record click that lands in the
    /// stop→start window doesn't race the still-persisted `.recording` session.
    private var stopTask: Task<Void, Never>?

    init(recorder: MeetingRecorder) {
        // Load config; a corrupt file is backed up (never clobbered) and replaced
        // with defaults, and the user is told below via `notice`.
        let loaded: ZMeetConfig
        var configRecoveryNote: String?
        switch store.loadOrBackupAndBootstrap() {
        case .loaded(let cfg):
            loaded = cfg
        case .bootstrapped(let cfg, let backup):
            loaded = cfg
            if let backup {
                configRecoveryNote = "Your settings file couldn't be read and was reset to defaults. The old file was saved as \(backup.lastPathComponent) in ~/.zmeet."
            }
        case .loadFailedLeftUntouched(let cfg, let reason):
            loaded = cfg
            configRecoveryNote = "Your settings file couldn't be read (\(reason)). Using defaults for this session — the file was left untouched."
        }
        self.recorder = recorder
        self.config = loaded
        self.manager = SessionManager(config: loaded, recorder: recorder)

        // Finalize any session interrupted by a previous crash/quit.
        _ = try? manager.recoverInterruptedSessions()
        // One-time (idempotent) tightening of any pre-v1.15.3 tree that still
        // has default (world-readable) permissions. Fire-and-forget so launch
        // is never blocked on a full directory walk. Captures only the (Sendable)
        // root URLs, not `manager` itself, which isn't Sendable.
        let sweepRoots = manager.permissionSweepRoots
        Task.detached(priority: .utility) {
            SessionManager.tightenPermissions(roots: sweepRoots)
        }
        reloadRecent()
        // Deferred off the init critical path so the menu-bar icon appears
        // first; still main-actor (`manager` isn't Sendable — the real fix is
        // gated on the SessionManager isolation story), just scheduled after
        // launch instead of blocking it.
        Task { @MainActor [weak self] in
            self?.manager.purgeExpiredAudio()
        }
        refreshSavedKeys()
        refreshPermissions()
        if let configRecoveryNote { notice = UserNotice(kind: .info, message: configRecoveryNote) }
        if config.detectMeetings { startMeetingDetection() }

        // Report a capture failure that happens after `start()` returned (async
        // stream setup failure, stream died mid-recording): surface it to the
        // user and mark the in-flight session `.failed` instead of leaving it
        // to look like a normal (silent) recording.
        self.recorder.onCaptureFailure = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.notice = UserNotice(kind: .error, message: message)
                // The menu (where `notice` renders) is closed 99% of the time —
                // also raise the failure banner so a mid-recording death is visible
                // without opening the menu.
                let active = self.allSessions.first(where: { $0.status == .recording })
                self.outcomePopup.show(kind: .failure, title: active?.title ?? "Recording") { [weak self] in
                    self?.openLibrary(select: active?.id)
                }
                if case .recording = self.phase, let active {
                    _ = try? await self.manager.stop()
                    _ = try? self.manager.markFailed(id: active.id, message: message)
                    self.phase = .idle
                    self.reloadRecent()
                }
            }
        }

        // Show first-run setup (or whenever a required permission is missing).
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onboarding.showIfNeeded(state: self)
        }
    }

    /// Dismiss the current menu notice.
    func dismissNotice() { notice = nil }

    /// Shown once after an update moved zMeet off its old bundle ID: macOS ties
    /// permissions and the login item to the app's identity, so those reset.
    func announceIdentityMove() {
        notice = UserNotice(kind: .info, message: "zMeet has a new app identity. macOS may ask again for screen recording and microphone access, and once to allow your saved AI key. If you used Launch at login, turn it back on in Settings.")
    }

    /// Re-open the setup window on demand (from the menu's permission hint).
    func openOnboarding() {
        onboarding.show(state: self)
    }

    func openSettings() {
        settingsWindow.show(state: self)
    }

    /// Open the Library/Reader window, optionally selecting a specific meeting.
    func openLibrary(select id: String? = nil) {
        reloadRecent()
        if let id { librarySelectedID = id }
        libraryWindow.show(state: self)
        Task { await reconcileSearchIndex() }
    }

    /// Rename a meeting's display title, then refresh the lists.
    func renameMeeting(id: String, to newTitle: String) {
        guard let renamed = try? manager.setTitle(id: id, to: newTitle) else { return }
        reloadRecent()
        // If this meeting was published to Obsidian, re-publish under the new name so
        // the vault note is renamed and the old one is cleaned up — best-effort,
        // background, using the transcript + summary already on disk.
        guard config.publishToObsidian, renamed.status == .processed else { return }
        Task {
            if let notes = onDiskNotes(for: renamed) {
                await publishToObsidianIfEnabled(session: renamed, transcript: notes.transcript, summary: notes.summary)
            }
        }
    }

    /// Delete a meeting (folder + record), then refresh the lists.
    func deleteMeeting(id: String) {
        do {
            try manager.delete(id: id)
        } catch {
            notice = UserNotice(kind: .error, message: "Couldn't delete: \(error.localizedDescription)")
        }
        reloadRecent()
    }

    /// Manually purge a single meeting's audio (keeps transcript + notes).
    func deleteAudio(id: String) {
        do {
            try manager.deleteAudio(id: id)
        } catch {
            notice = UserNotice(kind: .error, message: "Couldn't delete: \(error.localizedDescription)")
        }
        reloadRecent()
    }

    /// Purge audio for ALL processed meetings (the Settings "Free up space now").
    func freeUpAllAudio() {
        for session in allSessions where session.status == .processed {
            try? manager.deleteAudio(id: session.id)
        }
        reloadRecent()
    }

    /// Bytes of audio reclaimable right now (processed meetings).
    func reclaimableAudioBytes() -> Int64 {
        manager.reclaimableAudioBytes()
    }

    /// Reads a meeting's note file for the reader. File IO is small and local.
    func readNote(_ session: MeetingSession) -> String? {
        guard let path = session.notePath,
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return text
    }

    func readTranscript(_ session: MeetingSession) -> String? {
        guard let path = session.transcriptPath,
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return text
    }

    /// Full-text search over processed meetings. Runs off the main thread; results
    /// are returned on the main actor.
    func searchMeetings(_ query: String) async -> [SearchHit] {
        guard let store = manager.searchStore else { return [] }
        let q = query
        return await Task.detached(priority: .userInitiated) {
            store.search(q, limit: 50)
        }.value
    }

    /// Backfill/clean the search index from the meeting files. Cheap after the
    /// first run (already-indexed meetings are skipped). File IO + indexing run off
    /// the main thread. Notes files are reduced to their title-free body so the
    /// index matches what fresh processing stores.
    func reconcileSearchIndex() async {
        guard let store = manager.searchStore else { return }
        let docs = manager.searchIndexDocuments()
        await Task.detached(priority: .utility) {
            store.reconcile(documents: docs) { path in
                guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
                return path.hasSuffix("notes.md") ? ZMeetText.noteSearchBody(text) : text
            }
        }.value
    }

    /// Mutate + persist config, then apply side-effects (recorder uses the new
    /// config; meeting detection turns on/off).
    func updateConfig(_ mutate: (inout ZMeetConfig) -> Void) {
        let oldAppData = config.appDataPath
        let oldOutput = config.outputPath
        mutate(&config)
        try? store.write(config)
        if config.appDataPath != oldAppData || config.outputPath != oldOutput {
            // Storage layout / search DB location changed — rebuild the manager.
            manager = SessionManager(config: config, recorder: recorder)
        } else {
            manager.updateConfig(config)
        }
        if config.detectMeetings {
            startMeetingDetection()
        } else {
            detector.stop()
            meetingTracker.reset()
            meetingPopup.hide()
        }
    }

    // MARK: AI provider keys + connection (Keychain-backed)

    /// Mirrors which providers have a key in the Keychain, kept in sync on
    /// save/clear so the Settings UI observes it (and doesn't hit the Keychain on
    /// every render).
    private func refreshSavedKeys() {
        savedKeys = Set(AIProvider.allCases.filter { provider in
            guard let account = provider.secretAccount else { return false }
            return secretStore.read(account: account)?.isEmpty == false
        })
    }

    func saveKey(_ key: String, for provider: AIProvider) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let account = provider.secretAccount else { return }
        do {
            try secretStore.write(trimmed, account: account)
        } catch {
            notice = UserNotice(kind: .error, message: "Couldn't save the API key to your Keychain (error \((error as NSError).code)). Your previous key was not changed.")
        }
        refreshSavedKeys()
    }

    func clearKey(for provider: AIProvider) {
        guard let account = provider.secretAccount else { return }
        try? secretStore.delete(account: account)
        refreshSavedKeys()
    }

    /// The selected provider's connection (nil when on-device), read fresh so it
    /// always reflects the current config and Keychain.
    private var aiConnection: AIConnection? {
        AIConnection.current(config: config, secrets: secretStore)
    }

    /// Settings' Test connection: checks the address or key with a zero-token
    /// model-list request, then that the chosen model exists.
    func testAIConnection() async -> (ok: Bool, message: String) {
        guard let connection = aiConnection else { return (true, "On-device needs no connection.") }
        do {
            let models = try await connection.listModels()
            return AICopy.connectionCheck(models: models, model: connection.model, provider: connection.provider)
        } catch {
            return (false, AICopy.failureMessage(error, provider: connection.provider))
        }
    }

    /// The selected provider's model list for the Settings picker.
    func fetchAIModels() async -> (models: [String], error: String?) {
        guard let connection = aiConnection else { return ([], nil) }
        do {
            return (try await connection.listModels(), nil)
        } catch {
            return ([], AICopy.failureMessage(error, provider: connection.provider))
        }
    }

    private func startMeetingDetection() {
        // Each signal updates the live-meeting state FIRST (unconditionally — the
        // menu row must reflect reality even while the banner is up, dismissed, or
        // gone), then the banner is reconciled against it.
        detector.onChange = { [weak self] meeting in
            guard let self else { return }
            self.meetingTracker.windowChanged(meeting)
            self.meetingDetectionChanged()
        }
        detector.onAudioMeetingStarted = { [weak self] app in
            guard let self else { return }
            self.meetingTracker.audioStarted(app: app)
            self.meetingDetectionChanged()
        }
        // Audio ended after a meeting was actually under way — auto-stop a recording
        // that was started from detection. This is the reliable stop signal (a Teams
        // lobby looks like "no window" yet the meeting hasn't ended).
        detector.onAudioMeetingEnded = { [weak self] in
            guard let self else { return }
            self.meetingTracker.audioEnded()
            if self.isRecording, self.recordingFromDetection {
                self.stopRecording()
            }
            self.meetingDetectionChanged()
        }
        detector.start()
    }

    /// Reconcile the "Take notes" banner with the live detection state. The banner
    /// is a one-shot nudge; the menu row and icon badge (driven by `detectedMeeting`)
    /// carry the meeting for its whole duration.
    private func meetingDetectionChanged() {
        guard let meeting = detectedMeeting else {
            // Meeting over — both signals gone. Hide the banner and let the next
            // meeting prompt again.
            meetingPopup.hide()
            dismissedMeetingKeys.removeAll()
            return
        }
        // Not while recording, not over a banner already up, and not for a meeting
        // already dismissed or recorded. Audio confirming a window-detected meeting
        // resolves to the SAME meeting here, so a dismissed banner doesn't come back
        // as a second "Teams Meeting" prompt. (A banner that merely timed out can
        // re-prompt once when audio confirms you're actually in the call.)
        guard !isRecording, !meetingPopup.isVisible,
              !dismissedMeetingKeys.contains(meeting.key) else { return }
        promptToTakeNotes(meeting)
    }

    /// Show the "Take notes" prompt for a detected meeting.
    private func promptToTakeNotes(_ meeting: DetectedMeeting) {
        meetingPopup.show(
            meeting: meeting,
            onStart: { [weak self] in
                self?.recordDetectedMeeting(meeting)
            },
            onDismiss: { [weak self] in
                self?.dismissedMeetingKeys.insert(meeting.key)
            }
        )
    }

    /// Record the live detected meeting — from the menu row or the banner. Prefers
    /// the freshest detection (the window may have resolved the real title since the
    /// banner appeared) and falls back to the meeting the caller saw if detection
    /// ended in between. Starts exactly like the banner always has: real title,
    /// source app (which arms auto-stop at meeting end), remote mode.
    func recordDetectedMeeting(_ fallback: DetectedMeeting? = nil) {
        guard !isRecording, let meeting = detectedMeeting ?? fallback else { return }
        // Recording a meeting answers its prompt. Without this, auto-stop at the
        // meeting's end would re-run the reconciliation while the Teams window
        // lingers and pop a fresh "Take notes" banner for the meeting just recorded.
        // (The menu row stays, so a mistaken Stop can still be undone.)
        dismissedMeetingKeys.insert(meeting.key)
        draftTitle = meeting.title
        // Detected meetings are remote — no need to ask.
        startRecording(mode: .remote, sourceApp: meeting.app)
    }

    var isRecording: Bool {
        if case .recording = phase { return true }
        return false
    }

    /// True while any meeting is visibly processing — independent of `phase`, so
    /// a background re-process never masks a concurrent recording. Reflects the
    /// UI-visible lifecycle (clears at notes-ready), not the longer admission
    /// hold that continues through the background Obsidian publish.
    var isProcessing: Bool { processing.isAnyVisiblyProcessing }

    var iconState: StatusIconState {
        StatusIconState.resolve(
            isRecording: isRecording,
            meetingDetected: detectedMeeting != nil,
            isProcessing: isProcessing)
    }

    /// Manual start: ask remote vs in-person first, then record.
    func requestManualStart() {
        modeChoicePopup.show { [weak self] mode in
            self?.startRecording(mode: mode, sourceApp: nil)
        }
    }

    func startRecording(mode: RecordingMode, sourceApp: String? = nil) {
        notice = nil
        meetingPopup.hide()
        Task {
            // If a stop is still in flight, wait for it — otherwise this can hit
            // the still-persisted `.recording` session and drop the recording.
            await stopTask?.value
            let ok = await requestPermissions()
            guard ok else {
                notice = UserNotice(kind: .error, message: "Microphone and Screen Recording permission are required. Grant them in System Settings → Privacy & Security, then try again.")
                Permissions.openScreenRecordingSettings()
                return
            }
            // Permissions confirmed — apply the chosen mode's capture profile to
            // the live config (system audio, mic device, gain, noise suppression)
            // and persist it.
            updateConfig {
                let p = $0.profiles[mode]
                $0.recordingMode = mode
                $0.audio.captureSystemAudio = p.captureSystemAudio
                $0.audio.micDeviceID = p.micDeviceID
                $0.audio.micGain = p.micGain
                $0.noiseSuppression = p.noiseSuppression
                $0.audio.separateTracks = ($0.labelSpeakers && p.captureSystemAudio)
            }
            do {
                _ = try manager.start(title: draftTitle, sourceApp: sourceApp, mode: mode)
                phase = .recording(since: Date())
                recordingFromDetection = (sourceApp != nil)
                draftTitle = ""
                reloadRecent()
            } catch {
                notice = UserNotice(kind: .error, message: "Couldn't start recording: \(error.localizedDescription)")
            }
        }
    }

    func refreshPermissions() {
        micGranted = Permissions.microphoneAuthorized()
        screenGranted = Permissions.hasScreenRecording()
        speechGranted = Permissions.speechAuthorized()
    }

    /// All permissions zMeet needs to record + process are granted.
    var allPermissionsGranted: Bool {
        micGranted && screenGranted && speechGranted
    }

    // MARK: Per-permission grant actions (used by the first-run setup window)

    func grantMicrophone() {
        if Permissions.micNeedsSettings() {
            Permissions.openMicrophoneSettings()
            return
        }
        Task { _ = await Permissions.ensureMicrophone(); refreshPermissions() }
    }

    func grantSpeech() {
        if Permissions.speechNeedsSettings() {
            Permissions.openSpeechSettings()
            return
        }
        Task { _ = await Permissions.ensureSpeech(); refreshPermissions() }
    }

    func grantScreenRecording() {
        // First request shows the prompt; once decided, macOS requires a manual
        // toggle in Settings + relaunch, so always also open the pane.
        Permissions.requestScreenRecording()
        Permissions.openScreenRecordingSettings()
        refreshPermissions()
    }

    /// Request both permissions; returns true only if both end up granted.
    func requestPermissions() async -> Bool {
        let mic = await Permissions.ensureMicrophone()
        if !Permissions.hasScreenRecording() {
            Permissions.requestScreenRecording()
        }
        refreshPermissions()
        return mic && Permissions.hasScreenRecording()
    }

    func grantPermissions() {
        Task { _ = await requestPermissions() }
    }

    func stopRecording() {
        // Ignore a stop when we're not recording. Because the actual stop now
        // runs asynchronously, leaving `.recording` set here would let a second
        // Stop click — or the detector's auto-stop firing concurrently — spawn a
        // duplicate `manager.stop()` that finds no active session and surfaces a
        // spurious error. Flipping phase synchronously closes that window.
        guard isRecording else { return }
        notice = nil
        recordingFromDetection = false
        // Return to idle immediately — processing (if any) is now tracked entirely
        // via `processing`/`isProcessing`, independent of `phase`, so a
        // concurrent background re-process of another meeting is never clobbered.
        phase = .idle
        stopTask = Task {
            do {
                let stopped = try await manager.stop()
                if let warning = stopped.errorMessage {
                    outcomePopup.show(kind: .failure, title: stopped.title) { [weak self] in
                        self?.openLibrary(select: stopped.id)
                    }
                    notice = UserNotice(kind: .warning, message: warning)
                }
                // Best-effort offline noise cleanup (in place). A failure keeps the
                // original recording and must never block notes or surface an error.
                if config.noiseSuppression {
                    do {
                        try await AudioCleanup().clean(fileURL: URL(fileURLWithPath: stopped.audioPath))
                    } catch {
                        print("AudioCleanup failed, keeping original: \(error)")
                    }
                }
                reloadRecent()
                if config.autoProcessOnStop {
                    process(id: stopped.id)
                }
            } catch {
                notice = UserNotice(kind: .error, message: "Couldn't stop cleanly: \(error.localizedDescription)")
                reloadRecent()
            }
            stopTask = nil
        }
    }

    /// Sets (or, when `text` is nil, clears) the human-readable processing stage
    /// shown for a meeting. nil removes the entry entirely rather than storing
    /// an empty string, so `processingStages.values.first` / `[id]` lookups fall
    /// back to "Processing…" uniformly.
    private func setStage(_ id: String, _ text: String?) {
        if let text {
            processingStages[id] = text
        } else {
            processingStages.removeValue(forKey: id)
        }
    }

    /// Updates a transcribing stage with a rounded-to-10% progress suffix (e.g.
    /// "Transcribing… 40%"). Hops back to the main actor since the transcriber's
    /// progress callback is `@Sendable` and fires off-actor.
    private nonisolated func reportTranscribingProgress(_ id: String, label: String, fraction: Double) {
        let percent = Int((max(0, min(1, fraction)) * 10).rounded()) * 10
        Task { @MainActor [weak self] in
            self?.setStage(id, "\(label) \(percent)%")
        }
    }

    func process(id: String) {
        // Ignore a duplicate (re)process for a meeting whose process+publish is still
        // running — the publish continues after the UI returns to idle, so without
        // this two runs could race on the same notes + vault files. beginProcess
        // also marks the meeting visibly processing, so the Library can show a
        // per-row/reader spinner and refresh the open note when notes are ready —
        // re-processing an already-`.processed` meeting doesn't change its status,
        // so the Library can't detect completion from status alone.
        guard processing.beginProcess(id: id) else { return }
        notice = nil
        Task {
            // Carries the inputs for the background Obsidian publish, set only on success.
            var toPublish: (session: MeetingSession, transcript: String, summary: String)?
            do {
                // The async Apple speech/LLM work runs off the main actor; the
                // Core write below hops its heavy I/O off-actor internally and
                // only touches session state back on the caller's actor.
                let session = try manager.session(id: id)
                let (transcript, summary, engine) = try await produceNotes(session: session)
                if case .onDeviceAfterFailure(let failed) = engine {
                    notice = UserNotice(kind: .warning, message: AICopy.fallbackNotice(provider: failed))
                }
                // Give untitled meetings (in-person / manual, or an app's generic window
                // title like "Zoom Meeting") a descriptive title from
                // their notes, before the note is written + published so it carries
                // through. Best-effort; never overwrites a real/user-set title. You can
                // still rename afterward (Library → Rename), which republishes cleanly.
                if Self.needsAutoTitle(session.title) {
                    let generated = await TitleGenerator(connection: aiConnection).title(summary: summary)
                    if let generated, !generated.isEmpty {
                        _ = try? manager.setTitle(id: id, to: generated)
                    }
                }
                let processed = try await manager.applyProcessedText(id: id, transcript: transcript, summary: summary, engine: engine)
                outcomePopup.show(title: processed.title) { [weak self] in
                    self?.revealNote(processed)
                }
                manager.purgeExpiredAudio()
                toPublish = (processed, transcript, summary)
            } catch {
                notice = UserNotice(kind: .error, message: "Couldn't create notes: \(error.localizedDescription)")
                let failedTitle = (try? manager.session(id: id))?.title ?? "Meeting"
                outcomePopup.show(kind: .failure, title: failedTitle) { [weak self] in
                    self?.openLibrary(select: id)
                }
            }
            // Free the UI as soon as the notes are saved + shown. Admission
            // (`processing.isProcessing(id)`) stays held until endProcess below, so a
            // duplicate process(id:) is still rejected while the publish runs.
            processing.markNotesReady(id: id)
            // The stage row/capsule reads processingStages while isVisiblyProcessing
            // is true; clear it here too so nothing lingers if the visible lifecycle
            // ever ends without a fresh stage having been set. The Obsidian publish
            // below stays invisible (spinner already cleared above), so no
            // "Publishing…" stage is introduced for it.
            setStage(id, nil)
            reloadRecent()
            // Obsidian publish is a best-effort background step that runs AFTER the
            // UI is freed, so a slow entity-extraction call can't pin the icon in
            // .processing or delay the "notes ready" popup.
            if let toPublish {
                await publishToObsidianIfEnabled(session: toPublish.session, transcript: toPublish.transcript, summary: toPublish.summary)
            }
            processing.endProcess(id: id)
            setStage(id, nil)
        }
    }

    /// Whether a meeting should get an auto-generated title: only when it has no real
    /// one (blank, "Untitled Meeting", or an app's generic window title such as
    /// "Zoom Meeting"), so a user-set title or a real meeting subject is never
    /// overwritten.
    private static func needsAutoTitle(_ title: String) -> Bool {
        MeetingTitle.isPlaceholder(title)
    }

    private func transcribeForNotes(audioURL: URL, id: String) async throws -> String {
        let folder = audioURL.deletingLastPathComponent()
        let micURL = folder.appendingPathComponent("mic.m4a")
        let systemURL = folder.appendingPathComponent("system.m4a")
        let fm = FileManager.default
        guard fm.fileExists(atPath: micURL.path), fm.fileExists(atPath: systemURL.path) else {
            setStage(id, "Transcribing…")
            return try await SpeechTranscription().transcribe(audioURL: audioURL) { [weak self] fraction in
                self?.reportTranscribingProgress(id, label: "Transcribing…", fraction: fraction)
            }
        }
        // Diarize: transcribe each side (sequential — one shared speech model),
        // interleave, then drop the transient tracks. A corrupt/unfinalized track
        // (e.g. from a killed recording) must not block notes — drop the tracks and
        // fall back to the mixed recording.
        do {
            setStage(id, "Transcribing (you)…")
            let you = try await SpeechTranscription().transcribeSegments(audioURL: micURL) { [weak self] fraction in
                self?.reportTranscribingProgress(id, label: "Transcribing (you)…", fraction: fraction)
            }
            setStage(id, "Transcribing (others)…")
            let others = try await SpeechTranscription().transcribeSegments(audioURL: systemURL) { [weak self] fraction in
                self?.reportTranscribingProgress(id, label: "Transcribing (others)…", fraction: fraction)
            }
            let labeled = Diarizer().merge(you: you, others: others)
            try? fm.removeItem(at: micURL)
            try? fm.removeItem(at: systemURL)
            if !labeled.isEmpty { return labeled }
        } catch {
            try? fm.removeItem(at: micURL)
            try? fm.removeItem(at: systemURL)
        }
        setStage(id, "Transcribing…")
        return try await SpeechTranscription().transcribe(audioURL: audioURL) { [weak self] fraction in
            self?.reportTranscribingProgress(id, label: "Transcribing…", fraction: fraction)
        }
    }

    private func produceNotes(session: MeetingSession) async throws -> (transcript: String, summary: String, engine: SummaryEngine) {
        let transcript = try await transcript(for: session)
        setStage(session.id, "Summarizing…")
        let provider = config.aiProvider
        let connection = aiConnection
        let remote: (any Summarizer)? = connection.flatMap { c in
            c.isUsable ? c.summarizer(complete: { prompt in try await c.complete(prompt: prompt) }) : nil
        }
        let (summary, engine) = try await SummarizationPolicy().summarize(
            transcript: transcript,
            title: session.title,
            provider: provider,
            model: config.model(for: provider),
            remote: remote,
            onDevice: MeetingSummarizer()
        )
        if provider != .onDevice, remote == nil {
            notice = UserNotice(kind: .warning, message: AICopy.notConfiguredNotice(provider: provider))
        }
        return (transcript, summary, engine)
    }

    /// The transcript for a (re)process: transcribe the audio when it's present,
    /// otherwise fall back to the transcript already on disk. The fallback lets a
    /// meeting whose audio was purged (retention / free-up) still be re-processed —
    /// e.g. to back-fill it into Obsidian after enabling that feature.
    private func transcript(for session: MeetingSession) async throws -> String {
        let audioURL = URL(fileURLWithPath: session.audioPath)
        if FileManager.default.fileExists(atPath: audioURL.path) {
            return try await transcribeForNotes(audioURL: audioURL, id: session.id)
        }
        if let path = session.transcriptPath,
           FileManager.default.fileExists(atPath: path),
           let existing = try? String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8),
           !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return existing
        }
        throw NSError(
            domain: "zMeet", code: 2,
            userInfo: [NSLocalizedDescriptionKey: "The audio for this meeting is no longer available, so it can't be re-processed."]
        )
    }

    /// Publishes a linked copy of the meeting (main note + companion transcript) into
    /// the configured Obsidian vault. Best-effort: gated on the opt-in flag + an
    /// existing vault folder; any failure is logged and never blocks notes or surfaces
    /// as a user error. Re-processing overwrites the same two files; if the meeting was
    /// renamed since its last publish, the previously-published pair is removed first
    /// so the vault doesn't accumulate stale duplicates.
    private func publishToObsidianIfEnabled(session: MeetingSession, transcript: String, summary: String) async {
        guard config.publishToObsidian,
              let rawPath = config.obsidianVaultPath, !rawPath.isEmpty else { return }
        let vault = URL(fileURLWithPath: ZMeetPaths.expandTilde(rawPath))
        guard FileManager.default.fileExists(atPath: vault.path) else {
            print("zMeet: Obsidian vault not found at \(vault.path); skipping publish.")
            return
        }
        guard processing.beginPublish(id: session.id) else {
            // A publish for this meeting is already in flight; remember to re-run
            // once it finishes so a rename that raced it still converges the vault.
            pendingRepublishIDs.insert(session.id)
            return
        }
        // Admitted: run the actual extraction + write, then release the slot
        // unconditionally — `publishOnce` has no path that skips this release,
        // including its own early return when the meeting was deleted mid-flight.
        await publishOnce(session: session, transcript: transcript, summary: summary, vault: vault)
        processing.endPublish(id: session.id)
        // Drain a rename that raced this publish and got dropped above. This runs
        // strictly after the release so the recursive call is admitted by
        // beginPublish instead of being dropped again.
        if pendingRepublishIDs.remove(session.id) != nil {
            // Re-read fresh notes from disk; the racing rename's content/title wins.
            if let current = try? manager.session(id: session.id),
               let notes = onDiskNotes(for: current) {
                await publishToObsidianIfEnabled(session: current, transcript: notes.transcript, summary: notes.summary)
            }
        }
    }

    /// The actual extraction + vault write for an admitted publish. Split out of
    /// `publishToObsidianIfEnabled` so every return here (including the deleted-
    /// meeting guard) still lets the caller release the publish slot exactly once.
    private func publishOnce(session: MeetingSession, transcript: String, summary: String, vault: URL) async {
        let entities = await EntityExtractor(connection: aiConnection).extract(summary: summary, transcript: transcript)
        // Re-load: the meeting may have been renamed — or DELETED — while
        // extraction ran. A deleted meeting must never be re-published.
        guard let session = try? manager.session(id: session.id) else { return }
        let names = ObsidianVaultFiles.names(for: session)
        // Remove a stale prior pair so the vault doesn't keep an orphaned note:
        if let previous = session.obsidianBaseName {
            // …published before under a now-different name (the meeting was renamed).
            if previous != names.mainNoteName {
                ObsidianVaultFiles.remove(baseName: previous, from: vault)
            }
        } else {
            // …or first publish since upgrading from v1.12.0, which named files
            // date-only (no time). Remove that legacy pair if it differs.
            let legacy = ObsidianVaultFiles.legacyBaseName(for: session)
            if legacy != names.mainNoteName {
                ObsidianVaultFiles.remove(baseName: legacy, from: vault)
            }
        }
        // Rendering (string work proportional to transcript length) + the write
        // itself (~150KB across two files) run off the main actor; everything
        // that touches `manager`/session state stays here. Inputs/outputs are
        // all value types (String/URL/MeetingSession), so no isolation crosses
        // with them.
        do {
            try await Task.detached(priority: .utility) {
                let main = ObsidianNoteRenderer.mainNote(
                    session: session, summary: summary, entities: entities,
                    transcriptNoteName: names.transcriptNoteName)
                let tx = ObsidianNoteRenderer.transcriptNote(
                    session: session, transcript: transcript, mainNoteName: names.mainNoteName)
                try ObsidianVaultFiles.write(
                    main: main, transcript: tx,
                    mainName: names.main, transcriptName: names.transcript, into: vault)
            }.value
            // Remember what we published so a future rename can clean up this pair.
            try? manager.setObsidianBaseName(id: session.id, to: names.mainNoteName)
        } catch {
            print("zMeet: Obsidian publish failed: \(error.localizedDescription)")
        }
    }

    /// Backfills every already-processed meeting into the Obsidian vault, reusing the
    /// transcript + summary already on disk (no re-transcribing / re-summarizing) and
    /// adding the graph links. Best-effort and idempotent; meetings with no readable
    /// transcript/notes are skipped. Drives `obsidianBackfill` for the Settings UI.
    func publishAllToObsidian() {
        guard config.publishToObsidian,
              let rawPath = config.obsidianVaultPath, !rawPath.isEmpty,
              FileManager.default.fileExists(atPath: ZMeetPaths.expandTilde(rawPath)),
              obsidianBackfill == nil else { return }
        let vault = URL(fileURLWithPath: ZMeetPaths.expandTilde(rawPath))
        let sessions = ((try? manager.listSessions()) ?? []).filter { $0.status == .processed }
        obsidianBackfillMessage = nil
        obsidianBackfill = BackfillProgress(done: 0, total: sessions.count)
        Task {
            var done = 0, published = 0, skipped = 0
            for session in sessions {
                // The existence check + the two on-disk reads are pure, value-in
                // file I/O — run them off the main actor so hundreds of 150KB
                // reads don't serialize on the UI thread during a large backfill.
                let check = await Task.detached(priority: .utility) {
                    Self.checkBackfillFiles(session: session, vault: vault)
                }.value
                // Skip meetings already imported into THIS vault under their current
                // name — so re-running the backfill only picks up new/renamed/missing
                // meetings instead of re-publishing (and re-extracting) everything.
                if check.alreadyPublished {
                    skipped += 1
                } else if let transcript = check.transcript, let summary = check.summary {
                    await publishToObsidianIfEnabled(session: session, transcript: transcript, summary: summary)
                    published += 1
                } else {
                    skipped += 1  // no readable transcript/notes on disk
                }
                done += 1
                // Throttled: a per-meeting @Published assignment re-renders both
                // Settings and the Library, which adds up over hundreds of meetings.
                if done % 5 == 0 || done == sessions.count {
                    obsidianBackfill = BackfillProgress(done: done, total: sessions.count)
                }
            }
            obsidianBackfill = nil
            obsidianBackfillMessage = Self.backfillSummary(published: published, skipped: skipped, total: sessions.count)
        }
    }

    /// Combined, off-main-actor version of `isAlreadyPublished` + `onDiskNotes`
    /// for the backfill loop: one detached hop per meeting instead of two, and
    /// skips the notes read entirely once already-published is known true.
    /// Pure value-in/value-out — safe to run off the main actor.
    private struct BackfillFileCheck: Sendable {
        let alreadyPublished: Bool
        let transcript: String?
        let summary: String?
    }
    nonisolated private static func checkBackfillFiles(session: MeetingSession, vault: URL) -> BackfillFileCheck {
        let names = ObsidianVaultFiles.names(for: session)
        let alreadyPublished = session.obsidianBaseName == names.mainNoteName
            && FileManager.default.fileExists(atPath: vault.appendingPathComponent(names.main).path)
        guard !alreadyPublished else {
            return BackfillFileCheck(alreadyPublished: true, transcript: nil, summary: nil)
        }
        guard let transcriptPath = session.transcriptPath,
              let notePath = session.notePath,
              let transcript = try? String(contentsOf: URL(fileURLWithPath: transcriptPath), encoding: .utf8),
              let note = try? String(contentsOf: URL(fileURLWithPath: notePath), encoding: .utf8) else {
            return BackfillFileCheck(alreadyPublished: false, transcript: nil, summary: nil)
        }
        let summary = MarkdownRenderer().summaryBody(fromProcessedNote: note)
        guard !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return BackfillFileCheck(alreadyPublished: false, transcript: nil, summary: nil)
        }
        return BackfillFileCheck(alreadyPublished: false, transcript: transcript, summary: summary)
    }

    /// Human-readable outcome of a backfill run for the Settings UI.
    private static func backfillSummary(published: Int, skipped: Int, total: Int) -> String {
        func meetings(_ n: Int) -> String { "\(n) meeting\(n == 1 ? "" : "s")" }
        if total == 0 { return "No processed meetings to publish yet." }
        if published == 0 { return "All \(meetings(total)) already in the vault." }
        if skipped == 0 { return "Published \(meetings(published)) to the vault." }
        return "Published \(meetings(published)); \(meetings(skipped)) already in the vault."
    }

    /// True when the meeting's note already exists in the vault under its current name
    /// (tracked via obsidianBaseName + a file-existence check, so switching vaults or
    /// renaming a meeting correctly re-publishes).
    private func isAlreadyPublished(_ session: MeetingSession, in vault: URL) -> Bool {
        let names = ObsidianVaultFiles.names(for: session)
        return session.obsidianBaseName == names.mainNoteName
            && FileManager.default.fileExists(atPath: vault.appendingPathComponent(names.main).path)
    }

    /// Reads a processed meeting's transcript and summary back off disk (the summary is
    /// recovered from the rendered note). Returns nil if either isn't readable.
    private func onDiskNotes(for session: MeetingSession) -> (transcript: String, summary: String)? {
        guard let transcriptPath = session.transcriptPath,
              let notePath = session.notePath,
              let transcript = try? String(contentsOf: URL(fileURLWithPath: transcriptPath), encoding: .utf8),
              let note = try? String(contentsOf: URL(fileURLWithPath: notePath), encoding: .utf8) else { return nil }
        let summary = MarkdownRenderer().summaryBody(fromProcessedNote: note)
        guard !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return (transcript, summary)
    }

    /// Folder picker for choosing an Obsidian vault manually (mirrors the notes-
    /// folder picker). Writes the chosen path into config.
    func chooseObsidianVault() {
        settingsMenu = nil
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.prompt = "Choose"
        if let cur = config.obsidianVaultPath, !cur.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: ZMeetPaths.expandTilde(cur))
        }
        if panel.runModal() == .OK, let url = panel.url {
            updateConfig { $0.obsidianVaultPath = url.path }
        }
    }

    func revealNote(_ session: MeetingSession) {
        guard let path = session.revealPath(fileExists: { FileManager.default.fileExists(atPath: $0) }) else {
            openOutputFolder()
            return
        }
        NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
    }

    func openOutputFolder() {
        let path = ZMeetPaths.expandTilde(config.outputPath)
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    func openConfigFile() {
        NSWorkspace.shared.open(store.configURL)
    }

    private func reloadRecent() {
        let sessions = (try? manager.listSessions()) ?? []
        if sessions != allSessions { allSessions = sessions }
        let newRecent = Array(sessions.prefix(10))
        if newRecent != recent { recent = newRecent }
    }
}
