import Foundation
import Observation

/// The two demo technicians. Switching users in Settings shows how a
/// field note saved by one tech surfaces for the next - the multi-user
/// sync story.
enum DemoUser: String, CaseIterable, Identifiable {
    case kyle, bj

    var id: String { rawValue }
    var displayName: String { self == .kyle ? "Kyle" : "BJ" }
    var role: String { self == .kyle ? "Senior technician" : "Technician" }
    var initials: String { self == .kyle ? "K" : "B" }

    /// The tech signed in on this device (Settings writes it).
    static var current: DemoUser {
        DemoUser(rawValue: UserDefaults.standard.string(forKey: "activeUser") ?? "kyle") ?? .kyle
    }
}

struct ChatMessage: Identifiable {
    /// `.compaction` marks where older turns were summarized: its `text` is
    /// the summary, and the model sees it instead of everything before it.
    enum Role { case user, bot, compaction }

    let id = UUID()
    var role: Role
    var text: String

    // Bot-message payload: the retrieval pool and per-mode answers so
    // the sources sheet can compare rankings and re-run the LLM.
    var question: String = ""
    var rankedPool: [RankedSearchResult] = []
    var queryTokens: Set<String> = []
    var answers: [SearchMode: AIService.Answer] = [:]
    /// A shared field note from ANOTHER tech that reached the sources.
    var tip: SearchResult?
    /// True when this exchange stored a new field note.
    var savedNote: Bool = false
    var backend: AIService.ModelBackend = .onDevice
    /// Tools the agent ran for this answer (shown as cards above it).
    var toolCalls: [ToolActivity] = []
    /// For a compaction marker: how many turns the summary replaces.
    var compactedTurns: Int = 0
    /// What happened to a reported fix (saved / confirmed an existing note /
    /// replaced one), re-appended if the answer is regenerated.
    var noteMessage: String = ""
    /// Lines the app appended to the answer (parts check, close-out
    /// prompt), re-appended when a mode switch swaps the answer text.
    var appendix: String = ""
    /// The search mode whose answer the bubble shows.
    var shownMode: SearchMode?

    var isUser: Bool { role == .user }
    var isCompaction: Bool { role == .compaction }
}

/// Conversation state for the Ask tab: multi-turn RAG over the manuals
/// and shared field notes, kept per demo user.
@Observable
@MainActor
final class ChatEngine {
    /// Shared with Siri's actions (see DatabaseManager.shared).
    static let shared = ChatEngine()

    private(set) var conversations: [DemoUser: [ChatMessage]] = [:]
    private(set) var isTyping = false
    private(set) var isRerunning = false
    /// Live progress line under the typing indicator (model download etc).
    private(set) var statusText: String?
    /// Tool calls made so far for the in-flight answer, shown under the
    /// typing indicator until the answer bubble takes them over.
    private(set) var liveToolCalls: [ToolActivity] = []
    /// Qwen prewarm progress shown in the chat header (nil when idle).
    private(set) var qwenStatus: String?
    /// Determinate download fraction (0...1) while Qwen weights download;
    /// nil during the indeterminate load-into-memory phase and when idle.
    private(set) var qwenProgress: Double?
    /// True once the Qwen model has finished downloading and loading.
    private(set) var qwenReady = false
    /// Set when Qwen failed to load, so Settings can say so instead of
    /// showing a silent never-ready state.
    private(set) var qwenLoadError: String?
    var mode: SearchMode = .hybrid
    /// Asset context chip: (display label, asset model used as filter).
    private(set) var assetContext: (label: String, model: String)?
    /// The work order the chat is currently helping close, if the tech
    /// started the chat from a job screen. Drives the reported-issue
    /// grounding, the parts-stock check, the scripted prompts, and the
    /// Complete/Skip flow.
    private(set) var activeJob: Job?
    /// The bot message currently offering Complete/Skip buttons.
    private(set) var pendingJobCompletionMessageId: UUID?
    /// Context-window fill for the NEXT question (drives the ring).
    private(set) var contextUsage: ContextUsage?
    private(set) var isCompacting = false
    /// Tokens the most recent compaction freed (popover confirmation).
    private(set) var lastCompactionFreed: Int?
    /// Sources behind each tech's latest answer: the best estimate of what
    /// the next question's manual excerpts will cost.
    private var lastSources: [DemoUser: [SearchResult]] = [:]
    private var usageTask: Task<Void, Never>?
    /// Which saved chat each tech has on screen: a work-order id, or
    /// "general". Kept separately from `activeJob` so a just-completed job's
    /// chat keeps saving to that job.
    private var chatKeys: [DemoUser: String] = [:]
    /// What the app remembers about the active tech (rememberFact tool).
    private(set) var techFacts: [MemoryFact] = []
    /// What the app has noticed about the active tech from their work.
    private(set) var techActivity = TechActivity()

    /// Stored (not read from UserDefaults on demand) so views observe it:
    /// a computed UserDefaults read is invisible to Observation.
    var activeUser: DemoUser = .current {
        didSet {
            guard activeUser != oldValue else { return }
            UserDefaults.standard.set(activeUser.rawValue, forKey: "activeUser")
            loadChatIfNeeded(for: activeUser)
            contextDidChange()
        }
    }

    /// Appended to the visible bubble (never to the cached per-mode answer)
    /// when an exchange stored a new field note, so switching search modes
    /// preserves the confirmation instead of re-generating or dropping it.
    static let savedNoteConfirmation = "\n\nI've saved your fix to the shared field-notes knowledge base and synced it - it'll surface for the next tech who hits this."

    private var preferredBackend: AIService.ModelBackend { .preferred }

    /// The bot message currently being streamed into, if any. Set when the
    /// first token arrives, cleared once the answer is finalized.
    private var streamingBotId: UUID?

    private weak var dbManager: DatabaseManager?

    func attach(_ dbManager: DatabaseManager) {
        self.dbManager = dbManager
        loadChatIfNeeded(for: activeUser)
        contextDidChange()
    }

    // MARK: - Memory: saved chats, tech facts

    private func chatKey(_ user: DemoUser) -> String { chatKeys[user] ?? "general" }

    /// Restores a tech's saved chat the first time it's needed this session.
    private func loadChatIfNeeded(for user: DemoUser) {
        guard conversations[user] == nil else { return }
        conversations[user] = ChatStore.load(user: user.rawValue, key: chatKey(user))
    }

    private func persistChat(_ user: DemoUser) {
        ChatStore.save(conversations[user] ?? [], user: user.rawValue, key: chatKey(user))
    }

    /// Switches the screen to another saved chat, saving the current one.
    private func switchChat(to key: String, for user: DemoUser) {
        persistChat(user)
        chatKeys[user] = key
        conversations[user] = ChatStore.load(user: user.rawValue, key: key)
        lastSources[user] = nil
        aiFollowUps[user] = nil
        pendingJobCompletionMessageId = nil
    }

    /// Clears the chat on screen (and its saved copy) to start over.
    func newChat() {
        guard !isGenerating else { return }
        let user = activeUser
        conversations[user] = []
        lastSources[user] = nil
        aiFollowUps[user] = nil
        pendingJobCompletionMessageId = nil
        contextDidChange()
    }

    /// Background pass after an answer: saves lasting facts the tech stated
    /// about themselves that the model's own rememberFact call missed, and
    /// shows each as a Memory card on that answer.
    private func rememberFacts(from message: String, user: DemoUser, botId: UUID, epoch: Int) async {
        guard AgentTools.mentionsSelf(message) else { return }
        let name = user.displayName
        let facts = await AIService.extractTechFacts(from: message, known: TechMemoryStore.facts(for: name).map(\.text))
        guard epoch == resetEpoch, !Task.isCancelled else { return }
        let added = facts.filter { TechMemoryStore.add($0, for: name) }
        guard !added.isEmpty else { return }
        if let idx = conversations[user]?.firstIndex(where: { $0.id == botId }) {
            for fact in added {
                conversations[user]?[idx].toolCalls.append(ToolActivity(title: "Memory", inputs: "Saved about \(name)", result: fact))
            }
        }
        if user == activeUser { reloadTechFacts() }
        persistChat(user)
    }

    /// Refreshes both halves of tech memory: stated facts, and the profile
    /// observed from jobs, service records, notes and questions (which is
    /// also handed to the model with every answer).
    func reloadTechFacts() {
        let user = activeUser
        techFacts = TechMemoryStore.facts(for: user.displayName)
        guard let dbManager else { return }
        let activity = TechActivity.build(
            technician: user.displayName,
            jobs: (try? dbManager.allJobsUnfiltered()) ?? [],
            records: (try? dbManager.allServiceRecords()) ?? [],
            notes: (try? dbManager.recentFieldNotes(forAssetModel: nil, limit: 500)) ?? [],
            questions: ChatStore.allQuestions(user: user.rawValue))
        techActivity = activity
        ObservedProfileStore.set(activity.promptLine, for: user.displayName)
    }

    func forgetTechFact(_ id: UUID) {
        TechMemoryStore.remove(id, for: activeUser.displayName)
        reloadTechFacts()
    }

    func clearTechMemory() {
        TechMemoryStore.clear(activeUser.displayName)
        reloadTechFacts()
    }

    // MARK: - Memory: team notes

    /// "Worked for me" / "Didn't work" on a field-note tip. Updates the
    /// synced note and every card showing it.
    func voteOnNote(_ noteId: String, worked: Bool) {
        guard let dbManager else { return }
        let me = activeUser.displayName
        do {
            try dbManager.voteOnFieldNote(id: noteId, technician: me, worked: worked)
        } catch {
            print("[ChatEngine] Vote failed: \(error)")
            return
        }
        let user = activeUser
        guard let note = dbManager.fieldNotes(ids: [noteId]).first else { return }
        for i in (conversations[user] ?? []).indices where conversations[user]?[i].tip?.chunkId == noteId {
            conversations[user]?[i].tip?.noteConfirmedBy = note.confirmedBy ?? []
            conversations[user]?[i].tip?.noteDisputedBy = note.disputedBy ?? []
        }
        answerableCache = [:]
        reloadTechFacts()
    }

    // MARK: - Memory: unit history & team experience

    /// What has fixed this job's fault code on this model before.
    private func jobExperience(_ job: Job) -> Experience? {
        guard let dbManager,
              let code = SuggestionEngine.faultCodes(in: job.title + " " + job.reported).first else { return nil }
        return dbManager.experience(faultCode: code, assetModel: job.assetModel)
    }

    /// Writes a completed job into the unit's synced service history as a
    /// structured record, so the next visit (by anyone) starts from it.
    private func recordServiceHistory(job: Job, turns: [AIService.ConversationTurn], user: DemoUser,
                                      chatKey key: String, epoch: Int) async {
        guard let dbManager, !turns.isEmpty else { return }
        let code = SuggestionEngine.faultCodes(in: job.title + " " + job.reported).first
        let records = (try? dbManager.serviceHistory(forAssetModel: job.assetModel)) ?? []
        let notes = (try? dbManager.recentFieldNotes(forAssetModel: job.assetModel, limit: 100)) ?? []
        let known = ExperienceMemory.knownCategories(faultCode: code, records: records, notes: notes)
        let report = await AIService.extractServiceRecord(job: job, conversation: turns, knownCategories: known)
        guard epoch == resetEpoch, !Task.isCancelled else { return }

        func value(_ s: String?) -> String? {
            guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
            return t
        }
        // The tech's local calendar day (ISO8601DateFormatter is UTC, which
        // dates an evening job tomorrow in the Americas).
        let date = Date.now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        let record = ServiceRecord(
            id: "svc::\(job.assetTag)::\(date)::\(job.workOrderNumber)",
            assetTag: job.assetTag,
            date: date,
            summary: value(report?.summary) ?? "Completed \(job.workOrderNumber): \(job.title).",
            technician: user.displayName,
            workOrder: job.workOrderNumber,
            faultCode: value(report?.faultCode) ?? code,
            readings: report?.readings.filter { !$0.isEmpty },
            cause: value(report?.cause),
            causeCategory: value(report.map {
                AIService.canonicalCategory($0.causeCategory, known: known, text: $0.cause + " " + $0.fix)
            }),
            fix: value(report?.fix))
        do {
            try dbManager.saveServiceRecord(record)
        } catch {
            print("[ChatEngine] Service record save failed: \(error)")
            return
        }
        var line = "📋 Added to \(job.assetTag)'s service history: \(record.summary)"
        if let category = record.causeCategory { line += "\nCause: \(category)." }
        // The extraction takes seconds: by now the tech may have opened
        // another chat, so the line goes to the job's own chat.
        append(ChatMessage(role: .bot, text: line), toChat: key, of: user)
        if user == activeUser {
            refreshSuggestions()
            reloadTechFacts()  // a completed job changes the observed profile
        }
    }


    /// Adds a message to a saved chat, on screen or not.
    private func append(_ message: ChatMessage, toChat key: String, of user: DemoUser) {
        if chatKey(user) == key, conversations[user] != nil {
            conversations[user]?.append(message)
            persistChat(user)
        } else {
            ChatStore.save(ChatStore.load(user: user.rawValue, key: key) + [message], user: user.rawValue, key: key)
        }
    }

    // MARK: - Context window

    /// The model's view of a conversation: the latest compaction summary (if
    /// any) followed by every turn after it.
    private func history(from msgs: [ChatMessage]) -> (turns: [AIService.ConversationTurn], summarized: Int, live: Int) {
        var turns: [AIService.ConversationTurn] = []
        var start = msgs.startIndex
        var summarized = 0
        if let marker = msgs.lastIndex(where: \.isCompaction) {
            turns.append(.init(isUser: false, text: msgs[marker].text, isSummary: true))
            summarized = msgs[marker].compactedTurns
            start = marker + 1
        }
        let live = msgs[start...].filter { !$0.isCompaction }
        turns += live.map { .init(isUser: $0.isUser, text: $0.isUser ? $0.text : Self.modelText(of: $0)) }
        return (turns, summarized, live.count)
    }

    /// What the model sees of an earlier answer: the answer itself, without
    /// the parts-check and close-out lines the app appends for the tech
    /// (they were re-read on every later turn).
    private static func modelText(of message: ChatMessage) -> String {
        guard let raw = (message.shownMode.flatMap { message.answers[$0] } ?? message.answers.values.first)?.text
        else { return message.text }
        guard message.savedNote else { return raw }
        return raw + (message.noteMessage.isEmpty ? savedNoteConfirmation : message.noteMessage)
    }

    /// Re-measures the ring in the background (cheap; safe to call often).
    func refreshContextUsage() {
        usageTask?.cancel()
        usageTask = Task { await updateContextUsage() }
    }

    private func updateContextUsage() async {
        let user = activeUser
        let h = history(from: conversations[user] ?? [])
        let usage = await ContextMeter.measure(
            backend: preferredBackend,
            workOrder: activeJob.map(jobBriefing),
            sources: lastSources[user] ?? [],
            conversation: h.turns,
            summaryTurns: h.summarized,
            liveTurns: h.live)
        guard !Task.isCancelled, user == activeUser else { return }
        contextUsage = usage
    }

    /// At least one full exchange sits between the last compaction and the
    /// latest question (which always stays verbatim).
    var canCompact: Bool {
        guard !isGenerating, !isCompacting else { return false }
        let msgs = messages
        let start = msgs.lastIndex(where: \.isCompaction).map { $0 + 1 } ?? 0
        guard let keepFrom = msgs.lastIndex(where: \.isUser), keepFrom > start else { return false }
        return msgs[start..<keepFrom].filter { !$0.isCompaction }.count >= 2
    }

    /// Summarizes everything before the latest exchange into one marker.
    /// The latest question and answer stay verbatim so the thread reads
    /// naturally; a previous summary is folded into the new one.
    func compact() async {
        guard !isCompacting else { return }
        let user = activeUser
        let msgs = conversations[user] ?? []
        let start = msgs.lastIndex(where: \.isCompaction).map { $0 + 1 } ?? 0
        guard let keepFrom = msgs.lastIndex(where: \.isUser), keepFrom > start else { return }
        let older = msgs[start..<keepFrom].filter { !$0.isCompaction }
        guard older.count >= 2 else { return }

        var input = history(from: Array(msgs[..<start])).turns.filter(\.isSummary)
        input += older.map { .init(isUser: $0.isUser, text: $0.text) }
        let previouslySummarized = start > 0 ? msgs[start - 1].compactedTurns : 0
        let before = contextUsage?.conversationTokens ?? 0

        isCompacting = true
        lastCompactionFreed = nil
        defer { isCompacting = false }
        do {
            // Summaries run on the Foundation model when it's available: it is
            // out of process, so it never competes with Qwen for the GPU.
            let summarizer: AIService.ModelBackend = AIService.foundationAvailable ? .onDevice : preferredBackend
            let summary = try await AIService.summarize(input, preferredBackend: summarizer)
            // An auto-compaction cut short by a new question just tries again
            // after the next answer.
            guard !Task.isCancelled, !summary.isEmpty, var current = conversations[user],
                  let insertAt = current.firstIndex(where: { $0.id == msgs[keepFrom].id }) else { return }
            var marker = ChatMessage(role: .compaction, text: summary)
            marker.compactedTurns = previouslySummarized + older.count
            current.insert(marker, at: insertAt)
            conversations[user] = current
            persistChat(user)
            await updateContextUsage()
            lastCompactionFreed = max(0, before - (contextUsage?.conversationTokens ?? before))
        } catch {
            print("[ChatEngine] Compaction failed: \(error)")
        }
    }

    /// Last-resort guard: if even after compaction the prompt would not fit
    /// (auto-compact off, or one enormous turn), drop the oldest live turns.
    private func fitToWindow(_ turns: [AIService.ConversationTurn], question: String,
                             workOrder: SearchResult?, sources: [SearchResult]) async -> [AIService.ConversationTurn] {
        var turns = turns
        let limit = ContextMeter.limit(for: preferredBackend)
        while true {
            let usage = await ContextMeter.measure(
                backend: preferredBackend, workOrder: workOrder, sources: sources,
                conversation: turns + [.init(isUser: true, text: question)],
                summaryTurns: 0, liveTurns: turns.count)
            guard usage.total > limit,
                  let oldest = turns.firstIndex(where: { !$0.isSummary }) else { return turns }
            print("[ChatEngine] Prompt over the \(limit)-token window (\(usage.total)); dropping oldest turn")
            turns.remove(at: oldest)
        }
    }

    var messages: [ChatMessage] { conversations[activeUser] ?? [] }

    /// Suggested-prompt chips, rebuilt whenever the job, chat or user
    /// changes (see `SuggestionEngine` for the rules).
    private(set) var suggestions: [Suggestion] = []

    /// Model-written follow-ups for each tech's latest answer (fallback chips).
    private var aiFollowUps: [DemoUser: [String]] = [:]
    /// Retrieval check results, keyed by model + question text.
    private var answerableCache: [String: Bool] = [:]
    private var suggestionTask: Task<Void, Never>?

    /// Recomputes the chips from live data: the work order is re-read so
    /// checklist ticks made on the job screen count, and synced field notes
    /// from other techs are picked up. Chips that depend on the manuals are
    /// search-checked first, so the row never offers a dead end.
    @discardableResult
    private func updateSuggestions() async -> [Suggestion] {
        let user = activeUser
        let msgs = conversations[user] ?? []
        let asked = msgs.filter(\.isUser).map(\.text)
        var job = activeJob
        if let id = job?.id, let latest = try? dbManager?.job(id: id) { job = latest }
        // Demo work orders still walk through their scripted questions first.
        let scripted = job?.demoPrompts.flatMap { asked.count < $0.count ? $0[asked.count] : nil }
        let model = job?.assetModel ?? assetContext?.model
        let context = SuggestionContext(
            job: job,
            assetModel: model,
            part: job?.requiredPart.flatMap { try? dbManager?.part(withNumber: $0) },
            serviceHistory: job.flatMap { try? dbManager?.serviceHistory(forAssetTag: $0.assetTag) } ?? [],
            fieldNotes: (try? dbManager?.recentFieldNotes(forAssetModel: model)) ?? [],
            viewer: user.displayName,
            askedQuestions: asked,
            lastAnswer: msgs.last(where: { $0.role == .bot })?.text,
            fixReported: msgs.contains(where: \.savedNote),
            experience: job.flatMap(jobExperience),
            aiFollowUps: aiFollowUps[user] ?? [],
            scriptedPrompt: scripted)
        let candidates = SuggestionEngine.candidates(for: context)
        let chosen = await SuggestionEngine.select(candidates) { await self.isAnswerable($0.text, model: model) }
        guard !Task.isCancelled, user == activeUser else { return suggestions }
        suggestions = chosen
        return chosen
    }

    func refreshSuggestions() {
        suggestionTask?.cancel()
        suggestionTask = Task { _ = await updateSuggestions() }
    }

    /// True when the manuals or field notes hold something close enough to
    /// answer `question` (see `SuggestionEngine.deadEndDistance`). Fails open:
    /// if the check itself can't run, the chip is kept.
    private func isAnswerable(_ question: String, model: String?) async -> Bool {
        let key = (model ?? "") + "|" + question
        if let cached = answerableCache[key] { return cached }
        guard !Task.isCancelled else { return true }
        guard let dbManager,
              let vector = try? await EmbeddingService.shared.embedQuery(question),
              let pool = try? dbManager.rankedSearch(queryVector: vector, queryText: question, assetModel: model)
        else { return true }
        let nearest = pool.compactMap(\.result.distance).min() ?? 1
        let answerable = nearest <= SuggestionEngine.deadEndDistance
        guard !Task.isCancelled else { return answerable }  // don't cache a cut-short check
        if !answerable { print("[ChatEngine] Dropped dead-end suggestion (distance \(String(format: "%.2f", nearest))): \(question)") }
        answerableCache[key] = answerable
        return answerable
    }

    /// The job, conversation or user changed: update everything derived
    /// from them.
    private func contextDidChange() {
        persistChat(activeUser)
        reloadTechFacts()
        refreshContextUsage()
        refreshSuggestions()
    }

    /// Begins a fresh, job-focused chat from a work-order screen: clears the
    /// current conversation, pins the reported issue as context, and drives
    /// the scripted prompts / parts-check / completion flow.
    func startJobChat(_ job: Job) {
        // Switching chats mid-answer would land the answer in the new chat.
        guard !isGenerating else { return }
        let user = activeUser
        // Job memory: reopening a work order resumes its saved chat.
        switchChat(to: job.id, for: user)
        mode = .hybrid  // a job chat always starts on hybrid ranking
        activeJob = job
        assetContext = (label: "\(job.workOrderNumber) · \(job.title)", model: job.assetModel)
        contextDidChange()
        AIService.prewarmFoundation()  // the first question's routing/answer starts warm
    }

    /// Clears the asset/job context chip and any pending completion buttons.
    func clearContext() {
        guard !isGenerating else { return }
        let user = activeUser
        if chatKey(user) != "general" { switchChat(to: "general", for: user) }
        assetContext = nil
        activeJob = nil
        pendingJobCompletionMessageId = nil
        contextDidChange()
    }

    /// Starts a general chat about one asset: retrieval is filtered to its
    /// model, and any job context from an earlier job chat is dropped.
    func startAssetChat(label: String, model: String) {
        guard !isGenerating else { return }
        let user = activeUser
        if chatKey(user) != "general" { switchChat(to: "general", for: user) }
        activeJob = nil
        pendingJobCompletionMessageId = nil
        assetContext = (label: label, model: model)
        contextDidChange()
    }

    /// Marks the active work order complete and confirms in the chat.
    func completeActiveJob() {
        guard let job = activeJob, let dbManager else { return }
        let user = activeUser
        let key = chatKey(user)
        let turns = history(from: conversations[user] ?? []).turns
        let wo = job.workOrderNumber
        JobClock.shared.clockOut(job.id)  // before the save below, which would keep the old time
        do {
            guard var latest = try dbManager.job(id: job.id) else { return }
            latest.status = "Completed"
            try dbManager.saveJob(latest)
        } catch {
            // Don't sign the tech off on a job that didn't save.
            print("[ChatEngine] Completing \(wo) failed: \(error)")
            conversations[user, default: []].append(
                ChatMessage(role: .bot, text: "I couldn't mark \(wo) complete: \(error.localizedDescription)"))
            return
        }
        pendingJobCompletionMessageId = nil
        activeJob = nil
        assetContext = nil
        conversations[user, default: []].append(
            ChatMessage(role: .bot, text: "✅ Done — I've marked \(wo) complete and signed you off. It'll show under Completed on your Work tab.")
        )
        contextDidChange()
        // Unit memory, off the main path: the record lands a few seconds later.
        // Chained with the other knowledge writes, so Reset can stop it.
        let epoch = resetEpoch
        let previous = knowledgeTask
        knowledgeTask = Task {
            await previous?.value
            await recordServiceHistory(job: job, turns: turns, user: user, chatKey: key, epoch: epoch)
        }
    }

    // MARK: - Questions from Siri

    /// A question asked through Siri before the app finished starting.
    private var pendingQuestion: (text: String, job: Job?)?

    /// Asks on the tech's behalf, in the job's own chat when there is one.
    /// Returns false when an answer is still being written.
    func ask(_ question: String, about job: Job?) -> Bool {
        guard let dbManager, dbManager.isReady else {
            pendingQuestion = (question, job)
            return true
        }
        guard !isGenerating else { return false }
        if let job, activeJob?.id != job.id { startJobChat(job) }
        send(question)
        return true
    }

    /// Called once the app is ready.
    func sendPendingQuestion() {
        guard let question = pendingQuestion else { return }
        pendingQuestion = nil
        _ = ask(question.text, about: question.job)
    }

    /// Dismisses the Complete/Skip buttons without completing (the tech can
    /// keep asking; the buttons return after the next answer).
    func dismissJobActions() {
        pendingJobCompletionMessageId = nil
    }

    private func refrigerant(for job: Job) -> String? {
        (try? dbManager?.allAssets())?.first { $0.assetTag == job.assetTag }?.specs.refrigerant
    }

    /// The model numbers its sources in the order it was given them; with a
    /// work-order briefing leading, SOURCE 1 is the briefing. Shift the
    /// citations onto the manual list the Sources sheet shows.
    private static func citationsForSheet(_ answer: AIService.Answer, briefingLed: Bool) -> AIService.Answer {
        guard briefingLed else { return answer }
        var answer = answer
        answer.sourcesUsed = answer.sourcesUsed.compactMap { $0 > 1 ? $0 - 1 : nil }
        return answer
    }

    /// A one-line parts-stock check for the job's required part, or nil.
    private func jobPartLine(_ job: Job) -> String? {
        guard let partNo = job.requiredPart, let dbManager,
              let part = try? dbManager.part(withNumber: partNo) else { return nil }
        let van = part.quantityOnHand
        let wh = part.warehouseQty ?? 0
        let status: String
        if van > 0 {
            status = "you've got \(van) on the van" + (wh > 0 ? " and \(wh) in the warehouse" : "") + " — you're set."
        } else if wh > 0 {
            status = "none on the van, but \(wh) in the warehouse — grab one before you roll out."
        } else {
            status = "none on the van or in the warehouse — this one needs a backorder."
        }
        return "\n\n🔧 Parts check — \(part.description) (\(part.partNumber)): \(status)"
    }

    /// Grounding context built from the work order itself: the reported
    /// problem plus recent service history for the asset.
    private func jobBriefing(_ job: Job) -> SearchResult {
        // Unit memory: the unit's recent service records, with the structured
        // detail written when past jobs were completed.
        var history = ""
        if let recs = try? dbManager?.serviceHistory(forAssetTag: job.assetTag), !recs.isEmpty {
            history = " Service history for this unit, newest first: " + recs.prefix(5).map { r in
                var line = "\(r.date)\(r.workOrder.map { " \($0)" } ?? "") by \(r.technician): \(r.summary)"
                if let code = r.faultCode { line += " Fault: \(code)." }
                if let readings = r.readings, !readings.isEmpty { line += " Readings: \(readings.joined(separator: ", "))." }
                if let cause = r.cause { line += " Cause: \(cause)" + (cause.hasSuffix(".") ? "" : ".") }
                if let fix = r.fix { line += " Fix: \(fix)" + (fix.hasSuffix(".") ? "" : ".") }
                return line
            }.joined(separator: " | ")
        }
        // Procedural memory: what has fixed this fault on this model before.
        if let experience = jobExperience(job) {
            history += " " + experience.promptText
        }
        // The refrigerant lets the calculator tool pick the right PT data
        // without the tech having to say it.
        let refrigerant = refrigerant(for: job).map { ", charged with \($0)" } ?? ""
        let text = "\(job.workOrderNumber) (\(job.priority) priority). Asset: \(job.assetName) \(job.assetTag), a \(job.assetModel)\(refrigerant). Reported problem: \(job.reported)\(history)"
        return SearchResult(
            chunkId: "wo::\(job.id)",
            manualTitle: "Work order \(job.workOrderNumber)",
            section: "Reported issue & history",
            page: 0,
            text: text,
            distance: nil
        )
    }

    private func top5(_ pool: [RankedSearchResult], mode: SearchMode) -> [RankedSearchResult] {
        Array(pool
            .sorted {
                let a = mode.rank(of: $0) ?? Int.max
                let b = mode.rank(of: $1) ?? Int.max
                if a != b { return a < b }
                return $0.hybridRank < $1.hybridRank
            }
            .prefix(5))
    }

    /// True while an answer is being generated. Sending waits for it: two
    /// MLX generations at once share the GPU and both slow down.
    private(set) var isGenerating = false
    private var sendSeq = 0
    /// Post-answer knowledge writes (fix check, remembered facts). Chained one
    /// after another and never cancelled, so a reported fix is never lost.
    private var knowledgeTask: Task<Void, Never>?
    /// Post-answer extras (chip refresh, AI follow-ups, auto-compaction).
    /// Cancelled by the next send: the next question comes first.
    private var chipsTask: Task<Void, Never>?
    /// When the current answer's first token appeared (latency log).
    private var firstTokenAt: Date?
    /// The answer being generated (cancelled by Reset).
    private var answerTask: Task<Void, Never>?
    /// Bumped by Reset. Every background writer captures it when it starts
    /// and drops its write if a reset happened meanwhile - otherwise a fix
    /// check, remembered fact or service record still in flight would land
    /// in the freshly reset demo.
    private var resetEpoch = 0

    /// Thermal state and memory footprint for the latency log: a phone that
    /// has been running the model for a while throttles, which slows every
    /// pass - the usual reason a later run feels slower than the first.
    static func deviceState() -> String {
        let thermal: String = switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "SERIOUS"
        case .critical: "CRITICAL"
        @unknown default: "unknown"
        }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let footprint = kr == KERN_SUCCESS ? "\(info.phys_footprint / 1_048_576)MB" : "?"
        return "thermal=\(thermal) footprint=\(footprint)"
    }

    /// Words that point back to earlier turns: such a message needs the
    /// router to fold the topic into its search query.
    private static func refersBack(_ text: String) -> Bool {
        let t = " " + text.lowercased().filter { $0.isLetter || $0 == " " } + " "
        return [" it ", " that ", " this ", " those ", " them ", " they ", " same ", " again ",
                " what about ", " how about ", " the other "].contains { t.contains($0) }
    }

    /// A follow-up that names its own subject (a fault code or a reading)
    /// and doesn't refer back can skip the router in a job or asset chat,
    /// where retrieval is already filtered to the unit's model.
    private static func isStandalone(_ text: String) -> Bool {
        (!SuggestionEngine.faultCodes(in: text).isEmpty || AgentTools.hasPressureReading(text)) && !refersBack(text)
    }

    /// Qwen re-reads the whole prompt on every pass, so its history is kept
    /// to the latest summary plus the last 6 turns: answer time stays flat
    /// instead of growing with every exchange.
    private static func capForQwen(_ turns: [AIService.ConversationTurn]) -> [AIService.ConversationTurn] {
        let summary = turns.filter(\.isSummary)
        let live = turns.filter { !$0.isSummary }
        return summary + live.suffix(6)
    }

    /// `fromSuggestion`: the kind of chip tapped, if any. App-written chips
    /// are self-contained (and already search-checked), so they skip the
    /// routing call.
    func send(_ text: String, fromSuggestion: Suggestion.Kind? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isGenerating, let dbManager else { return }
        let user = activeUser
        sendSeq += 1
        let seq = sendSeq
        // The new question takes priority over the previous answer's extras.
        chipsTask?.cancel()
        suggestionTask?.cancel()
        usageTask?.cancel()

        conversations[user, default: []].append(ChatMessage(role: .user, text: trimmed))
        isTyping = true
        isGenerating = true
        lastCompactionFreed = nil
        aiFollowUps[user] = nil  // they belonged to the previous answer

        // Captured now: the background work after the answer may run after
        // the tech has moved to another job.
        let backend = preferredBackend
        let model = assetContext?.model
        let job = activeJob
        let jobCode = job.flatMap { SuggestionEngine.faultCodes(in: $0.title + " " + $0.reported).first }
        let refrigerant = job.flatMap(refrigerant(for:))
        let started = Date()
        let epoch = resetEpoch
        var timings: [String] = []
        func lap(_ label: String, _ since: Date) { timings.append("\(label)=\(Int(Date().timeIntervalSince(since) * 1000))ms") }

        answerTask = Task {
            defer {
                // Every exit (answer, error, or a cancellation not caused by
                // Reset) clears the typing state; after Reset it is already clear.
                if epoch == resetEpoch {
                    isGenerating = false
                    isTyping = false
                    statusText = nil
                    liveToolCalls = []
                }
            }
            do {
                var history = self.history(from: Array((conversations[user] ?? []).dropLast())).turns
                if backend == .qwen { history = Self.capForQwen(history) }

                // Route: the router is a model call (~1-2 s), so it runs only
                // when the message really needs a topic folded in.
                let route: AIService.MessageRoute
                let routeStart = Date()
                if AIService.isSmallTalk(trimmed) {
                    route = .conversation
                    timings.append("route=smalltalk")
                } else if let kind = fromSuggestion, kind != .followUp || !Self.refersBack(trimmed) {
                    route = .search(query: trimmed)
                    timings.append("route=chip")
                } else if history.isEmpty && (trimmed.count > 24 || trimmed.contains(where: \.isNumber)) {
                    route = .search(query: trimmed)
                    timings.append("route=first")
                } else if model != nil && Self.isStandalone(trimmed) {
                    route = .search(query: trimmed)
                    timings.append("route=standalone")
                } else {
                    statusText = "Understanding your question…"
                    route = await AIService.route(trimmed, conversation: history)
                    lap("route", routeStart)
                }

                if case .conversation = route {
                    statusText = "Writing a reply…"
                    let answer = try await AIService.converse(
                        trimmed,
                        conversation: history,
                        preferredBackend: backend,
                        technician: user.displayName
                    )
                    guard epoch == resetEpoch, !Task.isCancelled else { return }
                    var bot = ChatMessage(role: .bot, text: answer.text)
                    bot.backend = answer.backend
                    bot.toolCalls = answer.toolCalls
                    conversations[user, default: []].append(bot)
                    isTyping = false
                    statusText = nil
                    contextDidChange()
                    lap("total", started)
                    print("[Latency] seq=\(seq) backend=\(backend.rawValue) \(timings.joined(separator: " ")) \(Self.deviceState())")
                    let hadMemory = answer.toolCalls.contains { $0.title == "Memory" }
                    let previous = knowledgeTask
                    knowledgeTask = Task {
                        await previous?.value
                        if fromSuggestion == nil && !hadMemory {
                            await rememberFacts(from: trimmed, user: user, botId: bot.id, epoch: epoch)
                        }
                    }
                    return
                }

                guard case .search(let searchQuery) = route else { return }

                statusText = "Searching your manuals…"
                var t = Date()
                let queryVector = try await EmbeddingService.shared.embedQuery(searchQuery)
                lap("embed", t)
                t = Date()
                let pool = try dbManager.rankedSearch(
                    queryVector: queryVector,
                    queryText: searchQuery,
                    assetModel: model
                )
                let tokens = Set(SearchTokenizer.tokens(from: searchQuery))
                let top = top5(pool, mode: mode)
                lap("search", t)

                // In a job chat, lead the context with the work-order briefing
                // (reported issue + recent service) so the answer is grounded
                // in this specific job, not just the manuals.
                t = Date()
                let briefing = job.map(jobBriefing)
                lap("briefing", t)
                if backend == .onDevice {
                    t = Date()
                    history = await fitToWindow(history, question: trimmed, workOrder: briefing, sources: top.map(\.result))
                    lap("fit", t)
                }

                statusText = "Reading sources & writing your answer…"
                streamingBotId = nil
                liveToolCalls = []
                firstTokenAt = nil
                var contextResults = top.map(\.result)
                if let briefing { contextResults.insert(briefing, at: 0) }
                let generationStart = Date()
                // detectFixes:false — the field-note check is a second serial
                // model call, so we defer it (below) and show the answer first.
                // onPartial streams the answer token by token into the bubble.
                let answer = Self.citationsForSheet(try await AIService.answerQuestion(
                    trimmed,
                    context: contextResults,
                    conversation: history,
                    preferredBackend: backend,
                    detectFixes: false,
                    // The enclosing Task already holds self strongly (and the
                    // engine lives for the app), so these capture it directly.
                    // Each callback checks the reset counter: tokens still arriving
                    // from an answer stopped by Reset must not re-create a bubble.
                    onStatus: { status in
                        Task { @MainActor in
                            // Status only shows before the first token lands.
                            guard epoch == self.resetEpoch, self.streamingBotId == nil else { return }
                            self.statusText = status
                        }
                    },
                    // Each hop is its own task, so one can land after the
                    // answer was finalized: only this send's callbacks, while
                    // it is still generating, may touch the chat.
                    onPartial: { partial in
                        Task { @MainActor in
                            guard epoch == self.resetEpoch, seq == self.sendSeq, self.isGenerating else { return }
                            self.streamPartial(partial, user: user, question: trimmed)
                        }
                    },
                    onToolCall: { activity in
                        Task { @MainActor in
                            guard epoch == self.resetEpoch, seq == self.sendSeq, self.isGenerating else { return }
                            self.liveToolCalls.append(activity)
                        }
                    },
                    technician: user.displayName,
                    refrigerant: refrigerant
                ), briefingLed: briefing != nil)
                // Reset (or a stop) while generating: write nothing back.
                guard epoch == resetEpoch, !Task.isCancelled else { return }
                if let first = firstTokenAt {
                    timings.append("firstToken=\(Int(first.timeIntervalSince(generationStart) * 1000))ms")
                }
                lap("generate", generationStart)

                // Surface any field note that reached the sources — including
                // one this tech saved themselves. (It used to require a
                // different author, which meant your own note never showed up
                // after you saved it.) The card labels the author, so a note
                // from another tech still reads as shared knowledge.
                let tip = top.first(where: { $0.result.isFieldNote })?.result

                // Job chat: append the agentic parts-stock check, and once the
                // scripted questions are done, invite the tech to close it out.
                var appendix = ""
                var offerCompletion = false
                if let job {
                    if let partLine = jobPartLine(job) { appendix += partLine }
                    let asked = (conversations[user] ?? []).filter(\.isUser).count
                    if asked >= (job.demoPrompts?.count ?? 0) {
                        appendix += "\n\nDoes that give you what you need to close out \(job.workOrderNumber)?"
                        offerCompletion = true
                    }
                }
                let finalText = answer.text + appendix

                // Finalize: fill in the retrieval payload on the streamed
                // bubble (or create it now if nothing streamed, e.g. OpenAI).
                // The raw per-mode answer is cached; any field-note
                // confirmation is appended later by detectAndSaveFix.
                let botId: UUID
                if let id = streamingBotId,
                   let idx = conversations[user]?.firstIndex(where: { $0.id == id }) {
                    conversations[user]?[idx].text = finalText
                    conversations[user]?[idx].rankedPool = pool
                    conversations[user]?[idx].queryTokens = tokens
                    conversations[user]?[idx].answers[mode] = answer
                    conversations[user]?[idx].appendix = appendix
                    conversations[user]?[idx].shownMode = mode
                    conversations[user]?[idx].tip = tip
                    conversations[user]?[idx].backend = answer.backend
                    conversations[user]?[idx].toolCalls = answer.toolCalls
                    botId = id
                } else {
                    var bot = ChatMessage(role: .bot, text: finalText)
                    bot.question = trimmed
                    bot.rankedPool = pool
                    bot.queryTokens = tokens
                    bot.answers[mode] = answer
                    bot.appendix = appendix
                    bot.shownMode = mode
                    bot.tip = tip
                    bot.backend = answer.backend
                    bot.toolCalls = answer.toolCalls
                    botId = bot.id
                    conversations[user, default: []].append(bot)
                }
                streamingBotId = nil
                liveToolCalls = []
                isTyping = false
                statusText = nil
                if offerCompletion { pendingJobCompletionMessageId = botId }
                lastSources[user] = top.map(\.result)
                contextDidChange()
                // Switched tech mid-answer: contextDidChange saved the new
                // tech's chat, so save the one this answer belongs to.
                if user != activeUser { persistChat(user) }
                lap("total", started)
                print("[Latency] seq=\(seq) backend=\(backend.rawValue) \(timings.joined(separator: " ")) \(Self.deviceState())")

                schedulePostAnswerWork(
                    seq: seq, epoch: epoch, user: user, question: trimmed, answer: answer, sources: top.map(\.result),
                    botId: botId, fromSuggestion: fromSuggestion != nil, model: model,
                    workOrder: job?.workOrderNumber, jobCode: jobCode, backend: backend)
                return
            } catch {
                // Stopped by Reset: the chat was already cleared, so no error bubble.
                guard epoch == resetEpoch, !(error is CancellationError) else { return }
                print("[ChatEngine] Error: \(error)")
                conversations[user, default: []].append(
                    ChatMessage(role: .bot, text: "Something went wrong: \(error.localizedDescription)")
                )
            }
        }
    }

    /// Work after an answer is on screen, split so none of it delays the next
    /// question: knowledge writes run in a chain that is never cancelled (a
    /// reported fix is never lost), and the chip extras are cancelled by the
    /// next send. Model calls that can't change anything are skipped.
    private func schedulePostAnswerWork(seq: Int, epoch: Int, user: DemoUser, question: String, answer: AIService.Answer,
                                       sources: [SearchResult], botId: UUID, fromSuggestion: Bool,
                                       model: String?, workOrder: String?, jobCode: String?,
                                       backend: AIService.ModelBackend) {
        let previous = knowledgeTask
        let knowledge = Task {
            await previous?.value  // the daemon serves one request at a time
            if AgentTools.mightReportFix(question) {
                await detectAndSaveFix(question: question, answer: answer.text, sources: sources, user: user,
                                       botId: botId, model: model, workOrder: workOrder, jobCode: jobCode, epoch: epoch)
            } else {
                print("[BG] fix check skipped (a question with no fix verb)")
            }
            // Facts: not for chip taps (app-written text), and not when the
            // model already saved one during the answer.
            if !fromSuggestion && !answer.toolCalls.contains(where: { $0.title == "Memory" }) {
                await rememberFacts(from: question, user: user, botId: botId, epoch: epoch)
            }
        }
        knowledgeTask = knowledge

        chipsTask = Task {
            await knowledge.value
            guard !Task.isCancelled, seq == sendSeq, epoch == resetEpoch, user == activeUser else { return }
            // After the fix check, so a saved note brings in the close-out chip.
            let chosen = await updateSuggestions()
            guard !Task.isCancelled, seq == sendSeq else { return }
            // AI follow-ups rank below every rule chip and only fill an empty
            // diagnose slot: skip the model call when they couldn't show.
            if SuggestionEngine.followUpsCouldShow(chosen) {
                let followUps = await AIService.suggestFollowUps(question: question, answer: answer.text, sources: sources)
                guard !Task.isCancelled, seq == sendSeq else { return }
                if !followUps.isEmpty {
                    aiFollowUps[user] = followUps
                    _ = await updateSuggestions()
                }
            }
            // Auto-compaction runs here, after the answer, never in front of
            // the next question. Qwen's history is capped instead.
            guard !Task.isCancelled, seq == sendSeq, backend == .onDevice, ContextMeter.autoCompactEnabled else { return }
            await updateContextUsage()
            if let usage = contextUsage, usage.fraction >= 0.75, canCompact {
                await compact()
            }
        }
    }

    /// Streams a partial (cumulative) answer into the chat: creates the bot
    /// bubble on the first token — replacing the typing indicator — then
    /// grows its text. Guards against out-of-order updates by only ever
    /// lengthening the text.
    private func streamPartial(_ text: String, user: DemoUser, question: String) {
        guard !text.isEmpty else { return }
        if let id = streamingBotId,
           let idx = conversations[user]?.firstIndex(where: { $0.id == id }) {
            if text.count > (conversations[user]?[idx].text.count ?? 0) {
                conversations[user]?[idx].text = text
            }
        } else {
            var bot = ChatMessage(role: .bot, text: text)
            bot.question = question
            // Tools run before the first token, so the bubble inherits them.
            bot.toolCalls = liveToolCalls
            liveToolCalls = []
            streamingBotId = bot.id
            firstTokenAt = Date()
            conversations[user, default: []].append(bot)
            isTyping = false
            statusText = nil
        }
    }

    /// Runs after the answer is displayed: a second, deferred model call that
    /// checks whether the tech reported a novel fix. On a hit it embeds and
    /// saves the note, then appends the sync confirmation to the already-
    /// visible bubble — so the answer never waits on this extra call.
    private func detectAndSaveFix(question: String, answer: String, sources: [SearchResult], user: DemoUser, botId: UUID,
                                  model assetModel: String?, workOrder: String?, jobCode: String?, epoch: Int) async {
        guard let dbManager,
              let noteText = await AIService.detectNovelFix(latestMessage: question, assistantAnswer: answer, sources: sources)
        else { return }
        do {
            let noteVector = try await EmbeddingService.shared.embedDocument(noteText)
            let model = assetModel ?? "General"

            // Team memory, consolidated on write: is this new, a repeat of a
            // note the team already has, or a correction of one?
            let nearest = dbManager.nearestFieldNotes(to: noteVector).filter { $0.distance < 0.5 }.map(\.note)
            let records = model == "General" ? [] : ((try? dbManager.serviceHistory(forAssetModel: model)) ?? [])
            let notes = (try? dbManager.recentFieldNotes(forAssetModel: model == "General" ? nil : model, limit: 100)) ?? []
            let codeHint = SuggestionEngine.faultCodes(in: noteText).first ?? jobCode
            let known = ExperienceMemory.knownCategories(faultCode: codeHint, records: records, notes: notes)
            let decision = await AIService.consolidateNote(noteText, against: nearest, knownCategories: known)
            guard epoch == resetEpoch, !Task.isCancelled else { return }  // reset meanwhile: save nothing
            let match = decision.flatMap { d in nearest.indices.contains(d.existingNote - 1) ? nearest[d.existingNote - 1] : nil }

            let outcome: String
            if decision?.action == "same", let match {
                // A second tech hitting the same fix is a confirmation, not a
                // duplicate: it raises the existing note's rank for everyone.
                if match.author != user.displayName {
                    try dbManager.voteOnFieldNote(id: match.id, technician: user.displayName, worked: true)
                    outcome = "\n\nThat matches \(match.author)'s field note, so I've added your confirmation instead of saving a duplicate. It now ranks higher for everyone."
                } else {
                    outcome = "\n\nYou already have a field note for this fix, so I didn't save a duplicate."
                }
            } else {
                func value(_ s: String?) -> String? {
                    guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
                    return t
                }
                let replaces = decision?.action == "replaces" ? match : nil
                let note = FieldNote(
                    id: "note::\(UUID().uuidString)",
                    text: noteText,
                    author: user.displayName,
                    assetModel: model,
                    createdAt: ISO8601DateFormatter().string(from: Date()),
                    supersedes: replaces?.id,
                    faultCode: value(decision?.faultCode) ?? codeHint,
                    causeCategory: value(decision?.causeCategory),
                    workOrder: workOrder
                )
                try dbManager.saveFieldNote(note, embedding: noteVector)
                if let replaces {
                    try dbManager.supersedeFieldNote(replaces.id, by: note.id)
                    outcome = "\n\nI've saved your fix and marked it as replacing \(replaces.author == user.displayName ? "your" : replaces.author + "'s") earlier note on this, which drops out of search but stays on record."
                } else {
                    outcome = Self.savedNoteConfirmation
                }
            }
            answerableCache = [:]  // a new or re-ranked note can change what's answerable
            if let idx = conversations[user]?.firstIndex(where: { $0.id == botId }) {
                conversations[user]?[idx].savedNote = true
                conversations[user]?[idx].noteMessage = outcome
                conversations[user]?[idx].text += outcome
            }
            persistChat(user)
        } catch {
            print("[ChatEngine] Field-note save failed: \(error)")
        }
    }

    /// Sources-sheet mode switch: re-sorts that message's pool and
    /// re-runs the LLM with the new top-5 unless already cached. The
    /// chat bubble updates to the new mode's answer.
    func setMode(_ newMode: SearchMode, for messageId: UUID) {
        guard !isGenerating else { return }
        mode = newMode
        let user = activeUser
        guard let idx = conversations[user]?.firstIndex(where: { $0.id == messageId }),
              let msg = conversations[user]?[idx], !msg.isUser, !msg.rankedPool.isEmpty else { return }

        // The app's own lines (parts check, close-out, saved-note outcome)
        // belong to the exchange, not to one mode's answer.
        let suffix = msg.appendix + (msg.savedNote ? (msg.noteMessage.isEmpty ? Self.savedNoteConfirmation : msg.noteMessage) : "")

        if let cached = msg.answers[newMode] {
            conversations[user]?[idx].text = cached.text + suffix
            conversations[user]?[idx].shownMode = newMode
            conversations[user]?[idx].backend = cached.backend
            conversations[user]?[idx].toolCalls = cached.toolCalls
            return
        }

        isRerunning = true
        isGenerating = true  // a new question waits: two generations at once both slow down
        let epoch = resetEpoch
        // Built now, from the chat as it is: the turns before this answer's
        // question. Same grounding as the original send in a job chat.
        let history = self.history(from: Array((conversations[user] ?? []).prefix(max(0, idx - 1)))).turns
        let job = activeJob
        let briefing = job.map(jobBriefing)
        let refrigerant = job.flatMap(refrigerant(for:))
        let backend = preferredBackend
        // Stored so Reset cancels it like any answer.
        answerTask = Task {
            defer {
                if epoch == resetEpoch {
                    isGenerating = false
                    isRerunning = false
                }
            }
            do {
                let top = top5(msg.rankedPool, mode: newMode)
                // A mode switch only re-ranks and re-answers; the field note
                // was already detected and saved on the original send, so skip
                // fix detection here and re-attach the same confirmation.
                let answer = Self.citationsForSheet(try await AIService.answerQuestion(
                    msg.question,
                    context: (briefing.map { [$0] } ?? []) + top.map(\.result),
                    conversation: history,
                    preferredBackend: backend,
                    detectFixes: false,
                    technician: user.displayName,
                    refrigerant: refrigerant
                ), briefingLed: briefing != nil)
                // Re-find the message: the chat may have changed meanwhile.
                guard epoch == resetEpoch,
                      let idx = conversations[user]?.firstIndex(where: { $0.id == messageId }) else { return }
                conversations[user]?[idx].answers[newMode] = answer
                conversations[user]?[idx].shownMode = newMode
                conversations[user]?[idx].text = answer.text + suffix
                conversations[user]?[idx].backend = answer.backend
                conversations[user]?[idx].toolCalls = answer.toolCalls
            } catch {
                print("[ChatEngine] Mode re-run error: \(error)")
            }
        }
    }

    /// Warms the Qwen MLX model at launch (and on switching to it in Settings) so
    /// the first question pays no download/load cost.
    func prewarmQwenIfNeeded() {
        guard AIService.ModelBackend.preferred == .qwen, !qwenReady else { return }
        qwenLoadError = nil
        Task {
            do {
                try await QwenLLMService.shared.load { update in
                    Task { @MainActor in
                        // Callback fires ~10×/s; only publish real changes.
                        if self.qwenStatus != update.message { self.qwenStatus = update.message }
                        if self.qwenProgress != update.fraction { self.qwenProgress = update.fraction }
                    }
                }
                qwenReady = true
                refreshContextUsage()  // Qwen's tokenizer now gives exact counts
            } catch {
                // Leave qwenReady false so a retry re-attempts the load;
                // answers meanwhile fall back to the Foundation model.
                print("[ChatEngine] Qwen prewarm failed: \(error)")
                qwenLoadError = "\(QwenLLMService.displayName) couldn't load — answers will use the Foundation model."
            }
            qwenStatus = nil
            qwenProgress = nil
        }
    }

    /// Settings → Reset demo to defaults. Stops everything in flight
    /// first (so nothing can write into the reset demo), wipes the demo data
    /// and memories, and only then refreshes what the screens show.
    func resetDemo() {
        // 1. Stop in-flight work and fence late writers.
        resetEpoch += 1
        sendSeq += 1
        answerTask?.cancel()
        knowledgeTask?.cancel()
        chipsTask?.cancel()
        suggestionTask?.cancel()
        usageTask?.cancel()
        knowledgeTask = nil
        chipsTask = nil
        isGenerating = false
        isTyping = false
        isRerunning = false
        isCompacting = false
        statusText = nil
        liveToolCalls = []
        streamingBotId = nil

        JobClock.shared.stop()

        // 2. Wipe chats, memories and runtime choices.
        conversations = [:]
        chatKeys = [:]
        ChatStore.deleteAll()
        for tech in DemoUser.allCases {
            TechMemoryStore.clear(tech.displayName)
            ObservedProfileStore.set(nil, for: tech.displayName)
        }
        lastSources = [:]
        aiFollowUps = [:]
        answerableCache = [:]
        lastCompactionFreed = nil
        assetContext = nil
        activeJob = nil
        pendingJobCompletionMessageId = nil
        mode = .hybrid

        // 3. Re-seed the demo data (work orders, history, parts, assets) and
        // clear field notes - BEFORE recomputing chips, ring and profile,
        // which used to read the old data.
        do {
            try dbManager?.resetToSeed()
        } catch {
            print("[ChatEngine] Reset of demo data failed: \(error)")
        }
        QwenLLMService.releaseCachedMemory()

        // 4. Refresh everything derived from the (now reset) data.
        contextDidChange()
    }
}
