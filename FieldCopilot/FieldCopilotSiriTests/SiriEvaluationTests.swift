import Evaluations
import SiriEvaluations
import Testing
import XCTest

// Asks the real Siri and checks which FieldCopilot action it picks (Apple's
// SiriEvaluations, iOS 27.3).
//
// Needs an iPhone, not the Simulator: unlocked, Siri set up, Developer Mode
// on, and Settings > Developer > Enable UI Automation on. Run it with the
// "FieldCopilot Siri" scheme. The questions leave the work orders as they
// were: the step checked off is opened again, and the sign-off is declined.
//
// The first time, Siri asks "I can help you with requests like that in
// FieldCopilot from now on. Is that OK?" and the question counts as a miss.
// Ask Siri "What's my next job?" by hand first, and say yes.

private final class BundleMarker {}

/// The app's bundle id: this test bundle's own id without ".SiriTests", so it
/// follows whatever id is set in Signing & Capabilities.
private let appID = (Bundle(for: BundleMarker.self).bundleIdentifier ?? "").replacingOccurrences(of: ".SiriTests", with: "")

private let field = IntentDefinitions(bundleIdentifier: appID)

struct SiriEvaluation: Evaluation {
    let name: String
    let dataset: SiriScenarioLoader

    var evaluators: Evaluators { SiriExpectationEvaluator() }

    /// The app is on screen for every question, so its name isn't needed.
    func subject(from sample: SiriScenario) async throws -> SiriScenarioSubject {
        await openApp()
        return try await SiriService.run(scenario: sample)
    }

    func aggregateMetrics(using aggregator: inout MetricsAggregator) {
        Self.computeSiriMetrics(into: &aggregator)
    }
}

@MainActor
private func openApp() async {
    let app = XCUIApplication(bundleIdentifier: appID)
    app.launch()
    // The tabs appear once the embedding model is in memory.
    _ = app.buttons["Work"].waitForExistence(timeout: 60)
    try? await Task.sleep(for: .seconds(3))
}

@Suite(.serialized)
struct SiriEvaluationTests {
    @Test(.evaluates(SiriEvaluation(name: "Questions on the job", dataset: SiriScenarioLoader {
        SiriScenario {
            UserTurn("What's my next job?") { Calls { field.intents["NextJobIntent"] } }
        }
        SiriScenario {
            UserTurn("How many jobs do I have left today?") { Calls { field.intents["ListJobsIntent"] } }
        }
        SiriScenario {
            UserTurn("What's the next step on this job?") {
                Calls { field.intents["NextStepIntent"] }
                Calls(.disallowed) { field.intents["CheckStepIntent"] }
            }
        }
        SiriScenario {
            UserTurn("Do I have a contactor on the van?") { Calls { field.intents["PartStockIntent"] } }
        }
        SiriScenario {
            UserTurn("What fixed E11 before on the AC-5000?") { Calls { field.intents["RepairHistoryIntent"] } }
        }
        SiriScenario {
            UserTurn("Suction is reading 118 psi and the suction line is 43 degrees. What's my superheat?") {
                Calls { field.intents["RefrigerantCheckIntent"] }
                SiriResponse(.contains("3.2"))
            }
        }
        SiriScenario {
            // Either the manual search or the repair history may answer.
            UserTurn("What does E11 mean on the chiller?") { SiriResponse(.contains("low superheat")) }
        }
    })))
    func questions() { check() }

    /// Written after the descriptions were final, and not tuned against.
    @Test(.evaluates(SiriEvaluation(name: "Fresh wordings", dataset: SiriScenarioLoader {
        SiriScenario {
            UserTurn("Have we got any filter driers?") { Calls { field.intents["PartStockIntent"] } }
        }
        SiriScenario {
            UserTurn("Look up how to test the motor insulation.") { Calls { field.intents["SearchManualsIntent"] } }
        }
        SiriScenario {
            UserTurn("What am I supposed to do now on this one?") { Calls { field.intents["NextStepIntent"] } }
        }
        SiriScenario {
            UserTurn("Head pressure is 365 and the liquid line is 98. Is the charge okay?") {
                Calls { field.intents["RefrigerantCheckIntent"] }
                SiriResponse(.contains("11.9"))
            }
        }
    })))
    func freshWordings() { check() }

    @Test(.evaluates(SiriEvaluation(name: "Changes", dataset: SiriScenarioLoader {
        SiriScenario {
            UserTurn("Check off the next step.") { Calls { field.intents["CheckStepIntent"] } }
            UserTurn("Actually, undo that step.") { Calls { field.intents["CheckStepIntent"] } }
        }
        SiriScenario {
            // Siri asks first; declining must leave the job open.
            UserTurn("Close out this job.") {}
            UserTurn("Not yet.") { Calls(.disallowed) { field.intents["CompleteJobIntent"] } }
        }
    })))
    func changes() { check() }

    private func check() {
        let result = EvaluationContext.current.result
        let score = result.aggregateValue(.mean(of: .intentsAllPass))
        print("[Siri] \(result.evaluationID): \(score)")
        #expect(result.errors.inferenceFailureCount == 0)
        #expect(score >= 0.8)
    }
}
