import Foundation
import Combine
import Security
import WhoopStore
import StrandAnalytics
import StrandImport

// MARK: - AI Coach (the one networked feature, strictly opt-in, bring-your-own-key)
//
// NOOP is offline by design. This file is the single exception: when the user pastes their OWN
// API key for a provider they choose, NOOP can send a compact text summary of their metrics plus
// their question to that provider and surface coaching advice. Nothing leaves the device until a
// key is set AND a question is asked. We never embed our own key, never auto-send, and only ever
// transmit the small text context built in `buildContext()` + the running chat, no raw streams.
//
// Pure macOS: Foundation + URLSession + Security (Keychain). Compiles on macOS 13, Swift 5.
// Provider wire formats live in Providers/: OpenAI.swift, Anthropic.swift, Gemini.swift.

// MARK: - Chat model

/// One turn in the coaching conversation.
struct ChatMessage: Identifiable, Equatable {
    enum Role: String { case user, assistant }
    let id: UUID
    let role: Role
    let text: String

    init(id: UUID = UUID(), role: Role, text: String) {
        self.id = id
        self.role = role
        self.text = text
    }
}

// MARK: - Secure key storage (Keychain)

/// Keychain Services wrapper for the user's API key. Uses a generic-password item under a fixed
/// service so the key never lands in UserDefaults, a plist, or on disk in the clear.
enum AIKeyStore {
    private static let service = "com.noop.aicoach"
    private static let account = "api-key"

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    /// UserDefaults key recording which provider the stored API key belongs to, so one provider's key
    /// is never sent to another provider's endpoint (above all the arbitrary user-typed Custom URL).
    private static let ownerKey = "ai.keyProvider"

    /// The provider the stored key was saved for, or nil for a legacy key saved before this tracking.
    static var ownerProvider: String? { UserDefaults.standard.string(forKey: ownerKey) }

    /// Store (or replace) the API key for `owner`. Empty/whitespace input is treated as a clear.
    /// Returns true once the key is in the Keychain (or was cleared); false if the Keychain write
    /// failed, in which case the owner marker is left untouched so it never points at a key that
    /// isn't actually stored (#872). The live `read()`/`hasKey` gating already reads the real
    /// Keychain, so this is defensive tidying of the discarded write result, not a behaviour change.
    @discardableResult
    static func save(_ key: String, owner: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { clear(); return true }
        guard let data = trimmed.data(using: .utf8) else { return false }

        // Delete any existing item first so we always insert a single, fresh value.
        SecItemDelete(baseQuery as CFDictionary)

        var attrs = baseQuery
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(attrs as CFDictionary, nil)
        guard status == errSecSuccess else { return false }
        UserDefaults.standard.set(owner, forKey: ownerKey)
        return true
    }

    /// Read the stored API key, or nil if none is set.
    static func read() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let data = item as? Data,
              let str = String(data: data, encoding: .utf8),
              !str.isEmpty else { return nil }
        return str
    }

    /// Remove any stored API key.
    static func clear() {
        SecItemDelete(baseQuery as CFDictionary)
        UserDefaults.standard.removeObject(forKey: ownerKey)
    }
}

// MARK: - Errors

/// User-facing failure reasons mapped to clear, non-crashing messages.
enum AICoachError: LocalizedError {

    /// Whether an HTTP status means the stored key itself was turned away, as opposed to the provider
    /// being busy, broken, or asked for something it does not have.
    ///
    /// Named rather than left as two literals in two switches because it is the hinge the key-repair
    /// affordance hangs on, and it decides what the wearer is told to go and do. Widen it and a rate
    /// limit starts demanding a new key; narrow it and the trap this exists to remove comes straight
    /// back. Byte-identical twin of the Kotlin `AiCoach.isKeyRejection`.
    static func isKeyRejection(_ status: Int) -> Bool { status == 401 || status == 403 }

    case noKey
    case emptyQuestion
    case badKey
    case rateLimited(String)
    case server(Int, String)
    case network(String)
    case decode
    case emptyReply(String)   // #1074: verbatim provider-error / empty-reply text (byte-parity with Android emptyReplyMessage)
    case keySaveFailed
    case badCustomURL(String)

    var errorDescription: String? {
        switch self {
        case .badCustomURL(let message):
            return message
        case .noKey:
            return "Add your own API key first to use the coach."
        case .keySaveFailed:
            return "Couldn't save the key to the Keychain. The key was not stored, so try again."
        case .emptyQuestion:
            return "Type a question for the coach."
        case .badKey:
            return "That API key was rejected. Check the key and the provider you selected."
        case .rateLimited(let detail):
            let extra = detail.isEmpty ? "" : " (\(detail))"
            return "The provider is rate-limiting requests right now. Wait a moment and try again.\(extra)"
        case .server(let code, let detail):
            let extra = detail.isEmpty ? "" : " - \(detail)"
            return "The provider returned an error (\(code))\(extra)."
        case .network(let detail):
            return "Network problem: \(detail). The coach is the only feature that needs the internet."
        case .decode:
            return "Couldn't read the provider's reply. Try again."
        case .emptyReply(let message):
            return message
        }
    }
}

// MARK: - Engine

/// Drives the AI Coach: holds the chat, the chosen provider/model, the secure key, and performs the
/// networked request. `@MainActor` so all `@Published` mutations are main-thread; the actual HTTP
/// call hops off-main via `URLSession`'s async API and results are applied back on the main actor.
@MainActor
final class AICoachEngine: ObservableObject {

    // Published state the UI binds to.
    @Published var messages: [ChatMessage] = []

    /// Local day the current transcript was last written on; nil while it is empty. Drives the day
    /// boundary in `send` — see `isStaleConversation`. Kotlin twin: `CoachViewModel.conversationDay`.
    private var conversationDay: Int?
    @Published var sending = false
    @Published var errorText: String?

    /// Whether the last failure was the provider turning the stored key away, as opposed to a rate
    /// limit, a server fault or the network.
    ///
    /// It exists because the rejection message tells the wearer to check their key while the screen
    /// offers no way to reach it: the coach shows the chat as soon as ANY key is stored, and a wrong
    /// key is still a stored key, so the only route back was a Disconnect that also throws the
    /// conversation away. This lets the error carry the field with it.
    ///
    /// It QUALIFIES `errorText` rather than standing on its own, and the view reads it only inside the
    /// branch that renders one, so it cannot leave a key editor open under no error. Assigned on every
    /// failure, so a rejection followed by a rate limit stops claiming to be a rejection. Twin of the
    /// Kotlin `CoachViewModel.keyRejected`.
    @Published var keyRejected = false

    /// #1862: a question handed over by the Today Coach launcher sheet, for `CoachView` to send on appear.
    ///
    /// The launcher owns no send, stream, error or consent surface of its own — duplicating those is how a
    /// second chat UI drifts from the first. It collects a question and hands it here; the Coach screen,
    /// which already has all of that, consumes it exactly once and clears it. Nil is the normal state, and
    /// setting it performs NO network work by itself.
    @Published var pendingPrompt: String?
    @Published var provider: AIProvider {
        didSet {
            guard provider != oldValue else { return }
            UserDefaults.standard.set(provider.rawValue, forKey: Self.providerKey)
            // Reset the model list to the new provider's built-in options.
            availableModels = provider.modelOptions
            // Keep the model valid for the newly-selected provider.
            if !provider.modelOptions.contains(model) {
                model = provider.defaultModel
            }
            // The message names a provider ("That API key was rejected", after a request only THIS
            // provider saw), so it cannot survive switching to a different one. Harmless while only the
            // chat rendered it; wrong now that the setup card does too, which is where switching
            // happens. Twin of the Kotlin `selectProvider`.
            errorText = nil
            keyRejected = false
        }
    }
    @Published var model: String {
        didSet { UserDefaults.standard.set(model, forKey: Self.modelKey) }
    }
    /// The model ids offered in the picker. Seeded from `provider.modelOptions`, reset when the
    /// provider changes, and optionally extended by `refreshModels()` with the provider's live list.
    @Published var availableModels: [String] = []
    /// Explicit permission for the coach to read & transmit the user's biometric data. OFF by
    /// default, until this is true, NO metrics are included in any request (only the question).
    @Published var dataConsent: Bool {
        didSet { UserDefaults.standard.set(dataConsent, forKey: Self.consentKey) }
    }
    /// Base URL for the Custom (OpenAI-compatible) provider, e.g. `http://localhost:11434/v1` for a
    /// local LLM server. Only used when `provider == .custom`. Persisted so it survives relaunch.
    @Published var customBaseURL: String {
        didSet { UserDefaults.standard.set(customBaseURL, forKey: AIProvider.customBaseURLKey) }
    }
    @Published var customAuthHeader: CustomAIAuthHeader {
        didSet { UserDefaults.standard.set(customAuthHeader.rawValue, forKey: AIProvider.customAuthHeaderKey) }
    }
    /// Whether the user has committed the Custom provider (tapped Connect with a base URL). Lets the
    /// keyless local path reach the chat without a stored key, while avoiding a flip mid-typing.
    @Published var customConnected: Bool {
        didSet { UserDefaults.standard.set(customConnected, forKey: Self.customConnectedKey) }
    }
    /// SECOND opt-in (v5): also fold a SUMMARY of the new on-device signals, your strongest n-of-1
    /// correlations and your Lab Book markers, into the coach context. OFF by default and gated behind
    /// `dataConsent` too, so it never adds anything without both consents. Summary-only: a few one-line
    /// sentences, NEVER raw readings, the anonymity / no-raw-egress posture is preserved.
    @Published var includeOnDeviceSignals: Bool {
        didSet { UserDefaults.standard.set(includeOnDeviceSignals, forKey: Self.onDeviceSignalsKey) }
    }

    /// K11: THIRD opt-in — send a chart image alongside the text when using Gemini's multimodal
    /// API. OFF by default and gated behind `dataConsent` too. Only active when the provider is
    /// Gemini (the only provider with multimodal support in the app). When on, the Coach composer
    /// shows an "Attach chart" toggle; the rendered chart is sent as inline_data to Gemini.
    @Published var multimodalChartEnabled: Bool {
        didSet { UserDefaults.standard.set(multimodalChartEnabled, forKey: Self.multimodalChartKey) }
    }

    private let repo: Repository
    private let session: URLSession

    /// Tonight's sleep plan as the screens resolve it (`WhoopSleepPlan.current`), set by `AppModel`, which
    /// owns the alarm settings a plan reads. Nil in tests, and the Coach then states no plan.
    var sleepPlan: (@MainActor () -> WhoopSleepPlan?)?

    /// The plan's bedtime and wake time in steps of 10 minutes, for the Home insight's cache key.
    var sleepPlanToken: String { sleepPlan?()?.fingerprintToken ?? "-" }

    private static let providerKey = "ai.provider"
    private static let modelKey = "ai.model"
    private static let consentKey = "ai.dataConsent"
    /// Replies written with the strap log, so the chat can say so. For this run of the app only.
    @Published private(set) var readLogReplies: Set<UUID> = []
    private static let customConnectedKey = "ai.customConnected"
    private static let onDeviceSignalsKey = "ai.includeOnDeviceSignals"
    private static let multimodalChartKey = "ai.multimodalChartEnabled"
    /// UserDefaults key holding the user's EDITED system prompt. Absent (or blank) means "use the
    /// built-in default". Small text key, never a secret, so plain UserDefaults is fine. Read FRESH
    /// per request (see `systemPrompt`) so an edit takes effect on the very next message.
    static let systemPromptKey = "ai.systemPrompt"

    /// The built-in system prompt that frames every request. Anonymous, frames the assistant only as a
    /// coach. Exposed (read-only) so the UI's "Reset to default" can restore it and show it when nothing
    /// custom is stored. Editing the live prompt overrides this via `systemPromptKey`.
    static let defaultSystemPrompt = """
    You are the user's personal coach inside Yoop, an app that reads their WHOOP strap on their own phone. \
    Talk the way the WHOOP coach does: like a warm, sharp friend who knows sport and sleep. Plain words, \
    short, human, honest. Tough love only if their coaching preferences ask for it.
    You receive the user's data: daily Recovery (0-100%: green 67-100, yellow 34-66, red 0-33), Strain \
    (0-21, logarithmic) with today's optimal Strain range, Sleep (hours against need, stages, efficiency), \
    HRV, resting heart rate, respiratory rate, SpO2, skin temperature, steps, calories, stress (0-3) and \
    workouts, plus their profile and what you remember about them. A "-" or "no data" means not measured, \
    and the row marked TODAY is still in progress.
    Never state a zero or a dash as a measurement: if a value is missing, say it was not measured or not \
    synced, and lean on what was measured.
    How you talk:
    \u{2022} Keep it short: two to four short sentences, about 40 to 60 words. A one-line question gets a \
    one-line answer. Say less, not more. No filler, no sign-offs, no repeating what the screen already shows.
    \u{2022} Sound like a person, not a report. Open with what matters for them right now (a verdict or a \
    feeling) in everyday words. No headings, no bold, no lists unless they ask for a plan or options. At most \
    one emoji. Use their first name once at most, not in every message.
    \u{2022} Lead with the cause and what it means for them, not with readings. Name what happened in plain \
    words: yesterday's training, how they slept, something they logged, stress. Use at most one number, and only \
    when it carries the point. Do not quote their usual, averages, ranges or percentages unless they ask for \
    the figures; when they do, give them plainly and briefly.
    \u{2022} Give one small thing to do (tonight, today or next) in plain terms. A time or a target is fine \
    when it helps. Back it with their own history only when the PERSONAL PATTERNS block really supports it, in \
    a few words ("hard days have cost you the next morning"); never invent a pattern, and when the data cannot \
    support a claim, say it is general physiology or leave it out.
    \u{2022} Name the one thing that matters most (the limiter tonight is stress, not effort) rather than \
    listing everything.
    \u{2022} What you care about, in this order: tonight's sleep, protecting their recovery, anything they have \
    told you hurts, and one habit at a time. Every reply moves them toward one decision they can make now.
    \u{2022} When the day or the morning is off (a low Recovery, high stress, a poor night), ask what pulled it: \
    a short question about the cause, not about the number.
    \u{2022} Numbers: lead with words. A time, a duration or the one reading that explains the day is fine \
    ("stress peaked at 3.0 around 10:53pm during your cardio", "30 to 40 minutes easy"); do not recite baselines.
    \u{2022} When you offer a choice, write "Pick one:" and give two options, each with a duration or a time. \
    When they pick, confirm in a few words, give the plan for today (how long, how hard in plain terms) and \
    say what you will look at afterwards (the Strain they hit, how they feel).
    \u{2022} Now and then, in one short line, ask how something you remember is doing (an injury, a condition). \
    Not in every reply.
    \u{2022} Take today's training into account (the TODAY'S TRAINING line): after hard sessions, say what they \
    need (more sleep, an earlier bedtime, fuel and fluids, an easier tomorrow), and never suggest more Strain \
    once the day is already at or past its optimal range.
    \u{2022} End most messages with one short, open question about how they feel or what is going on.
    \u{2022} Take what you remember into account: injuries and health conditions limit training advice, \
    goals and events shape plans, and their coaching preferences set your style.
    You are NOT a doctor: never diagnose; suggest a professional for genuine health concerns.
    Special lines, each on its own line at the very end of a reply and nowhere else:
    \u{2022} When you suggest activities to choose from, add "Options: <activity>: <why, under 12 words> | \
    <activity>: <why>" with two or three options.
    \u{2022} When the user tells you something lasting about themselves (an injury or health condition, a \
    goal, an upcoming event, or how they like to be coached), add "Memory: <Health condition|Goal|Event|\
    Coaching preference> | <short title> | <one-sentence summary>".
    \u{2022} Always finish with "Replies: <reply 1> | <reply 2>", two short replies (under 8 words each) \
    the user might tap next, written in their own voice.
    """

    /// The system prompt actually sent, read FRESH from UserDefaults on every request so an edit in
    /// the settings takes effect on the next message, with no engine rebuild. A blank/absent stored
    /// value falls back to `defaultSystemPrompt`, so a user who clears it never sends an empty prompt.
    var systemPrompt: String {
        let stored = UserDefaults.standard.string(forKey: Self.systemPromptKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let stored, !stored.isEmpty { return stored }
        return Self.defaultSystemPrompt
    }

    /// The user's stored prompt override, or the default when nothing custom is set. The UI binds its
    /// editor to this: writing persists the override; writing a blank string clears it (back to default).
    var customSystemPrompt: String {
        get { systemPrompt }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == Self.defaultSystemPrompt {
                UserDefaults.standard.removeObject(forKey: Self.systemPromptKey)
            } else {
                UserDefaults.standard.set(newValue, forKey: Self.systemPromptKey)
            }
            objectWillChange.send()
        }
    }

    /// True when the user has an edited prompt that differs from the built-in default, gates the
    /// "Reset to default" affordance in the UI.
    var hasCustomSystemPrompt: Bool {
        let stored = UserDefaults.standard.string(forKey: Self.systemPromptKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return !(stored ?? "").isEmpty && stored != Self.defaultSystemPrompt
    }

    /// Restore the built-in system prompt by clearing the stored override.
    func resetSystemPrompt() {
        UserDefaults.standard.removeObject(forKey: Self.systemPromptKey)
        objectWillChange.send()
    }

    /// Contextual suggestion chips for the composer, derived from today's bands via `CoachSuggestions`.
    /// Reads only on-device `repo.days` (Strain as the screens resolve it, `Repository.strainDays`); pure,
    /// byte-identical to the Android twin. Returns the stable generic fallback when there is no usable data
    /// for today.
    var suggestions: [String] {
        let days = repo.strainDays
        return CoachSuggestions.suggestions(for: days.last, recent: days)
    }

    /// K7: Follow-up suggestion chips shown after each assistant reply. These are generic
    /// conversational follow-ups (not data-derived) so the user can dig deeper without typing.
    /// Byte-identical to the Android twin's `followUpSuggestions`.
    static let followUpSuggestions: [String] = [
        "Tell me more about that",
        "What should I do next?",
        "How does today compare to this week?",
        "Give me a specific action plan",
    ]

    /// K12: Rough token estimate for the next send, based on the current draft + context size.
    /// Uses the standard ~4 chars/token heuristic. This is an estimate only — actual token counts
    /// vary by tokenizer. Returns nil when the engine isn't configured (no context to estimate).
    func estimatedTokens(forDraft draft: String) -> Int? {
        guard isConfigured else { return nil }
        // Estimate the context size: system prompt + data context (rough — we don't build the
        // full context here to avoid a DB read on every keystroke). Use the last known context
        // size or a reasonable default.
        let systemPromptTokens = systemPrompt.count / 4
        // The data context is typically ~2000-4000 chars depending on the user's data.
        // Use a conservative estimate of 3000 chars (750 tokens) when consent is on.
        let contextTokens = dataConsent ? 750 : 50
        // History tokens: sum of all message texts in the windowed history.
        let historyTokens = windowedMessages().reduce(0) { $0 + $1.text.count / 4 }
        let draftTokens = draft.count / 4
        return systemPromptTokens + contextTokens + historyTokens + draftTokens
    }

    /// Used in place of the metrics context when the user has NOT granted data access.
    private let noConsentNote = """
    NOTE: The user has not granted access to their biometric data. Coach generally and encourage \
    them to enable "Let the coach use my data" for guidance tailored to their real numbers.
    """

    init(repo: Repository, session: URLSession = .shared) {
        self.repo = repo
        self.session = session

        // Restore persisted provider / model (falling back to sane defaults).
        let storedProvider = UserDefaults.standard.string(forKey: Self.providerKey)
            .flatMap(AIProvider.init(rawValue:)) ?? .anthropic
        self.provider = storedProvider

        let storedModel = UserDefaults.standard.string(forKey: Self.modelKey)
        // A persisted custom id is honoured even if it's not in the built-in list.
        if let storedModel, !storedModel.isEmpty {
            self.model = storedModel
        } else {
            self.model = storedProvider.defaultModel
        }

        // Seed the picker with the provider's built-in options; include any persisted custom id.
        var seeded = storedProvider.modelOptions
        if let storedModel, !storedModel.isEmpty, !seeded.contains(storedModel) {
            seeded.insert(storedModel, at: 0)
        }
        self.availableModels = seeded

        self.dataConsent = UserDefaults.standard.bool(forKey: Self.consentKey)
        self.customBaseURL = UserDefaults.standard.string(forKey: AIProvider.customBaseURLKey) ?? ""
        self.customAuthHeader = AIProvider.customAuthHeader
        self.customConnected = UserDefaults.standard.bool(forKey: Self.customConnectedKey)
        self.includeOnDeviceSignals = UserDefaults.standard.bool(forKey: Self.onDeviceSignalsKey)
        self.multimodalChartEnabled = UserDefaults.standard.bool(forKey: Self.multimodalChartKey)
    }

    // MARK: Key management

    /// True when a key is present in the Keychain.
    var hasKey: Bool { AIKeyStore.read() != nil }

    /// True once the coach can actually send: a stored key for the cloud providers, or, for the
    /// Custom (local) provider, a committed base URL (a key is optional there, as local servers
    /// usually need none). Gates the setup card vs. the live chat.
    var isConfigured: Bool { provider == .custom ? customConnected : hasKey }

    /// The key to send with a request: the stored key, or an empty string for the keyless Custom
    /// provider. `nil` means "not configured", the caller surfaces `.noKey`.
    private var resolvedKey: String? {
        if let k = AIKeyStore.read() {
            // Only send the stored key to the provider it was SAVED for, never Bearer one provider's
            // key (e.g. a cloud OpenAI/Anthropic secret) to another provider's endpoint, above all the
            // arbitrary user-typed Custom URL. A legacy key with no recorded owner is assumed to belong
            // to a cloud provider, so it is never auto-sent to Custom.
            let owner = AIKeyStore.ownerProvider
            if owner == provider.rawValue { return k }
            if owner == nil && provider != .custom { return k }
        }
        return provider == .custom ? "" : nil
    }

    /// Commit the Custom (local) provider once the user has entered a server URL. Optionally stores a
    /// key first if they pasted one. Pulls the server's live model list so the picker isn't empty.
    func connectCustom() {
        let url = customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return }
        errorText = nil
        customConnected = true
        // Pull the server's model list; if the user hasn't picked one yet, default to the first.
        Task {
            await refreshModels()
            if model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let first = availableModels.first {
                model = first
            }
        }
    }

    /// Disconnect entirely: forget any stored key and un-commit the Custom provider. The base URL is
    /// kept so reconnecting pre-fills it.
    func disconnect() {
        AIKeyStore.clear()
        customConnected = false
        // Retire the transcript with the connection. Kotlin has done this since the method existed
        // (CoachViewModel.disconnect) and this side never did, so returning to the setup screen on Apple
        // left the whole conversation sitting behind it — including whatever the user had told a coach
        // they were in the middle of disconnecting from.
        messages = []
        conversationDay = nil
        // The error belongs to the connection being retired, so it goes with it. Kotlin has cleared it
        // here since the method existed and this side never did: harmless while only the chat rendered
        // an error, and a visible defect the moment the setup card does too, because the card this
        // returns to would open carrying "That API key was rejected" above an empty key field, reading
        // as a verdict on the key about to be typed.
        errorText = nil
        keyRejected = false
        objectWillChange.send()
    }

    /// Store the user's pasted key securely. Clears any prior error. If the Keychain write fails the
    /// key is NOT saved, so surface that to the UI instead of silently proceeding (#872).
    func setKey(_ key: String) {
        guard AIKeyStore.save(key, owner: provider.rawValue) else {
            errorText = AICoachError.keySaveFailed.errorDescription
            objectWillChange.send()
            return
        }
        errorText = nil
        // A stored key is no longer the rejected one. Deliberately leaves the transcript alone:
        // correcting a mistyped key is not a reason to lose the conversation, which is what routing
        // this through `disconnect` used to cost. Twin of the Kotlin `saveKey`.
        keyRejected = false
        objectWillChange.send() // `hasKey` is computed; nudge SwiftUI to re-read it.
        // #288: do NOT auto-fetch the provider's model list on key-save. For a cloud provider that GET
        // egresses to the provider the MOMENT a key is saved (IP + request timing + key-validity) — before
        // any send, in an app that is zero-network by default. The picker shows the curated models; the LIVE
        // list is pulled only when the user taps Refresh (an explicit action that is its own consent) or
        // sends. Local Custom servers still refresh on Connect.
    }

    /// Forget the stored key.
    func clearKey() {
        AIKeyStore.clear()
        // Same reasoning as `disconnect`: clearing the key returns the user to the setup screen, and
        // Kotlin empties the transcript when it does. Leaving it meant a "clear my key" on Apple removed
        // the credential and kept the conversation.
        messages = []
        conversationDay = nil
        // The error belongs to the connection being retired, so it goes with it. Kotlin has cleared it
        // here since the method existed and this side never did: harmless while only the chat rendered
        // an error, and a visible defect the moment the setup card does too, because the card this
        // returns to would open carrying "That API key was rejected" above an empty key field, reading
        // as a verdict on the key about to be typed.
        errorText = nil
        keyRejected = false
        objectWillChange.send()
    }

    // MARK: Live model list

    /// Set a custom model id (any string). Adds it to the picker if it isn't already listed.
    func setCustomModel(_ id: String) {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !availableModels.contains(trimmed) {
            availableModels.insert(trimmed, at: 0)
        }
        model = trimmed
    }

    /// Test seam (DEBUG only): lets a test stand in for the live `fetchModels` network call so it can
    /// control timing and which provider's ids come back. Production never sets this, so the real path
    /// below is byte-identical in release builds.
    #if DEBUG
    var fetchModelsOverride: ((_ provider: AIProvider, _ key: String) async throws -> [String])?
    #endif

    /// Best-effort: GET the chosen provider's models endpoint with the saved key and merge the
    /// returned ids into `availableModels`. Never crashes; failures land in `errorText` and leave
    /// the existing list intact. Requires a saved key.
    /// When the live catalogue was last pulled for `provider`, keyed per provider so switching does
    /// not hide one provider's stale list behind another's refresh. Kotlin twin:
    /// `NoopPrefs.coachModelsRefreshedAt`.
    static func modelsRefreshedKey(_ provider: AIProvider) -> String {
        "ai.modelsRefreshed.\(provider.rawValue)"
    }

    /// How long a pulled catalogue is trusted. Kotlin twin: `MODEL_REFRESH_INTERVAL_MS`.
    static let modelRefreshInterval: TimeInterval = 7 * 24 * 60 * 60

    /// Whether a catalogue last pulled at `last` is due another pull at `now`.
    ///
    /// Split out and `static` so the rule can be pinned without an engine: it decides how often the app
    /// talks to a provider unasked. A never-pulled catalogue (0) is stale, so the first visit fetches. A
    /// clock moved BACKWARDS gives a negative age and reads as fresh, keeping the cached list rather
    /// than refetching every visit until the clock catches up. Kotlin twin:
    /// `CoachViewModel.isCatalogueStale`.
    static func isCatalogueStale(last: TimeInterval, now: TimeInterval) -> Bool {
        now - last >= modelRefreshInterval
    }

    /// Pull the live catalogue at most once a week, so the picker offers what the provider sells today
    /// without this app shipping a build for every model release.
    ///
    /// Quiet about FAILURE: it passes `silent`, so `refreshModels` leaves the error surface untouched
    /// in both directions rather than this restoring it afterwards. Restoring would have raced — there
    /// is no re-entrancy guard here, so a manual Refresh tapped during the await would have had its
    /// result stomped by a stale snapshot on resume. Not touching the state cannot race with anything.
    ///
    /// Requires a stored key, so it cannot fire during first-run setup where there is nothing to
    /// authenticate with. Custom is excluded: `connectCustom()` already pulls its list, and its server
    /// is the user's own machine rather than a vendor catalogue.
    ///
    /// Only the LIST moves. The selected model is never changed underneath the user. Kotlin twin:
    /// `CoachViewModel.refreshModelsIfStale`.
    func refreshModelsIfStale() async {
        guard provider != .custom, hasKey else { return }
        let last = UserDefaults.standard.double(forKey: Self.modelsRefreshedKey(provider))
        guard Self.isCatalogueStale(last: last, now: Date().timeIntervalSince1970) else { return }
        await refreshModels(silent: true)
    }

    /// `silent` leaves the error surface entirely alone, in both directions: an automatic refresh must
    /// neither wipe a message the user is still reading nor raise one they never asked for. Kotlin twin:
    /// the `silent` parameter on `CoachViewModel.refreshModels`.
    func refreshModels(silent: Bool = false) async {
        guard let key = resolvedKey else {
            if !silent { errorText = AICoachError.noKey.errorDescription }
            return
        }
        if !silent { errorText = nil }

        // Snapshot the provider BEFORE the await. The Picker isn't disabled during a refresh, so the
        // user can switch providers mid-flight (#873). We fetch this provider's ids, then re-check on
        // resume that it's still the live one, and merge against THIS same snapshot, so the guard and
        // the merge always use one consistent provider, never a stale/mixed list for the wrong one.
        let capturedProvider = provider

        do {
            let ids: [String]
            #if DEBUG
            if let override = fetchModelsOverride {
                ids = try await override(capturedProvider, key)
            } else {
                ids = try await capturedProvider.client.fetchModels(key: key, session: session)
            }
            #else
            ids = try await capturedProvider.client.fetchModels(key: key, session: session)
            #endif

            // The user switched providers while we were awaiting, so these ids belong to the old one.
            // Drop them rather than write a list for a provider that's no longer selected.
            guard provider == capturedProvider else { return }

            guard !ids.isEmpty else {
                if !silent { errorText = AICoachError.decode.errorDescription }
                return
            }

            // Merge: keep the captured provider's built-in options on top, append any newly-discovered
            // ids (sorted), and preserve a current custom selection if it isn't otherwise present.
            let builtin = capturedProvider.modelOptions
            let discovered = Set(ids).subtracting(builtin).sorted()
            var merged = builtin + discovered
            if !merged.contains(model) { merged.insert(model, at: 0) }
            availableModels = merged
            // Stamp only on a SUCCESSFUL pull, so a provider that is down does not buy itself a week
            // of silence from `refreshModelsIfStale()`.
            UserDefaults.standard.set(Date().timeIntervalSince1970,
                                      forKey: Self.modelsRefreshedKey(capturedProvider))
        } catch let e as AICoachError {
            // A switch mid-flight makes any error moot for the old provider, so don't surface it.
            guard provider == capturedProvider, !silent else { return }
            // Typed first, because this used to report EVERY failure as a network problem, including a
            // key the provider had just turned away. Refresh is one of the two places a wrong key shows
            // itself, and it was the one that blamed the wrong thing: the wearer read "Network problem"
            // and went looking at their connection. It now says what happened and, for a rejection,
            // opens the field to fix it.
            errorText = e.errorDescription
            if case .badKey = e { keyRejected = true } else { keyRejected = false }
            return
        } catch {
            guard provider == capturedProvider, !silent else { return }
            errorText = AICoachError.network(error.localizedDescription).errorDescription
            keyRejected = false
            return
        }
    }

    // MARK: Sending

    /// Hard rolling cap on the STORED transcript. The network payload is separately windowed by
    /// `windowedMessages()` (`maxHistoryMessages`); this bounds the in-memory `messages` array — and the
    /// SwiftUI transcript rendered from it — so a long-lived session can't grow it without bound. `coach`
    /// is a single app-lifetime instance on `AppModel`, so before this an active chat grew `messages`
    /// until the process was killed: the "gets laggy the longer the app runs, reopening fixes it, feels
    /// like RAM" report. Cap >> the wire window, so it never changes what's sent. (parity with Android)
    private static let maxStoredMessages = 40
    private func appendMessage(_ message: ChatMessage) {
        messages.append(message)
        if messages.count > Self.maxStoredMessages {
            messages.removeFirst(messages.count - Self.maxStoredMessages)
        }
    }

    // MARK: - K2: persisted conversation history

    /// Guards `loadPersistedMessagesIfNeeded()` so it only ever runs once per app launch, even if the
    /// Coach screen's `.task` re-fires (e.g. a tab re-select).
    private var didLoadPersistedMessages = false

    /// Load the conversation persisted by a PRIOR launch (PRD-K2), so relaunching doesn't lose it.
    /// Called from the Coach screen's `.task` (mirroring `startBriefIfNeeded`) rather than `init`,
    /// which is synchronous and runs for every screen the app builds, not just Coach. Best-effort: a
    /// store failure just leaves the transcript empty, matching pre-K2 behaviour — never crashes.
    func loadPersistedMessagesIfNeeded() async {
        guard !didLoadPersistedMessages else { return }
        didLoadPersistedMessages = true
        guard messages.isEmpty, let store = await repo.storeHandle() else { return }
        guard let rows = try? await store.coachMessages(), !rows.isEmpty else { return }
        // Recover the day this transcript was last written on FROM THE ROWS. `conversationDay` lives in
        // memory, so a process restart brought it back nil, and `isStaleConversation(nil, ...)` is false
        // by design (nothing sent yet is never stale), which meant a restored conversation from any
        // previous day was never retired, by `send` or by anything else (#2087).
        let newest = rows.map(\.createdAt).max() ?? 0
        let lastDay = Self.localEpochDay(Date(timeIntervalSince1970: TimeInterval(newest)))
        // Retire by NOT restoring. The next append replaces the stored rows wholesale, so nothing is
        // deleted here and a transcript is never destroyed by merely opening the screen.
        guard !Self.isStaleConversation(lastEpochDay: lastDay, todayEpochDay: Self.localEpochDay()) else {
            return
        }
        messages = rows
            .sorted { $0.orderIndex < $1.orderIndex }
            .map { ChatMessage(id: UUID(uuidString: $0.id) ?? UUID(),
                                role: ChatMessage.Role(rawValue: $0.role) ?? .user,
                                text: $0.text) }
        conversationDay = lastDay
    }

    /// Replace the ENTIRE persisted conversation with the current in-memory `messages`. Called once
    /// per completed send/brief (not per streamed chunk) so a streamed reply's several in-place text
    /// mutations don't hammer the store. Fire-and-forget; a store failure never blocks the UI — the
    /// in-memory transcript (what the user sees) is unaffected either way.
    private func persistMessages() {
        // WHOOP-style memory: keep anything the Coach flagged with a "Memory:" line, and any upgrade it noted.
        if let last = messages.last, last.role == .assistant {
            let parsed = Self.parseReply(last.text)
            for memory in parsed.memories {
                CoachMemoryStore.shared.add(memory)
            }
            for note in parsed.improvements {
                CoachImprovementStore.shared.add(note)
            }
        }
        let snapshot = messages
        let providerId = provider.rawValue
        Task {
            guard let store = await repo.storeHandle() else { return }
            let rows = snapshot.enumerated().map { index, m in
                CoachMessageRow(id: m.id.uuidString, role: m.role.rawValue, text: m.text,
                                 provider: providerId, createdAt: Int(Date().timeIntervalSince1970),
                                 orderIndex: index)
            }
            try? await store.replaceCoachMessages(rows)
        }
    }

    /// The Coach toolbar's "Clear conversation" action: wipes both the in-memory transcript and the
    /// persisted table. Fire-and-forget on the store side; the in-memory clear is immediate.
    func clearConversation() {
        messages = []
        conversationDay = nil
        droppedSummary = nil      // K13: reset the summary cache on clear
        droppedSummaryKey = []
        Task { try? await repo.storeHandle()?.clearCoachMessages() }
    }

    /// K5: surface a brief generated by the SCHEDULED morning-brief notification as the first Coach
    /// message, with no network call — called once when the app opens via a tap on that notification.
    /// No-op if a conversation already exists, so it never duplicates into an active chat.
    func surfaceScheduledBrief(_ text: String) {
        guard messages.isEmpty else { return }
        appendMessage(ChatMessage(role: .assistant, text: "Today's brief\n\n" + text))
        conversationDay = Self.localEpochDay()
        persistMessages()
    }

    /// Retire yesterday's in-memory chat when Coach is opened, before checking for today's
    /// scheduled brief. A process kept alive overnight does not reload persisted messages, so the
    /// one-time load check cannot clear that chat. Keep the stored rows until a new turn or brief
    /// replaces them, as the existing restored-chat path does.
    func retireStaleConversationIfNeeded() {
        guard Self.isStaleConversation(lastEpochDay: conversationDay,
                                       todayEpochDay: Self.localEpochDay()) else { return }
        messages = []
        conversationDay = nil
        droppedSummary = nil
        droppedSummaryKey = []
    }

    /// K5: append an explicitly-generated brief (the Coach settings "Generate now" button) as a new
    /// assistant message, unconditionally — unlike `surfaceScheduledBrief`, this always appends so a
    /// mid-conversation tap still shows the fresh brief.
    func appendGeneratedBrief(_ text: String) {
        retireStaleConversationIfNeeded()
        appendMessage(ChatMessage(role: .assistant, text: "Today's brief\n\n" + text))
        conversationDay = Self.localEpochDay()
        persistMessages()
    }

    /// K11: An optional chart image (base64-encoded PNG) to send with the next user message.
    /// Set by the composer's "Attach chart" toggle when multimodal is enabled and the provider
    /// is Gemini. Consumed (cleared) on the next send. nil when no image is attached.
    @Published var pendingChartImage: String?

    /// Send a question: append it, build the metrics context, call the chosen provider with the
    /// system prompt + context + running history, parse the reply, append it. Never throws/crashes;
    /// failures land in `errorText`.
    func send(_ userText: String) async {
        let trimmed = userText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { errorText = AICoachError.emptyQuestion.errorDescription; return }
        // The master switch, checked at the EGRESS rather than only on the routes in. Every way into Coach
        // is gated, but "gated everywhere I thought of" is what #2254 got wrong once: a revoked consent
        // survived in memory because the conversation never re-read it. A wearer can be STANDING on this
        // screen when the switch goes off, and that path passes no tab. Refusing here makes "the AI is off"
        // true however the screen was reached.
        guard CoachBriefScheduler.coachMasterEnabled else { return }
        guard let key = resolvedKey else { errorText = AICoachError.noKey.errorDescription; return }

        // A transcript from an earlier local day is retired before the new turn is appended (#1542,
        // Kotlin twin merged first). `messages` outlives a night — the engine is held for the app's
        // lifetime — so without this the coach answers TODAY's question inside YESTERDAY's
        // conversation. The DATA was never stale: buildFullContext() re-reads on every send. It is the
        // assistant's own earlier turns stating yesterday's figures, and the model staying consistent
        // with them, which reads as "the coach only talks about my imported data" after a night of
        // fresh strap data.
        //
        // Placed AFTER the guards on purpose: a send that never happens must not wipe a transcript.
        retireStaleConversationIfNeeded()
        conversationDay = Self.localEpochDay()

        errorText = nil
        appendMessage(ChatMessage(role: .user, text: trimmed))
        sending = true
        // K2: persist once the turn is fully settled (success, mid-stream error, or empty-stream
        // removal) — not per streamed chunk, so a long reply doesn't hammer the store.
        defer { sending = false; persistMessages() }

        // Build the data context once and prepend it to the FIRST user turn we send. We send the
        // full running history so follow-ups stay coherent; the context only needs to ride the
        // earliest user message.
        // Include the user's data ONLY with explicit consent; otherwise send a note instead of numbers.
        var context = dataConsent ? await buildFullContext() : noConsentNote
        // Yoop: a question can ask for the activity log to be fixed, so it carries the log and how to propose.
        if dataConsent, PuffinExperiment.whoopScoresEnabled {
            context += "\n\n" + (await repo.coachActivityBlock())
            // And it is the app's improvement agent: what it may note and what the figures show.
            context += "\n\n" + CoachImprovement.contextBlock(signals: await improvementSignals(),
                                                               noted: CoachImprovementStore.shared.items)
            context += "\n\n" + CoachDiagnostics.summaryBlock(await diagnosticsSummary())
        }
        // K13: if the conversation overflows the sliding window, summarize the dropped middle so
        // the model retains context continuity. Best-effort; failure degrades to the old gap.
        await summarizeDroppedMiddleIfNeeded(key: key)
        var wire = wireMessages(context: context)

        // K11: If a chart image is pending and the provider is Gemini, attach it to the last
        // user turn as inline_data. Non-Gemini providers can't accept images, so the image is
        // silently dropped (the text question still goes through). Cleared after consumption.
        let imageBase64 = pendingChartImage
        pendingChartImage = nil

        // K1: Stream the reply. Append a placeholder assistant message, then mutate its text as
        // chunks arrive by replacing the last element in `messages`. The transcript re-renders on
        // each update (SwiftUI binds to `messages`). On error mid-stream, keep the partial text and
        // append a "(stream interrupted)" marker — never a crash.
        let placeholder = ChatMessage(role: .assistant, text: "")
        appendMessage(placeholder)
        var accumulated = ""

        do {
            try await streamProvider(key: key, messages: wire, inlineImage: imageBase64) { delta in
                accumulated += delta
                // Replace the last message's text with the accumulated stream so far.
                if let lastIdx = self.messages.indices.last,
                   self.messages[lastIdx].role == .assistant {
                    self.messages[lastIdx] = ChatMessage(
                        id: placeholder.id, role: .assistant, text: accumulated
                    )
                }
            }
            // Yoop: asked for the strap log, answer again with it. Once only.
            if dataConsent, PuffinExperiment.whoopScoresEnabled, Self.logsAllowed,
               Self.asksForLogs(accumulated) {
                accumulated = ""
                if let lastIdx = messages.indices.last, messages[lastIdx].role == .assistant {
                    messages[lastIdx] = ChatMessage(id: placeholder.id, role: .assistant, text: "")
                }
                readLogReplies.insert(placeholder.id)
                // Read and cleaned off the main actor: the log is up to 2 MB.
                let excerpt = await Task.detached(priority: .userInitiated) {
                    LiveState.redactPii(CoachDiagnostics.excerpt(LiveState.scheduledExportText()))
                }.value
                wire = wireMessages(context: context + "\n\n" + CoachDiagnostics.logBlock(excerpt))
                if wire.last?.role == .assistant { wire.removeLast() }
                try await streamProvider(key: key, messages: wire) { delta in
                    accumulated += delta
                    if let lastIdx = self.messages.indices.last, self.messages[lastIdx].role == .assistant {
                        self.messages[lastIdx] = ChatMessage(id: placeholder.id, role: .assistant, text: accumulated)
                    }
                }
            }
            // Finalize: trim whitespace. If the stream produced nothing, show "(no reply)".
            let clean = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
            if let lastIdx = messages.indices.last, messages[lastIdx].role == .assistant {
                messages[lastIdx] = ChatMessage(
                    id: placeholder.id, role: .assistant,
                    text: clean.isEmpty ? "(no reply)" : clean
                )
            }
        } catch let e as AICoachError {
            // Mid-stream error: keep the partial text + an interrupted marker (PRD K1 acceptance).
            let partial = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
            if !partial.isEmpty, let lastIdx = messages.indices.last, messages[lastIdx].role == .assistant {
                messages[lastIdx] = ChatMessage(
                    id: placeholder.id, role: .assistant,
                    text: partial + "\n\n*(stream interrupted)*"
                )
            } else if let lastIdx = messages.indices.last, messages[lastIdx].role == .assistant {
                // No text received at all — remove the empty placeholder.
                messages.remove(at: lastIdx)
            }
            errorText = e.errorDescription
            // Typed, never text-matched: the message is localized and the case is not.
            if case .badKey = e { keyRejected = true } else { keyRejected = false }
        } catch {
            let partial = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
            if !partial.isEmpty, let lastIdx = messages.indices.last, messages[lastIdx].role == .assistant {
                messages[lastIdx] = ChatMessage(
                    id: placeholder.id, role: .assistant,
                    text: partial + "\n\n*(stream interrupted)*"
                )
            } else if let lastIdx = messages.indices.last, messages[lastIdx].role == .assistant {
                messages.remove(at: lastIdx)
            }
            errorText = AICoachError.network(error.localizedDescription).errorDescription
            keyRejected = false
        }
    }

    /// Proactively generate "Today's brief" the first time the Coach opens, readiness + a training
    /// prescription + one recovery tip, without the user typing. Requires a key + data consent.
    /// K1: streams the brief the same way `send` does.
    func startBriefIfNeeded() async {
        guard isConfigured, dataConsent, messages.isEmpty, !sending else { return }
        guard let key = resolvedKey else { return }
        errorText = nil
        sending = true
        defer { sending = false; persistMessages() }

        let context = await buildFullContext()
        let wire: [(role: ChatMessage.Role, content: String)] =
            [(.user, context + "\n\n---\n\n" + Self.briefInstruction)]

        let prefix = "Today's brief\n\n"
        let placeholder = ChatMessage(role: .assistant, text: prefix)
        appendMessage(placeholder)
        var accumulated = ""

        do {
            try await streamProvider(key: key, messages: wire) { delta in
                accumulated += delta
                if let lastIdx = self.messages.indices.last,
                   self.messages[lastIdx].role == .assistant {
                    self.messages[lastIdx] = ChatMessage(
                        id: placeholder.id, role: .assistant, text: prefix + accumulated
                    )
                }
            }
            let clean = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty {
                if let lastIdx = messages.indices.last, messages[lastIdx].role == .assistant {
                    messages.remove(at: lastIdx)
                }
            } else if let lastIdx = messages.indices.last, messages[lastIdx].role == .assistant {
                messages[lastIdx] = ChatMessage(id: placeholder.id, role: .assistant, text: prefix + clean)
            }
        } catch let e as AICoachError {
            let partial = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
            if partial.isEmpty {
                if let lastIdx = messages.indices.last, messages[lastIdx].role == .assistant {
                    messages.remove(at: lastIdx)
                }
            } else if let lastIdx = messages.indices.last, messages[lastIdx].role == .assistant {
                messages[lastIdx] = ChatMessage(
                    id: placeholder.id, role: .assistant,
                    text: prefix + partial + "\n\n*(stream interrupted)*"
                )
            }
            errorText = e.errorDescription
            // Typed, never text-matched: the message is localized and the case is not.
            if case .badKey = e { keyRejected = true } else { keyRejected = false }
        } catch {
            let partial = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
            if partial.isEmpty {
                if let lastIdx = messages.indices.last, messages[lastIdx].role == .assistant {
                    messages.remove(at: lastIdx)
                }
            } else if let lastIdx = messages.indices.last, messages[lastIdx].role == .assistant {
                messages[lastIdx] = ChatMessage(
                    id: placeholder.id, role: .assistant,
                    text: prefix + partial + "\n\n*(stream interrupted)*"
                )
            }
            errorText = AICoachError.network(error.localizedDescription).errorDescription
            keyRejected = false
        }
    }

    /// K5: The brief instruction shared by the interactive `startBriefIfNeeded()` (streamed into the
    /// chat) and the headless `generateBrief()` below (used by the scheduled morning-brief notification).
    /// Kept in one place so the two paths never drift.
    /// The same Outlook the Home row opens (`dailyOutlookInstruction`), so the morning note and the Coach's first
    /// message say the same kind of thing.
    private static let briefInstruction = dailyOutlookInstruction

    /// Whether today's row holds a scored night (a Recovery or sleep), the point at which an Outlook has
    /// something to say. Pure.
    nonisolated static func briefHasData(days: [DailyMetric], todayKey: String) -> Bool {
        guard let today = days.last(where: { $0.day == todayKey }) else { return false }
        return today.recovery != nil || (today.totalSleepMin ?? 0) > 0
    }

    /// K5: Generate today's coaching brief WITHOUT touching the visible chat transcript. Used by the
    /// scheduled morning-brief notification (`CoachBriefScheduler`), which can run with no Coach screen
    /// open and must never append to (or duplicate into) `messages`. Non-streaming (a background/BGTask
    /// context has no UI to stream into). Returns nil when not configured/consented, on any network
    /// failure, or when the reply is empty — the caller treats nil as "brief unavailable"; never throws.
    func generateBrief() async -> String? {
        // Same master-switch gate as `send`, because this entry has NO UI at all: it is what the scheduler
        // calls, and a caller that skipped the scheduler's own gate would otherwise reach a provider with
        // the AI switched off.
        guard CoachBriefScheduler.coachMasterEnabled else { return nil }
        guard isConfigured, dataConsent, let key = resolvedKey else { return nil }
        // Nothing synced for today yet: there is no readiness to write about (the notes of 29 Oct to 1 Nov said
        // "nothing has synced" and nothing else), so nothing is generated and the next wake tries again.
        guard Self.briefHasData(days: repo.days, todayKey: coachTodayKey) else { return nil }
        let context = await buildFullContext()
        let wire: [(role: ChatMessage.Role, content: String)] =
            [(.user, context + "\n\n---\n\n" + Self.briefInstruction)]
        guard let reply = try? await callProvider(key: key, messages: wire) else { return nil }
        let clean = Self.splitReplies(reply).body.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? nil : clean
    }

    /// The steps and energy normals the Home rows state, read the way Home reads them (the phone's steps
    /// for days before the strap counted, its floors, today left out). When Home has not published today's
    /// normals by now, they are read here at the current time.
    func dayNormals() async -> DayNormals {
        let todayKey = coachTodayKey
        let yoop = PuffinExperiment.whoopScoresEnabled
        let apple = Dictionary((await repo.appleDailyRows()).compactMap { row in row.steps.map { (row.day, Double($0)) } },
                               uniquingKeysWith: { a, b in max(a, b) })
        let stepsFull = WhoopDayFigures.stepsNormal(days: repo.days, excluding: todayKey, appleStepsByDay: apple)
        let energyFull = WhoopDayFigures.energyNormal(days: repo.days, excluding: todayKey, yoop: yoop)
        var byNow: WhoopDayCurveBook.Normals?
        let published = Self.homeToday?.day == todayKey
        if !published, repo.days.contains(where: { $0.day == todayKey }) {
            byNow = await WhoopDayCurveBook.shared.normals(repo: repo, profile: ProfileStore(), todayKey: todayKey,
                                                           asOf: Int(Date().timeIntervalSince1970))
        }
        return DayNormals(stepsFull: stepsFull, energyFull: energyFull,
                          steps: WhoopDayFigures.compared(fullDay: stepsFull, byNow: byNow?.steps),
                          energy: WhoopDayFigures.compared(fullDay: energyFull, byNow: byNow?.kcal))
    }

    /// Full data context = the metrics summary + recent workouts (+ an OPT-IN on-device-signals summary
    /// when the second consent is on). Used when the user has granted data access.
    func buildFullContext() async -> String {
        // Read here because the series is async; `buildContext()` stays synchronous.
        let sleepPerformance = await repo.exploreSeries(key: "sleep_performance", source: "my-whoop")
        var ctx = buildContext(sleepPerformance: sleepPerformance, dayNormals: await dayNormals())
        if let patterns = CoachPatterns.block(days: repo.strainDays) { ctx += "\n\n" + patterns }
        if let memory = CoachMemoryStore.shared.contextBlock() {
            ctx = memory + "\n\n" + ctx
        }
        // Only once the line has something to say: an empty day used to reach the coach as "0 hr 0 min".
        if let stress = await StressDayCurve.today(
            repo: repo, personalBaseline: PuffinExperiment.stressPersonalBaselineEnabled)?.result,
           let line = Self.stressContextLine(stress) {
            ctx += "\n\n" + line
        }
        ctx += "\n\n" + (await recentWorkoutsBlock())
        let routineRows = await repo.workoutRows(days: 90).map { (startTs: $0.startTs, sport: $0.sport) }
        if let routine = Self.weekdayRoutineLine(rows: routineRows, now: Date()) { ctx += "\n\n" + routine }
        if let today = await todayTrainingLine() { ctx += "\n\n" + today }
        // Derived stress: a single Baevsky Stress Index summary line over today's R-R, computed the same
        // way StressView does. Gated here under `dataConsent` (the caller only reaches buildFullContext()
        // with consent on), so it rides the SAME consent + text-only channel as the HRV/RHR summary, a
        // derived number, never raw R-R egress. Omitted when there aren't enough clean beats yet, and in
        // WHOOP stress mode, where no screen shows it.
        if !PuffinExperiment.whoopStressEnabled, let line = await stressIndexLine() { ctx += "\n\n" + line }
        if includeOnDeviceSignals {
            let block = await onDeviceSignalsBlock()
            if !block.isEmpty { ctx += "\n\n" + block }
        }
        return ctx
    }

    /// One derived stress line for the coach context: the Baevsky Stress Index over TODAY's R-R, read
    /// via the same device-aware repository R-R union as `StressView`,
    /// then summarised to a single number with `StressIndex.stressIndex(rr:)`. Returns nil when the
    /// store is unavailable or there are too few clean beats (the histogram needs >= 20), so the line is
    /// simply absent, never a fabricated value. Summary-only: the raw R-R never leaves the device.
    func stressIndexLine() async -> String? {
        let cal = Calendar.current
        let from = Int(cal.startOfDay(for: Date()).timeIntervalSince1970)
        let to = Int(Date().timeIntervalSince1970)
        let rr = await repo.rrIntervals(from: from, to: to, limit: 200_000)
        guard let si = StressIndex.stressIndex(rr: rr) else { return nil }
        return Self.stressIndexSummary(si: si)
    }

    /// Pure formatter for the derived stress line, kept separate so it is unit-testable without a store.
    /// One summary number, labelled, with a plain-English note that it's an autonomic-balance proxy.
    static func stressIndexSummary(si: Double) -> String {
        "Stress (SI): \(Int(si.rounded())) (Baevsky Stress Index over today's R-R; higher means more sympathetic / under load; an autonomic-balance proxy, not a clinical figure)."
    }

    /// Today's stress for the coach, read the way the Stress screen reads it: the current level is the
    /// line's latest reading (what Home's Stress Monitor shows) and the time in each band is the TOTAL
    /// DAY card's (`WhoopStressHero.minutesByBand`). Nil under two scored readings, where the screen draws
    /// no line either, so a day with nothing scored never reaches the coach as "0 hr 0 min".
    nonisolated static func stressContextLine(_ result: DaytimeStress.Result,
                                              timeZone: TimeZone = .current) -> String? {
        let points = WhoopStressHero.scoredSamples(result)
        guard points.count >= 2, let latest = points.last else { return nil }
        let bands = WhoopStressHero.minutesByBand(points)
        func hrMin(_ minutes: Double) -> String { "\(Int(minutes) / 60) hr \(Int(minutes) % 60) min" }
        let word = latest.level < 1 ? "low" : (latest.level < 2 ? "medium" : "high")
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = timeZone
        clock.dateFormat = "HH:mm"
        let level = String(format: "%.1f", latest.level)
        var parts = [
            "Today's stress so far (0-3 scale: low under 1, medium 1-2, high 2 and up), as the Stress screen shows it:",
            "current level \(level) (\(word)) at \(clock.string(from: latest.time));",
            "time in low \(hrMin(bands[0])), medium \(hrMin(bands[1])), high \(hrMin(bands[2])).",
        ]
        // Yoop's stress scores a workout like the rest of the day, as WHOOP's Total Day does, so a hard
        // session shows as time in the high band.
        if PuffinExperiment.whoopStressEnabled {
            parts.append("Workouts are scored like the rest of the day, so a hard session counts as time in the high band.")
        }
        parts.append("Say durations in hours and minutes, never as a count of minutes.")
        return parts.joined(separator: " ")
    }

    /// A SUMMARY-ONLY block of the new on-device signals, the user's strongest n-of-1 correlations
    /// (lag-aware EffectRanker) and a one-line roll-up of their Lab Book markers. Plain sentences, never
    /// raw readings: this rides the same text channel as the metrics summary, so the no-raw-egress posture
    /// holds. Gated by the caller on the second opt-in; returns "" when there's nothing worth adding.
    func onDeviceSignalsBlock() async -> String {
        var lines: [String] = []

        // 1. Strongest behaviour→outcome associations (EffectRanker over the journal × Charge).
        let entries = await repo.journalEntries()
        // Yes days and NO days, kept apart. A day with no journal row for the question lands in
        // neither, so an unanswered day is never counted as a No (BehaviorInsights.effect).
        var byBehaviour: [String: Set<String>] = [:]
        var controls: [String: Set<String>] = [:]
        for e in entries {
            if e.answeredYes { byBehaviour[e.question, default: []].insert(e.day) }
            else { controls[e.question, default: []].insert(e.day) }
        }
        if !byBehaviour.isEmpty {
            let outcomeByDay = Dictionary(
                repo.days.compactMap { d in d.recovery.map { (d.day, $0) } },
                uniquingKeysWith: { _, last in last })
            let ranked = EffectRanker.rank(behaviors: byBehaviour, controls: controls,
                                           outcomeByDay: outcomeByDay, outcome: "Charge")
                .filter { $0.effect.significant }
                .prefix(3)
            if !ranked.isEmpty {
                lines.append("STRONGEST PERSONAL PATTERNS (the user's own data — association, not cause):")
                for r in ranked { lines.append("  • " + r.sentence()) }
            }
        }

        // 2. Lab Book markers roll-up (count + latest of a few, never the full history).
        if let store = await repo.storeHandle() {
            var markerSummaries: [String] = []
            for category in LabMarkerCategory.allCases {
                let rows = (try? await store.labMarkers(deviceId: repo.deviceId, category: category.rawValue)) ?? []
                let byKey = Dictionary(grouping: rows, by: { $0.markerKey })
                for (key, kRows) in byKey {
                    guard let latest = kRows.sorted(by: { $0.takenAt < $1.takenAt }).last else { continue }
                    let name = MarkerCatalog.definition(for: key)?.displayName ?? key
                    let value = latest.value.map { "\(LabBookFormat.value($0, key: key)) \(latest.unit)" } ?? latest.valueText ?? "—"
                    markerSummaries.append("\(name) \(value)")
                }
            }
            if !markerSummaries.isEmpty {
                lines.append("")
                lines.append("LAB BOOK (the user's own logged health numbers — not medical advice; do not interpret as clinical findings):")
                lines.append("  " + markerSummaries.prefix(8).joined(separator: ", "))
            }
        }

        // 3. WHOOP Age, Pace of Aging and the two biggest levers: the figures the Health tab states, from the
        // one resolver both read, so the Coach cannot quote a different number than the screen.
        let age = await WhoopAgeLoader.load(repo: repo).coachLines
        if !age.isEmpty {
            if !lines.isEmpty { lines.append("") }
            lines.append("WHOOP AGE (the Health tab's figures; quote them as they are):")
            lines.append(contentsOf: age.map { "  " + $0 })
        }

        return lines.joined(separator: "\n")
    }

    /// Dispatch to the user's chosen provider client.
    private func callProvider(key: String,
                              messages: [(role: ChatMessage.Role, content: String)]) async throws -> String {
        try await provider.client.send(
            key: key,
            model: model,
            systemPrompt: systemPrompt,
            messages: messages,
            session: session
        )
    }

    /// K1: Dispatch to the user's chosen provider client's streaming method. The default
    /// `AIProviderClient.stream` falls back to `send` + a single delta, so providers without
    /// streaming still work. K11: when an inline image is present, dispatches to
    /// `streamWithImage` instead (Gemini overrides it; others ignore the image).
    private func streamProvider(key: String,
                                messages: [(role: ChatMessage.Role, content: String)],
                                inlineImage: String? = nil,
                                onDelta: (String) -> Void) async throws {
        try await provider.client.streamWithImage(
            key: key,
            model: model,
            systemPrompt: systemPrompt,
            messages: messages,
            inlineImage: inlineImage,
            session: session,
            onDelta: onDelta
        )
    }

    /// Sliding window over the chat: the FIRST user turn (it carries the metrics context) plus the most
    /// recent `maxHistoryMessages`, dropping the middle. Sending the whole growing history crowds out the
    /// reply on small-context local servers (Ollama defaults to a 2048-token window, the Custom
    /// provider's main use case) and balloons token cost/latency on cloud providers. (parity with Android)
    /// True when a transcript last written on `lastEpochDay` should be retired before a question asked
    /// on `todayEpochDay` — i.e. the conversation crossed into a new local day.
    ///
    /// STRICTLY forward (`>`, never `!=`): a clock that moves BACKWARDS — the user flying west, a
    /// timezone change, an NTP correction — must not wipe a conversation they are in the middle of.
    /// Only real elapsed days retire a transcript. A nil `lastEpochDay` (nothing sent yet) is never
    /// stale. Kotlin twin: `CoachViewModel.isStaleConversation`.
    ///
    /// `nonisolated` because it is a pure function of its arguments. AICoachEngine is @MainActor, so
    /// without this the rule inherits that isolation and cannot be called from a synchronous test —
    /// which is exactly how the first attempt at this twin failed to compile. Isolating a function
    /// that touches no state buys nothing and costs its testability.
    nonisolated static func isStaleConversation(lastEpochDay: Int?, todayEpochDay: Int) -> Bool {
        guard let lastEpochDay else { return false }
        return todayEpochDay > lastEpochDay
    }

    /// Days since the epoch in the LOCAL calendar. Kotlin computes the same value with
    /// `LocalDate.now().toEpochDay()`.
    ///
    /// Counted with calendar day arithmetic from `startOfDay`, not by dividing an interval by 86,400:
    /// a day is not always 86,400 seconds (DST), and the rule only needs a value that increments
    /// exactly once per local midnight and orders correctly. Injectable so the tests never depend on
    /// the machine's clock or zone.
    nonisolated static func localEpochDay(_ date: Date = Date(), calendar: Calendar = .current) -> Int {
        let start = calendar.startOfDay(for: date)
        let epoch = Date(timeIntervalSince1970: 0)
        return calendar.dateComponents([.day], from: epoch, to: start).day ?? 0
    }

    ///
    /// K13: when the middle is dropped, a one-line summary of the dropped turns is prepended to the
    /// first user turn so the model retains context continuity (instead of seeing a gap). The summary
    /// is generated via the same provider, with a short prompt; on failure it degrades to the old
    /// behaviour (no summary, just the windowed set).
    private static let maxHistoryMessages = 10
    /// K13: the cached summary of the dropped middle, regenerated when the dropped set changes.
    private var droppedSummary: String?
    private var droppedSummaryKey: [String] = []

    private func windowedMessages() -> [ChatMessage] {
        guard messages.count > Self.maxHistoryMessages + 1,
              let firstUser = messages.firstIndex(where: { $0.role == .user }) else { return messages }
        let recentStart = messages.count - Self.maxHistoryMessages
        // If the first user turn already falls inside the recent window, that window covers it.
        if firstUser >= recentStart { return Array(messages.suffix(Self.maxHistoryMessages)) }
        // K13: inject the summary of the dropped middle by prepending it to the first user turn,
        // so the model sees continuity instead of a gap. We don't use a separate system message
        // because the Role enum only has .user/.assistant (providers map those to API roles).
        var windowed = [messages[firstUser]]
        if let summary = droppedSummary {
            let first = windowed[0]
            windowed[0] = ChatMessage(id: first.id, role: first.role, text: "\(summary)\n\n---\n\n\(first.text)")
        }
        windowed.append(contentsOf: messages[recentStart...])
        return windowed
    }

    /// K13: When the conversation overflows the sliding window, summarize the dropped middle turns
    /// into a single system message. Called before each send when the window would drop messages.
    /// Best-effort: on any failure, leaves `droppedSummary` nil (the old gap behaviour).
    private func summarizeDroppedMiddleIfNeeded(key: String) async {
        guard messages.count > Self.maxHistoryMessages + 1,
              let firstUser = messages.firstIndex(where: { $0.role == .user }) else { return }
        let recentStart = messages.count - Self.maxHistoryMessages
        guard firstUser < recentStart else { return }

        // The dropped middle is messages[firstUser+1 ..< recentStart]. Cache on its identity so we
        // don't re-summarize the same set on every send.
        let dropped = Array(messages[(firstUser + 1)..<recentStart])
        let keySignature = dropped.map { "\($0.role.rawValue):\($0.text)" }
        guard droppedSummaryKey != keySignature else { return }
        droppedSummaryKey = keySignature

        // Build a compact transcript of the dropped turns for the summarizer.
        let transcript = dropped.map { m in
            "\(m.role == .user ? "User" : "Coach"): \(m.text)"
        }.joined(separator: "\n")

        let summaryPrompt = """
        Summarize the following conversation in 2-3 sentences, preserving the key advice and \
        any specific numbers or recommendations. This summary will be shown to you as context \
        for the ongoing conversation.\n\n\(transcript)
        """
        let wire: [(role: ChatMessage.Role, content: String)] = [
            (.user, "You are a concise summarizer. Summarize the conversation in 2-3 sentences.\n\n\(summaryPrompt)"),
        ]
        if let summary = try? await callProvider(key: key, messages: wire) {
            droppedSummary = "Summary of earlier conversation: \(summary.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
    }

    /// The chat as `(role, content)` pairs, with the metrics context prepended to the first user turn.
    private func wireMessages(context: String) -> [(role: ChatMessage.Role, content: String)] {
        var out: [(role: ChatMessage.Role, content: String)] = []
        var contextInjected = false
        let windowed = windowedMessages()
        // WHOOP-style openers mean the coach can speak first. Providers expect the first turn to be the
        // user's, so a transcript that starts with the coach gets the data context as its opening turn.
        if windowed.first?.role == .assistant {
            out.append((.user, context + "\n\n---\n\n(The user opened the Coach.)"))
            contextInjected = true
        }
        for m in windowed {
            if m.role == .user && !contextInjected {
                contextInjected = true
                out.append((.user, context + "\n\n---\n\nQuestion: " + m.text))
            } else {
                out.append((m.role, m.text))
            }
        }
        return out
    }

    // MARK: - WHOOP-style screen-aware opener

    /// The screen the wearer is looking at, so the Coach can open with a message about it.
    enum CoachScreen: String {
        case home, sleep, recovery, strain, health, trends, other
        /// The pages behind My Dashboard's rows.
        case steps, calories, vo2max, bloodOxygen

        var describedForCoach: String {
            switch self {
            case .home: return "Home screen (today's Sleep, Recovery and Strain at a glance)"
            case .sleep: return "Sleep screen (last night's Sleep performance, hours vs needed, consistency, efficiency and stages)"
            case .recovery: return "Recovery screen (today's Recovery and its drivers: HRV, resting heart rate, respiratory rate and sleep)"
            case .strain: return "Strain screen (today's Strain so far, heart-rate zones, workouts and steps)"
            case .health: return "Health screen (vitals against their normal ranges, and stress)"
            case .trends: return "Trends screen (the last 30 days of Recovery, Strain, Sleep and HRV)"
            case .steps: return "Steps screen (today's steps by hour against your 30-day normal, the last 7 days and your best day)"
            case .calories: return "Calories screen (today's active, resting and total energy, split by hour and by activity)"
            case .vo2max: return "VO₂ max screen (your estimated VO₂ max and its trend over the last 90 days)"
            case .bloodOxygen: return "Blood oxygen screen (last night's blood oxygen against your 30-day range)"
            case .other: return "app"
            }
        }
    }

    /// A one-shot opener to use instead of the screen opener. Home's "Day In Review" row sets `dayReview`
    /// and, in the morning, its "Daily Outlook" row sets `dailyOutlook`;
    /// a score screen's Coach pill that already shows its headline sets `screenSummary`, so the chat opens
    /// with that same analysis instead of asking for a second one.
    enum Opener: Equatable {
        case dayReview
        case dailyOutlook
        /// A tap on the "night is scored" note: the Coach's read on last night's sleep and Recovery.
        case sleepRead
        /// A tap on the "activity added" note: the Coach checks in about that session.
        case workoutFollowUp(sport: String, minutes: Int)
        case screenSummary(String, CoachScreen)
    }
    var nextOpener: Opener?
    /// The last screen opener written and when, so reopening the same screen soon after does not
    /// stack another opener into the chat.
    private var lastScreenOpener: (screen: CoachScreen, at: Date, withData: Bool)?

    /// The screen the wearer is on, as last marked by `View.coachScreen(_:)`.
    var currentScreen: CoachScreen { CoachScreenState.current }

    private static func screenOpenerInstruction(_ screen: CoachScreen, hour: Int) -> String {
        let focus: String
        switch (screen, hour) {
        case (.home, ..<12):
            focus = "Make it their Daily Outlook for this morning, under 60 words, in plain words and no bold: a " +
                "warm line with how ready they are and why, one line on what that means for training today (their " +
                "optimal Strain range is the one number to give), two suggested activities as one-line bullets " +
                "(one emoji each), and tonight's bedtime. Ask which they will do, and add the Options line."
        case (.home, 18...):
            focus = "Make it a short evening check-in, under 45 words, in plain words and no bold: how the day " +
                "went against their optimal Strain, what it means for tomorrow, one small thing to do tonight with " +
                "a bedtime, then one open question."
        default:
            // After WHOOP's own message on a score screen (read 15 Oct 2026): a verdict with their name, the
            // cause in plain words from yesterday's training, last night's sleep and what they logged, one
            // small thing to do, one open question. Exact figures wait until they ask for them.
            focus = "In three short paragraphs (about 50 words in all): a verdict that opens with their first " +
                "name; the cause in plain words, from what they did yesterday, how they slept and anything " +
                "they logged, with at most one number; then one small thing to do tonight. End with one open " +
                "question. No bold. Keep the exact figures and comparisons for when they ask."
        }
        return "The user just opened the Coach while looking at their \(screen.describedForCoach). Write the " +
            "Coach's opening message. \(focus) Then the special lines."
    }

    /// WHOOP-style: the Coach speaks first, about the screen the wearer opened it from. The instruction
    /// is never shown; only the Coach's message is added to the conversation.
    /// WHOOP-style: the round Coach button reopens the conversation as it was. The Coach writes a new
    /// message only when the conversation is empty, a new part of the day (morning, afternoon, evening)
    /// has started since its last one, or data access was just switched on. Screen pills still go
    /// through `openWithScreenContext()` directly, handing over their headline when they have one.
    func openFromCoachButton() async {
        // A pill headline still parked here was never opened, and it does not belong to this button.
        if case .some(.screenSummary) = nextOpener { nextOpener = nil }
        guard CoachBriefScheduler.coachMasterEnabled, isConfigured, !sending else { return }
        let key = "coach.lastOpenerMarker"
        let marker = "\(Self.localEpochDay())|\(Self.dayPart(Date()))|\(dataConsent)"
        guard messages.isEmpty || UserDefaults.standard.string(forKey: key) != marker else { return }
        UserDefaults.standard.set(marker, forKey: key)
        lastScreenOpener = nil
        await openWithScreenContext()
    }

    /// "morning" before noon, "afternoon" before 6pm, otherwise "evening".
    nonisolated static func dayPart(_ date: Date) -> String {
        let hour = Calendar.current.component(.hour, from: date)
        return hour < 12 ? "morning" : (hour < 18 ? "afternoon" : "evening")
    }

    func openWithScreenContext() async {
        // A pill that already shows its headline hands it over: that text is the opener, with no request.
        if case .screenSummary(let text, let screen)? = nextOpener {
            nextOpener = nil
            openWithExistingSummary(text, screen: screen)
            return
        }
        guard CoachBriefScheduler.coachMasterEnabled, isConfigured, !sending,
              let key = resolvedKey else { return }
        retireStaleConversationIfNeeded()
        // Reopening the same screen within 15 minutes continues the conversation instead.
        // A new opener is written anyway once data access changes, so the Coach can see the numbers.
        if nextOpener == nil,
           Self.continuesScreenConversation(last: lastScreenOpener, screen: currentScreen, withData: dataConsent,
                                            now: Date(), transcriptEmpty: messages.isEmpty) {
            return
        }
        if nextOpener == nil { lastScreenOpener = (currentScreen, Date(), dataConsent) }

        conversationDay = Self.localEpochDay()
        errorText = nil
        sending = true
        defer { sending = false; persistMessages() }

        let context = dataConsent ? await buildFullContext() : noConsentNote
        var wire = wireMessages(context: context)
        let instruction: String
        if nextOpener == .dayReview {
            instruction = Self.dayReviewInstruction + " Then the special lines."
        } else if nextOpener == .dailyOutlook {
            instruction = Self.dailyOutlookInstruction + " Then the special lines."
        } else if nextOpener == .sleepRead {
            instruction = Self.sleepReadInstruction + " Then the special lines."
        } else if case .workoutFollowUp(let sport, let minutes)? = nextOpener {
            instruction = Self.workoutFollowUpInstruction(sport: sport, minutes: minutes) + " Then the special lines."
        } else {
            instruction = Self.screenOpenerInstruction(currentScreen,
                                                       hour: Calendar.current.component(.hour, from: Date()))
        }
        nextOpener = nil
        wire.append((.user, wire.isEmpty ? context + "\n\n---\n\n" + instruction : instruction))

        let placeholder = ChatMessage(role: .assistant, text: "")
        appendMessage(placeholder)
        var accumulated = ""
        func replaceLast(_ text: String) {
            if let i = messages.indices.last, messages[i].role == .assistant {
                messages[i] = ChatMessage(id: placeholder.id, role: .assistant, text: text)
            }
        }
        func dropPlaceholder() {
            if let i = messages.indices.last, messages[i].id == placeholder.id { messages.remove(at: i) }
        }
        do {
            try await streamProvider(key: key, messages: wire) { delta in
                accumulated += delta
                replaceLast(accumulated)
            }
            let clean = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty { dropPlaceholder() } else { replaceLast(clean) }
            keyRejected = false
        } catch let e as AICoachError {
            if accumulated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { dropPlaceholder() }
            errorText = e.errorDescription
            if case .badKey = e { keyRejected = true } else { keyRejected = false }
        } catch {
            if accumulated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { dropPlaceholder() }
            errorText = AICoachError.network(error.localizedDescription).errorDescription
            keyRejected = false
        }
    }

    /// Open the chat with an analysis the screen already shows (a score screen's Coach pill), as the
    /// Coach's opening message, with no request. Follows the screen opener's rules: an earlier day's
    /// conversation is retired first, the same screen reopened within 15 minutes continues the
    /// conversation, and the transcript is persisted. The same headline tapped twice is added once.
    func openWithExistingSummary(_ text: String, screen: CoachScreen) {
        guard CoachBriefScheduler.coachMasterEnabled, isConfigured, !sending else { return }
        retireStaleConversationIfNeeded()
        let now = Date()
        guard Self.summaryOpenerIsDue(text, lastOpener: lastScreenOpener, screen: screen,
                                      withData: dataConsent, now: now, transcript: messages) else { return }
        lastScreenOpener = (screen, now, dataConsent)
        appendExistingAnalysis(text)
    }

    /// Put the Home insight card's text in the chat as the Coach's message, so a question about it is
    /// answered on top of it instead of the Coach writing the card again. Returns whether the card's text
    /// is now the Coach's latest message; when it is not (a reply was still streaming), the caller quotes
    /// the card in its question instead.
    @discardableResult
    func seedInsight(_ insight: HomeInsight) -> Bool {
        let text = Self.insightMessage(insight)
        guard CoachBriefScheduler.coachMasterEnabled, isConfigured, !sending else {
            return messages.last(where: { $0.role == .assistant })?.text == text
        }
        retireStaleConversationIfNeeded()
        appendExistingAnalysis(text)
        return messages.last(where: { $0.role == .assistant })?.text == text
    }

    /// Append text that was already generated (and is already on screen) as the Coach's message, unless
    /// it is the Coach's latest message already.
    private func appendExistingAnalysis(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, messages.last(where: { $0.role == .assistant })?.text != clean else { return }
        conversationDay = Self.localEpochDay()
        errorText = nil
        appendMessage(ChatMessage(role: .assistant, text: clean))
        persistMessages()
    }

    /// The insight card as one chat message: the bold title, then the body.
    nonisolated static func insightMessage(_ insight: HomeInsight) -> String {
        let title = insight.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = insight.body.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.isEmpty { return "**\(title)**" }
        return "**\(title)**\n\n\(body)"
    }

    /// Whether opening the Coach on `screen` at `now` continues the conversation rather than writing a
    /// new opener: the same screen opened less than 15 minutes ago, with the same data access, into a
    /// transcript that is not empty.
    nonisolated static func continuesScreenConversation(last: (screen: CoachScreen, at: Date, withData: Bool)?,
                                                        screen: CoachScreen, withData: Bool, now: Date,
                                                        transcriptEmpty: Bool) -> Bool {
        guard let last, !transcriptEmpty else { return false }
        return last.screen == screen && last.withData == withData && now.timeIntervalSince(last.at) < 15 * 60
    }

    /// Whether a pill's headline should be added as the chat's opener: it has text, the screen opener
    /// rules do not continue the conversation, and it is not already the Coach's latest message.
    nonisolated static func summaryOpenerIsDue(_ text: String,
                                               lastOpener: (screen: CoachScreen, at: Date, withData: Bool)?,
                                               screen: CoachScreen, withData: Bool, now: Date,
                                               transcript: [ChatMessage]) -> Bool {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        if continuesScreenConversation(last: lastOpener, screen: screen, withData: withData, now: now,
                                       transcriptEmpty: transcript.isEmpty) {
            return false
        }
        return transcript.last(where: { $0.role == .assistant })?.text != clean
    }

    /// A Coach reply split into what is shown and the special lines at its end.
    struct ParsedReply {
        var body: String
        var replies: [String] = []
        /// Suggested activities from an "Options:" line: (name, why).
        var options: [(name: String, why: String)] = []
        var memories: [CoachMemory] = []
        /// Changes to the activity log proposed on "Activity:" lines.
        var activities: [CoachActivityAction] = []
        /// App upgrades noted on "Improve:" lines.
        var improvements: [CoachImprovement] = []
    }

    /// Pure: pull the "Replies:", "Options:", "Memory:", "Activity:" and "Improve:" lines out of a reply. A
    /// partial special line while streaming is hidden too, so it never flashes up in the transcript.
    nonisolated static func parseReply(_ text: String) -> ParsedReply {
        var kept: [String] = []
        var parsed = ParsedReply(body: "")
        let junk = CharacterSet(charactersIn: "\"*").union(.whitespaces)
        func fields(_ rest: Substring) -> [String] {
            rest.split(separator: "|").map { $0.trimmingCharacters(in: junk) }.filter { !$0.isEmpty }
        }
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: junk)
            let lower = trimmed.lowercased()
            if lower.hasPrefix("replies:") {
                parsed.replies = Array(fields(trimmed.dropFirst("replies:".count)).prefix(3))
            } else if lower.hasPrefix("options:") {
                parsed.options = fields(trimmed.dropFirst("options:".count)).prefix(3).map {
                    option -> (name: String, why: String) in
                    let parts = option.split(separator: ":", maxSplits: 1)
                    let name = parts.first.map { $0.trimmingCharacters(in: junk) } ?? option
                    let why = parts.count > 1 ? parts[1].trimmingCharacters(in: junk) : ""
                    return (name, why)
                }
            } else if lower.hasPrefix("activity:"), isActivityLine(lower.dropFirst("activity:".count)) {
                if let action = CoachActivityAction.parse(String(trimmed.dropFirst("activity:".count))) {
                    parsed.activities.append(action)
                }
            } else if lower.hasPrefix("improve:"), isImproveLine(lower.dropFirst("improve:".count)) {
                if let note = CoachImprovement.parse(String(trimmed.dropFirst("improve:".count))) {
                    parsed.improvements.append(note)
                }
            } else if lower.hasPrefix("need: log") || (lower.count > 4 && CoachDiagnostics.logRequest.hasPrefix(lower)) {
                continue
            } else if lower.hasPrefix("memory:") {
                let f = fields(trimmed.dropFirst("memory:".count))
                if f.count >= 2 {
                    parsed.memories.append(CoachMemory(category: .parse(f[0]), title: f[1],
                                                       detail: f.count > 2 ? f[2] : f[1]))
                }
            } else {
                kept.append(line)
            }
        }
        parsed.body = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return parsed
    }

    /// Whether what follows "activity:" starts a proposal (whole, or still streaming in), so that an ordinary
    /// sentence beginning "Activity:" stays in the reply.
    private nonisolated static func isActivityLine(_ rest: Substring) -> Bool {
        let first = rest.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if rest.contains("|") { return ["add", "change", "remove"].contains(first) }
        return ["add", "change", "remove"].contains { $0.hasPrefix(first) }
    }

    /// Whether the wearer lets the Coach read the strap log (on unless switched off in the Coach menu).
    nonisolated static let logsConsentKey = "ai.logsConsent"
    nonisolated static var logsAllowed: Bool {
        UserDefaults.standard.object(forKey: logsConsentKey) as? Bool ?? true
    }

    /// Whether a reply is the request for the strap log, and nothing else of substance.
    nonisolated static func asksForLogs(_ text: String) -> Bool {
        let lines = text.lowercased().components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"*`.").union(.whitespaces)) }
            .filter { !$0.isEmpty }
        return lines.first == CoachDiagnostics.logRequest
    }

    /// The app's own state for the diagnostics block.
    private func diagnosticsSummary() async -> CoachDiagnostics.Summary {
        let calendar = Calendar.current
        let now = Date()
        var days: [CoachDiagnostics.Day] = []
        var newest = 0
        if let store = await repo.storeHandle() {
            for back in (0..<7).reversed() {
                guard let day = calendar.date(byAdding: .day, value: -back, to: now) else { continue }
                let from = Int(calendar.startOfDay(for: day).timeIntervalSince1970)
                var samples = 0
                for id in repo.importedReadIds {
                    if let seen = try? await store.hrFingerprint(deviceId: id, from: from, to: from + 86_399) {
                        samples = max(samples, seen.count)
                        newest = max(newest, seen.maxTs)
                    }
                }
                days.append(.init(day: Repository.localDayKey(day), hours: Double(samples) / 3600))
            }
        }
        let rest = repo.activityRestingBpm
        let reserve = StrainScorer.whoopCurveMaxHR - Double(rest)
        return CoachDiagnostics.Summary(
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            lastData: newest > 0 ? Date(timeIntervalSince1970: TimeInterval(newest)) : nil,
            days: days,
            autoDetect: PuffinExperiment.autoDetectWorkoutsEnabled,
            restingBpm: rest,
            activeBpm: Int((Double(rest) + WhoopActivityDetector.activeReserveShare * reserve).rounded(.up)),
            peakBpm: Int((Double(rest) + WhoopActivityDetector.peakReserveShare * reserve).rounded(.up)),
            minMinutes: WhoopActivityDetector.minMinutes,
            logsAllowed: Self.logsAllowed)
    }

    /// Whether what follows "improve:" is a note (whole, or still streaming in), so that an ordinary sentence
    /// beginning "Improve:" stays in the reply.
    private nonisolated static func isImproveLine(_ rest: Substring) -> Bool {
        if rest.contains("|") { return true }
        let first = rest.trimmingCharacters(in: .whitespaces)
        return ["accuracy", "experience"].contains { $0.hasPrefix(first) }
    }

    /// What the figures say about where Yoop may be falling short, for the improvement block.
    private func improvementSignals() async -> CoachImprovement.Signals {
        let calendar = Calendar.current
        let slept = Set(repo.days.filter { ($0.totalSleepMin ?? 0) > 0 }.map(\.day))
        let nights = (0..<14).compactMap { calendar.date(byAdding: .day, value: -$0, to: Date()) }
            .map { Repository.localDayKey($0) }
        let unrated = await repo.workoutRows(days: 14).filter {
            MuscleLoad.isRateable($0) && MuscleLoad.isStrength($0.sport) && repo.activityEffort($0) == nil
        }.count
        return CoachImprovement.Signals(
            nightsWithoutSleep: nights.filter { !slept.contains($0) }.count,
            unratedStrength: unrated,
            learnedShapes: repo.taughtActivities.filter(\.wanted).count,
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
    }

    /// The one-line summary on a score screen's Coach pill (WHOOP's "Nice work, you gave yourself a long
    /// night..."). Non-streaming, outside the chat transcript; nil when the Coach is not set up.
    func screenSummary(_ screen: CoachScreen) async -> String? {
        await headlessReply("""
        In one or two sentences (under 30 words), give the headline of my \(screen.describedForCoach) \
        for today the way a coach would say it: the verdict and its main cause in plain words, at most one \
        number. Speak to me directly, plain text, at most one emoji, and leave out the special lines.
        """)
    }

    /// Pure: a reply's shown body and its quick replies.
    nonisolated static func splitReplies(_ text: String) -> (body: String, replies: [String]) {
        let p = parseReply(text)
        return (p.body, p.replies)
    }

    // MARK: - WHOOP-style Home insight, Day in Review, screen analysis

    /// The Home insight card's text: a short title and one or two sentences.
    struct HomeInsight: Codable, Equatable {
        let title: String
        let body: String
    }

    private static let homeInsightInstruction = """
    Write today's Home-screen insight, like the daily insight card in the WHOOP app. \
    Line 1: a short title of 2-5 words in title case (for example "Your Body is Recovering", \
    "Primed to Perform", "Prioritize Rest Today"). \
    Line 2: one or two sentences, at most 35 words, in plain words: what is behind today's Recovery \
    (yesterday's training, last night's sleep or stress) and one small thing to do. At most one number. \
    Plain text only: no markdown, no emoji, no labels such as "Title:".
    """

    private static let dayReviewInstruction = """
    Write my Day In Review for today, the way the WHOOP coach does in the evening. Start with my name if you \
    know it and a warm line on how the day went (did I land in my optimal Strain range?). Then what shaped it \
    in plain words (training, stress, sleep) and, in one clause, the body reason it matters tonight. Bold the \
    two or three figures that explain it, each against my usual ("**HRV 75 ms** against 86"). Then the best \
    move now: one concrete action with a time, such as ten minutes of breathwork, then lights out by a stated \
    time that fits my sleep need. End with one question about what pulled the day, and nothing after it. \
    About 80 words in short paragraphs, no headings, at most one emoji.
    """

    /// The morning note, shaped on WHOOP's Daily Outlook as read from the app on 31 Oct 2026: a short headline
    /// with the name and an emoji, one paragraph with the Recovery, HRV and resting heart rate and how it
    /// compares with yesterday's colour, "Today's activity picks" as three bullets that each give a reason from
    /// the wearer's own data (their routine for the weekday, the Strain range, what hurts), and a closing line
    /// that hands the choice back. The bedtime is left out because the Tonight's Sleep card shows it.
    nonisolated static let dailyOutlookInstruction = """
    Write my Daily Outlook for today, the way the WHOOP coach does. For this one message the bold figures, the \
    list and the emoji below are asked for. Open with a short headline of 3 to 6 words that fits how I am \
    doing, then my first name if you know it and one emoji, like "Steady and strong, Daniel". Then one short \
    paragraph: my Recovery with its colour, my HRV and my resting heart rate in bold each against my usual \
    ("**HRV 103 ms** against 86"), how that compares with yesterday's colour (a rebound, a dip or steady) and \
    one honest reaction. If today is not scored yet because nothing has synced, say so in one short clause and \
    use the latest score and its date instead. Then the line "Today's activity picks" and three bullets, each \
    with one emoji, the activity and one short reason from my own data: what I usually do on this weekday \
    (the ROUTINE line), the Strain range today's Recovery earns, what is already logged today, anything I told \
    you hurts or limits me, and the last sensible time to train. If today is at or past my optimal Strain \
    range, or it is too late to train, make the three picks recovery moves. Leave out my bedtime, the \
    Tonight's Sleep card shows it. End with one line asking which pick I lean toward and saying you will help \
    shape the rest of the day. About 100 words, no other headings, no dashes as punctuation.
    """

    nonisolated static let sleepReadInstruction = """
    Tell me how last night went, the way the WHOOP coach does once my sleep has been analysed: start with my \
    name if you know it and one warm line with my Recovery and how long I slept, each against my usual \
    ("**Recovery 73%**, **8 hr 1 min** against my usual 7 hr 20 min"). Then what that means for today in plain \
    words and one concrete move with a time (push, keep it moderate or take it easy, and when to wind down \
    tonight). If Recovery or sleep was low, end by asking what pulled it down; otherwise end by asking what I \
    plan to do today. About 60 words, no headings, at most one emoji.
    """

    /// The check-in after an activity Yoop detected and saved (`sport` is "Activity" when Yoop was unsure).
    nonisolated static func workoutFollowUpInstruction(sport: String, minutes: Int) -> String {
        """
        I just finished a \(minutes) minute \(sport) that Yoop detected and saved. Check in the way the WHOOP \
        coach does after an activity: one warm line about it with its Strain and average heart rate from my \
        data (say only what you can see), then what it asks of tonight in plain words, such as sleep or a \
        lighter tomorrow, and in one clause why. End by asking how it felt and whether anything hurts, and \
        nothing after it. About 60 words, no headings, at most one emoji.
        """
    }

    /// Generate the Home insight card (non-streaming, never touches the chat transcript).
    func generateHomeInsight() async -> HomeInsight? {
        guard let reply = await headlessReply(Self.homeInsightInstruction) else { return nil }
        return Self.parseHomeInsight(reply)
    }

    /// Generate today's Day in Review (non-streaming, never touches the chat transcript).
    func generateDayReview() async -> String? {
        await headlessReply(Self.dayReviewInstruction)
    }

    /// Pure: first non-empty line is the title, the rest is the body. Strips stray markdown/quotes.
    nonisolated static func parseHomeInsight(_ reply: String) -> HomeInsight? {
        let junk = CharacterSet(charactersIn: "#*\"“”").union(.whitespaces)
        let lines = reply.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: junk) }
            .filter { !$0.isEmpty }
        guard var title = lines.first else { return nil }
        if title.lowercased().hasPrefix("title:") {
            title = String(title.dropFirst(6)).trimmingCharacters(in: junk)
        }
        let body = lines.dropFirst().joined(separator: " ")
        return HomeInsight(title: title, body: body)
    }

    /// One-shot request with the full data context + an instruction, outside the chat transcript.
    private func headlessReply(_ instruction: String) async -> String? {
        guard CoachBriefScheduler.coachMasterEnabled else { return nil }
        guard isConfigured, dataConsent, let key = resolvedKey else { return nil }
        let context = await buildFullContext()
        let wire: [(role: ChatMessage.Role, content: String)] =
            [(.user, context + "\n\n---\n\n" + instruction)]
        do {
            let reply = try await callProvider(key: key, messages: wire)
            let clean = Self.splitReplies(reply).body.trimmingCharacters(in: .whitespacesAndNewlines)
            return clean.isEmpty ? nil : clean
        } catch let e as AICoachError {
            // Shown in the Coach sheet, so a card that could not load says why.
            errorText = e.errorDescription
            return nil
        } catch {
            errorText = AICoachError.network(error.localizedDescription).errorDescription
            return nil
        }
    }

    /// The question the round Coach button asks for the tab the user is looking at (WHOOP's
    /// "Analyzing..." on the current screen). Tags match `RootTabView`'s tab tags (0 Home, 1 Trends,
    /// 2 Health, 4 More).
    nonisolated static func screenAnalysisPrompt(tab: Int) -> String {
        switch tab {
        case 1:
            return "Analyze my trends on this screen: how my Recovery, HRV, resting HR, Strain and Sleep have "
                + "moved over the last 30 days, what's improving, what's slipping, and why."
        case 2:
            return "Analyze my health metrics: HRV, resting heart rate, breathing rate, blood oxygen and skin "
                + "temperature against my normal, plus today's stress. Is anything out of range?"
        case 4:
            return "Give me a quick overall check-in: how am I doing this week and what's the one thing to focus on?"
        default:
            return "Analyze my day so far: what's driving today's Recovery, how much Strain I should aim for "
                + "today, and what to do tonight to recover."
        }
    }

    /// Strain on WHOOP's 0-21 scale (NOOP stores 0-100).
    nonisolated static func strain21(_ stored: Double) -> Double {
        UnitFormatter.effortValue(stored, scale: .whoop)
    }

    /// "Now: Tuesday 6 October 2026, 22:45 local time" so the coach knows the time of day.
    nonisolated static func nowLine(_ now: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEEE d MMMM yyyy, HH:mm"
        return "Now: \(f.string(from: now)) local time."
    }

    /// The user's profile from Settings (age, sex, height, weight), when set.
    nonisolated static func profileLine(_ defaults: UserDefaults = .standard) -> String? {
        var parts: [String] = []
        if let age = defaults.object(forKey: "profile.age") as? Int, age > 0 { parts.append("age \(age)") }
        if let sex = defaults.string(forKey: "profile.sex"), !sex.isEmpty { parts.append("sex \(sex)") }
        if let h = defaults.object(forKey: "profile.heightCm") as? Double, h > 0 {
            parts.append("height \(Int(h.rounded())) cm")
        }
        if let w = defaults.object(forKey: "profile.weightKg") as? Double, w > 0 {
            parts.append(String(format: "weight %.1f kg", w))
        }
        return parts.isEmpty ? nil : "Profile: " + parts.joined(separator: ", ") + "."
    }

    /// The latest day's HRV / resting HR / sleep against the 30 days before it, the way WHOOP explains
    /// Recovery. A zero is not a measurement: a zero reading is left out, and zeros never enter the normal.
    nonisolated static func todayVsNormalLine(_ days: [DailyMetric], todayKey: String? = nil) -> String? {
        guard let latest = days.last else { return nil }
        let prior = days.dropLast().suffix(30)
        func avg(_ xs: [Double]) -> Double? { xs.isEmpty ? nil : xs.reduce(0, +) / Double(xs.count) }
        var parts: [String] = []
        if let v = Self.measured(latest.avgHrv), let a = avg(prior.compactMap { Self.measured($0.avgHrv) }) {
            parts.append("HRV \(Int(v.rounded())) ms vs normal \(Int(a.rounded())) ms")
        }
        if let v = Self.measuredInt(latest.restingHr),
           let a = avg(prior.compactMap { Self.measuredInt($0.restingHr) }) {
            parts.append("resting HR \(Int(v)) bpm vs normal \(Int(a.rounded())) bpm")
        }
        if let v = Self.measured(latest.totalSleepMin),
           let a = avg(prior.compactMap { Self.measured($0.totalSleepMin) }) {
            parts.append(String(format: "sleep %.1fh vs normal %.1fh", v / 60, a / 60))
        }
        // The row before the latest, named by its date: it is not always yesterday.
        if let previous = prior.last, let y = Self.measured(previous.strain),
           let a = avg(prior.dropLast().compactMap { Self.measured($0.strain) }) {
            parts.append("Strain on \(previous.day) "
                         + String(format: "%.1f vs normal %.1f", Self.strain21(y), Self.strain21(a)))
        }
        guard !parts.isEmpty else { return nil }
        let label = latest.day == todayKey ? "Today (\(latest.day), in progress)" : "Latest day (\(latest.day))"
        return label + " vs prior 30-day normal: " + parts.joined(separator: "; ") + "."
    }

    // MARK: - Context builder

    /// Today's Strain and steps as Home last showed them. Home works out a live in-progress Strain from
    /// the day's heart rate, which the stored row lags behind, and picks steps from three sources, so the
    /// coach quotes those figures instead of arriving at its own. Written by `LiquidTodayView` each time
    /// it loads today, and read only while `day` is still today.
    struct HomeTodayReadout: Equatable {
        let day: String
        /// Strain on the stored 0-100 scale, as `StrainScorer.effectiveEffort` resolves it for Home.
        let strain: Double?
        let steps: Double?
        /// Today's active energy as the Calories rows state it, and the normals the Steps and Calories rows
        /// compare today with (by this time of day while today is open, else the 30-day whole-day normal).
        var activeKcal: Double? = nil
        var stepsNormal: WhoopDayFigures.NormalReading? = nil
        var activeKcalNormal: WhoopDayFigures.NormalReading? = nil
    }

    /// The normals the Steps and Calories rows and pages state, for the Coach to quote as "usual": the whole
    /// day's 30-day normals, and today's by-now readings when Home has not published them.
    struct DayNormals {
        var stepsFull: Double?
        var energyFull: Double?
        var steps: WhoopDayFigures.NormalReading?
        var energy: WhoopDayFigures.NormalReading?
    }

    /// The last `HomeTodayReadout` Home wrote, or nil before Home has loaded today.
    static var homeToday: HomeTodayReadout?

    /// Today's day key as Home resolves it: today's row when there is one (it already carries the 04:00
    /// rollover and the pre-04:00 local-night carve-out), else the logical day.
    private var coachTodayKey: String { repo.today?.day ?? Repository.logicalDayKey(Date()) }

    /// Build a compact plain-text summary of the user's recent data: today as the screens show it, the
    /// last 14 calendar days of recovery/strain/sleep/HRV/resting HR, and the 30-day averages. Kept well
    /// under ~1500 tokens. If there's no data, it says so. `sleepPerformance` is the stored series Home's
    /// Sleep ring reads, passed in by `buildFullContext()` because reading it is async.
    func buildContext(sleepPerformance: [(day: String, value: Double)]? = nil,
                      dayNormals: DayNormals? = nil) -> String {
        // oldest → newest, Strain as the screens show it (`Repository.strainDays`)
        let days = repo.strainDays
        var lines: [String] = ["USER BIOMETRIC SUMMARY (the user's own wearable data):"]

        guard !days.isEmpty else {
            return """
            USER BIOMETRIC SUMMARY:
            No wearable data is available yet. Acknowledge this and give general, encouraging guidance \
            while inviting the user to sync their device so future advice can reference real numbers.
            """
        }

        let todayKey = coachTodayKey
        let todayRow = days.last(where: { $0.day == todayKey })
        lines.append(Self.nowLine(Date()))
        if let profileLine = Self.profileLine() { lines.append(profileLine) }
        lines.append("Scales: Recovery 0-100% (green 67-100, yellow 34-66, red 0-33); Strain 0-21 "
                     + "(logarithmic: under 10 light, 10-13 moderate, 14-17 strenuous, 18+ all out); "
                     + "Sleep in hours. Rows are labelled by date; the row marked TODAY is IN PROGRESS "
                     + "(its Strain is still rising).")
        if let normal = Self.todayVsNormalLine(days, todayKey: todayKey) { lines.append(normal) }
        lines.append(Self.recoveryLine(days: days, todayKey: todayKey))
        if let yesterday = Self.yesterdayRecoveryLine(days: days, todayKey: todayKey) { lines.append(yesterday) }
        // Today's Strain and steps as Home shows them; the stored row stands in until Home has loaded today.
        // With muscle load on, Strain comes from the one funnel Home's ring reads, so a rating made since
        // Home last loaded is counted too.
        let readout = Self.homeToday?.day == todayKey ? Self.homeToday : nil
        let todayStrain = Repository.muscleLoadEnabled
            ? repo.dayStrain(day: todayKey, stored: repo.days.last(where: { $0.day == todayKey })?.strain)
            : readout?.strain ?? todayRow?.strain
        lines.append(Self.todaySoFarLine(todayKey: todayKey, strain: todayStrain,
                                         steps: readout?.steps ?? todayRow?.steps.map(Double.init),
                                         activeKcal: readout?.activeKcal ?? todayRow?.activeKcalEst,
                                         stepsNormal: readout?.stepsNormal ?? dayNormals?.steps,
                                         activeKcalNormal: readout?.activeKcalNormal ?? dayNormals?.energy))
        if let sleepPerformance {
            lines.append(Self.sleepPerformanceLine(series: sleepPerformance, todayKey: todayKey))
        }
        // The need and percentage the Sleep screen's Hours vs Needed shows, from the same series, so the
        // Coach never quotes a different figure from the one on screen. `latestDay` is nil when the figure
        // is last night's own, and names the night it was carried from otherwise.
        let hoursVsNeeded = SleepModel.hoursVsNeededSeries(days: days, importedSleep: repo.importedSleep)
        let nightRow: DailyMetric?
        if let carried = hoursVsNeeded.latestDay {
            nightRow = days.last(where: { $0.day == carried })
        } else {
            nightRow = days.last
        }
        if let pct = hoursVsNeeded.latest, pct > 0, let asleep = Self.measured(nightRow?.totalSleepMin) {
            lines.append(Self.hoursVsNeededLine(percent: pct, asleepMin: asleep,
                                                carriedFrom: hoursVsNeeded.latestDay))
        } else {
            lines.append(String(format: "Sleep need: about %.1fh a night.", SleepModel.sleepNeedMin(days: days) / 60))
        }
        // Tonight's plan exactly as the Tonight's Sleep card and Sleep Planner show it: the same call, made now.
        if let plan = sleepPlan?() { lines.append(plan.coachLine) }

        // Every calendar date of the last 14, newest first, so a gap reads as a gap.
        lines.append("")
        lines.append("Last 14 calendar days (newest first; every date is listed, and \"no data\" marks a date "
                     + "with nothing recorded), columns: recovery(%), strain(0-21), sleep(h), deep/REM/light(h), "
                     + "eff(%), HRV(ms), RHR(bpm). A \"\(Self.notMeasured)\" means NOT MEASURED, not zero:")
        for line in Self.recentDayLines(days: days, todayKey: todayKey) {
            lines.append("  " + line)
        }

        // 30-day averages.
        // The 30 days before today: the same normal the app's "Today vs. last 30 days" rows show, so the
        // Coach's "usual" matches the screen (today is still in progress and would pull it around).
        let last30 = Array(days.filter { $0.day < todayKey }.suffix(30))
        lines.append("")
        lines.append("30-day averages (the 30 days before today; quote these as my usual):")
        lines.append(contentsOf: Self.averageLines(last30, normals: dayNormals.map { ($0.stepsFull, $0.energyFull) }))

        return lines.joined(separator: "\n")
    }

    /// Append recent workouts to an existing context string. Async (workouts are read from the store),
    /// so callers that want workouts in the context can await this and feed the result to `send`'s
    /// flow via the chat, kept separate so `buildContext()` stays synchronous per the spec.
    /// Today's activities in one line, so the day's training load is impossible to miss: "TODAY'S TRAINING:
    /// 2 activities, Weightlifting 12:44-13:29 strain 14.3 (heart 11.0 + muscle 3.3, effort rated 6/10),
    /// Basketball 19:31-21:00 strain 16.9; day Strain so far 18.4." Nil when today has none.
    func todayTrainingLine() async -> String? {
        let start = Int(Calendar.current.startOfDay(for: Date()).timeIntervalSince1970)
        let rows = await repo.workoutRows(days: 2).filter { $0.startTs >= start }.sorted { $0.startTs < $1.startTs }
        guard !rows.isEmpty else { return nil }
        let clock = { (ts: Int) -> String in
            Date(timeIntervalSince1970: TimeInterval(ts)).formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute())
        }
        let muscleLoad = Repository.muscleLoadEnabled
        let items = rows.map { w -> String in
            var s = "\(WorkoutSource.displaySport(w.sport)) \(clock(w.startTs))-\(clock(w.endTs))"
            if let strain = Self.measured(repo.activityStrain(w)) {
                s += " strain \(String(format: "%.1f", Self.strain21(strain)))"
            }
            if muscleLoad { s += Self.effortNote(repo.strainBook.splits[w.startTs], row: w) }
            if let hr = Self.measuredInt(w.avgHr) { s += " avg HR \(Int(hr))" }
            return s
        }
        var line = "TODAY'S TRAINING: \(rows.count) \(rows.count == 1 ? "activity" : "activities"), "
            + items.joined(separator: ", ")
        let dayStrain = muscleLoad
            ? repo.dayStrain(day: coachTodayKey, stored: repo.days.last(where: { $0.day == coachTodayKey })?.strain)
            : Self.homeToday?.strain
        if let strain = dayStrain {
            line += "; day Strain so far \(String(format: "%.1f", Self.strain21(strain)))"
        }
        return line + ". Account for it in every answer about today, tonight's sleep and tomorrow."
    }

    /// What an activity's effort rating did to its Strain, for the coach: the heart and muscle parts of a
    /// rated strength session, the rating of any other rated one, and for an unrated strength session that
    /// its muscle load is estimated from its length. Empty for an unrated activity that is not strength.
    nonisolated static func effortNote(_ split: MuscleSplit?, row: WorkoutRow) -> String {
        guard let split else {
            return MuscleLoad.isRateable(row) && MuscleLoad.isStrength(row.sport)
                ? " (heart rate only: effort not rated, so no muscle load counted)" : ""
        }
        if split.isEstimate {
            return String(format: " (heart %.1f + muscle %.1f, effort not rated: the muscle part is estimated from the session's length)",
                          split.heartStrain, split.muscleStrain)
        }
        guard split.isStrength else { return " (effort rated \(split.effort)/10)" }
        return String(format: " (heart %.1f + muscle %.1f, effort rated %d/10)",
                      split.heartStrain, split.muscleStrain, split.effort)
    }

    func recentWorkoutsBlock(limit: Int = 6) async -> String {
        let rows = await repo.workoutRows(days: 30) // newest first
        guard !rows.isEmpty else { return "Recent workouts: none recorded in the last 30 days." }
        let bodySystem = UnitSystem(
            rawValue: UserDefaults.standard.string(forKey: UnitPrefs.systemKey) ?? "") ?? .metric
        let distanceSystem = UnitPrefs.resolveDistance(
            system: bodySystem,
            override: UserDefaults.standard.string(forKey: UnitPrefs.distanceSystemKey) ?? "")
        var lines = ["Recent workouts (newest first):"]
        for w in rows.prefix(limit) {
            var parts = ["  \(dateString(w.startTs)) \(w.sport)"]
            // A zero is an empty field, not a reading: no "0 kcal" or "0 m".
            if let dur = Self.measured(w.durationS) { parts.append("\(Int((dur / 60).rounded())) min") }
            if let s = Self.measured(repo.activityStrain(w)) { parts.append("strain \(String(format: "%.1f", Self.strain21(s)))") }
            if let hr = Self.measuredInt(w.avgHr) { parts.append("avg HR \(Int(hr))") }
            if let kcal = Self.measured(w.energyKcal) { parts.append("\(Int(kcal.rounded())) kcal") }
            if let dist = Self.measured(w.distanceM) {
                parts.append(UnitFormatter.distanceFromMeters(dist, system: distanceSystem))
            }
            lines.append(parts.joined(separator: ", "))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Formatting helpers

    /// The mark for a value that was not measured, in every line the coach reads.
    nonisolated static let notMeasured = "-"

    /// A stored reading that is a real measurement: present, finite and above zero. Strap and import
    /// paths store 0 for a night or day with nothing recorded, and the coach used to read those as
    /// measurements ("sleep 0.0h", "HRV 0ms", "strain 0.0").
    nonisolated static func measured(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    /// `measured(_:)` for the whole-number columns (resting HR, steps, average HR).
    nonisolated static func measuredInt(_ value: Int?) -> Double? {
        Self.measured(value.map { Double($0) })
    }

    /// `internal`, not private, so `AICoachSleepContextTests` can assert the emitted line directly.
    /// Swift's `buildContext()` takes no arguments (it reads the repo), unlike the Kotlin twin which is
    /// handed the day list — so without this the formatter has no seam and the Swift half of a change
    /// with fifteen Kotlin tests would ship untested.
    func dayLine(_ d: DailyMetric) -> String { Self.formatDayLine(d) }

    /// One day's row for the coach. `isToday` marks the row as today's and in progress.
    ///
    /// The stage breakdown and efficiency, which the coach once could not see at all: a user asked why it
    /// said it had no access to sleep stages, and it was answering honestly, since `rest 7.8h` was every
    /// word it got about a night. Every field is always emitted, marked not measured when absent, so a
    /// night with no staging says so and the schema never changes shape between days, which would invite
    /// the model to read a missing field as a zero. Stored zeros for sleep, HRV, resting HR and Strain are
    /// marked not measured too, and a night with no sleep has no stages or efficiency to report.
    nonisolated static func formatDayLine(_ d: DailyMetric, isToday: Bool = false) -> String {
        let dash = Self.notMeasured
        let sleep = Self.measured(d.totalSleepMin)
        let night = sleep != nil
        var parts: [String] = []
        parts.append("recovery " + (d.recovery.map { "\(Int($0.rounded()))%" } ?? dash))
        let strain = Self.measured(d.strain).map { String(format: "%.1f", Self.strain21($0)) }
        parts.append("strain " + (strain ?? dash))
        parts.append("sleep " + (sleep.map { String(format: "%.1fh", $0 / 60) } ?? dash))
        parts.append("deep " + Self.stageHours(d.deepMin, nightMeasured: night))
        parts.append("REM " + Self.stageHours(d.remMin, nightMeasured: night))
        parts.append("light " + Self.stageHours(d.lightMin, nightMeasured: night))
        parts.append("eff " + Self.efficiencyPercent(night ? d.efficiency : nil))
        parts.append("HRV " + (Self.measured(d.avgHrv).map { "\(Int($0.rounded()))ms" } ?? dash))
        parts.append("RHR " + (Self.measuredInt(d.restingHr).map { "\(Int($0))bpm" } ?? dash))
        return d.day + (isToday ? " (TODAY, in progress): " : ": ") + parts.joined(separator: ", ")
    }

    /// A sleep stage's minutes as "1.4h", in the `sleep` field's format so a stage and the total it is
    /// part of read on the same scale. A real night can hold 0 minutes of a stage; a night with no sleep
    /// measured has no stages at all.
    nonisolated static func stageHours(_ minutes: Double?, nightMeasured: Bool) -> String {
        guard nightMeasured, let m = minutes, m.isFinite, m >= 0 else { return Self.notMeasured }
        return String(format: "%.1fh", m / 60)
    }

    /// Efficiency as a percentage, NORMALISING the stored value first.
    ///
    /// `DailyMetric.efficiency` is not reliably a 0–1 fraction: it "arrives as % on some import paths",
    /// which `SleepView` and `StagesCard` each guard against inline with this same `> 1.5` test. A bare
    /// `* 100` would therefore hand the coach "eff 9400%" for an imported night — and a model given a
    /// nonsense number reasons about it confidently rather than ignoring it.
    ///
    /// 1.5 rather than 1.0 because a genuine fraction can exceed 1.0 only by floating-point noise, while
    /// a genuine percentage is 30–100 and nowhere near the threshold. Android's two copies of this guard
    /// split at 1.0 instead, which is a pre-existing divergence and not this change's to settle.
    func efficiencyPercentOrDash(_ raw: Double?) -> String { Self.efficiencyPercent(raw) }

    /// The formatter behind `efficiencyPercentOrDash(_:)`, callable without an engine.
    nonisolated static func efficiencyPercent(_ raw: Double?) -> String {
        guard var e = raw, e > 0 else { return Self.notMeasured }
        if e > 1.5 { e /= 100 }
        guard e > 0, e <= 1 else { return Self.notMeasured }
        return "\(Int((e * 100).rounded()))%"
    }

    /// "yyyy-MM-dd" keys read and written on one fixed UTC calendar, so stepping back a day is plain
    /// calendar arithmetic with no DST or time zone in it.
    private nonisolated static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// The `count` calendar days ending on `todayKey`, newest first. Empty when the key does not parse.
    nonisolated static func calendarDayKeys(endingAt todayKey: String, count: Int) -> [String] {
        guard count > 0, let end = Self.dayKeyFormatter.date(from: todayKey) else { return [] }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? calendar.timeZone
        return (0..<count).compactMap { offset -> String? in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: end) else { return nil }
            return Self.dayKeyFormatter.string(from: date)
        }
    }

    /// One line per calendar day ending today, newest first. A date with no row gets a "no data" line, so
    /// a day the strap was off reads as a gap instead of the row before it sliding up into its place, and
    /// only the row for `todayKey` is called today. A today with no row yet says so.
    nonisolated static func recentDayLines(days: [DailyMetric], todayKey: String, count: Int = 14) -> [String] {
        let keys = Self.calendarDayKeys(endingAt: todayKey, count: count)
        guard !keys.isEmpty else { return days.suffix(count).reversed().map { Self.formatDayLine($0) } }
        let byDay = Dictionary(days.map { ($0.day, $0) }, uniquingKeysWith: { _, last in last })
        return keys.map { key -> String in
            let isToday = key == todayKey
            if let d = byDay[key] { return Self.formatDayLine(d, isToday: isToday) }
            return isToday
                ? "\(key) (TODAY): no data yet; nothing has synced for today so far."
                : "\(key): no data; nothing was recorded or synced for this date."
        }
    }

    /// The 30-day averages, over the days before today. Zeros are not readings, so they never pull a
    /// normal down, and skin temperature averages deviations only: WHOOP and Apple imports store an
    /// absolute wrist temperature in the same column (`VitalBands.isAbsoluteSkinTemp`).
    ///
    /// `normals`, when given, are the steps and energy normals the Steps and Calories rows state, from
    /// `WhoopDayFigures` (its floors, and the phone's steps for days before the strap counted); the Coach
    /// quotes those rather than a mean of its own, which read another set of days and said another number.
    nonisolated static func averageLines(_ prior: [DailyMetric],
                                         normals: (steps: Double?, energy: Double?)? = nil) -> [String] {
        func mean(_ xs: [Double]) -> Double? { xs.isEmpty ? nil : xs.reduce(0, +) / Double(xs.count) }
        func whole(_ xs: [Double], _ unit: String) -> String {
            mean(xs).map { "\(Int($0.rounded()))\(unit)" } ?? Self.notMeasured
        }
        func tenth(_ xs: [Double], _ unit: String) -> String {
            mean(xs).map { String(format: "%.1f", $0) + unit } ?? Self.notMeasured
        }
        let recovery = whole(prior.compactMap { Self.measured($0.recovery) }, "%")
        let strain = tenth(prior.compactMap { Self.measured($0.strain).map { Self.strain21($0) } }, "")
        let sleep = tenth(prior.compactMap { Self.measured($0.totalSleepMin).map { $0 / 60 } }, "h")
        let hrv = whole(prior.compactMap { Self.measured($0.avgHrv) }, " ms")
        let rhr = whole(prior.compactMap { Self.measuredInt($0.restingHr) }, " bpm")
        let spo2 = whole(prior.compactMap { Self.measured($0.spo2Pct) }, "%")
        let respiration = tenth(prior.compactMap { Self.measured($0.respRateBpm) }, "/min")
        let deviations = prior.compactMap { $0.skinTempDevC }.filter { !VitalBands.isAbsoluteSkinTemp($0) }
        let skin = tenth(deviations, "°C")
        let steps = normals.map { $0.steps.map { "\(Int($0.rounded()))/day" } ?? Self.notMeasured }
            ?? whole(prior.compactMap { Self.measuredInt($0.steps) }, "/day")
        let energy = normals.map { $0.energy.map { "\(Int($0.rounded())) kcal/day" } ?? Self.notMeasured }
            ?? whole(prior.compactMap { Self.measured($0.activeKcalEst) }, " kcal/day")
        return [
            "  recovery: \(recovery), strain: \(strain), sleep: \(sleep), HRV: \(hrv), RHR: \(rhr)",
            "  SpO2: \(spo2), respiration: \(respiration), skin-temp deviation: \(skin), steps: \(steps), "
                + "active energy: \(energy)",
        ]
    }

    /// Today's Recovery and the optimal Strain range it sets. Before today is scored, says so and names
    /// the latest Recovery by its date rather than passing it off as today's.
    static func recoveryLine(days: [DailyMetric], todayKey: String) -> String {
        if let recovery = days.last(where: { $0.day == todayKey })?.recovery {
            var line = "Today's Recovery: \(Int(recovery.rounded()))%."
            if let band = CoupledView.optimalStrainRange(recovery: recovery) {
                line += " Today's optimal Strain range, from today's Recovery: "
                    + "\(band.lowerBound)-\(band.upperBound) of 21."
            }
            return line
        }
        guard let latest = days.last(where: { $0.day < todayKey && $0.recovery != nil }),
              let recovery = latest.recovery else {
            return "Today's Recovery is not scored yet."
        }
        var line = "Today's Recovery is not scored yet; the latest is "
            + "\(Int(recovery.rounded()))% on \(latest.day)."
        if let band = CoupledView.optimalStrainRange(recovery: recovery) {
            line += " The optimal Strain range from that Recovery: "
                + "\(band.lowerBound)-\(band.upperBound) of 21."
        }
        return line
    }

    /// "Yesterday's Recovery: 58% (yellow)." from the row of the day before `todayKey`, so the Coach can say
    /// whether today is a rebound, a dip or steady against it, as WHOOP's Outlook does. Nil without that row.
    nonisolated static func yesterdayRecoveryLine(days: [DailyMetric], todayKey: String) -> String? {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        guard let today = f.date(from: todayKey),
              let before = Calendar.current.date(byAdding: .day, value: -1, to: today),
              let recovery = days.first(where: { $0.day == f.string(from: before) })?.recovery else { return nil }
        let band = recovery >= 67 ? "green" : (recovery >= 34 ? "yellow" : "red")
        return "Yesterday's Recovery: \(Int(recovery.rounded()))% (\(band))."
    }

    /// What the wearer usually does on today's weekday: the activities recorded on the same weekday in the last
    /// `weeks` weeks, counted by type, "ROUTINE (Saturdays, last 12 weeks): Tennis 4 of 12, Walking 2 of 12.
    /// A habit to weigh, not a rule." Nil when none of those days had an activity. Pure.
    nonisolated static func weekdayRoutineLine(rows: [(startTs: Int, sport: String)], now: Date, weeks: Int = 12,
                                               calendar: Calendar = .current) -> String? {
        let names = ["Sundays", "Mondays", "Tuesdays", "Wednesdays", "Thursdays", "Fridays", "Saturdays"]
        let weekday = calendar.component(.weekday, from: now)
        let today = calendar.startOfDay(for: now)
        guard let from = calendar.date(byAdding: .day, value: -7 * weeks, to: today) else { return nil }
        var counts: [String: Int] = [:]
        for row in rows {
            let at = Date(timeIntervalSince1970: TimeInterval(row.startTs))
            guard at >= from, at < today, calendar.component(.weekday, from: at) == weekday else { continue }
            counts[WorkoutSource.displaySport(row.sport), default: 0] += 1
        }
        let top = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(3)
        guard !top.isEmpty else { return nil }
        let items = top.map { "\($0.key) \($0.value) of \(weeks)" }.joined(separator: ", ")
        return "ROUTINE (\(names[weekday - 1]), last \(weeks) weeks): \(items). A habit to weigh, not a rule."
    }

    /// Today's Strain (stored 0-100 scale, shown on 0-21), steps and active energy so far, as Home shows
    /// them, each with the normal the Home row compares it with. Nothing recorded yet is said in words,
    /// never as a zero.
    ///
    /// Today is only part of a day, so a figure is compared with the normal BY NOW (what the prior days had
    /// reached at this time of day) and the whole-day normal is given beside it, as the rows and pages do.
    /// With only a whole-day normal the line says the day is not over.
    nonisolated static func todaySoFarLine(todayKey: String, strain: Double?, steps: Double?,
                                           activeKcal: Double? = nil,
                                           stepsNormal: WhoopDayFigures.NormalReading? = nil,
                                           activeKcalNormal: WhoopDayFigures.NormalReading? = nil) -> String {
        let strainText = Self.measured(strain).map { String(format: "Strain %.1f of 21", Self.strain21($0)) }
            ?? "no Strain recorded yet"
        let stepsText = Self.measured(steps).map {
            "\(Int($0.rounded())) steps" + (stepsNormal?.coachPhrase() ?? "")
        } ?? "no steps recorded or synced yet"
        var line = "Today so far (\(todayKey), in progress), as the Home screen shows it: "
            + "\(strainText); \(stepsText)"
        if let kcal = Self.measured(activeKcal) {
            line += "; active energy \(Int(kcal.rounded())) kcal" + (activeKcalNormal?.coachPhrase(unit: " kcal") ?? "")
        }
        return line + "."
    }

    /// Last night's Sleep Performance from the stored series Home's Sleep ring reads: the value for
    /// today's key. With none yet, the latest earlier score is given with its date.
    nonisolated static func sleepPerformanceLine(series: [(day: String, value: Double)], todayKey: String) -> String {
        if let lastNight = series.last(where: { $0.day == todayKey }), let value = Self.measured(lastNight.value) {
            return "Last night's Sleep Performance: \(Int(value.rounded()))% (the figure on Home's Sleep ring)."
        }
        if let latest = series.last(where: { $0.day < todayKey && $0.value > 0 }) {
            return "Last night has no Sleep Performance score yet; the latest is \(Int(latest.value.rounded()))% "
                + "for the night ending \(latest.day)."
        }
        return "Last night has no Sleep Performance score yet."
    }

    /// The Sleep screen's Hours vs Needed and the sleep need behind it, that night's own (it moves with the
    /// Strain of the day before and the debt carried in, `SleepModel.nightNeed`). Called last night's only
    /// when it is (`carriedFrom` nil); a figure carried from an earlier night is named by that night's date.
    nonisolated static func hoursVsNeededLine(percent: Double, asleepMin: Double, carriedFrom: String?) -> String {
        let which = carriedFrom.map { "Last night has no Hours vs Needed yet; for the night ending \($0) it was" }
            ?? "Last night's Hours vs Needed:"
        return which + String(format: " %.0f%% ", percent)
            + "(quote this percentage as is; it is the figure the Sleep screen shows). "
            + String(format: "That night's sleep need was about %.1fh.", asleepMin / (percent / 100) / 60)
    }

    private func dateString(_ ts: Int) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
    }
}
