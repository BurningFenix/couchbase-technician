import ActivityKit
import SwiftUI
import WidgetKit

@main
struct FieldCopilotWidgets: WidgetBundle {
    var body: some Widget { JobLiveActivity() }
}

/// The clocked-in job on the Lock Screen and in the Dynamic Island: time on
/// site and the next step. While it runs, Siri also takes requests like
/// "what's the next step?" without hearing the app's name.
struct JobLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: JobActivityAttributes.self) { context in
            LockScreenView(job: context.attributes, state: context.state)
                .widgetURL(context.attributes.url)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.attributes.workOrder, systemImage: "wrench.and.screwdriver.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(context.attributes.tint)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Clock(zero: context.state.clockZero)
                        .font(.headline)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(context.attributes.title).font(.headline).lineLimit(1)
                        NextStep(state: context.state).font(.subheadline)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                Image(systemName: "wrench.and.screwdriver.fill").foregroundStyle(context.attributes.tint)
            } compactTrailing: {
                Clock(zero: context.state.clockZero)
                    .font(.caption2)
                    .frame(maxWidth: 52)
            } minimal: {
                Image(systemName: "wrench.and.screwdriver.fill").foregroundStyle(context.attributes.tint)
            }
            .widgetURL(context.attributes.url)
        }
    }
}

private struct LockScreenView: View {
    let job: JobActivityAttributes
    let state: JobActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.title).font(.headline).lineLimit(1)
                    Text("\(job.workOrder) · \(job.unit)").font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 12)
                Clock(zero: state.clockZero)
                    .font(.title2.weight(.semibold))
                    .frame(maxWidth: 96, alignment: .trailing)
            }
            NextStep(state: state).font(.subheadline)
            ProgressView(value: Double(state.stepsDone), total: Double(max(state.stepsTotal, 1)))
                .tint(state.nextStep == nil ? .green : job.tint)
                .accessibilityLabel("\(state.stepsDone) of \(state.stepsTotal) steps done")
        }
        .padding(16)
    }
}

private struct NextStep: View {
    let state: JobActivityAttributes.ContentState

    var body: some View {
        if let step = state.nextStep {
            Label(step, systemImage: "circle").lineLimit(2)
        } else {
            Label("All steps done. Ready to complete", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        }
    }
}

/// Counts up by itself, so the app doesn't have to update it every second.
private struct Clock: View {
    let zero: Date

    var body: some View {
        Text(timerInterval: zero...Date.distantFuture, countsDown: false)
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            .lineLimit(1)
    }
}

private extension JobActivityAttributes {
    var tint: Color { isEmergency ? .red : .blue }

    /// Handled by the app's `onOpenURL`.
    var url: URL? {
        var parts = URLComponents()
        parts.scheme = "fieldcopilot"
        parts.host = "job"
        parts.queryItems = [URLQueryItem(name: "id", value: jobId)]
        return parts.url
    }
}

#Preview("Clocked in", as: .content, using: JobActivityAttributes(
    jobId: "job::wo-4821", workOrder: "WO-4821", title: "E11 low-superheat alarm", unit: "Rooftop Chiller A-204", isEmergency: false)) {
    JobLiveActivity()
} contentStates: {
    JobActivityAttributes.ContentState(clockZero: .now.addingTimeInterval(-2517), nextStep: "Read superheat at the compressor", stepsDone: 0, stepsTotal: 5)
    JobActivityAttributes.ContentState(clockZero: .now.addingTimeInterval(-4000), nextStep: nil, stepsDone: 5, stepsTotal: 5)
}
