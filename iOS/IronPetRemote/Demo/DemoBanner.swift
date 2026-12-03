import SwiftUI

private struct ExitDemoKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    /// Leaves demo mode. Nil outside the demo, so a screen shows its demo controls only while it runs.
    var exitDemo: (() -> Void)? {
        get { self[ExitDemoKey.self] }
        set { self[ExitDemoKey.self] = newValue }
    }
}

/// The strip at the top of every tab while the demo runs: what this is, and the way out.
struct DemoBanner: View {
    let exit: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Label("Demo", systemImage: "play.rectangle.on.rectangle")
                .font(.footnote.weight(.semibold))
            // At large text sizes the line drops out rather than squeezing the button.
            ViewThatFits(in: .horizontal) {
                Text("Sample data, no Mac connected").lineLimit(1)
                Color.clear.frame(width: 0, height: 0)
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Button("Exit demo", action: exit)
                .font(.footnote.weight(.semibold))
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .accessibilityIdentifier("demo-exit")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("demo-banner")
    }
}

/// The first section of Settings and of the Device sheet while the demo runs.
struct DemoExitSection: View {
    let exit: () -> Void

    var body: some View {
        Section {
            Button("Exit demo", role: .destructive, action: exit).accessibilityIdentifier("demo-exit-settings")
        } header: {
            Text("Demo")
        } footer: {
            Text("You are looking at sample data. Nothing is sent anywhere. Exit to pair this phone with IronPet on your Mac.")
        }
    }
}
