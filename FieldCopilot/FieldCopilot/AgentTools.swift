import Foundation
import FoundationModels

// MARK: - Tool activity (what the chat shows)

/// One tool invocation made by the agent while answering, recorded so the
/// chat can show a "the agent used a tool" card above the answer.
struct ToolActivity: Sendable, Identifiable, Hashable, Codable {
    var id = UUID()
    /// Card title, e.g. "Refrigerant calculator".
    let title: String
    /// The inputs the model passed, e.g. "R-410A · 118 psig · 43°F line".
    let inputs: String
    /// The computed headline, e.g. "Superheat 3.2°F".
    let result: String
}

/// Collects tool calls during one answer. Tools run on the framework's
/// executor, so this is lock-protected rather than actor-isolated (the
/// tool `call` and the MLX dispatch closure are both synchronous to it).
final class ToolCallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ToolActivity] = []
    private let onCall: (@Sendable (ToolActivity) -> Void)?

    init(onCall: (@Sendable (ToolActivity) -> Void)? = nil) {
        self.onCall = onCall
    }

    func record(_ activity: ToolActivity) {
        // A retried generation can repeat the same call; show it once.
        let isNew = lock.withLock {
            guard !items.contains(where: { $0.inputs == activity.inputs && $0.result == activity.result }) else { return false }
            items.append(activity)
            return true
        }
        if isNew { onCall?(activity) }
    }

    var all: [ToolActivity] { lock.withLock { items } }
}

// MARK: - Refrigerant calculator (deterministic)

private func f1(_ v: Double) -> String { String(format: "%.1f", v) }
/// Whole numbers without ".0". Guarded: `Int(v)` traps on values too large
/// for an Int, and readings and targets can come straight from user text.
private func whole(_ v: Double) -> String {
    abs(v) < 1e9 && v == v.rounded() ? String(Int(v)) : f1(v)
}
private func range(_ lo: Double, _ hi: Double) -> String {
    lo == hi ? "\(whole(lo))°F" : "\(whole(lo))-\(whole(hi))°F"
}

/// Superheat / subcooling / saturation math against real pressure-temperature
/// data. Small on-device models cannot do PT-chart lookups reliably, so the
/// agent is given this as a tool and told never to estimate these itself.
enum RefrigerantCalculator {
    enum Calculation: String, CaseIterable, Sendable {
        case superheat, subcooling, saturation
    }

    struct Result: Sendable {
        let calculation: Calculation
        let refrigerant: String
        let pressurePsig: Double
        let saturationTempF: Double
        let lineTempF: Double?
        /// Superheat or subcooling in °F; nil for a plain saturation lookup.
        let value: Double?
        /// Target range from the manual, as the model read it.
        var targetMinF: Double? = nil
        var targetMaxF: Double? = nil
        /// Write the result in °C (the tech's remembered preference). The
        /// tool does the conversion because the model can't: asked to, it
        /// relabelled "8-12°F" as "8-12°C" and swapped numbers between units.
        var celsius = false

        /// Deterministic comparison against the target. Small models misjudge
        /// "is 3.2 inside 8-12?" (observed: "3.2°F is within 8 to 12°F, no
        /// action needed"), so the tool states the verdict outright.
        var verdict: Verdict? {
            guard let value, let lo = targetMinF ?? targetMaxF, let hi = targetMaxF ?? targetMinF else { return nil }
            let (low, high) = (min(lo, hi), max(lo, hi))
            if value < low { return .below(low - value, low, high) }
            if value > high { return .above(value - high, low, high) }
            return .within(low, high)
        }

        enum Verdict {
            case within(Double, Double), below(Double, Double, Double), above(Double, Double, Double)
        }

        // Unit helpers: absolute temperatures convert with the offset;
        // superheat, subcooling and target ranges are DIFFERENCES (x 5/9).
        private func temp(_ f: Double) -> String { celsius ? "\(f1((f - 32) * 5 / 9))°C" : "\(whole(f))°F" }
        private func diff(_ f: Double) -> String { celsius ? "\(f1(f * 5 / 9))°C" : "\(f1(f))°F" }
        private func span(_ lo: Double, _ hi: Double) -> String {
            guard celsius else { return range(lo, hi) }
            return lo == hi ? diff(lo) : "\(f1(lo * 5 / 9))-\(f1(hi * 5 / 9))°C"
        }

        private var verdictShort: String? {
            switch verdict {
            case .within(let lo, let hi)?: "within \(span(lo, hi)) target"
            case .below(let d, let lo, let hi)?: "\(diff(d)) BELOW \(span(lo, hi)) target"
            case .above(let d, let lo, let hi)?: "\(diff(d)) ABOVE \(span(lo, hi)) target"
            case nil: nil
            }
        }

        /// Text handed back to the model as the tool output.
        var modelSummary: String {
            switch calculation {
            case .saturation:
                return "\(refrigerant) at \(whole(pressurePsig)) psig: saturation temperature \(temp(saturationTempF))."
            case .superheat:
                return "\(refrigerant) suction \(whole(pressurePsig)) psig = \(temp(saturationTempF)) saturation. Suction line \(temp(lineTempF ?? 0)). SUPERHEAT = \(diff(value ?? 0)).\(verdictSentence)"
            case .subcooling:
                return "\(refrigerant) head/liquid \(whole(pressurePsig)) psig = \(temp(saturationTempF)) saturation. Liquid line \(temp(lineTempF ?? 0)). SUBCOOLING = \(diff(value ?? 0)).\(verdictSentence)"
            }
        }

        /// The result as one or two sentences made to be heard, for Siri.
        var spoken: String {
            guard let value else {
                return "\(refrigerant) at \(whole(pressurePsig)) psig saturates at \(temp(saturationTempF))."
            }
            let name = calculation == .superheat ? "Superheat" : "Subcooling"
            let place: String = switch verdict {
            case .within(let lo, let hi)?: ", inside the \(span(lo, hi)) target"
            case .below(let d, let lo, let hi)?: ", \(diff(d)) below the \(span(lo, hi)) target"
            case .above(let d, let lo, let hi)?: ", \(diff(d)) above the \(span(lo, hi)) target"
            case nil: ""
            }
            return "\(name) is \(diff(value))\(place).\(meaningSentence.map { " " + $0 } ?? "")"
        }

        private var verdictSentence: String {
            guard let verdict else {
                return " No target range was given; compare against the target range in the sources."
            }
            // A plain sentence the model can repeat as-is: raw "VERDICT:" tags
            // and instructions in tool output got copied into answers verbatim.
            let name = calculation == .superheat ? "Superheat" : "Subcooling"
            let where_: String
            switch verdict {
            case .within(let lo, let hi): where_ = "is within the \(span(lo, hi)) target"
            case .below(let d, let lo, let hi): where_ = "is \(diff(d)) below the \(span(lo, hi)) target"
            case .above(let d, let lo, let hi): where_ = "is \(diff(d)) above the \(span(lo, hi)) target"
            }
            let units = celsius ? " (All values in °C, as the technician prefers.)" : ""
            return " Result: \(name) of \(diff(value ?? 0)) \(where_). \(meaningSentence ?? "")\(units)"
        }

        /// The textbook reading of an out-of-range value (matching the
        /// AC-5000 manual §6.2-6.3). The model reliably got the direction
        /// wrong on its own, e.g. "low superheat suggests undercharge".
        private var meaningSentence: String? {
            switch (calculation, verdict) {
            case (.superheat, .below?): "Superheat too low: the evaporator is overfed, risking liquid floodback into the compressor."
            case (.superheat, .above?): "Superheat too high: the evaporator is starved, usually an undercharge or a restricted/underfeeding metering device."
            case (.subcooling, .below?): "Subcooling too low: points to an undercharge."
            case (.subcooling, .above?): "Subcooling too high: points to an overcharge or a liquid-line restriction."
            case (.superheat, .within?): "Superheat is in range, so the metering device is feeding correctly."
            case (.subcooling, .within?): "Subcooling is in range, so the refrigerant charge is correct."
            default: nil
            }
        }

        var activity: ToolActivity {
            let line = lineTempF.map { " · \(temp($0)) line" } ?? ""
            let headline: String
            switch calculation {
            case .saturation: headline = "Saturation \(temp(saturationTempF))"
            case .superheat: headline = "Superheat \(diff(value ?? 0))"
            case .subcooling: headline = "Subcooling \(diff(value ?? 0))"
            }
            let verdictLine = verdictShort.map { " · \($0)" } ?? ""
            return ToolActivity(
                title: "Refrigerant calculator",
                inputs: "\(refrigerant) · \(whole(pressurePsig)) psig → \(temp(saturationTempF)) sat\(line)",
                result: headline + verdictLine)
        }
    }

    enum CalcError: LocalizedError {
        case unknownRefrigerant(String)
        case outOfRange(Double)
        case missingLineTemperature(Calculation)

        var errorDescription: String? {
            switch self {
            case .unknownRefrigerant(let r):
                "Unsupported refrigerant '\(r)'. Supported: \(RefrigerantCalculator.supported.joined(separator: ", "))."
            case .outOfRange(let p):
                "Pressure \(p) psig is outside the PT table (-40°F to 160°F saturation)."
            case .missingLineTemperature(let c):
                "\(c.rawValue) needs a line temperature in °F."
            }
        }
    }

    static let supported = ["R-410A", "R-22", "R-32", "R-134a"]

    /// Parses the target the model copied from the manual: "8 to 12",
    /// "10-14°F", "12". A single value (a nameplate figure) gets ±2°F.
    /// One text field is used because the small model reliably filled only
    /// one of two separate min/max number fields.
    static func parseTarget(_ text: String?) -> (Double, Double)? {
        guard let text else { return nil }
        let nums = text.split(whereSeparator: { !($0.isNumber || $0 == ".") }).compactMap { Double($0) }
        switch nums.count {
        case 0: return nil
        case 1: return (nums[0] - 2, nums[0] + 2)
        default: return (min(nums[0], nums[1]), max(nums[0], nums[1]))
        }
    }

    static func compute(calculation: String, refrigerant: String, pressurePsig: Double,
                        lineTemperatureF: Double?, targetRange: String? = nil,
                        celsius: Bool = false) throws -> Result {
        let target = parseTarget(targetRange)
        let targetMinF = target?.0, targetMaxF = target?.1
        var calc = Calculation(rawValue: calculation.lowercased()) ?? .saturation
        let (name, table) = try lookup(refrigerant)
        let sat = try saturationTemperature(psig: pressurePsig, table: table)
        // Physics beats the model's label: a line warmer than saturation is
        // superheated vapor, colder is subcooled liquid. Small models often
        // ask for "superheat" on a liquid-line reading (→ a nonsense negative
        // superheat), so the reading decides which number is meaningful.
        if calc != .saturation, let line = lineTemperatureF {
            calc = line >= sat ? .superheat : .subcooling
        }
        var value: Double?
        switch calc {
        case .saturation:
            break
        case .superheat:
            guard let line = lineTemperatureF else { throw CalcError.missingLineTemperature(calc) }
            value = line - sat
        case .subcooling:
            guard let line = lineTemperatureF else { throw CalcError.missingLineTemperature(calc) }
            value = sat - line
        }
        return Result(calculation: calc, refrigerant: name, pressurePsig: pressurePsig,
                      saturationTempF: sat, lineTempF: lineTemperatureF, value: value,
                      targetMinF: targetMinF, targetMaxF: targetMaxF, celsius: celsius)
    }

    /// Accepts "R410A", "r-410a", "410A", "Puron"…; blank defaults to R-410A,
    /// the refrigerant in every demo unit.
    private static func lookup(_ raw: String) throws -> (String, [Double]) {
        let key = raw.uppercased().filter { $0.isLetter || $0.isNumber }
        switch key {
        case "", "R410A", "410A", "PURON": return ("R-410A", PTTable.r410A)
        case "R22", "22", "HCFC22": return ("R-22", PTTable.r22)
        case "R32", "32", "HFC32": return ("R-32", PTTable.r32)
        case "R134A", "134A", "HFC134A": return ("R-134a", PTTable.r134a)
        default: throw CalcError.unknownRefrigerant(raw)
        }
    }

    /// Linear interpolation over the 5°F-step table (error under 0.3°F).
    private static func saturationTemperature(psig: Double, table: [Double]) throws -> Double {
        guard let first = table.first, let last = table.last, psig >= first, psig <= last else {
            throw CalcError.outOfRange(psig)
        }
        for i in 1..<table.count where psig <= table[i] {
            let t0 = PTTable.startF + Double(i - 1) * PTTable.stepF
            let frac = (psig - table[i - 1]) / (table[i] - table[i - 1])
            return t0 + frac * PTTable.stepF
        }
        return PTTable.startF + Double(table.count - 1) * PTTable.stepF
    }
}

/// Saturation pressures (psig) from -40°F to 160°F in 5°F steps.
private enum PTTable {
    static let startF = -40.0
    static let stepF = 5.0

    // Generated with CoolProp 8.0.0 (saturated vapor, Q=1). These four are
    // pure or near-azeotropic (R-410A glide < 0.2°F), so one curve serves
    // both superheat and subcooling.
    static let r410A: [Double] = [
        10.7, 14.0, 17.7, 21.8, 26.2, 31.0, 36.3, 42.0, 48.2,
        54.9, 62.2, 70.0, 78.4, 87.4, 97.0, 107.3, 118.4, 130.1,
        142.6, 156.0, 170.1, 185.1, 201.1, 217.9, 235.7, 254.6, 274.5,
        295.4, 317.6, 340.8, 365.4, 391.2, 418.3, 446.8, 476.8, 508.4,
        541.5, 576.3, 613.0, 651.7, 692.6,
    ]
    static let r22: [Double] = [
        0.6, 2.6, 4.9, 7.4, 10.2, 13.2, 16.5, 20.1, 24.0,
        28.3, 32.8, 37.8, 43.1, 48.8, 55.0, 61.5, 68.6, 76.1,
        84.1, 92.6, 101.6, 111.2, 121.4, 132.2, 143.6, 155.7, 168.4,
        181.8, 195.9, 210.8, 226.4, 242.8, 260.0, 278.0, 296.9, 316.7,
        337.4, 359.0, 381.7, 405.3, 430.1,
    ]
    static let r32: [Double] = [
        11.0, 14.4, 18.2, 22.3, 26.8, 31.7, 37.1, 42.9, 49.3,
        56.1, 63.5, 71.4, 80.0, 89.2, 99.1, 109.7, 121.0, 133.0,
        145.8, 159.5, 174.0, 189.5, 205.8, 223.2, 241.5, 260.9, 281.3,
        302.9, 325.7, 349.6, 374.9, 401.4, 429.3, 458.7, 489.5, 521.8,
        555.8, 591.4, 628.8, 668.1, 709.4,
    ]
    static let r134a: [Double] = [
        -7.3, -6.1, -4.8, -3.4, -1.8, 0.0, 1.9, 4.1, 6.5,
        9.1, 11.9, 15.0, 18.4, 22.1, 26.1, 30.4, 35.0, 40.1,
        45.4, 51.2, 57.4, 64.0, 71.1, 78.7, 86.7, 95.2, 104.3,
        113.9, 124.2, 135.0, 146.4, 158.4, 171.2, 184.6, 198.7, 213.6,
        229.2, 245.7, 262.9, 281.0, 300.0,
    ]
}

// MARK: - Tool definitions per backend

enum AgentTools {
    static let calculatorName = "refrigerantCalculator"
    /// Whether a message carries a gauge reading the calculator could use.
    /// The Foundation model only gets the tool for such messages: offered
    /// on every question, the on-device daemon can stall on long RAG prompts
    /// that don't need it (observed on macOS 27 / iOS 27).
    static func hasPressureReading(_ text: String) -> Bool {
        text.range(of: pressurePattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A gauge pressure as techs type it: "118 psig", "118psi", "118 lbs",
    /// "118 pounds". Group 1 is the number. Shared by the tool gate and the
    /// Qwen pre-computation so the two never disagree about a reading.
    private static let pressurePattern = #"(\d+(?:\.\d+)?)\s*(?:psig|psi|lbs?|pounds)\b"#

    static let calculatorDescription = """
    Computes refrigerant superheat, subcooling, or saturation temperature from a gauge pressure \
    (psig) and a line temperature (°F) using real pressure-temperature data. ALWAYS use this for \
    any superheat, subcooling, or saturation question - never estimate these yourself.
    """

    /// Shared by every backend so all of them log and report identically.
    static func runCalculator(calculation: String, refrigerant: String, pressurePsig: Double,
                              lineTemperatureF: Double?, targetRange: String? = nil,
                              technician: String? = nil, log: ToolCallLog) -> String {
        do {
            let result = try RefrigerantCalculator.compute(
                calculation: calculation, refrigerant: refrigerant,
                pressurePsig: pressurePsig, lineTemperatureF: lineTemperatureF,
                targetRange: targetRange, celsius: prefersCelsius(technician))
            log.record(result.activity)
            print("[AgentTools] \(result.modelSummary)")
            return result.modelSummary
        } catch {
            print("[AgentTools] Calculator error: \(error.localizedDescription)")
            return "Calculator error: \(error.localizedDescription)"
        }
    }

    // Apple Foundation model: native `Tool`.
    struct RefrigerantCalculatorTool: Tool {
        let log: ToolCallLog
        var technician: String? = nil
        let name = AgentTools.calculatorName
        let description = AgentTools.calculatorDescription

        @Generable
        struct Arguments {
            @Guide(description: "superheat (suction pressure + suction line temperature), subcooling (head/liquid pressure + liquid line temperature), or saturation (pressure only)",
                   .anyOf(["superheat", "subcooling", "saturation"]))
            var calculation: String
            @Guide(description: "Refrigerant, e.g. R-410A. Use the unit's refrigerant from the work order; R-410A if unknown.")
            var refrigerant: String
            @Guide(description: "Gauge pressure in psig")
            var pressurePsig: Double
            @Guide(description: "Measured line temperature in °F (suction line for superheat, liquid line for subcooling). 0 for a saturation lookup.")
            var lineTemperatureF: Double
            @Guide(description: "The target range for this value copied from the manual sources, both ends, e.g. '8 to 12' for '8 to 12°F superheat'. Empty string if the sources give none.")
            var targetRange: String
        }

        func call(arguments: Arguments) async throws -> String {
            AgentTools.runCalculator(
                calculation: arguments.calculation, refrigerant: arguments.refrigerant,
                pressurePsig: arguments.pressurePsig,
                // 0 is the schema's "no line temperature" value: passing it on
                // would turn a missing reading into a confident bogus result.
                lineTemperatureF: arguments.calculation == "saturation" || arguments.lineTemperatureF == 0
                    ? nil : arguments.lineTemperatureF,
                targetRange: arguments.targetRange,
                technician: technician, log: log)
        }
    }

    // MLX (Qwen) and OpenAI: OpenAI-style JSON function schema.
    static let calculatorSchema: [String: any Sendable] = [
        "type": "function",
        "function": [
            "name": calculatorName,
            "description": calculatorDescription,
            "parameters": [
                "type": "object",
                "properties": [
                    "calculation": [
                        "type": "string",
                        "enum": ["superheat", "subcooling", "saturation"],
                        "description": "superheat (suction pressure + suction line temp), subcooling (head/liquid pressure + liquid line temp), or saturation (pressure only)",
                    ] as [String: any Sendable],
                    "refrigerant": [
                        "type": "string",
                        "description": "Refrigerant, e.g. R-410A. Use the unit's refrigerant; R-410A if unknown.",
                    ] as [String: any Sendable],
                    "pressurePsig": ["type": "number", "description": "Gauge pressure in psig"] as [String: any Sendable],
                    "lineTemperatureF": ["type": "number", "description": "Measured line temperature in °F"] as [String: any Sendable],
                    "targetRange": ["type": "string", "description": "Target range for this value copied from the manual, both ends, e.g. '8 to 12'"] as [String: any Sendable],
                ] as [String: any Sendable],
                "required": ["calculation", "refrigerant", "pressurePsig"],
            ] as [String: any Sendable],
        ] as [String: any Sendable],
    ]

    /// The tech's remembered unit preference, applied by the tools.
    static func prefersCelsius(_ technician: String?) -> Bool {
        guard let technician else { return false }
        return TechMemoryStore.facts(for: technician).contains { f in
            let t = f.text.lowercased()
            return t.contains("celsius") || t.contains("°c") || t.contains("metric")
        }
    }

    // MARK: Tech memory tool

    static let rememberName = "rememberFact"
    static let rememberDescription = """
    Saves a lasting fact about the technician you're helping - a preference (units, level of detail), their \
    experience, or tools and kit they do or don't carry - so future chats can use it. Not for readings, \
    fault codes or other details of the current job.
    """

    static func runRemember(fact: String, technician: String, log: ToolCallLog) -> String {
        let added = TechMemoryStore.add(fact, for: technician)
        log.record(ToolActivity(title: "Memory", inputs: "Saved about \(technician)", result: fact))
        print("[AgentTools] Remember (\(technician)): \(fact)\(added ? "" : " [already known]")")
        return added ? "Saved." : "Already remembered."
    }

    struct RememberTool: Tool {
        let technician: String
        let log: ToolCallLog
        let name = AgentTools.rememberName
        let description = AgentTools.rememberDescription

        @Generable
        struct Arguments {
            @Guide(description: "The fact as one short third-person sentence, e.g. 'Prefers temperatures in °C.'")
            var fact: String
        }

        func call(arguments: Arguments) async throws -> String {
            AgentTools.runRemember(fact: arguments.fact, technician: technician, log: log)
        }
    }

    static let rememberSchema: [String: any Sendable] = [
        "type": "function",
        "function": [
            "name": rememberName,
            "description": rememberDescription,
            "parameters": [
                "type": "object",
                "properties": [
                    "fact": ["type": "string", "description": "The fact as one short third-person sentence, e.g. 'Prefers temperatures in °C.'"] as [String: any Sendable],
                ] as [String: any Sendable],
                "required": ["fact"],
            ] as [String: any Sendable],
        ] as [String: any Sendable],
    ]

    /// Whether a message sounds like the tech telling us about themselves.
    /// The Foundation model only gets the memory tool then (same daemon
    /// stall concern as the calculator); Qwen and OpenAI always have it.
    static func mentionsSelf(_ text: String) -> Bool {
        // The iPhone keyboard types curly apostrophes ("I’m", "don’t"), which
        // never matched the straight ones below - so on a phone this check
        // only ever fired on the word "remember".
        let t = normalized(text)
        return ["remember", "prefer", "rather", " i like", " i always", " i usually", " i never", " i don't",
                " i dont", " i do not", " i use ", " i work", " i'm ", " im ", " i am ", " i've ", " ive ",
                " my ", " we usually", " our van", " call me", " years", " carry", " junior", " senior",
                " step-by-step", " step by step"].contains { t.contains($0) }
    }

    private static func normalized(_ text: String) -> String {
        " " + text.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'") + " "
    }

    /// Stricter than `mentionsSelf`: the message states a lasting fact, so
    /// the model is offered the memory tool. Excludes bare "my"/"I'm", which
    /// match ordinary questions ("What's my superheat?") and cost Qwen a full
    /// extra pass whenever it called the tool needlessly. The broader
    /// background extraction pass still catches the rest.
    static func statesLastingFact(_ text: String) -> Bool {
        let t = normalized(text)
        return ["prefer", "rather", "remember", " i always", " i usually", " i never", " i don't carry", " i dont carry",
                " i do not carry", " i carry", " i work", " years", " call me", " junior", " senior",
                "step by step", "step-by-step"].contains { t.contains($0) }
    }

    /// Whether a message might report a fix (worth the background fix check).
    /// Only a question with no fix verb is skipped: "What's my superheat?"
    /// never reports a fix, "Found it — … re-routed it" does.
    static func mightReportFix(_ text: String) -> Bool {
        let t = normalized(text)
        guard t.trimmingCharacters(in: .whitespaces).hasSuffix("?") else { return true }
        return ["found", "fixed", "replaced", "re-routed", "rerouted", "swapped", "cleaned", "tightened", "repaired",
                "reseated", "re-seated", "re-strapped", "turned out", "it was", "was the", "was clogged", "was loose",
                "was bad", "cleared", "sorted it", "changed", "installed", "adjusted", "flushed", "reset", "blew",
                "unplugged"].contains { t.contains($0) }
    }

    // MARK: Reading pre-computation (Qwen)

    private static func matches(_ pattern: String, in text: String) -> [NSTextCheckingResult] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        return re.matches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func number(_ m: NSTextCheckingResult, _ group: Int, in text: String) -> Double? {
        guard let r = Range(m.range(at: group), in: text) else { return nil }
        return Double(text[r])
    }

    /// For Qwen: when a message holds one unambiguous reading, run the
    /// calculator in code before generating, so the answer needs ONE pass
    /// instead of two (each Qwen tool round re-prefills the whole prompt:
    /// ~5 s on a Mac, more on a phone). Returns the tool's result sentence,
    /// or nil to leave it to the model's tool call. Strict on purpose: one
    /// psig value, one °F value, one clear calculation, and one target range
    /// found in a manual source next to the measurement word.
    static func precomputeReading(question: String, sources: [SearchResult], refrigerant: String?,
                                  technician: String?, log: ToolCallLog) -> String? {
        func skip(_ why: String) -> String? {
            if hasPressureReading(question) { print("[AgentTools] Reading not pre-computed: \(why)") }
            return nil
        }
        let pressures = matches(pressurePattern, in: question)
        guard pressures.count == 1, let psig = number(pressures[0], 1, in: question) else { return skip("needs exactly one psig value") }
        let temps = matches(#"(\d+(?:\.\d+)?)\s*(?:°\s*F|º\s*F|degrees?\s*F\b|deg\s*F\b)"#, in: question)
        guard temps.count == 1, let lineF = number(temps[0], 1, in: question) else { return skip("needs exactly one °F value") }
        guard matches(#"\d\s*(?:°\s*C|degrees?\s*C\b)"#, in: question).isEmpty else { return skip("°C value present") }

        let q = question.lowercased()
        let suction = q.contains("suction")
        let liquidSide = q.contains("head") || q.contains("liquid") || q.contains("discharge")
        guard suction != liquidSide else { return skip("ambiguous: suction and liquid side both/neither named") }
        let calculation = suction ? "superheat" : "subcooling"
        let keyword = suction ? "superheat" : "subcool"

        // Refrigerant: from the question if named, else the unit's.
        let named: String? = {
            let compact = q.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: " ", with: "")
            if compact.contains("r410a") || compact.contains("puron") { return "R-410A" }
            if compact.contains("r134a") { return "R-134a" }
            if compact.contains("r22") { return "R-22" }
            if compact.contains("r32") { return "R-32" }
            return nil
        }()
        if let named, let refrigerant, named != refrigerant { return skip("question names \(named), unit is \(refrigerant)") }

        guard let target = manualTarget(for: suction ? .superheat : .subcooling, in: sources) else {
            return skip("no single target range near '\(keyword)' in the manual sources")
        }

        let result = runCalculator(calculation: calculation, refrigerant: named ?? refrigerant ?? "R-410A",
                                   pressurePsig: psig, lineTemperatureF: lineF,
                                   targetRange: "\(target.0) to \(target.1)", technician: technician, log: log)
        guard !result.hasPrefix("Calculator error") else { return skip(result) }
        print("[AgentTools] Reading pre-computed for Qwen (one generation pass): \(calculation), target \(target.0)-\(target.1)°F")
        return result
    }

    /// The target range the manual gives for a measurement, or nil when no
    /// source gives one or a source gives two. Looks at the best-ranked MANUAL
    /// source (never the work-order briefing or service history, whose dates
    /// look like "N-M") with exactly one range in °F within ~80 characters of
    /// the measurement word and no other measurement word in between.
    static func manualTarget(for calculation: RefrigerantCalculator.Calculation, in sources: [SearchResult]) -> (Double, Double)? {
        guard calculation != .saturation else { return nil }
        let keyword = calculation == .superheat ? "superheat" : "subcool"
        let other = calculation == .superheat ? "subcool" : "superheat"
        for source in sources where !source.isFieldNote && source.page > 0 {
            // Every index below is into `lower`: lowercasing can change a
            // string's length ("İ"), so indices from the original text
            // must never be used on the lowercased copy.
            let lower = source.text.lowercased()
            var found: [(Double, Double)] = []
            for m in matches(#"(?<![\d.-])(\d{1,2}(?:\.\d)?)\s*(?:to|-|–)\s*(\d{1,2}(?:\.\d)?)(?![\d-])\s*(?:°\s*F|degrees?\s*F\b)"#, in: lower) {
                guard let lo = number(m, 1, in: lower), let hi = number(m, 2, in: lower), lo < hi,
                      let range = Range(m.range, in: lower) else { continue }
                let start = lower.distance(from: lower.startIndex, to: range.lowerBound)
                let end = lower.distance(from: lower.startIndex, to: range.upperBound)
                let window = lower.index(lower.startIndex, offsetBy: max(0, start - 80))..<lower.index(lower.startIndex, offsetBy: min(lower.count, end + 80))
                var near = false
                var searchFrom = window.lowerBound
                while let hit = lower.range(of: keyword, range: searchFrom..<window.upperBound) {
                    let between = hit.lowerBound < range.lowerBound
                        ? lower[hit.upperBound..<range.lowerBound] : lower[range.upperBound..<hit.lowerBound]
                    if !between.contains(other) { near = true; break }
                    searchFrom = hit.upperBound
                }
                if near, !found.contains(where: { $0 == (lo, hi) }) { found.append((lo, hi)) }
            }
            if found.count == 1 { return found[0] }
            if found.count > 1 { return nil }
        }
        return nil
    }

    /// Dispatches a JSON-arguments tool call (MLX or OpenAI) by name.
    static func dispatch(name: String, arguments: [String: Any], log: ToolCallLog,
                         technician: String? = nil) -> String {
        if name == rememberName {
            guard let technician, let fact = arguments["fact"] as? String else { return "Nothing saved." }
            return runRemember(fact: fact, technician: technician, log: log)
        }
        guard name == calculatorName else { return "Unknown tool '\(name)'." }
        func number(_ key: String) -> Double? {
            switch arguments[key] {
            case let d as Double: d
            case let i as Int: Double(i)
            case let n as NSNumber: n.doubleValue
            case let s as String: Double(s.filter { $0.isNumber || $0 == "." || $0 == "-" })
            default: nil
            }
        }
        guard let pressure = number("pressurePsig") else {
            return "Calculator error: pressurePsig is required."
        }
        return runCalculator(
            calculation: arguments["calculation"] as? String ?? "saturation",
            refrigerant: arguments["refrigerant"] as? String ?? "R-410A",
            pressurePsig: pressure,
            lineTemperatureF: number("lineTemperatureF"),
            targetRange: arguments["targetRange"].map { "\($0)" },
            technician: technician, log: log)
    }
}
