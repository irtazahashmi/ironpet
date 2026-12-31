import IronPetKit
import SwiftUI

/// The line under a session in a Chats list (mockup 01a): the device whose open chat it is, with its icon, then the folder and the time.
struct SessionCaption: View {
    var device: RemoteDeviceLabel?
    var parts: [String]

    var body: some View {
        let rest = parts.filter { !$0.isEmpty }.joined(separator: " · ")
        Group {
            if let device {
                Text(Image(systemName: device.symbol)) + Text(" \(device.name)") + Text(rest.isEmpty ? "" : " · \(rest)")
            } else {
                Text(rest)
            }
        }
        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        .accessibilityIdentifier(device == nil ? "session-caption" : "session-device-\(device?.name ?? "")")
    }
}

/// Why a session of another device is read-only here, above the input (mockup 03), with New chat to go back to the server's own chat.
struct SessionNotice: View {
    var text: String
    var symbol: String
    var newChat: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(text, systemImage: symbol).font(.footnote).accessibilityElement(children: .combine).accessibilityIdentifier("session-notice")
            if let newChat {
                Button(action: newChat) { Label("New chat", systemImage: SharedSymbols.newChat).font(.footnote) }
                    .padding(.leading, 26).accessibilityIdentifier("session-new-chat")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.vertical, 8)
        .background(.thinMaterial)
    }
}

extension PhoneSessionDevice {
    var label: RemoteDeviceLabel { RemoteDeviceLabel(name: name, symbol: symbol) }
}
