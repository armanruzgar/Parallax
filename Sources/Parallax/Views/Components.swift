import AppKit
import SwiftUI

struct AppIcon: View {
    var path: String

    var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(forFile: path))
            .resizable()
            .aspectRatio(contentMode: .fit)
    }
}

@MainActor
private let relativeFormatter: RelativeDateTimeFormatter = {
    let formatter = RelativeDateTimeFormatter()
    formatter.dateTimeStyle = .named
    return formatter
}()

/// How long ago something happened. Pages update once a minute, so their time can be a little behind it.
@MainActor
func relativeTime(_ date: Date, now: Date) -> String {
    relativeFormatter.localizedString(for: min(date, now), relativeTo: now)
}

@MainActor
func resetText(_ date: Date, now: Date) -> String {
    "\(date <= now ? "Reset" : "Resets") \(relativeFormatter.localizedString(for: date, relativeTo: now))"
}

struct UsageBar: View {
    var window: UsageWindow

    var body: some View {
        TimelineView(.everyMinute) { context in
            let percent = window.percent(at: context.date)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(window.title).font(.callout)
                    Spacer()
                    Text("\(percent)%").font(.callout.monospacedDigit().weight(.semibold))
                }
                ProgressView(value: Double(percent), total: 100)
                    .tint(percent >= 100 ? .red : percent >= 85 ? .orange : .accentColor)
                if let resetsAt = window.resetsAt {
                    Text(resetText(resetsAt, now: context.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct UsageBadge: View {
    var account: UsageAccount

    var body: some View {
        if account.signedIn && !account.windows.isEmpty {
            TimelineView(.everyMinute) { context in
                let now = context.date
                if let headline = account.headline(at: now) {
                    Text("\(headline.percent)%")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((account.badgeState(at: now) == .stale ? Color.secondary : color(headline.percent)).opacity(0.18), in: Capsule())
                        .foregroundStyle((account.badgeState(at: now) == .stale ? Color.secondary : color(headline.percent)))
                        .help("\(account.label): \(headline.title) \(headline.percent)% used")
                }
            }
        }
    }

    private func color(_ percent: Int) -> Color {
        percent >= 100 ? .red : percent >= 85 ? .orange : .green
    }
}

struct RunningDot: View {
    var running: Bool

    var body: some View {
        Circle()
            .fill(running ? Color.green : Color.secondary.opacity(0.3))
            .frame(width: 8, height: 8)
            .accessibilityLabel(running ? "Running" : "Not running")
    }
}
