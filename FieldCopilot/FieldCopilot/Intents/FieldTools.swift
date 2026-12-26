import AppIntents
import Foundation
import UIKit

/// What Siri gets back from an action: words and a card.
struct FieldAnswer {
    /// The whole answer, for when Siri can only speak: gloves on, phone in a pocket.
    var text: String
    /// One short sentence for when the card already shows the rest.
    var brief: String?
    var card: SiriCard

    var dialog: IntentDialog {
        guard let brief else { return IntentDialog(stringLiteral: text) }
        return IntentDialog(full: "\(text)", supporting: "\(brief)")
    }
}

/// Reasons an action can't run, in words Siri can say.
enum FieldError: Error, CustomLocalizedStringResourceConvertible {
    case notSetUp, noOpenJobs, notFound(String), notSaved(String), explained(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .notSetUp: "Open FieldCopilot once first, so it can load your work orders."
        case .noOpenJobs: "You have no open work orders. You’re all caught up."
        case .notFound(let what): "I couldn’t find \(what) on this phone."
        case .notSaved(let what): "\(what) wasn’t saved. Nothing changed."
        case .explained(let why): "\(why)"
        }
    }
}

/// The work behind every Siri action. It all runs on the phone against
/// Couchbase Lite, with no network and no model call, so it also works on a
/// roof with no signal.
@MainActor
enum FieldTools {
    /// The database, opened if Siri started the app in the background.
    static func database() throws -> DatabaseManager {
        let db = DatabaseManager.shared
        try db.openIfNeeded()
        guard db.hasWorkOrders else { throw FieldError.notSetUp }
        JobClock.shared.resume()
        return db
    }

    // MARK: Which job

    static func openJobs() throws -> [Job] { try database().allJobs().filter(\.isOpen) }

    /// The job the tech is clearly on: the one on screen, else the one they
    /// are clocked in to, else the only one in progress.
    static func activeJob() throws -> Job? {
        let open = try openJobs()
        var ids: [String?] = []
        // Siri covers the app without sending it to the background.
        if UIApplication.shared.applicationState != .background {
            let router = AppRouter.shared
            ids.append(router.selectedTab == .ask ? ChatEngine.shared.activeJob?.id : router.viewedJobId)
        }
        ids.append(JobClock.shared.jobId)
        for id in ids.compactMap(\.self) {
            if let job = open.first(where: { $0.id == id }) { return job }
        }
        let started = open.filter { $0.status == "In Progress" }
        return started.count == 1 ? started[0] : nil
    }

    /// For questions, where guessing the next stop is harmless.
    static func activeOrNextJob() throws -> Job {
        guard let job = try activeJob() ?? openJobs().first else { throw FieldError.noOpenJobs }
        return job
    }

    static func job(_ id: String) throws -> Job {
        guard let job = try database().job(id: id) else { throw FieldError.notFound("that work order") }
        return job
    }

    // MARK: Jobs

    static func nextJob() throws -> (Job, FieldAnswer) {
        let open = try openJobs()
        let here = JobClock.shared.jobId
        guard let next = open.first(where: { $0.id != here }) ?? open.first else { throw FieldError.noOpenJobs }
        var text = "Your next job is \(next.workOrderNumber), \(next.title), on the \(next.assetName) \(next.assetTag) at \(spokenSite(next)). \(spokenWindow(next))."
        if next.priority == "Emergency" { text += " It’s an emergency." }
        let after = open.first { $0.id != next.id && $0.id != here }
        var card = jobCard(next, kicker: "Next job")
        if let after { card.rows.append(.init("arrow.turn.down.right", "Then \(after.workOrderNumber), \(after.title), \(after.timeLabel)")) }
        return (next, FieldAnswer(text: text, brief: "\(next.title), at \(spokenSite(next)).", card: card))
    }

    static func jobs(_ filter: JobListFilter) throws -> ([Job], FieldAnswer) {
        let all = try database().allJobs()
        let list = all.filter {
            switch filter {
            case .open: $0.isOpen
            case .emergency: $0.isOpen && $0.priority == "Emergency"
            case .completed: !$0.isOpen
            }
        }
        let kind = filter == .open ? "open" : filter.rawValue
        let count = "\(list.count) \(kind) job\(list.count == 1 ? "" : "s")"
        let card = SiriCard(kicker: "Today", title: count.capitalizedFirst,
                            rows: list.prefix(5).map { .init($0.priority == "Emergency" ? "exclamationmark.triangle.fill" : "wrench.and.screwdriver",
                                                             "\($0.timeLabel) · \($0.title) · \($0.assetTag)",
                                                             $0.priority == "Emergency" ? .critical : .plain) })
        guard !list.isEmpty else { return ([], FieldAnswer(text: "You have no \(kind) jobs today.", card: card)) }
        let spoken = list.prefix(5).map { "\($0.title), \($0.timeLabel)" }.joined(separator: ". ")
        return (list, FieldAnswer(text: "You have \(count). \(spoken).", brief: "You have \(count).", card: card))
    }

    /// Everything worth knowing before opening the panel.
    static func briefing(_ job: Job) throws -> FieldAnswer {
        let db = try database()
        var text = "\(job.workOrderNumber), \(job.priority.lowercased()) priority, on the \(job.assetName) \(job.assetTag). \(job.reported)"
        var card = jobCard(job, kicker: "Job briefing")
        card.rows.insert(.init("exclamationmark.bubble", job.reported), at: 0)
        if let fixes = experience(for: job, in: db) {
            text += " \(spokenFixes(fixes))"
            card.rows.append(.init("person.2", "Fixed before: \(fixes.causes.map { "\($0.label) ×\($0.count)" }.joined(separator: ", "))"))
        }
        if let part = try requiredPart(job, in: db) {
            text += " Part needed: \(shortName(part)), \(part.quantityOnHand > 0 ? "\(part.quantityOnHand) \(place(part))" : "none on hand")."
            card.rows.append(partRow(part))
        }
        if let step = job.nextStep { text += " Next step: \(step.text)." }
        return FieldAnswer(text: text, brief: "\(job.title), on the \(job.assetName).", card: card)
    }

    static func nextStep(_ job: Job) -> FieldAnswer {
        let card = jobCard(job, kicker: "Checklist")
        guard let step = job.nextStep else {
            return FieldAnswer(text: "Every step on \(job.workOrderNumber) is checked off. It’s ready to complete.", card: card)
        }
        return FieldAnswer(text: "Step \(step.number) of \(job.steps.count) on \(job.workOrderNumber): \(step.text).",
                           brief: "\(step.text).", card: card)
    }

    /// Checks off a step, or clears it when `done` is false. Without a number
    /// it takes the next open step (or the last one checked off).
    static func check(_ job: Job, step number: Int?, done: Bool) throws -> FieldAnswer {
        let db = try database()
        guard var job = try db.job(id: job.id) else { throw FieldError.notFound("that work order") }
        guard !job.steps.isEmpty else { throw FieldError.notFound("a checklist for \(job.workOrderNumber)") }
        guard let number = number ?? (done ? job.nextStep?.number : job.stepsDone.last(where: job.steps.indices.contains).map { $0 + 1 }) else {
            return done ? nextStep(job) : FieldAnswer(text: "No steps on \(job.workOrderNumber) are checked off yet.", card: jobCard(job, kicker: "Checklist"))
        }
        guard job.steps.indices.contains(number - 1) else {
            throw FieldError.explained("\(job.workOrderNumber) has only \(job.steps.count) step\(job.steps.count == 1 ? "" : "s").")
        }
        job.stepsDone.removeAll { $0 == number - 1 }
        if done { job.stepsDone.append(number - 1) }
        if job.status == "New" || job.status == "Scheduled" { job.status = "In Progress" }
        try db.saveJob(job)
        JobActivity.update()

        let step = job.steps[number - 1]
        let what = done ? "Checked off step \(number), \(step)." : "Step \(number), \(step), is open again."
        let next = job.nextStep.map { "Next is step \($0.number): \($0.text)." } ?? "That was the last step. \(job.workOrderNumber) is ready to complete."
        return FieldAnswer(text: done ? "\(what) \(next)" : what, brief: done ? next : what, card: jobCard(job, kicker: "Checklist"))
    }

    /// Signs the job off, the same way the app's own buttons do.
    static func complete(_ job: Job) throws -> FieldAnswer {
        let db = try database()
        let chat = ChatEngine.shared
        if chat.activeJob?.id == job.id, !chat.isGenerating {
            chat.completeActiveJob()  // also writes what the chat learned into the unit's history
        } else {
            JobClock.shared.clockOut(job.id)
            guard var latest = try db.job(id: job.id) else { throw FieldError.notFound("that work order") }
            latest.status = "Completed"
            try db.saveJob(latest)
        }
        guard let saved = try db.job(id: job.id), !saved.isOpen else { throw FieldError.notSaved(job.workOrderNumber) }
        let next = try openJobs().first.map { " Next is \($0.title), \($0.timeLabel)." } ?? " That was your last open job."
        return FieldAnswer(text: "\(job.workOrderNumber) is complete, and you’re signed off.\(next)",
                           brief: "\(job.workOrderNumber) is complete.", card: jobCard(saved, kicker: "Signed off"))
    }

    // MARK: Clock

    static func clockIn(_ job: Job) throws -> FieldAnswer {
        let clock = JobClock.shared
        if clock.isRunning(job.id) {
            return FieldAnswer(text: "You’re already clocked in to \(job.workOrderNumber).", card: jobCard(job, kicker: "Time on site"))
        }
        let left = try clock.jobId.flatMap { try database().job(id: $0)?.workOrderNumber }
        clock.clockIn(job)
        let moved = left.map { "Clocked out of \($0). " } ?? ""
        return FieldAnswer(text: "\(moved)You’re clocked in to \(job.workOrderNumber), \(job.title).",
                           brief: "\(moved)You’re clocked in.", card: jobCard(job, kicker: "Time on site"))
    }

    static func clockOut() throws -> FieldAnswer {
        let db = try database()
        guard let id = JobClock.shared.jobId else {
            let card = SiriCard(kicker: "Time on site", title: "Not clocked in")
            return FieldAnswer(text: "You’re not clocked in to a job.", card: card)
        }
        JobClock.shared.clockOut()
        guard let job = try db.job(id: id) else { throw FieldError.notFound("that work order") }
        return FieldAnswer(text: "Clocked out of \(job.workOrderNumber), with \(spokenTime(job.clockSeconds)) on site.",
                           card: jobCard(job, kicker: "Time on site"))
    }

    // MARK: Refrigerant

    /// Superheat or subcooling from gauge readings, checked against the
    /// unit's own manual. The reading decides which of the two it is.
    static func reading(pressure: Double, lineTemperature: Double?, refrigerant: String?, model: String?, unitRefrigerant: String?) throws -> FieldAnswer {
        let db = try database()
        let gas = refrigerant ?? unitRefrigerant ?? "R-410A"
        let celsius = AgentTools.prefersCelsius(DemoUser.current.displayName)
        func compute(target: (Double, Double)?) throws -> RefrigerantCalculator.Result {
            do {
                return try RefrigerantCalculator.compute(
                    calculation: lineTemperature == nil ? "saturation" : "superheat", refrigerant: gas,
                    pressurePsig: pressure, lineTemperatureF: lineTemperature,
                    targetRange: target.map { "\($0.0) to \($0.1)" }, celsius: celsius)
            } catch RefrigerantCalculator.CalcError.outOfRange {
                throw FieldError.explained("\(pressure.formatted()) psi is outside what I can work out for \(gas). Check the reading.")
            } catch {
                throw FieldError.explained(error.localizedDescription)
            }
        }
        var result = try compute(target: nil)
        if let model, result.value != nil {
            let word = result.calculation == .superheat ? "superheat" : "subcooling"
            let sources = try db.rankedSearch(queryVector: nil, queryText: "\(word) target range", assetModel: model).map(\.result)
            if let target = AgentTools.manualTarget(for: result.calculation, in: sources) { result = try compute(target: target) }
        }
        let activity = result.activity
        let parts = activity.result.components(separatedBy: " · ")
        var card = SiriCard(kicker: "Refrigerant check", title: parts[0], subtitle: activity.inputs)
        switch result.verdict {
        case .within?: card.badge = .init("On target", .good)
        case .below?: card.badge = .init("Too low", .critical)
        case .above?: card.badge = .init("Too high", .critical)
        case nil: break
        }
        if result.value != nil {
            card.rows = [.init("text.book.closed", parts.count > 1 ? parts[1].capitalizedFirst : "No target range found in this unit’s manual")]
        }
        // Say which gas was assumed: the wrong one makes every number wrong.
        let assumed = refrigerant == nil ? " That’s for \(result.refrigerant)." : ""
        return FieldAnswer(text: result.spoken + assumed, card: card)
    }

    // MARK: Parts

    /// The part someone named. Several matches are read out, never guessed.
    static func part(named name: String) throws -> Part {
        let hits = FieldMatcher.best(name, in: try database().allParts(), names: { [$0.partNumber, $0.description] }, details: { [$0.binLocation] })
        guard let first = hits.first else { throw FieldError.notFound("a part called \(name)") }
        guard hits.count == 1 else {
            throw FieldError.explained("More than one part matches: \(hits.prefix(3).map(shortName).joined(separator: "; ")). Which one? Ask again with its full name.")
        }
        return first
    }

    static func requiredPart(_ job: Job, in db: DatabaseManager) throws -> Part? {
        try job.requiredPart.flatMap { try db.part(withNumber: $0) }
    }

    static func stock(_ part: Part) -> FieldAnswer {
        let warehouse = part.warehouseQty ?? 0
        var text = part.quantityOnHand > 0
            ? "Yes, you have \(part.quantityOnHand) \(place(part)): \(shortName(part))."
            : "You have none: \(shortName(part))."
        text += warehouse > 0 ? " The warehouse has \(warehouse) to send." : " The warehouse has none to send."
        if part.requested == true { text += " You’ve already requested it." }
        return FieldAnswer(text: text, brief: part.quantityOnHand > 0 ? "Yes, you have \(part.quantityOnHand)." : "None on hand.",
                           card: partCard(part, kicker: "Parts"))
    }

    static func request(_ part: Part) throws -> FieldAnswer {
        let db = try database()
        try db.setPartRequested(part.id, requested: true)
        guard let saved = try db.part(withNumber: part.partNumber), saved.requested == true else { throw FieldError.notSaved("The request") }
        return FieldAnswer(text: "Requested \(shortName(saved)), part \(saved.partNumber).", card: partCard(saved, kicker: "Part requested"))
    }

    // MARK: What the team knows

    /// What fixed a fault before, or the unit's latest visits when there is
    /// no fault code to go on.
    static func repairHistory(fault: String?, tag: String, model: String, unit: String) throws -> FieldAnswer {
        let db = try database()
        let visits = try db.serviceHistory(forAssetTag: tag)
        var card = SiriCard(kicker: "Repair history", title: unit, subtitle: model)
        let visitRows = visits.prefix(3).map { SiriCard.Row("calendar", "\($0.date) · \($0.technician): \($0.summary)") }

        if let fault {
            // Siri also sends "what does E11 mean?" here, so say that first.
            let meaning = meaning(of: fault, model: model, in: db)
            let intro = meaning.map { "\($0) " } ?? ""
            card.title = "\(fault) on the \(model)"
            card.subtitle = meaning
            if let fixes = db.experience(faultCode: fault, assetModel: model) {
                card.rows = fixes.causes.prefix(4).map {
                    .init("checkmark.seal", "\($0.label) ×\($0.count)\($0.latestFix.map { fix in " · \(fix)" } ?? "")")
                }
                return FieldAnswer(text: intro + spokenFixes(fixes), brief: "\(intro)Fixed \(times(fixes.total)) before: \(fixes.causes.prefix(2).map(\.label).joined(separator: "; ")).", card: card)
            }
            card.rows = Array(visitRows)
            let last = visits.first.map { " The last visit to \(tag) was on \(spokenDate($0.date)): \($0.summary)" } ?? ""
            return FieldAnswer(text: "\(intro)The team hasn’t recorded a fix for \(fault) on the \(model) yet.\(last)", card: card)
        }
        card.rows = Array(visitRows)
        guard !visits.isEmpty else { return FieldAnswer(text: "There’s no service history for \(unit) on this phone.", card: card) }
        let spoken = visits.prefix(2).map { "On \(spokenDate($0.date)), \($0.technician): \($0.summary)" }.joined(separator: " ")
        return FieldAnswer(text: spoken, brief: "Here are the latest visits to \(tag).", card: card)
    }

    /// The manual's own first sentence on a fault: "Fault E11: low superheat alarm."
    private static func meaning(of fault: String, model: String, in db: DatabaseManager) -> String? {
        let hits = (try? db.rankedSearch(queryVector: nil, queryText: fault, assetModel: model)) ?? []
        guard let text = hits.map(\.result).first(where: { !$0.isFieldNote && $0.text.hasPrefix("Fault \(fault)") })?.text,
              let end = text.range(of: ". ") else { return nil }
        return text[..<end.lowerBound] + "."
    }

    /// Searches the manuals and the team's field notes. Returns the passages
    /// themselves, so Siri answers from them instead of from the web.
    static func searchManuals(_ query: String, model: String?) async throws -> (passages: String, answer: FieldAnswer) {
        let db = try database()
        // Vectors when the app has its embedding model in memory, full text
        // otherwise: loading 1.2 GB for one question would keep Siri waiting.
        let vector = await EmbeddingService.shared.isLoaded ? try? await EmbeddingService.shared.embedQuery(query) : nil
        func search(_ model: String?) throws -> [RankedSearchResult] {
            let hits = try db.rankedSearch(queryVector: vector, queryText: query, assetModel: model)
            // Vector search always returns something. Quoting a page that has
            // nothing to do with the question is worse than finding nothing.
            let nearest = hits.compactMap(\.result.distance).min()
            let namesFault = !SuggestionEngine.faultCodes(in: query).isEmpty && hits.contains { $0.ftsRank != nil }
            return nearest.map { $0 <= SuggestionEngine.deadEndDistance } ?? true || namesFault ? hits : []
        }
        var hits = try search(model)
        if hits.isEmpty, model != nil { hits = try search(nil) }
        let top = hits.sorted { $0.hybridRank < $1.hybridRank }.prefix(3).map(\.result)
        guard let first = top.first else { throw FieldError.notFound("anything about that in the manuals") }

        let passages = top.map { "[\(source($0))] \($0.text)" }.joined(separator: "\n\n")
        let card = SiriCard(kicker: "Manuals", title: first.section, subtitle: source(first),
                            rows: [.init("text.quote", first.text.shortened(to: 260))]
                                + top.dropFirst().map { .init("doc.text", "\($0.section) · \(source($0))") })
        let answer = FieldAnswer(text: "\(source(first)) says: \(first.text.shortened(to: 320))", brief: "Here’s what the \(first.isFieldNote ? "team" : "manual") says.", card: card)
        return (passages, answer)
    }

    // MARK: Cards

    static func jobCard(_ job: Job, kicker: String) -> SiriCard {
        let tone: SiriCard.Tone = !job.isOpen ? .good : job.priority == "Emergency" ? .critical : job.priority == "High" ? .warning : .plain
        var card = SiriCard(kicker: kicker, title: job.title,
                            subtitle: "\(job.workOrderNumber) · \(job.assetName) \(job.assetTag) · \(job.site)",
                            badge: .init(job.isOpen ? job.priority : "Completed", tone))
        if job.isOpen {
            card.rows.append(.init("clock", job.window))
            if let step = job.nextStep { card.rows.append(.init("checklist", "Step \(step.number) of \(job.steps.count): \(step.text)")) }
        }
        let seconds = JobClock.shared.seconds(for: job)
        if seconds >= 60 { card.rows.append(.init("stopwatch", "\(spokenTime(seconds)) on site")) }
        return card
    }

    static func partCard(_ part: Part, kicker: String) -> SiriCard {
        SiriCard(kicker: kicker, title: part.description, subtitle: part.partNumber,
                 badge: .init(part.requested == true ? "Requested" : part.stockLevel.label, tone(part)),
                 rows: [.init("shippingbox", "\(part.quantityOnHand) on hand · \(part.binLocation)"),
                        .init("building.2", "\(part.warehouseQty ?? 0) in the warehouse")])
    }

    private static func partRow(_ part: Part) -> SiriCard.Row {
        .init("shippingbox", "\(part.partNumber): \(part.quantityOnHand) on hand · \(part.binLocation)", tone(part))
    }

    private static func tone(_ part: Part) -> SiriCard.Tone {
        switch part.stockLevel {
        case .ok: .good
        case .low: .warning
        case .out, .backorder: .critical
        }
    }

    // MARK: Words

    private static func experience(for job: Job, in db: DatabaseManager) -> Experience? {
        faultCode(of: job).flatMap { db.experience(faultCode: $0, assetModel: job.assetModel) }
    }

    static func faultCode(of job: Job) -> String? {
        SuggestionEngine.faultCodes(in: "\(job.title) \(job.reported)").first
    }

    private static func times(_ n: Int) -> String { n == 1 ? "once" : n == 2 ? "twice" : "\(n) times" }

    static func spokenFixes(_ fixes: Experience) -> String {
        let causes = fixes.causes.prefix(3).map { "\($0.label), \(times($0.count))" }
        var text = "The team has fixed \(fixes.faultCode) on the \(fixes.assetModel) \(times(fixes.total)): \(causes.joined(separator: "; "))."
        if let fix = fixes.causes[0].latestFix { text += " Last time, \(fixes.causes[0].latestTech) noted: \(fix.hasSuffix(".") ? fix : fix + ".")" }
        return text
    }

    /// "Run capacitor, 7.5 microfarad, 440V (condenser fan)" → "run capacitor, 7.5 microfarad".
    static func shortName(_ part: Part) -> String {
        let name = part.description.split(separator: "(")[0].split(separator: ",").prefix(2).joined(separator: ",").trimmingCharacters(in: .whitespaces)
        // Keep "V-belt" and "POE oil" as written.
        guard let second = name.dropFirst().first, second.isLowercase else { return name }
        return name.prefix(1).lowercased() + name.dropFirst()
    }

    /// "Van shelf B2" → "on van shelf B2"; the bin can also be in the warehouse.
    static func place(_ part: Part) -> String {
        let bin = part.binLocation
        guard let first = bin.first else { return "on hand" }
        return "\(bin.localizedCaseInsensitiveContains("cage") ? "in" : "on") \(first.lowercased())\(bin.dropFirst())"
    }

    private static func spokenSite(_ job: Job) -> String { job.site.replacingOccurrences(of: " · ", with: ", ") }

    private static func spokenWindow(_ job: Job) -> String {
        job.window.first?.isNumber == true ? "The window is \(job.window)" : job.window
    }

    static func spokenTime(_ seconds: Int) -> String {
        seconds < 60 ? "less than a minute" : Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: .wide))
    }

    private static func spokenDate(_ iso: String) -> String {
        (try? Date(iso, strategy: Date.ISO8601FormatStyle(timeZone: .current).year().month().day()))
            .map { $0.formatted(.dateTime.month(.wide).day().year()) } ?? iso
    }

    private static func source(_ hit: SearchResult) -> String {
        if hit.isFieldNote { return "\(hit.fieldNoteAuthor ?? "A tech")’s field note" }
        return "\(hit.manualTitle), page \(hit.page)"
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }

    /// Cut at the last full sentence that fits, else at a word.
    func shortened(to limit: Int) -> String {
        guard count > limit else { return self }
        let head = prefix(limit)
        if let stop = head.range(of: ". ", options: .backwards), head.distance(from: head.startIndex, to: stop.lowerBound) > limit / 3 {
            return String(head[..<stop.lowerBound]) + "."
        }
        return head.split(separator: " ").dropLast().joined(separator: " ") + "…"
    }
}
