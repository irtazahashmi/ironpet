import IronPetKit
import SwiftUI

/// Pairing that starts on the phone (issue 704): the Macs found on the network, and an address field for a Mac that is not found.
/// A Mac in the list is asked at once. Whoever answers, the user presses Allow on the Mac after checking the six digits.
struct PairFromPhoneSection: View {
    let ask: AskPairingModel
    @State private var browser = MacBrowser()
    @State private var address = ""
    @State private var enteringAddress = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch ask.state {
            case .asking:
                HStack(spacing: 8) { ProgressView(); Text("Asking the Mac…") }.accessibilityIdentifier("ask-connecting")
                fallbackCode
                cancelButton
            case .comparing(let digits):
                comparison(digits)
                fallbackCode
                cancelButton
            case .idle, .denied, .failed:
                found
                if case .denied = ask.state { Text("The Mac refused. Ask again if that was a mistake.").foregroundStyle(.red).accessibilityIdentifier("ask-denied") }
                if case .failed(let message) = ask.state { Label(message, systemImage: SharedSymbols.warning).foregroundStyle(.red).accessibilityIdentifier("ask-failed") }
                addressEntry
            }
        }
        .onAppear { browser.start() }
        .onDisappear { browser.stop() }
    }

    private var found: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Macs on this network").font(.headline)
            if browser.macs.isEmpty {
                Text(browser.failure ?? "Looking for Macs with IronPet. The Remote API must be on in the Mac's Settings › Devices.")
                    .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("found-macs-empty")
            }
            ForEach(browser.macs) { mac in
                Button { ask.ask(mac.baseURL) } label: {
                    Label(mac.name, systemImage: "laptopcomputer").frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered).accessibilityIdentifier("found-mac-\(mac.name)")
            }
        }
    }

    @ViewBuilder private var addressEntry: some View {
        if enteringAddress {
            VStack(alignment: .leading, spacing: 8) {
                TextField("my-mac.tailnet.ts.net:47380", text: $address)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    .textFieldStyle(.roundedBorder).accessibilityIdentifier("pair-address-field")
                Button("Continue") { ask.ask(address: address) }
                    .buttonStyle(.borderedProminent).disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityIdentifier("pair-address-continue")
                Text("The phone then shows a code. On the Mac, open Settings › Devices › Pair with a code and type it.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } else {
            Button("Mac not listed? Enter its address") { enteringAddress = true }.accessibilityIdentifier("pair-enter-address")
        }
    }

    private func comparison(_ digits: String) -> some View {
        VStack(spacing: 8) {
            Text("Check that the Mac shows").font(.subheadline).foregroundStyle(.secondary)
            Text(digits).font(.system(size: 44, weight: .semibold, design: .monospaced)).tracking(6)
                .accessibilityIdentifier("pair-comparison-code")
            Text("If the digits match, click Allow on the Mac. If they differ, click Deny and cancel here.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity).padding()
        .background(SharedTheme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder private var fallbackCode: some View {
        if let code = ask.shortCode, let link = ask.link {
            VStack(alignment: .leading, spacing: 6) {
                Text("Type this on the Mac, under Settings › Devices › Pair with a code").font(.subheadline)
                Text(code).font(.system(size: 28, weight: .semibold, design: .monospaced)).accessibilityIdentifier("pair-short-code")
                Text(link).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled).accessibilityIdentifier("pair-short-link")
                ShareLink(item: link) { Label("Share link", systemImage: "square.and.arrow.up") }.font(.footnote)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var cancelButton: some View {
        Button("Cancel", role: .cancel) { ask.cancel() }.accessibilityIdentifier("ask-cancel")
    }
}
