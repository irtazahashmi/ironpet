import IronPetKit
import SwiftUI

/// The first screen of a fresh install: use the phone as a remote for IronPet on a Mac, or run IronPet on the phone.
struct ModeChoiceView: View {
    let app: AppModel

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Image(systemName: SharedSymbols.pet)
                    .font(.system(size: 56, weight: .medium))
                    .frame(width: 96, height: 96)
                    .chromeGlass(in: Circle())
                    .accessibilityHidden(true)
                Text("How do you want to use IronPet?")
                    .font(.title2.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("mode-choice-title")
                VStack(spacing: 14) {
                    choice("Connect to a computer", detail: "The phone is a remote for IronPet on your Mac.", symbol: "desktopcomputer", id: "mode-remote") {
                        app.choose(.remote)
                    }
                    choice("Run on this phone", detail: "The agent runs here, with your own API keys. No computer needed.", symbol: "iphone", id: "mode-standalone") {
                        app.choose(.standalone)
                    }
                }
                Spacer()
            }
            .padding()
            .navigationTitle("IronPet")
            .navigationBarTitleDisplayMode(.inline)
            .themedScreen()
        }
    }

    private func choice(_ title: String, detail: String, symbol: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.title2).frame(width: 36)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
                Spacer()
            }
            .padding()
            .frame(maxWidth: .infinity)
            .chromeGlass(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}
