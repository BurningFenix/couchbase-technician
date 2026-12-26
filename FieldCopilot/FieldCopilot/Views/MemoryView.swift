import SwiftUI

/// "What Field Assist knows about you": the stated facts the assistant
/// saved (deletable) and the profile it has observed from the tech's work.
/// Both are handed to the model with every answer.
struct MemoryView: View {
    @Environment(ChatEngine.self) private var engine
    @State private var confirmForgetAll = false

    private var name: String { engine.activeUser.displayName }

    var body: some View {
        List {
            Section {
                MemoryHeroCard(name: name, initials: engine.activeUser.initials,
                               factCount: engine.techFacts.count, activity: engine.techActivity)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }

            Section {
                if engine.techFacts.isEmpty {
                    EmptyFactsCard()
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(engine.techFacts) { fact in
                        FactRow(fact: fact)
                            .swipeActions {
                                Button("Forget", systemImage: "trash", role: .destructive) {
                                    withAnimation { engine.forgetTechFact(fact.id) }
                                }
                            }
                            .contextMenu {
                                Button("Forget this", systemImage: "trash", role: .destructive) {
                                    withAnimation { engine.forgetTechFact(fact.id) }
                                }
                            }
                    }
                }
            } header: {
                sectionHeader("You told me", icon: "bubble.left.and.text.bubble.right")
            } footer: {
                if !engine.techFacts.isEmpty {
                    Text("Swipe left on a line to forget it.")
                }
            }

            Section {
                if engine.techActivity.isEmpty {
                    Text("Nothing yet. This fills in as you work jobs, ask questions and share fixes.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(observations) { item in
                        ObservationRow(item: item)
                    }
                }
            } header: {
                sectionHeader("What I've noticed", icon: "sparkle.magnifyingglass")
            } footer: {
                Text("Learned from your jobs, questions and field notes. It updates as you work and is never written by the AI.")
            }
        }
        .navigationTitle("Memory")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !engine.techFacts.isEmpty {
                Button("Forget all", role: .destructive) { confirmForgetAll = true }
            }
        }
        .confirmationDialog("Forget everything you told Field Assist?", isPresented: $confirmForgetAll,
                            titleVisibility: .visible) {
            Button("Forget all \(engine.techFacts.count)", role: .destructive) {
                withAnimation { engine.clearTechMemory() }
            }
        } message: {
            Text("What it noticed from your work stays, because it comes from your jobs and notes.")
        }
        .onAppear { engine.reloadTechFacts() }
    }

    private func sectionHeader(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .textCase(nil)
    }

    private var observations: [MemoryObservation] {
        let a = engine.techActivity
        var items: [MemoryObservation] = []
        if a.jobsAssigned > 0 {
            items.append(MemoryObservation(icon: "checkmark.seal.fill", tint: .green, title: "\(a.jobsCompleted) of \(a.jobsAssigned) jobs completed",
                                     detail: a.latestCompleted.map { "Latest: \($0)" }))
        }
        if let top = a.models.first {
            let others = a.models.dropFirst().map(\.name).joined(separator: ", ")
            items.append(MemoryObservation(icon: "fan.fill", tint: .blue, title: "Works mostly on the \(top.name)",
                                     detail: "\(top.count) job\(top.count == 1 ? "" : "s")" + (others.isEmpty ? "" : " · also \(others)")))
        }
        if !a.topics.isEmpty {
            items.append(MemoryObservation(icon: "questionmark.bubble.fill", tint: .orange,
                                     title: "Asks most about \(a.topics.map(\.name).joined(separator: ", "))",
                                     detail: "\(a.questionsAsked) question\(a.questionsAsked == 1 ? "" : "s") asked so far"))
        } else if a.questionsAsked > 0 {
            items.append(MemoryObservation(icon: "questionmark.bubble.fill", tint: .orange,
                                     title: "\(a.questionsAsked) question\(a.questionsAsked == 1 ? "" : "s") asked so far",
                                     detail: "Recurring topics show up here once they repeat"))
        }
        if a.notesShared > 0 {
            items.append(MemoryObservation(icon: "person.2.fill", tint: .purple,
                                     title: "Shared \(a.notesShared) field note\(a.notesShared == 1 ? "" : "s") with the team",
                                     detail: a.confirmedBy.isEmpty ? "No confirmations yet" : "Confirmed by \(a.confirmedBy.joined(separator: ", "))"))
        }
        return items
    }
}

struct MemoryObservation: Identifiable {
    let icon: String
    let tint: Color
    let title: String
    let detail: String?
    var id: String { title }
}

/// Gradient header: who the memory is about and the headline numbers.
private struct MemoryHeroCard: View {
    let name: String
    let initials: String
    let factCount: Int
    let activity: TechActivity

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                ZStack {
                    Circle().fill(.white.opacity(0.22))
                    Text(initials)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                }
                .frame(width: 56, height: 56)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "brain.head.profile.fill")
                        .font(.caption)
                        .foregroundStyle(.indigo)
                        .padding(5)
                        .background(.white, in: Circle())
                        .offset(x: 4, y: 4)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text("What Field Assist knows about \(name)")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Used in every answer · learns as you work")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                }
            }

            HStack(spacing: 8) {
                StatPill(value: factCount, label: factCount == 1 ? "fact" : "facts")
                StatPill(value: activity.jobsCompleted, label: "jobs done")
                StatPill(value: activity.questionsAsked, label: "questions")
                StatPill(value: activity.notesShared, label: activity.notesShared == 1 ? "note" : "notes")
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(colors: [Color(red: 0.29, green: 0.25, blue: 0.85), Color(red: 0.55, green: 0.24, blue: 0.78)],
                           startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 22)
        )
        .padding(.vertical, 4)
    }
}

private struct StatPill: View {
    let value: Int
    let label: String

    var body: some View {
        VStack(spacing: 1) {
            Text("\(value)")
                .font(.title3.weight(.bold))
                .monospacedDigit()
                .contentTransition(.numericText())
            Text(label)
                .font(.caption2.weight(.medium))
                .opacity(0.85)
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }
}

/// One stated fact, with an icon guessed from what it's about.
private struct FactRow: View {
    let fact: MemoryFact

    private var style: (icon: String, tint: Color, kind: String) {
        let t = fact.text.lowercased()
        if t.contains("celsius") || t.contains("°c") || t.contains("fahrenheit") || t.contains("metric") || t.contains("unit") {
            return ("thermometer.medium", .red, "Units")
        }
        if t.contains("year") || t.contains("senior") || t.contains("junior") || t.contains("experience") || t.contains("new to") || t.contains("newer") {
            return ("star.fill", .yellow, "Experience")
        }
        if t.contains("carr") || t.contains("van") || t.contains("tool") || t.contains("manifold") || t.contains("gauge") || t.contains("meter") {
            return ("wrench.and.screwdriver.fill", .blue, "Kit")
        }
        if t.contains("step") || t.contains("detail") || t.contains("brief") || t.contains("explain") {
            return ("list.number", .teal, "How to answer")
        }
        if t.contains("always") || t.contains("usually") || t.contains("first") || t.contains("never") {
            return ("arrow.triangle.turn.up.right.diamond.fill", .orange, "Habit")
        }
        return ("brain.head.profile", .indigo, "About you")
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: style.icon)
                .font(.body.weight(.semibold))
                .foregroundStyle(style.tint)
                .frame(width: 38, height: 38)
                .background(style.tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(fact.text)
                    .font(.body)
                HStack(spacing: 6) {
                    Text(style.kind.uppercased())
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(style.tint)
                    Text("·").foregroundStyle(.secondary)
                    Text("Learned \(fact.createdAt.formatted(.relative(presentation: .named)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

private struct ObservationRow: View {
    let item: MemoryObservation

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: item.icon)
                .font(.body)
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(item.tint.gradient, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                    .font(.body.weight(.medium))
                if let detail = item.detail {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// Empty state for stated facts: what to say to teach it something.
private struct EmptyFactsCard: View {
    private let examples = ["I prefer temperatures in °C", "I don’t carry a digital manifold",
                            "I’m newer to chillers, give me step-by-step"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "brain.head.profile")
                    .font(.title2)
                    .foregroundStyle(.indigo)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tell Field Assist about yourself")
                        .font(.headline)
                    Text("Mention it in any chat and it remembers.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(examples, id: \.self) { example in
                    Text("“\(example)”")
                        .font(.subheadline)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.indigo.opacity(0.1), in: Capsule())
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(.indigo.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
        )
    }
}
