import AppIntents
import Foundation

// What Siri can do in FieldCopilot.
//
// On iOS 27.3 each action is a `ToolIntent` (Siri AI Developer Preview): Siri
// calls it from an ordinary request, with no fixed phrase, and without the
// app's name while the app is on screen or a job's Live Activity is running.
// Siri chooses by title and description, so those are written for someone who
// has never seen the app. Once an app has one tool, Siri AI ignores its App
// Shortcuts, so every action Siri should keep must be a tool (end of file).
//
// The plain question actions run in the background: they read Couchbase Lite
// on the phone, with no network and no model.

typealias FieldResult = IntentResult & ProvidesDialog & ShowsSnippetView

// MARK: - Jobs

struct NextJobIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Next Job"
    static let description = IntentDescription("Gets the field technician’s next work order today: what is wrong, which unit, where it is and when to be there. Use for “what’s my next job”, “where am I going next” or “what’s up next”.")

    @MainActor
    func perform() async throws -> some FieldResult & ReturnsValue<JobEntity> {
        let (job, answer) = try FieldTools.nextJob()
        return .result(value: JobEntity(job), dialog: answer.dialog, view: SiriCardView(card: answer.card))
    }
}

enum JobListFilter: String, AppEnum {
    case open, emergency, completed

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Kind of Job"
    static let caseDisplayRepresentations: [JobListFilter: DisplayRepresentation] = [
        .open: DisplayRepresentation(title: "Open", synonyms: ["assigned", "remaining", "left", "today’s"]),
        .emergency: DisplayRepresentation(title: "Emergency", synonyms: ["urgent"]),
        .completed: DisplayRepresentation(title: "Completed", synonyms: ["done", "finished"]),
    ]
}

struct ListJobsIntent: AppIntent {
    static let title: LocalizedStringResource = "List Jobs"
    static let description = IntentDescription("Lists the technician’s work orders for today, in route order. Use for “what’s on my schedule”, “how many jobs are left”, “any emergencies” or “what did I finish today”.")

    @Parameter(title: "Kind of job", description: "Open jobs unless the person asks for emergencies or finished ones", default: .open)
    var filter: JobListFilter

    static var parameterSummary: some ParameterSummary { Summary("List \(\.$filter) jobs") }

    @MainActor
    func perform() async throws -> some FieldResult & ReturnsValue<[JobEntity]> {
        let (jobs, answer) = try FieldTools.jobs(filter)
        return .result(value: jobs.map(JobEntity.init), dialog: answer.dialog, view: SiriCardView(card: answer.card))
    }
}

struct JobBriefingIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Job Briefing"
    static let description = IntentDescription("Briefs the technician on one work order: the reported problem, what fixed it before, the part it needs and the next step. Use for “brief me”, “what’s wrong with this unit” or “tell me about this job”.")

    @Parameter(title: "Work order", description: "The job to describe. Leave empty for the job the technician is on")
    var job: JobEntity?

    static var parameterSummary: some ParameterSummary { Summary("Brief me on \(\.$job)") }

    @MainActor
    func perform() async throws -> some FieldResult & ReturnsValue<String> {
        let answer = try FieldTools.briefing(job.map { try FieldTools.job($0.id) } ?? FieldTools.activeOrNextJob())
        return .result(value: answer.text, dialog: answer.dialog, view: SiriCardView(card: answer.card))
    }
}

// MARK: - Checklist

struct NextStepIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Next Step"
    static let description = IntentDescription("Reads the next step on a work order’s checklist without changing it. Use for “what’s the next step” or “what do I do now”.")

    @Parameter(title: "Work order", description: "Leave empty for the job the technician is on")
    var job: JobEntity?

    static var parameterSummary: some ParameterSummary { Summary("Get the next step on \(\.$job)") }

    @MainActor
    func perform() async throws -> some FieldResult & ReturnsValue<String> {
        let answer = FieldTools.nextStep(try job.map { try FieldTools.job($0.id) } ?? FieldTools.activeOrNextJob())
        return .result(value: answer.text, dialog: answer.dialog, view: SiriCardView(card: answer.card))
    }
}

struct CheckStepIntent: AppIntent {
    static let title: LocalizedStringResource = "Check Off a Step"
    static let description = IntentDescription("Checks off a step on a work order’s checklist and reads the one after it. Use for “check that off”, “done with that step”, “step three is done” or “undo that step”. It does not finish the whole job.")

    @Parameter(title: "Step number", description: "Counted from 1. Leave empty for the next open step", inclusiveRange: (1, 50))
    var step: Int?

    @Parameter(title: "Done", description: "False to open a step again", default: true)
    var done: Bool

    @Parameter(title: "Work order", description: "Leave empty for the job the technician is on")
    var job: JobEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Check off step \(\.$step)") {
            \.$done
            \.$job
        }
    }

    @MainActor
    func perform() async throws -> some FieldResult & ReturnsValue<String> {
        let target = try await resolveJob($job, dialog: "Which job is that step on?")
        let answer = try FieldTools.check(target, step: step, done: done)
        return .result(value: answer.text, dialog: answer.dialog, view: SiriCardView(card: answer.card))
    }
}

// MARK: - Time on site and sign-off

/// `LiveActivityIntent` lets iOS start the job's Live Activity when Siri runs
/// this with the app in the background.
struct ClockInIntent: AppIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Clock In"
    static let description = IntentDescription("Starts the time-on-site clock for a work order and shows the job on the Lock Screen. Use for “clock me in”, “I’m on site” or “start the timer”.")

    @Parameter(title: "Work order", description: "Leave empty for the job the technician is on")
    var job: JobEntity?

    static var parameterSummary: some ParameterSummary { Summary("Clock in to \(\.$job)") }

    @MainActor
    func perform() async throws -> some FieldResult & ReturnsValue<String> {
        let answer = try FieldTools.clockIn(try await resolveJob($job, dialog: "Which job are you on site for?"))
        return .result(value: answer.text, dialog: answer.dialog, view: SiriCardView(card: answer.card))
    }
}

struct ClockOutIntent: AppIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Clock Out"
    static let description = IntentDescription("Stops the time-on-site clock and says how long the technician was there. The job stays open. Use for “clock me out” or “stop the timer”.")

    @MainActor
    func perform() async throws -> some FieldResult & ReturnsValue<String> {
        let answer = try FieldTools.clockOut()
        return .result(value: answer.text, dialog: answer.dialog, view: SiriCardView(card: answer.card))
    }
}

struct CompleteJobIntent: AppIntent {
    static let title: LocalizedStringResource = "Complete Job"
    static let description = IntentDescription("Marks a whole work order complete and signs the technician off. Always asks first. Use for “close out this job” or “I’m finished here”. For a single step, use Check Off a Step.")
    /// Signing off is on the tech's name, so the phone has to be unlocked.
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Work order", description: "Leave empty for the job the technician is on")
    var job: JobEntity?

    static var parameterSummary: some ParameterSummary { Summary("Complete \(\.$job)") }

    @MainActor
    func perform() async throws -> some FieldResult & ReturnsValue<String> {
        let target = try await resolveJob($job, dialog: "Which job did you finish?")
        guard target.isOpen else {
            let answer = FieldAnswer(text: "\(target.workOrderNumber) is already complete.", card: FieldTools.jobCard(target, kicker: "Signed off"))
            return .result(value: answer.text, dialog: answer.dialog, view: SiriCardView(card: answer.card))
        }
        let left = target.steps.count - target.doneSteps.count
        let warning = left > 0 ? "\(left) of \(target.steps.count) steps \(left == 1 ? "is" : "are") still open. " : ""
        try await requestConfirmation(
            actionName: .custom(acceptLabel: "Complete", acceptAlternatives: ["Yes", "Sign off"], denyLabel: "Not yet", denyAlternatives: ["No", "Cancel"]),
            dialog: "\(warning)Complete \(target.workOrderNumber), \(target.title), and sign off?")
        let answer = try FieldTools.complete(target)
        return .result(value: answer.text, dialog: answer.dialog, view: SiriCardView(card: answer.card))
    }
}

// MARK: - Readings

enum RefrigerantOption: String, AppEnum {
    case r410a = "R-410A", r22 = "R-22", r32 = "R-32", r134a = "R-134a"

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Refrigerant"
    static let caseDisplayRepresentations: [RefrigerantOption: DisplayRepresentation] = [
        .r410a: DisplayRepresentation(title: "R-410A", synonyms: ["410A", "410", "Puron"]),
        .r22: DisplayRepresentation(title: "R-22", synonyms: ["22", "Freon"]),
        .r32: DisplayRepresentation(title: "R-32", synonyms: ["32"]),
        .r134a: DisplayRepresentation(title: "R-134a", synonyms: ["134a", "134"]),
    ]
}

struct RefrigerantCheckIntent: AppIntent {
    static let title: LocalizedStringResource = "Calculate Superheat or Subcooling"
    static let description = IntentDescription("Works out superheat or subcooling from a refrigerant gauge pressure and a pipe temperature, and says whether it is in the range the unit’s manual gives. Always use this for superheat, subcooling or saturation temperature; never work them out yourself. Use for “suction is 118 and the line is 43”.")

    @Parameter(title: "Gauge pressure in psi", description: "Suction pressure for superheat, or liquid (head) pressure for subcooling, in psig")
    var pressure: Double

    @Parameter(title: "Line temperature in Fahrenheit", description: "Temperature of the same pipe in degrees Fahrenheit. Convert it if the person says Celsius. Leave empty for the saturation temperature only")
    var lineTemperature: Double?

    @Parameter(title: "Refrigerant", description: "Set only if the person names it. Otherwise the unit’s own refrigerant is used")
    var refrigerant: RefrigerantOption?

    @Parameter(title: "Unit", description: "Leave empty for the unit the technician is working on")
    var unit: AssetEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Check \(\.$pressure) psi at \(\.$lineTemperature) °F") {
            \.$refrigerant
            \.$unit
        }
    }

    @MainActor
    func perform() async throws -> some FieldResult & ReturnsValue<String> {
        let assets = try FieldTools.database().allAssets()
        let tag = try unit?.tag ?? FieldTools.activeJob()?.assetTag
        let asset = assets.first { $0.assetTag == tag }
        let answer = try FieldTools.reading(pressure: pressure, lineTemperature: lineTemperature, refrigerant: refrigerant?.rawValue,
                                            model: asset?.model, unitRefrigerant: asset?.specs.refrigerant)
        return .result(value: answer.text, dialog: answer.dialog, view: SiriCardView(card: answer.card))
    }
}

// MARK: - Parts

// Parts are taken as plain text and matched here: on iOS 27.3.1 Siri asked
// "Which part?" even when the person had named one, if this was a `PartEntity`.

struct PartStockIntent: AppIntent {
    static let title: LocalizedStringResource = "Check Part Stock"
    static let description = IntentDescription("Says how many of a spare part the technician has, which van shelf it is on, and how many the warehouse has. Use for “do I have a contactor” or “do I have the part for this job”.")

    @Parameter(title: "Part", description: "The part the person names, such as “contactor”, “filter” or “BX-38 belt”. Always fill this in when they name one. Leave it empty only for “the part for this job”")
    var part: String?

    static var parameterSummary: some ParameterSummary { Summary("Check stock of \(\.$part)") }

    @MainActor
    func perform() async throws -> some FieldResult & ReturnsValue<PartEntity> {
        let db = try FieldTools.database()
        let record: Part
        if let part {
            record = try FieldTools.part(named: part)
        } else if let needed = try FieldTools.requiredPart(FieldTools.activeOrNextJob(), in: db) {
            record = needed
        } else {
            record = try FieldTools.part(named: try await $part.requestValue("Which part?"))
        }
        let answer = FieldTools.stock(record)
        return .result(value: PartEntity(record), dialog: answer.dialog, view: SiriCardView(card: answer.card))
    }
}

struct RequestPartIntent: AppIntent {
    static let title: LocalizedStringResource = "Request a Part"
    static let description = IntentDescription("Requests a spare part from the warehouse for the technician’s van. Always asks first. Use for “order me a contactor” or “I need more filters”.")
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Part", description: "The part by name or number", requestValueDialog: "Which part do you need?")
    var part: String

    static var parameterSummary: some ParameterSummary { Summary("Request \(\.$part)") }

    @MainActor
    func perform() async throws -> some FieldResult & ReturnsValue<PartEntity> {
        let record = try FieldTools.part(named: part)
        if record.requested == true {
            let answer = FieldAnswer(text: "You’ve already requested \(FieldTools.shortName(record)).", card: FieldTools.partCard(record, kicker: "Parts"))
            return .result(value: PartEntity(record), dialog: answer.dialog, view: SiriCardView(card: answer.card))
        }
        let warehouse = record.warehouseQty ?? 0
        let have = record.quantityOnHand > 0 ? "You have \(record.quantityOnHand) \(FieldTools.place(record)). " : ""
        let supply = warehouse > 0 ? "" : " The warehouse has none, so it will be a backorder."
        try await requestConfirmation(
            actionName: .custom(acceptLabel: "Request", acceptAlternatives: ["Yes", "Order it"], denyLabel: "Cancel", denyAlternatives: ["No"]),
            dialog: "\(have)Request \(FieldTools.shortName(record)), part \(record.partNumber)?\(supply)")
        let answer = try FieldTools.request(record)
        return .result(value: PartEntity(record), dialog: answer.dialog, view: SiriCardView(card: answer.card))
    }
}

// MARK: - Knowledge

struct RepairHistoryIntent: AppIntent {
    static let title: LocalizedStringResource = "Find Past Fixes"
    static let description = IntentDescription("Says what fixed a fault before on this kind of equipment, counted from the team’s past jobs, or lists a unit’s latest service visits. Use for “what fixed E11 before”, “has this happened before” or “who worked on this unit last”. It doesn’t explain what a fault code means: use Search Equipment Manuals for that.")

    @Parameter(title: "Fault code", description: "Such as E11. Leave empty for the current job’s fault")
    var fault: String?

    @Parameter(title: "Unit", description: "Leave empty for the unit the technician is working on")
    var unit: AssetEntity?

    static var parameterSummary: some ParameterSummary { Summary("What fixed \(\.$fault) on \(\.$unit)") }

    @MainActor
    func perform() async throws -> some FieldResult & ReturnsValue<String> {
        let spoken = fault.flatMap(FieldMatcher.faultCode)
        let answer: FieldAnswer
        if let unit {
            answer = try FieldTools.repairHistory(fault: spoken, tag: unit.tag, model: unit.model, unit: "\(unit.name) \(unit.tag)")
        } else {
            let job = try FieldTools.activeOrNextJob()
            answer = try FieldTools.repairHistory(fault: spoken ?? FieldTools.faultCode(of: job), tag: job.assetTag, model: job.assetModel,
                                                  unit: "\(job.assetName) \(job.assetTag)")
        }
        return .result(value: answer.text, dialog: answer.dialog, view: SiriCardView(card: answer.card))
    }
}

struct SearchManualsIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Equipment Manuals"
    static let description = IntentDescription("Explains what a fault code means, and answers how-to and specification questions, from the HVAC equipment manuals and the team’s field notes: fault codes, procedures, torque values, wiring, filter sizes. Answer from the passages it returns and mention the page. Use for “what does E11 mean”, “what is fault E04” or “how do I replace the belt”.")

    @Parameter(title: "Question", description: "What to look up, in the person’s own words, with any fault code or part name")
    var question: String

    @Parameter(title: "Unit", description: "Leave empty for the unit the technician is working on")
    var unit: AssetEntity?

    static var parameterSummary: some ParameterSummary { Summary("Search the manuals for \(\.$question)") { \.$unit } }

    @MainActor
    func perform() async throws -> some FieldResult & ReturnsValue<String> {
        let model = try unit?.model ?? FieldTools.activeJob()?.assetModel
        let (passages, answer) = try await FieldTools.searchManuals(question, model: model)
        return .result(value: passages, dialog: answer.dialog, view: SiriCardView(card: answer.card))
    }
}

/// Opens the app and asks its own assistant, which reasons over the manuals
/// and the job, and saves a reported fix for the team.
struct AskFieldAssistIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask Field Assist"
    static let description = IntentDescription("Opens FieldCopilot and asks its assistant, which works through a diagnosis with the technician and records a fix they report. Use when the person wants help diagnosing, or says what they found or fixed. For a quick fact, use Search Equipment Manuals.")
    static let supportedModes: IntentModes = .foreground

    @Parameter(title: "Question", description: "What the person asked or reported, in their own words", requestValueDialog: "What do you want to ask?")
    var question: String

    static var parameterSummary: some ParameterSummary { Summary("Ask Field Assist \(\.$question)") }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        // Read before switching tabs, which changes what is on screen.
        let job = try? FieldTools.activeJob()
        AppRouter.shared.selectedTab = .ask
        guard ChatEngine.shared.ask(question, about: job) else {
            return .result(dialog: "Field Assist is still writing its last answer. Ask again in a moment.")
        }
        return .result(dialog: "Asking Field Assist.")
    }
}

// MARK: - Opening things (Siri and Spotlight results)

@AppIntent(schema: .system.open)
struct OpenJobIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Work Order"
    var target: JobEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        AppRouter.shared.open(job: target.id)
        return .result()
    }
}

@AppIntent(schema: .system.open)
struct OpenAssetIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Unit"
    var target: AssetEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        AppRouter.shared.open(asset: target.id)
        return .result()
    }
}

@AppIntent(schema: .system.open)
struct OpenPartIntent: OpenIntent {
    static let title: LocalizedStringResource = "Show Part"
    var target: PartEntity

    @MainActor
    func perform() async throws -> some IntentResult {
        AppRouter.shared.open(part: target.id)
        return .result()
    }
}

// MARK: - Asking which job

extension AppIntent {
    /// For actions that change something: the named job, else the one the
    /// tech is clearly on, else ask. Never a guess.
    @MainActor
    fileprivate func resolveJob(_ parameter: IntentParameter<JobEntity?>, dialog: IntentDialog) async throws -> Job {
        if let named = parameter.wrappedValue { return try FieldTools.job(named.id) }
        if let active = try FieldTools.activeJob() { return active }
        let open = try FieldTools.openJobs()
        guard !open.isEmpty else { throw FieldError.noOpenJobs }
        guard open.count > 1 else { return open[0] }
        // Not requestChoice: Siri AI can't show that one (iOS 27.3.1).
        return try FieldTools.job(try await parameter.requestDisambiguation(among: open.map(JobEntity.init), dialog: dialog).id)
    }
}

// MARK: - Siri AI tools and cards (iOS 27.3)

// What `@AppIntent(.tool)` expands to, written out because the app still
// supports iOS 27.0, where Siri uses the phrases in FieldShortcuts instead.
@available(iOS 27.3, *) extension NextJobIntent: ToolIntent {}
@available(iOS 27.3, *) extension ListJobsIntent: ToolIntent {}
@available(iOS 27.3, *) extension JobBriefingIntent: ToolIntent {}
@available(iOS 27.3, *) extension NextStepIntent: ToolIntent {}
@available(iOS 27.3, *) extension CheckStepIntent: ToolIntent {}
@available(iOS 27.3, *) extension ClockInIntent: ToolIntent {}
@available(iOS 27.3, *) extension ClockOutIntent: ToolIntent {}
@available(iOS 27.3, *) extension CompleteJobIntent: ToolIntent {}
@available(iOS 27.3, *) extension RefrigerantCheckIntent: ToolIntent {}
@available(iOS 27.3, *) extension PartStockIntent: ToolIntent {}
@available(iOS 27.3, *) extension RequestPartIntent: ToolIntent {}
@available(iOS 27.3, *) extension RepairHistoryIntent: ToolIntent {}
@available(iOS 27.3, *) extension SearchManualsIntent: ToolIntent {}
@available(iOS 27.3, *) extension AskFieldAssistIntent: ToolIntent {}
