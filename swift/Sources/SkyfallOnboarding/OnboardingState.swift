import Foundation
import ServiceManagement
import SkyfallCore
import SkyfallSession

// ---------------------------------------------------------------------------
// OnboardingState — which steps are done, the user's download choices, and
// where they persist. UserDefaults, keyed by schema version: a future schema
// bump re-runs the steps that changed.
//
// SKYFALL_ONBOARDING_RESET=1 wipes the record at launch (the fresh-user
// verification path, and the "run onboarding again" hook).
// ---------------------------------------------------------------------------

public enum OnboardingStep: Int, CaseIterable, Identifiable, Sendable {
    case welcome, download, prepare, permissions, tryIt, done

    public var id: Int { rawValue }

    public var title: String {
        switch self {
        case .welcome: return "Welcome"
        case .download: return "Download"
        case .prepare: return "Prepare"
        case .permissions: return "Permissions"
        case .tryIt: return "Try it"
        case .done: return "Start"
        }
    }

    /// The step's one-line purpose (the rail's caption).
    public var caption: String {
        switch self {
        case .welcome: return "What Skyfall is"
        case .download: return "Choose models"
        case .prepare: return "Warm it up"
        case .permissions: return "Grant access"
        case .tryIt: return "See it work"
        case .done: return "Finish"
        }
    }
}

/// Per-artifact download status shown on the download step.
public enum DownloadArtifactStatus: Equatable, Codable, Sendable {
    case pending
    case running(progress: Double?)
    case verified
    case failed(String)
}

@MainActor
public final class OnboardingState: ObservableObject {
    /// Bump when the persisted record's meaning changes.
    public static let schemaVersion = 1

    private enum Keys {
        static let schema = "skyfall.onboarding.schema"
        static let completed = "skyfall.onboarding.completed"
        static let terms = "skyfall.onboarding.terms"
        static let voice = "skyfall.onboarding.voice"
        static let voiceEngine = "skyfall.onboarding.voiceEngine"
        static let startAtLogin = "skyfall.onboarding.startAtLogin"
        static let tryIt = "skyfall.onboarding.tryIt"
        static let statuses = "skyfall.onboarding.statuses"
        static let prepare = "skyfall.onboarding.prepare"
    }

    private let defaults: UserDefaults

    @Published public private(set) var completed: Set<Int> = []
    @Published public var acceptedTerms = false
    @Published public var includeVoice = false
    @Published public var voiceEngine: VoiceEngineKind = .fluidAudio
    @Published public var startAtLogin = false
    @Published public var tryItCompleted = false
    @Published public var downloadStatuses: [String: DownloadArtifactStatus] = [:]
    @Published public var prepareDone = false

    // The running download (not persisted), shared by setup and Settings.
    /// The ids of the artifacts in the current run; empty when none runs.
    @Published public internal(set) var downloading: Set<String> = []
    @Published public internal(set) var downloadProgress: [String: DownloadProgress] = [:]
    @Published public internal(set) var downloadPhase: DownloadPhase?

    /// Packages waiting for the current run to end, in order.
    @Published public internal(set) var queued: [ModelPackage] = []

    public var isDownloading: Bool { !downloading.isEmpty }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.integer(forKey: Keys.schema) == Self.schemaVersion {
            completed = Set(defaults.array(forKey: Keys.completed)?.compactMap { $0 as? Int } ?? [])
            acceptedTerms = defaults.bool(forKey: Keys.terms)
            includeVoice = defaults.bool(forKey: Keys.voice)
            voiceEngine = VoiceEngineKind(rawValue: defaults.string(forKey: Keys.voiceEngine) ?? "") ?? .fluidAudio
            startAtLogin = defaults.bool(forKey: Keys.startAtLogin)
            tryItCompleted = defaults.bool(forKey: Keys.tryIt)
            prepareDone = defaults.bool(forKey: Keys.prepare)
            if let data = defaults.data(forKey: Keys.statuses),
               let statuses = try? JSONDecoder().decode([String: DownloadArtifactStatus].self, from: data) {
                downloadStatuses = statuses
            }
        }
        // Record the schema this state was built against: a future bump
        // re-runs the steps even when nothing was marked complete yet.
        defaults.set(Self.schemaVersion, forKey: Keys.schema)
    }

    // MARK: Completion

    public var isComplete: Bool {
        Set(OnboardingStep.allCases.map(\.rawValue)).isSubset(of: completed)
    }

    public func markComplete(_ step: OnboardingStep) {
        completed.insert(step.rawValue)
        defaults.set(Array(completed).sorted(), forKey: Keys.completed)
        defaults.set(Self.schemaVersion, forKey: Keys.schema)
    }

    public func markCompleted(_ steps: [OnboardingStep]) {
        for step in steps { completed.insert(step.rawValue) }
        defaults.set(Array(completed).sorted(), forKey: Keys.completed)
        defaults.set(Self.schemaVersion, forKey: Keys.schema)
    }

    public func setDownloadStatus(_ status: DownloadArtifactStatus, for artifactID: String) {
        downloadStatuses[artifactID] = status
        if let data = try? JSONEncoder().encode(downloadStatuses) {
            defaults.set(data, forKey: Keys.statuses)
        }
    }

    public func setPrepareDone(_ done: Bool) {
        prepareDone = done
        defaults.set(done, forKey: Keys.prepare)
    }

    // MARK: Choices

    public func setAcceptedTerms(_ value: Bool) {
        acceptedTerms = value
        defaults.set(value, forKey: Keys.terms)
    }

    public func setIncludeVoice(_ value: Bool) {
        includeVoice = value
        defaults.set(value, forKey: Keys.voice)
    }

    public func setVoiceEngine(_ value: VoiceEngineKind) {
        voiceEngine = value
        defaults.set(value.rawValue, forKey: Keys.voiceEngine)
        // The live session reads `skyfall.voiceEngine`; keep the two keys
        // in step so the choice made here is the engine that starts.
        defaults.set(value.rawValue, forKey: VoiceSettings.engineKey)
    }

    public func setStartAtLogin(_ value: Bool) {
        startAtLogin = value
        defaults.set(value, forKey: Keys.startAtLogin)
    }

    public func markTryItDone() {
        tryItCompleted = true
        defaults.set(true, forKey: Keys.tryIt)
    }

    // MARK: Reset

    /// Wipe the record (all steps re-run; choices return to defaults).
    public static func reset(defaults: UserDefaults = .standard) {
        for key in [Keys.schema, Keys.completed, Keys.terms, Keys.voice, Keys.voiceEngine, Keys.startAtLogin, Keys.tryIt, Keys.statuses, Keys.prepare] {
            defaults.removeObject(forKey: key)
        }
    }

    /// Reset when SKYFALL_ONBOARDING_RESET=1 is in the environment.
    public static func resetIfNeeded(defaults: UserDefaults = .standard) {
        if ProcessInfo.processInfo.environment["SKYFALL_ONBOARDING_RESET"] == "1" {
            reset(defaults: defaults)
        }
    }

    // MARK: Start at login

    /// Register/unregister the login item; reports the SMAppService result
    /// (an unapproved ad-hoc bundle throws — the toggle just stays off).
    public func applyStartAtLogin() {
        let service = SMAppService.mainApp
        do {
            if startAtLogin {
                if service.status != .enabled { try service.register() }
            } else {
                if service.status == .enabled { try service.unregister() }
            }
        } catch {
            // Keep the recorded preference either way; the toggle reflects
            // what the user asked for.
        }
    }
}
