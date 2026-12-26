import Foundation

// Agent memory, in the usual four kinds:
//   working    - the live conversation + compaction summaries (ChatEngine)
//   episodic   - job chats that survive restarts (ChatStore) and completed
//                jobs written into the unit's synced service history
//   semantic   - shared field notes the team confirms, disputes and
//                supersedes (DatabaseManager), plus per-tech facts
//                (TechMemoryStore)
//   procedural - what has fixed a fault before, counted across past jobs
//                (ExperienceMemory)

// MARK: - Job chats (episodic)

/// The persisted shape of a chat message. The retrieval payload (ranked
/// pool, per-mode answers) is not kept: a restored answer keeps its text,
/// tool cards and saved-note state, but its Sources sheet is gone.
struct StoredMessage: Codable {
    var role: String
    var text: String
    var toolCalls: [ToolActivity] = []
    var compactedTurns: Int = 0
    var savedNote: Bool = false
}

extension ChatMessage {
    var stored: StoredMessage {
        let r: String
        switch role {
        case .user: r = "user"
        case .bot: r = "bot"
        case .compaction: r = "compaction"
        }
        return StoredMessage(role: r, text: text, toolCalls: toolCalls,
                             compactedTurns: compactedTurns, savedNote: savedNote)
    }

    init(stored: StoredMessage) {
        let role: Role = switch stored.role {
        case "user": .user
        case "compaction": .compaction
        default: .bot
        }
        self.init(role: role, text: stored.text)
        toolCalls = stored.toolCalls
        compactedTurns = stored.compactedTurns
        savedNote = stored.savedNote
    }
}

/// Chats saved on the device per tech and per work order (or "general"),
/// so reopening a job picks up where the tech left off. Local rather than
/// synced: a chat stored on the work-order document would be overwritten by
/// every checklist tick, and the durable outcome of a job is synced anyway
/// as its service record.
enum ChatStore {
    private static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Chats", isDirectory: true)
    }

    private static func url(user: String, key: String) -> URL {
        let safe = key.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }
        return root.appendingPathComponent(user, isDirectory: true)
            .appendingPathComponent(String(safe) + ".json")
    }

    static func load(user: String, key: String) -> [ChatMessage] {
        let file = url(user: user, key: key)
        guard let data = try? Data(contentsOf: file) else { return [] }
        do {
            return try JSONDecoder().decode([StoredMessage].self, from: data).map(ChatMessage.init(stored:))
        } catch {
            // The caller saves right after loading; without this an
            // undecodable chat (e.g. after a format change) would be
            // silently replaced by an empty one.
            setAside(file, error: error)
            return []
        }
    }

    static func save(_ messages: [ChatMessage], user: String, key: String) {
        let file = url(user: user, key: key)
        guard !messages.isEmpty else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(messages.map(\.stored)).write(to: file, options: .atomic)
        } catch {
            print("[ChatStore] Save failed: \(error)")
        }
    }

    static func deleteAll() {
        try? FileManager.default.removeItem(at: root)
    }
}

/// Moves a file that no longer decodes out of the way (kept beside it as
/// `.corrupt`, which nothing reads) so the next save can't destroy it.
private func setAside(_ file: URL, error: any Error) {
    let backup = file.deletingPathExtension().appendingPathExtension("corrupt")
    try? FileManager.default.removeItem(at: backup)
    try? FileManager.default.moveItem(at: file, to: backup)
    print("[Memory] Couldn't decode \(file.lastPathComponent), kept as \(backup.lastPathComponent): \(error)")
}

// MARK: - Tech memory (semantic, personal)

struct MemoryFact: Codable, Identifiable, Hashable, Sendable {
    var id = UUID()
    var text: String
    var createdAt = Date()
}

/// Lasting facts about each technician, written by the model through its
/// `rememberFact` tool and shown (and deletable) in Settings. Lock-guarded
/// because the tool runs off the main actor.
enum TechMemoryStore {
    private static let lock = NSLock()

    private static func url(_ technician: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TechMemory", isDirectory: true)
            .appendingPathComponent(technician + ".json")
    }

    static func facts(for technician: String) -> [MemoryFact] {
        lock.withLock { read(technician) }
    }

    /// Adds a fact unless an identical one is already stored.
    @discardableResult
    static func add(_ text: String, for technician: String) -> Bool {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        return lock.withLock {
            var facts = read(technician)
            guard !facts.contains(where: { $0.text.lowercased() == clean.lowercased() }) else { return false }
            facts.append(MemoryFact(text: clean))
            write(facts, technician)
            return true
        }
    }

    static func remove(_ id: UUID, for technician: String) {
        lock.withLock {
            write(read(technician).filter { $0.id != id }, technician)
        }
    }

    static func clear(_ technician: String) {
        lock.withLock { write([], technician) }
    }

    private static func read(_ technician: String) -> [MemoryFact] {
        let file = url(technician)
        guard let data = try? Data(contentsOf: file) else { return [] }
        do {
            return try JSONDecoder().decode([MemoryFact].self, from: data)
        } catch {
            // The next add would otherwise overwrite every stored fact.
            setAside(file, error: error)
            return []
        }
    }

    private static func write(_ facts: [MemoryFact], _ technician: String) {
        let file = url(technician)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(facts).write(to: file, options: .atomic)
    }
}

// MARK: - Experience (procedural)

/// What has fixed a fault code on an equipment model before, counted
/// across the team's completed jobs and field notes.
struct Experience: Sendable, Equatable {
    struct Cause: Sendable, Equatable {
        let label: String
        let count: Int
        let latestDate: String
        let latestTech: String
        let latestFix: String?
    }

    let faultCode: String
    let assetModel: String
    let causes: [Cause]

    var total: Int { causes.reduce(0) { $0 + $1.count } }

    /// The block given to the model in the job briefing.
    var promptText: String {
        let list = causes.map { c in
            let fix = c.latestFix.map { ": \($0)" } ?? ""
            return "\(c.label) ×\(c.count) (latest \(c.latestDate) by \(c.latestTech)\(fix))"
        }.joined(separator: "; ")
        // Only claim a "most frequent" cause when one actually leads: with a
        // tie, Qwen picked one at random and contradicted itself turn to turn.
        let lead: String
        if causes.count > 1, causes[0].count > causes[1].count {
            lead = "\(causes[0].label) is the most frequent cause (\(causes[0].count) of \(total)): suggest checking it first."
        } else if causes.count > 1 {
            lead = "No single cause leads yet (each seen equally often): suggest checking all of them, most recent first."
        } else {
            lead = "Suggest checking this cause first."
        }
        return "Team experience - what fixed \(faultCode) on the \(assetModel) in \(total) past job\(total == 1 ? "" : "s"): \(list). \(lead)"
    }
}

enum ExperienceMemory {
    /// Groups past fixes for `faultCode` by their canonical cause.
    /// `records` should already be limited to units of `assetModel`.
    static func build(faultCode: String, assetModel: String,
                      records: [ServiceRecord], notes: [FieldNote]) -> Experience? {
        let code = faultCode.uppercased()
        struct Evidence { let label: String; let date: String; let tech: String; let fix: String? }
        var evidence: [Evidence] = []

        let fromRecords = records.filter { $0.faultCode?.uppercased() == code }
        for r in fromRecords {
            guard let label = (r.causeCategory ?? r.cause)?.trimmingCharacters(in: .whitespaces), !label.isEmpty else { continue }
            evidence.append(Evidence(label: label, date: r.date, tech: r.technician, fix: r.fix))
        }
        // Notes add incidents not already recorded as a completed job, and
        // only ones the team hasn't rejected or replaced.
        let recordedJobs = Set(fromRecords.compactMap(\.workOrder))
        for n in notes where n.faultCode?.uppercased() == code && n.assetModel == assetModel
            && n.supersededBy == nil && n.trust >= 0 && !(n.workOrder.map(recordedJobs.contains) ?? false) {
            guard let label = n.causeCategory, !label.isEmpty else { continue }
            evidence.append(Evidence(label: label, date: String(n.createdAt.prefix(10)), tech: n.author, fix: n.text))
        }
        guard !evidence.isEmpty else { return nil }

        // Group on the canonical label (the extraction step reuses existing
        // labels verbatim, so exact matching is enough).
        var groups: [String: [Evidence]] = [:]
        var order: [String] = []
        for e in evidence {
            let key = e.label.lowercased()
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(e)
        }
        let causes = order.map { key -> Experience.Cause in
            let items = groups[key]!.sorted { $0.date > $1.date }
            return Experience.Cause(label: items[0].label, count: items.count, latestDate: items[0].date,
                                    latestTech: items[0].tech, latestFix: items[0].fix)
        }.sorted { $0.count != $1.count ? $0.count > $1.count : $0.latestDate > $1.latestDate }
        return Experience(faultCode: code, assetModel: assetModel, causes: causes)
    }

    /// Canonical labels already used for this fault, so new extractions
    /// reuse them instead of inventing synonyms.
    static func knownCategories(faultCode: String?, records: [ServiceRecord], notes: [FieldNote]) -> [String] {
        guard let code = faultCode?.uppercased() else { return [] }
        var seen = Set<String>()
        let labels = records.filter { $0.faultCode?.uppercased() == code }.compactMap(\.causeCategory)
            + notes.filter { $0.faultCode?.uppercased() == code }.compactMap(\.causeCategory)
        return labels.filter { seen.insert($0.lowercased()).inserted }
    }
}

// MARK: - Observed profile (learned from activity)

/// What the app has *noticed* about a tech from their work, as opposed to
/// facts they stated: jobs, equipment, recurring questions, shared notes.
/// Computed from data, so it can't be wrong in the way a model-written
/// memory can, and it changes as they work.
struct TechActivity: Equatable, Sendable {
    struct Count: Equatable, Sendable, Identifiable {
        let name: String
        let count: Int
        var id: String { name }
    }

    var jobsAssigned = 0
    var jobsCompleted = 0
    /// e.g. "WO-4821 · EEV harness chafed"
    var latestCompleted: String?
    var models: [Count] = []
    var topics: [Count] = []
    var questionsAsked = 0
    var notesShared = 0
    /// Teammates who confirmed this tech's notes.
    var confirmedBy: [String] = []

    var isEmpty: Bool { jobsAssigned == 0 && questionsAsked == 0 && notesShared == 0 }

    /// Shown to the model alongside the stated facts.
    var promptLine: String? {
        var parts: [String] = []
        if jobsAssigned > 0 { parts.append("has completed \(jobsCompleted) of \(jobsAssigned) assigned jobs") }
        if let top = models.first { parts.append("works mostly on the \(top.name) (\(top.count) job\(top.count == 1 ? "" : "s"))") }
        if !topics.isEmpty { parts.append("asks most about \(topics.prefix(3).map(\.name).joined(separator: ", "))") }
        if notesShared > 0 {
            parts.append("has shared \(notesShared) field note\(notesShared == 1 ? "" : "s")"
                + (confirmedBy.isEmpty ? "" : ", confirmed by \(confirmedBy.joined(separator: " and "))"))
        }
        return parts.isEmpty ? nil : "Observed from their work: " + parts.joined(separator: "; ") + "."
    }

    /// Topics counted at most once per question.
    static let topicWords: [(label: String, keys: [String])] = [
        ("superheat", ["superheat"]), ("subcooling", ["subcool"]), ("refrigerant charge", ["charge", "refrigerant"]),
        ("fault codes", []), ("expansion valve", ["eev", "expansion valve", "txv"]), ("sensors", ["sensor"]),
        ("capacitors", ["capacitor"]), ("contactors", ["contactor"]), ("belts", ["belt"]), ("filters", ["filter"]),
        ("airflow", ["airflow", "cfm"]), ("leaks", ["leak"]), ("compressor", ["compressor"]), ("coils", ["coil"]),
    ]

    static func build(technician: String, jobs: [Job], records: [ServiceRecord],
                      notes: [FieldNote], questions: [String]) -> TechActivity {
        var a = TechActivity()
        let mine = jobs.filter { $0.assignedTo == technician }
        a.jobsAssigned = mine.count
        a.jobsCompleted = mine.filter { $0.status == "Completed" }.count
        a.models = counts(mine.map(\.assetModel)).prefix(2).map { $0 }
        if let r = records.filter({ $0.technician == technician }).max(by: { $0.date < $1.date }) {
            a.latestCompleted = [r.workOrder, r.causeCategory ?? String(r.summary.prefix(40))].compactMap(\.self).joined(separator: " · ")
        }
        a.questionsAsked = questions.count
        var topicHits: [String] = []
        for q in questions.map({ $0.lowercased() }) {
            for (label, keys) in topicWords {
                let hit = keys.isEmpty ? !SuggestionEngine.faultCodes(in: q.uppercased()).isEmpty : keys.contains { q.contains($0) }
                if hit { topicHits.append(label) }
            }
        }
        // A topic needs at least two questions to count as a pattern.
        a.topics = counts(topicHits).filter { $0.count >= 2 }.prefix(3).map { $0 }
        let shared = notes.filter { $0.author == technician }
        a.notesShared = shared.count
        var seen = Set<String>()
        a.confirmedBy = shared.flatMap { $0.confirmedBy ?? [] }.filter { $0 != technician && seen.insert($0).inserted }
        return a
    }

    private static func counts(_ items: [String]) -> [Count] {
        var c: [String: Int] = [:]
        var order: [String] = []
        for i in items { if c[i] == nil { order.append(i) }; c[i, default: 0] += 1 }
        return order.map { Count(name: $0, count: c[$0]!) }.sorted { $0.count > $1.count }
    }
}

/// The latest observed-profile line per tech, read when building prompts
/// (AIService runs off the main actor, so it can't ask ChatEngine).
enum ObservedProfileStore {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lines: [String: String] = [:]

    static func set(_ line: String?, for technician: String) {
        lock.withLock { lines[technician] = line }
    }

    static func line(for technician: String) -> String? {
        lock.withLock { lines[technician] }
    }
}

extension ChatStore {
    /// Every question a tech has asked across their saved chats.
    static func allQuestions(user: String) -> [String] {
        let dir = root.appendingPathComponent(user, isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.flatMap { file -> [String] in
            guard let data = try? Data(contentsOf: file),
                  let stored = try? JSONDecoder().decode([StoredMessage].self, from: data) else { return [] }
            return stored.filter { $0.role == "user" }.map(\.text)
        }
    }
}
