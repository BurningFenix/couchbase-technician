import SwiftUI

/// What a Siri answer shows. Plain data, so every action shares one card.
struct SiriCard: Sendable {
    enum Tone: Sendable {
        case plain, good, warning, critical

        var color: Color {
            switch self {
            case .plain: .blue
            case .good: .green
            case .warning: .orange
            case .critical: .red
            }
        }
    }

    struct Badge: Sendable {
        var text: String
        var tone: Tone
        init(_ text: String, _ tone: Tone) { self.text = text; self.tone = tone }
    }

    struct Row: Sendable {
        var icon: String
        var text: String
        var tone: Tone
        init(_ icon: String, _ text: String, _ tone: Tone = .plain) { self.icon = icon; self.text = text; self.tone = tone }
    }

    var kicker: String
    var title: String
    var subtitle: String?
    var badge: Badge?
    var rows: [Row] = []
}

/// FieldCopilot's card for Siri, Spotlight and Shortcuts. Siri draws it as a
/// still picture, so it holds only text and symbols.
struct SiriCardView: View {
    let card: SiriCard

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "wrench.and.screwdriver.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(.blue, in: RoundedRectangle(cornerRadius: 7))
                Text(card.kicker)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 6)
                if let badge = card.badge {
                    Text(badge.text)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(badge.tone.color)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(badge.tone.color.opacity(0.15), in: Capsule())
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(card.title)
                    .font(.title3.weight(.bold))
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle = card.subtitle {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            ForEach(Array(card.rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: row.icon)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(row.tone.color)
                        .frame(width: 20)
                    Text(row.text)
                        .font(.subheadline)
                        .lineLimit(5)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Text("From Couchbase Lite on this iPhone")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }
}

#Preview {
    SiriCardView(card: SiriCard(
        kicker: "Refrigerant check", title: "Superheat 3.2°F", subtitle: "R-410A · 118 psig → 40°F sat · 43°F line",
        badge: .init("Too low", .critical), rows: [.init("text.book.closed", "4.8°F BELOW 8-12°F target")]))
}
