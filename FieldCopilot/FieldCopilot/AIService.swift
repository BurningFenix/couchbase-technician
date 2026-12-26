import Foundation
import FoundationModels

enum AIService {
    /// OpenAI model used for the cloud answer mode.
    static let openAIModel = "gpt-5.1"

    enum ModelBackend: String, Sendable {
        case onDevice
        case qwen
        case openAI

        /// The user's Settings choice; the Foundation model is the default.
        static var preferred: ModelBackend {
            let stored = UserDefaults.standard.string(forKey: "modelBackend") ?? ModelBackend.onDevice.rawValue
            let backend = ModelBackend(rawValue: stored) ?? .onDevice
            if backend == .openAI && !AIConfig.hasOpenAIKey { return .onDevice }
            return backend
        }
    }

    struct Answer: Sendable {
        var text: String
        /// 1-based indices into the context array of the sources the
        /// model reports its answer is based on.
        var sourcesUsed: [Int]
        /// The backend that actually generated this answer (may differ
        /// from the requested one if the cloud call failed).
        var backend: ModelBackend
        /// Non-nil when the technician's message reported a fix the
        /// sources don't cover: a note worth saving for other techs.
        var novelFixNote: String?
        /// Tools the agent called while producing this answer.
        var toolCalls: [ToolActivity] = []
    }

    struct ConversationTurn: Sendable {
        var isUser: Bool
        var text: String
        /// A compaction summary standing in for older turns.
        var isSummary = false
    }

    // On-device schemas stay SMALL: the beta guided-generation daemon is
    // reliable with the original two-field shape but can stall on larger
    // schemas, so answer and fix-detection run as two separate calls.
    @Generable(description: "An answer to a technician's question with the sources it is based on")
    struct CitedAnswer {
        @Guide(description: "The answer to the question, citing manual name, section, and page. Concise and practical.")
        var answer: String

        @Guide(description: "The 1-based numbers of the SOURCE blocks the answer is actually based on. Only include sources whose content directly supports the answer.")
        var sourcesUsed: [Int]
    }

    @Generable(description: "Classification of whether a technician message reports a newly discovered fix")
    struct FixCheck {
        @Guide(description: "true ONLY when the technician's message reports a fix or root cause they discovered themselves in the field that the listed sources do not cover. false for questions or symptom reports.")
        var reportsNovelFix: Bool

        @Guide(description: "When reportsNovelFix is true: a concise 1-3 sentence field note describing the symptom, root cause, and fix, written to help other technicians. Empty string otherwise.")
        var novelFixNote: String
    }

    // MARK: - Message routing

    enum MessageRoute: Sendable {
        /// Chat that needs no manual lookup (greeting, thanks, banter).
        case conversation
        /// Needs retrieval; query is the message rewritten to stand alone
        /// (follow-ups get the conversation topic folded in).
        case search(query: String)
    }

    @Generable(description: "Routing decision for one technician chat message")
    struct RouteDecision {
        @Guide(description: "conversation: a greeting, thanks, acknowledgment, or small talk that needs no manual lookup. search: a technical question or follow-up, OR the technician reporting a symptom, an observation, or a fix they made in the field - anything that should be checked against the manuals.", .anyOf(["conversation", "search"]))
        var kind: String

        @Guide(description: "For a search: the message rewritten as one self-contained search query, folding in the equipment model and topic from the conversation when it is a follow-up. Empty string for conversation.")
        var searchQuery: String
    }

    /// Classifies a message before any retrieval runs. Fail-soft: on any
    /// error the message is treated as a search (today's behavior).
    static func route(_ message: String, conversation: [ConversationTurn]) async -> MessageRoute {
        // If routing fails, search with the previous question folded in, so a
        // follow-up like "and what about F04?" keeps its topic.
        let fallback: MessageRoute = {
            guard let previous = conversation.last(where: { $0.isUser && !$0.isSummary })?.text else { return .search(query: message) }
            return .search(query: previous + " " + message)
        }()
        guard SystemLanguageModel.default.availability == .available else {
            return fallback
        }

        var historyBlock = ""
        if !conversation.isEmpty {
            historyBlock = "Recent conversation:\n"
            for turn in conversation.suffix(4) {
                let speaker = turn.isSummary ? "Summary" : (turn.isUser ? "Technician" : "Assistant")
                historyBlock += "\(speaker): \(turn.text.prefix(200))\n"
            }
            historyBlock += "\n"
        }

        let instructions = routerInstructions
        let prompt = "\(historyBlock)Technician's message: \(message)"

        do {
            // Healthy routes take ~1 s; a stalled daemon shouldn't hold the
            // answer for long when a fallback query is ready.
            let decision = try await withDeadline(seconds: 8, timeoutError: AIError.generationTimedOut) {
                let session = LanguageModelSession(instructions: instructions)
                let response = try await session.respond(
                    to: prompt,
                    generating: RouteDecision.self,
                    options: GenerationOptions(samplingMode: .greedy)
                )
                return (response.content.kind, response.content.searchQuery)
            }
            print("[AIService] Route: \(decision.0), query: \(decision.1)")
            if decision.0 == "conversation" { return .conversation }
            let query = decision.1.trimmingCharacters(in: .whitespacesAndNewlines)
            return .search(query: query.isEmpty ? message : query)
        } catch {
            print("[AIService] Router skipped (\(error))")
            return fallback
        }
    }

    static var foundationAvailable: Bool { SystemLanguageModel.default.availability == .available }

    static let routerInstructions = """
    You route one technician chat message for a field-service assistant that can search equipment manuals. \
    Classify the message and, when a manual lookup is needed, produce one self-contained search query.
    """

    /// Loads the on-device model before the tech hits Send (cold first calls
    /// measured ~1.5 s vs ~0.4 s warm). Throttled; fire-and-forget.
    @MainActor static func prewarmFoundation() {
        guard SystemLanguageModel.default.availability == .available else { return }
        if let last = lastPrewarm, Date().timeIntervalSince(last) < 20 { return }
        lastPrewarm = Date()
        LanguageModelSession(instructions: routerInstructions).prewarm()
    }
    @MainActor private static var lastPrewarm: Date?

    /// Greetings and thanks need no routing call: a closed vocabulary, no
    /// question, no digits. "ok swapped the contactor" is NOT small talk.
    static func isSmallTalk(_ message: String) -> Bool {
        let allowed: Set<String> = ["hi", "hello", "hey", "thanks", "thank", "you", "ok", "okay", "cool", "great",
                                    "got", "it", "bye", "cheers", "perfect", "awesome", "nice", "much", "so", "good", "morning"]
        guard !message.contains("?"), !message.contains(where: \.isNumber) else { return false }
        let words = message.lowercased().split(whereSeparator: { !$0.isLetter })
        return !words.isEmpty && words.count <= 4 && words.allSatisfy { allowed.contains(String($0)) }
    }

    /// Direct conversational reply - no retrieval, no citations.
    static func converse(
        _ message: String,
        conversation: [ConversationTurn],
        preferredBackend: ModelBackend = .onDevice,
        technician: String? = nil,
        onToolCall: (@Sendable (ToolActivity) -> Void)? = nil
    ) async throws -> Answer {
        // Small talk needs only recent context (the same window the router sees).
        let historyBlock = historyBlock(for: Array(conversation.suffix(4)))
        let toolLog = ToolCallLog { onToolCall?($0) }
        let offerRemember = technician != nil && AgentTools.statesLastingFact(message)

        let base = """
        You are Field Assist, a friendly assistant built into the FieldCopilot app for HVAC field technicians. \
        Reply briefly and naturally. When the technician asks a technical question you can search their synced \
        equipment manuals and shared field notes, so you may mention that ability when it helps.
        """
        // Only a model that is given the memory tool is told about it.
        let withTool = base + """
         When the technician tells you something lasting about themselves (a preference, their experience, kit they \
        do or don't carry), save it with the rememberFact tool and confirm briefly.
        """
        let instructions = offerRemember ? withTool : base
        let prompt = "\(profileBlock(for: technician))\(historyBlock)Technician's message: \(message)"

        // Qwen gets no memory tool (whether it called it was random: 1 or 2
        // passes); the background pass after the reply saves the fact.
        if preferredBackend == .qwen {
            do {
                let text = try await QwenLLMService.shared.generate(
                    instructions: offerRemember ? base + " " + answerAutoMemory : base, prompt: prompt, maxTokens: 200)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                // An empty reply (e.g. cut off mid-<think>) falls through
                // to the Foundation model rather than an empty bubble.
                if !text.isEmpty {
                    return Answer(text: text, sourcesUsed: [], backend: .qwen, novelFixNote: nil, toolCalls: toolLog.all)
                }
            } catch {
                // A reply stopped by Reset must not fall through to another model.
                if error is CancellationError || Task.isCancelled { throw error }
                print("[AIService] Qwen reply failed (\(error)), falling back")
            }
        }

        if preferredBackend == .openAI,
           let cloud = try? await openAIConverse(instructions: instructions, prompt: prompt) {
            return cloud
        }

        guard SystemLanguageModel.default.availability == .available else {
            throw AIError.modelUnavailable
        }

        let text = try await withDeadline(seconds: 45, timeoutError: AIError.generationTimedOut) {
            let tools: [any Tool] = (offerRemember ? technician : nil).map { [AgentTools.RememberTool(technician: $0, log: toolLog)] } ?? []
            let session = LanguageModelSession(tools: tools, instructions: instructions)
            let response = try await session.respond(to: prompt, options: GenerationOptions(samplingMode: .greedy))
            return response.content
        }
        return Answer(text: text, sourcesUsed: [], backend: .onDevice, novelFixNote: nil, toolCalls: toolLog.all)
    }

    private static func openAIConverse(instructions: String, prompt: String) async throws -> Answer {
        guard let apiKey = AIConfig.openAIKey else { throw AIError.openAIKeyMissing }
        let message = try await openAIChatMessage(apiKey: apiKey, body: [
            "model": openAIModel,
            "messages": [
                ["role": "system", "content": instructions],
                ["role": "user", "content": prompt]
            ]
        ])
        guard let content = message["content"] as? String else {
            throw AIError.openAIRequestFailed("unexpected response shape")
        }
        return Answer(text: content, sourcesUsed: [], backend: .openAI, novelFixNote: nil)
    }

    // MARK: - Prompt building (shared with the context meter)

    /// System instructions for a grounded answer. The context meter counts
    /// these exact strings, so keep every prompt piece built here.
    // Answer instructions are assembled from parts so each prompt carries
    // only what the offered tools need: for Qwen every unused paragraph (and
    // the chat template's tools block) is prefilled again on every pass.
    static let answerBase = """
    You are a helpful field technician assistant. Answer the technician's latest message based on the provided source material and the conversation. \
    Read every source carefully before answering - the most relevant source may appear at any position in the list. \
    Technicians describe symptoms in everyday words; if a source describes a likely cause or fix for the symptom, \
    explain it even when the source uses different wording than the question. \
    Only say the information is not available when no source is plausibly related. \
    Cite the manual name, section, and page number; cite shared field notes as field notes. \
    Be concise and practical: about 120 words at most, or up to 5 short numbered steps for a procedure. \
    If the technician reports a fix they discovered that no source covers, acknowledge it. \
    The work order may include the unit's service history and the team's experience with this fault: use them, \
    e.g. "this unit had the same fault in March". Tailor answers to what you know about the technician.
    """
    static let answerCalculator = """
    You have a refrigerantCalculator tool. Whenever the technician gives a pressure reading and asks about \
    superheat, subcooling, saturation temperature, or whether the charge or readings are OK, call the tool \
    first and use its numbers - never work out saturation temperatures yourself. When the technician gives a \
    pressure AND a line temperature, always pass both: suction pressure + suction line temperature is superheat, \
    head pressure + liquid line temperature is subcooling (which is how charge is verified). Use the unit's refrigerant \
    from the work order (R-410A if not stated). Also pass the target range for that value from the sources as \
    targetRange, both ends (e.g. "8 to 12"). The tool's Result sentence already says whether the value is within, below or above \
    the target and what that means: repeat that conclusion as given - never re-compare the numbers yourself - and \
    then say what to check or do next, in light of the work order and the conversation.
    """
    static let answerPrecomputed = """
    The app has already run its refrigerant calculator on the technician's reading; the result is given with the \
    question. Repeat its conclusion as given - never re-compare the numbers yourself - then say what to check or do \
    next, in light of the work order and the conversation.
    """
    static let answerMemory = """
    You also have a rememberFact tool: when the technician tells you something lasting about themselves (a preference, \
    their experience, kit they do or don't carry), call it with a short third-person sentence. Never save readings or job details.
    """
    /// For Qwen, which has no memory tool: the app saves stated facts itself.
    static let answerAutoMemory = """
    The app automatically remembers lasting facts the technician tells you about themselves; acknowledge such a \
    fact in a few words (e.g. "Noted - I'll use °C from now on") and carry on.
    """
    static let answerUnits = """
    Units: if they prefer °C, use the °C values the calculator gives. Superheat and subcooling are temperature \
    DIFFERENCES (1°F = 0.56°C): never just relabel a °F number as °C.
    """

    /// For the Foundation model's guided answer, which fills a separate
    /// sourcesUsed field. Qwen writes plain prose and echoed this sentence
    /// into its answers, so it is left out of Qwen's instructions.
    static let answerReportSources = "Report which numbered sources you based the answer on."

    static func answerInstructions(calculator: Bool, precomputed: Bool, remember: Bool, units: Bool,
                                   reportSources: Bool = false) -> String {
        var parts = [answerBase]
        if reportSources { parts.append(answerReportSources) }
        if calculator { parts.append(answerCalculator) }
        if precomputed { parts.append(answerPrecomputed) }
        if remember { parts.append(answerMemory) }
        if units { parts.append(answerUnits) }
        return parts.joined(separator: " ")
    }

    /// The full set: the Foundation path (whose tools are gated per message
    /// but whose instructions were tuned with all parts) and the context ring.
    static let answerInstructions = answerInstructions(calculator: true, precomputed: false, remember: true, units: true,
                                                       reportSources: true)

    /// Tokens held back for the model's reply when measuring context.
    static let answerReserveTokens = 700

    static func contextBlock(for sources: [SearchResult]) -> String {
        var block = ""
        for (i, chunk) in sources.enumerated() {
            if chunk.page == 0 && !chunk.isFieldNote {
                // The job briefing (reported issue + history), not a manual.
                block += """
                --- SOURCE \(i + 1) (\(chunk.manualTitle.uppercased()) - the job you are on, not a manual) ---
                Content: \(chunk.text)

                """
            } else if chunk.isFieldNote {
                var trust = ""
                if !chunk.noteConfirmedBy.isEmpty { trust += ", confirmed by \(chunk.noteConfirmedBy.joined(separator: " and "))" }
                if !chunk.noteDisputedBy.isEmpty { trust += ", flagged as NOT working by \(chunk.noteDisputedBy.joined(separator: " and "))" }
                block += """
                --- SOURCE \(i + 1) (SHARED FIELD NOTE from technician \(chunk.fieldNoteAuthor ?? "unknown")\(trust), not from a manual) ---
                Content: \(chunk.text)

                """
            } else {
                block += """
                --- SOURCE \(i + 1) ---
                Manual: \(chunk.manualTitle)
                Section: \(chunk.section)
                Page: \(chunk.page)
                Content: \(chunk.text)

                """
            }
        }
        return block
    }

    /// The whole conversation since the last compaction. There is no fixed
    /// turn cap any more: ChatEngine measures the prompt against the model's
    /// context window and compacts (or, as a last resort, trims) to fit.
    static func historyBlock(for conversation: [ConversationTurn]) -> String {
        guard !conversation.isEmpty else { return "" }
        var block = "Conversation so far:\n"
        for turn in conversation {
            let speaker = turn.isSummary ? "Summary of earlier conversation" : (turn.isUser ? "Technician" : "Assistant")
            block += "\(speaker): \(turn.text)\n"
        }
        return block + "\n"
    }

    /// What the app remembers about the technician (their rememberFact
    /// entries), placed ahead of the reference material.
    static func profileBlock(for technician: String?) -> String {
        guard let technician else { return "" }
        let facts = TechMemoryStore.facts(for: technician)
        let observed = ObservedProfileStore.line(for: technician)
        guard !facts.isEmpty || observed != nil else { return "" }
        var lines = facts.map { "- \($0.text)" }
        if let observed { lines.append("- \(observed)") }
        return "About the technician you're helping (\(technician), remembered from earlier chats and their work):\n"
            + lines.joined(separator: "\n") + "\n\n"
    }

    // MARK: - Compaction

    /// Separate fields keep "the assistant suggested X" from turning into
    /// "the tech did X" — prose summaries from a small model blur the two.
    @Generable(description: "Facts from a technician's chat, sorted by who said them")
    struct CompactSummary {
        @Guide(description: "The unit or equipment and its model, if mentioned. Empty string if not.")
        var equipment: String
        @Guide(description: "Symptoms and fault codes the technician reported")
        var symptoms: [String]
        @Guide(description: "Every measured reading or computed value with its number and unit, e.g. 'superheat 3.2°F'")
        var readings: [String]
        @Guide(description: "Checks or causes the ASSISTANT suggested. Not things the technician did.")
        var assistantSuggested: [String]
        @Guide(description: "Work the TECHNICIAN explicitly said they did or found. Empty if they reported none.")
        var technicianDid: [String]
        @Guide(description: "Questions still unresolved")
        var openQuestions: [String]

        var text: String {
            var parts: [String] = []
            if !equipment.isEmpty { parts.append("Unit: \(equipment).") }
            func add(_ label: String, _ items: [String]) {
                let clean = items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                if !clean.isEmpty { parts.append("\(label): \(clean.joined(separator: "; ")).") }
            }
            add("Symptoms", symptoms)
            add("Readings", readings)
            add("Assistant suggested", assistantSuggested)
            add("Technician did", technicianDid)
            add("Open", openQuestions)
            return parts.joined(separator: " ")
        }
    }

    /// Condenses older turns into a short running memory. Uses the selected
    /// backend, falling back to the Foundation model.
    static func summarize(_ turns: [ConversationTurn], preferredBackend: ModelBackend) async throws -> String {
        let instructions = """
        You condense a field technician's chat with an assistant into a short memory note the assistant will rely on later. \
        Keep: the equipment and unit, symptoms and fault codes, every measured reading with its number and unit, conclusions \
        reached, fixes tried or found, and open questions. Use ONLY facts stated in the conversation: never add checks, \
        results or conclusions nobody stated - if something was only suggested, say it was suggested. \
        Drop pleasantries and citations. Write 2-5 plain sentences.
        """
        // Per-turn cap keeps the request itself inside the smallest window.
        let transcript = turns.map { turn in
            let speaker = turn.isSummary ? "Earlier summary" : (turn.isUser ? "Technician" : "Assistant")
            return "\(speaker): \(turn.text.prefix(700))"
        }.joined(separator: "\n")
        let prompt = "Conversation to condense:\n\(transcript)"

        if preferredBackend == .qwen,
           let text = try? await QwenLLMService.shared.generate(instructions: instructions, prompt: prompt, maxTokens: 300),
           !text.isEmpty {
            return text
        }
        if preferredBackend == .openAI,
           let cloud = try? await openAIConverse(instructions: instructions, prompt: prompt) {
            return cloud.text
        }
        guard SystemLanguageModel.default.availability == .available else { throw AIError.modelUnavailable }
        let session = LanguageModelSession(instructions: instructions)
        let response = try await session.respond(to: prompt, generating: CompactSummary.self,
                                                  options: GenerationOptions(samplingMode: .greedy))
        return response.content.text
    }

    static func answerQuestion(
        _ question: String,
        context: [SearchResult],
        conversation: [ConversationTurn] = [],
        preferredBackend: ModelBackend = .onDevice,
        detectFixes: Bool = true,
        onStatus: (@Sendable (String) -> Void)? = nil,
        onPartial: (@Sendable (String) -> Void)? = nil,
        onToolCall: (@Sendable (ToolActivity) -> Void)? = nil,
        technician: String? = nil,
        refrigerant: String? = nil
    ) async throws -> Answer {
        // Five manual/note sources, plus the work-order briefing when it leads.
        let sources = Array(context.prefix(context.first?.isWorkOrderBriefing == true ? 6 : 5))
        // Every backend gets the same tools and reports calls into this log,
        // so the chat can show what the agent ran, whichever model answered.
        let toolLog = ToolCallLog { activity in
            onStatus?("\(activity.title): \(activity.result) — writing answer…")
            onToolCall?(activity)
        }
        let contextBlock = contextBlock(for: sources)
        let historyBlock = historyBlock(for: conversation)
        let baseInstructions = answerInstructions
        // The cloud model handles the combined 4-field schema in one call.
        let instructions = baseInstructions
            + " If the technician reports a fix they discovered that no source covers, also produce a field note for it."

        func buildPrompt(calculatorResult: String? = nil) -> String {
            let calc = calculatorResult.map { "Calculator result (computed by the app's refrigerantCalculator): \($0)\n\n" } ?? ""
            return """
            \(profileBlock(for: technician))Here is reference material from equipment service manuals and shared field notes:

            \(contextBlock)
            \(historyBlock)\(calc)Based on the reference material\(conversation.isEmpty ? "" : " and the conversation"), answer the technician's latest message: \(question)
            """
        }
        let prompt = buildPrompt()

        if preferredBackend == .qwen {
            do {
                // Qwen (MLX, no guided generation) is asked for a PLAIN
                // prose answer only - forcing a multi-field JSON contract
                // on a 4B model makes it emit a long "Thinking Process"
                // preamble that buries the answer. Field-note detection is
                // delegated to the Foundation model's guided call, which is
                // reliable at that structured task.
                // Every Qwen tool round re-prefills the whole prompt, so:
                // a clear reading is computed by the app up front (one pass,
                // not two), and tools are offered only when this message can
                // use them - otherwise Qwen called the calculator on plain
                // questions, failed, and paid two extra passes.
                let precomputed = AgentTools.precomputeReading(
                    question: question, sources: sources, refrigerant: refrigerant, technician: technician, log: toolLog)
                // Calculator only when THIS message has a reading the app
                // couldn't pre-compute. (Offering it because the previous
                // message had one made Qwen call it at random on the fix
                // report - a whole extra pass in some runs, not others.)
                let offerCalculator = precomputed == nil && AgentTools.hasPressureReading(question)
                var tools: [[String: any Sendable]] = []
                if offerCalculator { tools.append(AgentTools.calculatorSchema) }
                // No memory tool for Qwen: whether it called it was random
                // (1 or 2 passes). The background pass after the answer saves
                // the fact and shows the Memory card instead.
                var qwenInstructions = answerInstructions(
                    calculator: offerCalculator, precomputed: precomputed != nil, remember: false,
                    units: offerCalculator || precomputed != nil || AgentTools.prefersCelsius(technician))
                if technician != nil && AgentTools.statesLastingFact(question) { qwenInstructions += " " + answerAutoMemory }
                let text = try await QwenLLMService.shared.generate(
                    instructions: qwenInstructions, prompt: buildPrompt(calculatorResult: precomputed),
                    maxTokens: 450,
                    tools: tools.isEmpty ? nil : tools,
                    toolDispatch: { name, args in
                        AgentTools.dispatch(name: name, arguments: args, log: toolLog, technician: technician)
                    },
                    onStatus: onStatus, onPartial: onPartial)
                let answerText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !answerText.isEmpty else { throw AIError.generationTimedOut }
                var novelFix: String?
                if detectFixes {
                    onStatus?("Checking for new field knowledge…")
                    novelFix = await detectNovelFix(latestMessage: question, assistantAnswer: answerText, sources: sources)
                }
                return Answer(text: answerText, sourcesUsed: [], backend: .qwen, novelFixNote: novelFix,
                              toolCalls: toolLog.all)
            } catch {
                // A stopped answer (Reset, or the task cancelled) must not
                // fall through to another model.
                if error is CancellationError || Task.isCancelled { throw error }
                // Local-first resilience: Qwen model trouble (still loading,
                // memory pressure, or a stalled load) falls back to the
                // Foundation model so the demo never dead-ends.
                print("[AIService] Qwen failed (\(error)), falling back to Foundation model")
                onStatus?("Qwen unavailable — using Foundation model…")
            }
        }

        if preferredBackend == .openAI {
            do {
                return try await askOpenAI(instructions: instructions, prompt: prompt, sourceCount: sources.count,
                                           toolLog: toolLog, technician: technician)
            } catch {
                // Offline-first: any cloud failure falls back to on-device.
                print("[AIService] OpenAI failed (\(error)), falling back to on-device")
            }
        }

        guard SystemLanguageModel.default.availability == .available else {
            throw AIError.modelUnavailable
        }

        print("[AIService] Sending prompt via on-device model with \(sources.count) sources (~\(prompt.count) chars)")
        let start = Date()
        do {
            // Tools are offered only when the message calls for them (the
            // on-device daemon can stall on long prompts carrying unused tools).
            var foundationTools: [any Tool] = []
            if AgentTools.hasPressureReading(question) {
                foundationTools.append(AgentTools.RefrigerantCalculatorTool(log: toolLog, technician: technician))
            }
            if let technician, AgentTools.statesLastingFact(question) {
                foundationTools.append(AgentTools.RememberTool(technician: technician, log: toolLog))
            }
            let raw = try await respondWithRetry(instructions: baseInstructions, prompt: prompt, toolLog: toolLog,
                                                 tools: foundationTools,
                                                 onStatus: onStatus, onPartial: onPartial)
            let valid = raw.sourcesUsed.filter { $0 >= 1 && $0 <= sources.count }
            print("[AIService] Generated in \(String(format: "%.1f", Date().timeIntervalSince(start)))s")
            print("[AIService] Response: \(raw.answer)")
            var novelFix: String?
            if detectFixes {
                onStatus?("Checking for new field knowledge…")
                novelFix = await detectNovelFix(latestMessage: question, assistantAnswer: raw.answer, sources: sources)
            }
            print("[AIService] Sources used: \(valid), novelFix: \(novelFix != nil)")
            return Answer(text: raw.answer, sourcesUsed: valid, backend: .onDevice, novelFixNote: novelFix,
                          toolCalls: toolLog.all)
        } catch {
            // Last resort: if the on-device model is stuck or broken and
            // a cloud key exists, rescue the answer via OpenAI.
            // Not when OpenAI was the chosen backend: it already failed above.
            if !(error is CancellationError), preferredBackend != .openAI, AIConfig.hasOpenAIKey {
                print("[AIService] On-device generation failed (\(error)) — attempting OpenAI rescue")
                onStatus?("On-device model stuck — trying cloud…")
                if let rescued = try? await askOpenAI(instructions: instructions, prompt: prompt, sourceCount: sources.count,
                                                      toolLog: toolLog, technician: technician) {
                    return rescued
                }
            }
            throw error
        }
    }

    private struct RawAnswer: Sendable {
        let answer: String
        let sourcesUsed: [Int]
    }

    /// One generation attempt with a hard watchdog timeout. The beta
    /// inference daemon can hang indefinitely on some inputs; without
    /// this the UI spins forever.
    private static func respondOnce(
        instructions: String,
        prompt: String,
        timeout: Double,
        toolLog: ToolCallLog,
        tools: [any Tool],
        onPartial: (@Sendable (String) -> Void)? = nil
    ) async throws -> RawAnswer {
        try await withDeadline(seconds: timeout, timeoutError: AIError.generationTimedOut) {
            // The framework runs any tool calls the model makes before
            // the guided answer starts streaming.
            let session = LanguageModelSession(tools: tools, instructions: instructions)
            // Stream the guided generation: the `answer` field fills in
            // token by token (sourcesUsed lands at the end), so we emit
            // the growing answer for a live typewriter effect.
            let stream = session.streamResponse(
                to: prompt,
                generating: CitedAnswer.self,
                options: GenerationOptions(samplingMode: .greedy)
            )
            var answer = ""
            var sources: [Int] = []
            for try await snapshot in stream {
                // A timed-out attempt is abandoned; it must not keep
                // streaming into the bubble while the retry runs.
                try Task.checkCancellation()
                if let partial = snapshot.content.answer, partial.count > answer.count {
                    answer = partial
                    onPartial?(partial)
                }
                if let used = snapshot.content.sourcesUsed { sources = used }
            }
            return RawAnswer(answer: answer, sourcesUsed: sources)
        }
    }

    /// Second, deliberately tiny guided call: does the technician's
    /// message report a fix the sources don't cover? Short prompt, short
    /// schema - the shape the on-device daemon handles reliably. Fail-soft:
    /// detection is an enhancement, never worth failing the answer over.
    /// Callable on its own so the chat can show the answer first and run
    /// this in the background (it is a second serial model call).
    static func detectNovelFix(latestMessage: String, assistantAnswer: String, sources: [SearchResult]) async -> String? {
        let sourceList = sources.prefix(4).map { s in
            let head = s.isFieldNote
                ? "Shared field note by \(s.fieldNoteAuthor ?? "a tech")"
                : "\(s.manualTitle), \(s.section)"
            return "- \(head): \(s.text.prefix(140))"
        }.joined(separator: "\n")

        // Give the classifier both the manual material AND the answer we just
        // gave, so it decides novelty by COMPARING the tech's report against
        // what was already known - not by looking for an explicit "not in the
        // manual" phrase.
        let instructions = """
        Compare a technician's latest message against the manual material and the answer that was just given to them. Decide whether the technician is reporting a NEW fix or root cause they found in the field - a specific cause or repair that the material and the answer do not already describe. If the cause or repair they describe is not present in that material, it is new and worth saving for other techs. A plain question, a symptom with no fix, or something already covered in the material is NOT new.
        """
        let prompt = """
        Manual material used:
        \(sourceList)

        The answer already given to the technician: \(assistantAnswer.prefix(500))

        The technician's latest message: \(latestMessage)
        """

        do {
            let result = try await withDeadline(seconds: 30, timeoutError: AIError.generationTimedOut) {
                let session = LanguageModelSession(instructions: instructions)
                let response = try await session.respond(
                    to: prompt,
                    generating: FixCheck.self,
                    options: GenerationOptions(samplingMode: .greedy)
                )
                return (response.content.reportsNovelFix, response.content.novelFixNote)
            }
            return result.0 && !result.1.isEmpty ? result.1 : nil
        } catch {
            print("[AIService] Fix-check skipped (\(error))")
            return nil
        }
    }

    // MARK: - Memory writes

    @Generable(description: "Structured service record for a completed job")
    struct ServiceReport {
        @Guide(description: "One or two sentences: what was wrong and what the technician did")
        var summary: String
        @Guide(description: "The fault code worked on, e.g. E11. Empty string if none")
        var faultCode: String
        @Guide(description: "Each measured or computed reading with its number and unit, e.g. 'superheat 3.2°F'")
        var readings: [String]
        @Guide(description: "Root cause the technician found, one sentence. Empty string if not found")
        var cause: String
        @Guide(description: "2-4 word label for the root cause. If it is the same cause as one of the KNOWN CAUSE LABELS, copy that label exactly")
        var causeCategory: String
        @Guide(description: "What the technician did to fix it. Empty string if nothing")
        var fix: String
    }

    /// Unit memory: turns a finished job's conversation into a structured
    /// service record. `knownCategories` are cause labels already used for
    /// this fault, so repeat causes get the same label and can be counted.
    static func extractServiceRecord(job: Job, conversation: [ConversationTurn],
                                     knownCategories: [String]) async -> ServiceReport? {
        guard SystemLanguageModel.default.availability == .available else { return nil }
        let transcript = conversation.map { t in
            let who = t.isSummary ? "Earlier summary" : (t.isUser ? "Technician" : "Assistant")
            return "\(who): \(t.text.prefix(600))"
        }.joined(separator: "\n")
        let instructions = """
        You write the service record for a completed HVAC job from the technician's chat with the assistant. \
        Use ONLY what the conversation states; the technician's own reports are what happened, the assistant's \
        suggestions are not. Leave fields empty rather than guessing.
        """
        let prompt = """
        Job: \(job.workOrderNumber), \(job.title), unit \(job.assetTag) (\(job.assetModel)). Reported: \(job.reported)
        KNOWN CAUSE LABELS for this fault: \(knownCategories.isEmpty ? "none yet" : knownCategories.joined(separator: "; "))

        Conversation:
        \(transcript)
        """
        do {
            let session = LanguageModelSession(instructions: instructions)
            return try await session.respond(to: prompt, generating: ServiceReport.self,
                                             options: GenerationOptions(samplingMode: .greedy)).content
        } catch {
            print("[AIService] Service record extraction failed (\(error))")
            return nil
        }
    }

    /// How a new field note relates to the closest existing one. `action`
    /// is decided in code from three yes/no answers: a single multiple-choice
    /// field made the on-device model answer "replaces" for everything,
    /// including brand-new and unrelated notes.
    struct NoteDecision: Sendable {
        var action: String          // "new", "same" or "replaces"
        var existingNote: Int       // 1-based index into `existing`, 0 for new
        var faultCode: String
        var causeCategory: String
    }

    @Generable(description: "Comparison of a new field note with an existing one")
    struct NoteComparison {
        @Guide(description: "true if both notes describe the same root cause of the problem")
        var sameCause: Bool
        @Guide(description: "true if the new note's fix is essentially the same as the existing note's fix (wording differences don't matter)")
        var sameFix: Bool
        @Guide(description: "true ONLY if the new note says the existing note's fix didn't hold, was wrong, or needed an extra step")
        var correctsExisting: Bool
    }

    @Generable(description: "Labels for a field note")
    struct NoteLabels {
        @Guide(description: "The fault code the note is about, e.g. E11. Empty string if none is mentioned")
        var faultCode: String
        @Guide(description: "2-4 word label for the note's root cause. If it is the same cause as one of the KNOWN CAUSE LABELS, copy that label exactly")
        var causeCategory: String
    }

    /// Team memory consolidation on write (the add / update / no-op pattern
    /// used by memory layers such as Mem0): before a note is saved, decide
    /// whether it is new, repeats the closest existing note, or corrects it.
    static func consolidateNote(_ text: String, against existing: [FieldNote],
                                knownCategories: [String]) async -> NoteDecision? {
        guard SystemLanguageModel.default.availability == .available else { return nil }
        do {
            let labels = try await LanguageModelSession(
                instructions: "You label field notes written by HVAC technicians."
            ).respond(to: """
                Note: \(text)
                KNOWN CAUSE LABELS: \(knownCategories.isEmpty ? "none yet" : knownCategories.joined(separator: "; "))
                """, generating: NoteLabels.self, options: GenerationOptions(samplingMode: .greedy)).content

            let category = canonicalCategory(labels.causeCategory, known: knownCategories, text: text)
            var decision = NoteDecision(action: "new", existingNote: 0,
                                        faultCode: labels.faultCode, causeCategory: category)
            // Compare with the closest existing note only: one pairwise
            // judgement is far more reliable for a small model than picking
            // from a list.
            guard let closest = existing.first else { return decision }
            let comparison = try await LanguageModelSession(
                instructions: "You compare two field notes written by HVAC technicians about equipment problems."
            ).respond(to: """
                EXISTING note: \(closest.text)
                NEW note: \(text)
                """, generating: NoteComparison.self, options: GenerationOptions(samplingMode: .greedy)).content

            // The shared cause label is a steadier "same cause" signal than
            // the model's yes/no alone (it judged "harness chafed again at the
            // bracket edge" a different cause from "harness chafed").
            let sameLabel = !category.isEmpty && category.lowercased() == closest.causeCategory?.lowercased()
            if comparison.sameCause || sameLabel {
                if comparison.correctsExisting {
                    decision.action = "replaces"
                    decision.existingNote = 1
                } else if comparison.sameFix {
                    decision.action = "same"
                    decision.existingNote = 1
                }
            }
            print("[AIService] Note vs closest: sameCause=\(comparison.sameCause) sameLabel=\(sameLabel) sameFix=\(comparison.sameFix) corrects=\(comparison.correctsExisting) -> \(decision.action)")
            return decision
        } catch {
            print("[AIService] Note consolidation skipped (\(error))")
            return nil
        }
    }

    /// Cleans a cause label the model returned. It sometimes pastes the
    /// whole KNOWN list ("A; B"): keep the known label sharing the most words
    /// with the note itself, else the first piece.
    static func canonicalCategory(_ raw: String, known: [String], text: String) -> String {
        let pieces = raw.split(whereSeparator: { ";,\n".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let knownHits = pieces.compactMap { p in known.first { $0.lowercased() == p.lowercased() } }
        guard knownHits.count > 1 else { return knownHits.first ?? pieces.first ?? "" }
        let words = Set(SearchTokenizer.tokens(from: text))
        return knownHits.max { a, b in
            words.intersection(SearchTokenizer.tokens(from: a)).count < words.intersection(SearchTokenizer.tokens(from: b)).count
        } ?? knownHits[0]
    }

    @Generable(description: "Lasting facts a technician states about themselves")
    struct TechFacts {
        @Guide(description: "Each lasting fact the technician states about THEMSELVES in the message - a preference (units, detail), their experience, or tools and kit they do or don't carry - as a short third-person sentence. Exclude readings, fault codes, job details and anything already in KNOWN FACTS. Empty if none.", .maximumCount(3))
        var facts: [String]
    }

    /// Tech memory safety net: the model makes one tool choice per turn and
    /// favours the calculator, so personal facts mentioned alongside a
    /// reading were missed. This background pass (the extraction step memory
    /// layers like Mem0 run on every message) catches them.
    static func extractTechFacts(from message: String, known: [String]) async -> [String] {
        guard SystemLanguageModel.default.availability == .available else { return [] }
        do {
            let response = try await LanguageModelSession(
                instructions: "You pick out lasting personal facts an HVAC technician states about themselves."
            ).respond(to: """
                KNOWN FACTS: \(known.isEmpty ? "none" : known.joined(separator: "; "))
                Message: \(message)
                """, generating: TechFacts.self, options: GenerationOptions(samplingMode: .greedy))
            return groundedFacts(response.content.facts, message: message, known: known)
        } catch {
            print("[AIService] Fact extraction skipped (\(error))")
            return []
        }
    }

    /// Keeps only facts the message actually supports. The on-device model
    /// invents plausible ones ("Carries a set of gauges" from a message that
    /// was only readings) and repeats known ones, so each fact must share at
    /// least two meaningful words with the message and must not mostly repeat
    /// a known fact or one already kept.
    static func groundedFacts(_ facts: [String], message: String, known: [String]) -> [String] {
        func stems(_ text: String) -> Set<String> {
            Set(SearchTokenizer.tokens(from: text).map { w in
                for suffix in ["ing", "ed", "s"] where w.count > suffix.count + 3 && w.hasSuffix(suffix) {
                    return String(w.dropLast(suffix.count))
                }
                return w
            })
        }
        let said = stems(message)
        var kept: [String] = []
        var seen = known.map(stems)
        for fact in facts.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where fact.count > 3 {
            let words = stems(fact)
            guard words.intersection(said).count >= 2 else { continue }
            let repeats = seen.contains { other in
                !words.isEmpty && Double(words.intersection(other).count) / Double(words.count) >= 0.6
            }
            guard !repeats else { continue }
            kept.append(fact)
            seen.append(words)
        }
        return kept
    }

    @Generable(description: "Follow-up questions a technician might ask next")
    struct FollowUps {
        @Guide(description: "Short follow-up questions (under 12 words each) the technician is likely to ask next. Each must be answerable from the reference material shown. Questions only - no answers.", .count(2...3))
        var questions: [String]
    }

    /// Fallback chips: 2-3 follow-ups grounded in the answer just given.
    /// Always the Foundation model (it runs out of process, so it never
    /// competes with Qwen for the app's memory); fail-soft, never blocks.
    static func suggestFollowUps(question: String, answer: String, sources: [SearchResult]) async -> [String] {
        guard SystemLanguageModel.default.availability == .available else { return [] }
        let material = sources.prefix(4).map { s in
            let head = s.isFieldNote ? "Field note by \(s.fieldNoteAuthor ?? "a tech")" : "\(s.manualTitle), \(s.section)"
            return "- \(head): \(s.text.prefix(160))"
        }.joined(separator: "\n")
        let instructions = """
        Suggest what an HVAC field technician would naturally ask next, based on the answer they just got and the \
        reference material. Only suggest questions the reference material can answer. Don't repeat their question.
        """
        let prompt = """
        Reference material:
        \(material)

        Technician asked: \(question)
        Answer given: \(answer.prefix(500))
        """
        do {
            // Fallback chips only: never let a stalled call hold the daemon
            // (one request at a time) for the next message.
            return try await withDeadline(seconds: 10, timeoutError: AIError.generationTimedOut) {
                let session = LanguageModelSession(instructions: instructions)
                let response = try await session.respond(to: prompt, generating: FollowUps.self,
                                                         options: GenerationOptions(samplingMode: .greedy))
                return response.content.questions
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { $0.count > 8 && $0.hasSuffix("?") }
            }
        } catch {
            print("[AIService] Follow-ups skipped (\(error))")
            return []
        }
    }

    /// On-device generation fails transiently in two ways: the system
    /// rate-limits rapid successive requests, and the beta inference
    /// daemon occasionally dies underneath the framework (opaque
    /// ModelManagerError). Both get retries with a FRESH session each
    /// attempt (a new session reconnects to the daemon). Deterministic
    /// errors (guardrails, context size, refusal) fail immediately.
    private static func respondWithRetry(
        instructions: String,
        prompt: String,
        toolLog: ToolCallLog,
        tools: [any Tool],
        maxRetries: Int = 3,
        onStatus: (@Sendable (String) -> Void)? = nil,
        onPartial: (@Sendable (String) -> Void)? = nil
    ) async throws -> RawAnswer {
        var attempt = 0
        var timeoutRetries = 0
        while true {
            do {
                return try await respondOnce(instructions: instructions, prompt: prompt, timeout: 60,
                                             toolLog: toolLog, tools: tools, onPartial: onPartial)
            } catch {
                if error is CancellationError { throw error }

                // A hung generation rarely recovers on retry: allow one,
                // then bail (the caller may rescue via cloud).
                if case AIError.generationTimedOut = error {
                    guard timeoutRetries < 1 else { throw error }
                    timeoutRetries += 1
                    print("[AIService] Generation timed out after 60s, retrying once")
                    onStatus?("Taking too long — retrying…")
                    continue
                }

                var isRateLimit = false
                if let lmError = error as? LanguageModelError {
                    switch lmError {
                    case .guardrailViolation, .refusal, .contextSizeExceeded,
                         .unsupportedGenerationGuide, .unsupportedLanguageOrLocale,
                         .unsupportedCapability, .unsupportedTranscriptContent:
                        throw error
                    case .rateLimited:
                        isRateLimit = true
                    default:
                        break
                    }
                }

                guard attempt < maxRetries else { throw error }
                attempt += 1
                let delay = isRateLimit ? Double(attempt) * 2.0 : Double(attempt)
                print("[AIService] \(isRateLimit ? "Rate limited" : "Transient failure (\(error))"), retrying in \(delay)s (\(attempt)/\(maxRetries))")
                onStatus?(isRateLimit
                    ? "System busy — retrying (\(attempt)/\(maxRetries))…"
                    : "Model hiccup — retrying (\(attempt)/\(maxRetries))…")
                try await Task.sleep(for: .seconds(delay))
                onStatus?("Generating…")
            }
        }
    }

    // MARK: - OpenAI backend

    private static func askOpenAI(instructions: String, prompt: String, sourceCount: Int,
                                  toolLog: ToolCallLog, technician: String? = nil) async throws -> Answer {
        guard let apiKey = AIConfig.openAIKey else {
            throw AIError.openAIKeyMissing
        }

        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "answer": [
                    "type": "string",
                    "description": "The answer, citing manual name, section, and page."
                ],
                "sourcesUsed": [
                    "type": "array",
                    "items": ["type": "integer"],
                    "description": "1-based numbers of the SOURCE blocks the answer is based on."
                ],
                "reportsNovelFix": [
                    "type": "boolean",
                    "description": "true ONLY when the technician's latest message reports a fix or root cause they discovered in the field that no provided source covers."
                ],
                "novelFixNote": [
                    "type": "string",
                    "description": "When reportsNovelFix is true: a concise 1-3 sentence field note describing symptom, root cause, and fix. Empty string otherwise."
                ]
            ],
            "required": ["answer", "sourcesUsed", "reportsNovelFix", "novelFixNote"],
            "additionalProperties": false
        ]
        var messages: [[String: Any]] = [
            ["role": "system", "content": instructions],
            ["role": "user", "content": prompt]
        ]

        // Function-calling loop: the model may call the calculator before
        // producing the final structured answer. Capped so a confused model
        // can't loop forever.
        var content: String?
        for round in 0..<4 {
            let body: [String: Any] = [
                "model": openAIModel,
                "messages": messages,
                "tools": [AgentTools.calculatorSchema] + (technician == nil ? [] : [AgentTools.rememberSchema]),
                "response_format": [
                    "type": "json_schema",
                    "json_schema": ["name": "cited_answer", "strict": true, "schema": schema]
                ]
            ]
            print("[AIService] Sending prompt via OpenAI (\(openAIModel)), round \(round + 1)")
            let message = try await openAIChatMessage(apiKey: apiKey, body: body)
            guard let toolCalls = message["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty else {
                content = message["content"] as? String
                break
            }
            messages.append(message)
            for call in toolCalls {
                let function = call["function"] as? [String: Any] ?? [:]
                let argsJSON = (function["arguments"] as? String ?? "{}").data(using: .utf8) ?? Data()
                let args = (try? JSONSerialization.jsonObject(with: argsJSON)) as? [String: Any] ?? [:]
                let output = AgentTools.dispatch(name: function["name"] as? String ?? "", arguments: args,
                                                 log: toolLog, technician: technician)
                messages.append(["role": "tool", "tool_call_id": call["id"] as? String ?? "", "content": output])
            }
        }

        guard let content else {
            throw AIError.openAIRequestFailed("still calling tools after 4 rounds")
        }
        guard let contentData = content.data(using: .utf8),
              let parsed = try JSONSerialization.jsonObject(with: contentData) as? [String: Any],
              let answerText = parsed["answer"] as? String else {
            throw AIError.openAIRequestFailed("unexpected response shape")
        }

        let used = (parsed["sourcesUsed"] as? [Int] ?? []).filter { $0 >= 1 && $0 <= sourceCount }
        let novelFix = (parsed["reportsNovelFix"] as? Bool ?? false)
            ? (parsed["novelFixNote"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            : nil
        print("[AIService] OpenAI response: \(answerText)")
        print("[AIService] Sources used: \(used), novelFix: \(novelFix != nil)")
        return Answer(text: answerText, sourcesUsed: used, backend: .openAI, novelFixNote: novelFix,
                      toolCalls: toolLog.all)
    }

    /// One chat-completions round trip, returning the raw assistant message
    /// (kept as a dictionary so tool_calls can be echoed back verbatim).
    private static let openAIEndpoint = URL(string: "https://api.openai.com/v1/chat/completions")!

    private static func openAIChatMessage(apiKey: String, body: [String: Any]) async throws -> [String: Any] {
        var request = URLRequest(url: openAIEndpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw AIError.openAIRequestFailed(String(data: data, encoding: .utf8) ?? "no body")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else {
            throw AIError.openAIRequestFailed("unexpected response shape")
        }
        return message
    }

    enum AIError: LocalizedError {
        case modelUnavailable
        case openAIKeyMissing
        case openAIRequestFailed(String)
        case generationTimedOut

        var errorDescription: String? {
            switch self {
            case .modelUnavailable:
                "Apple Intelligence is not available on this device. Please use an Apple Intelligence-eligible device with the models downloaded."
            case .openAIKeyMissing:
                "No OpenAI API key configured. Add OPENAI_API_KEY to Secrets.xcconfig."
            case .openAIRequestFailed(let detail):
                "OpenAI request failed: \(detail)"
            case .generationTimedOut:
                "The on-device model did not respond in time. Try again, or restart the device if this persists."
            }
        }
    }
}
