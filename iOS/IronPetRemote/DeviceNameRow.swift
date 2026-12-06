import IronPetKit
import SwiftUI

/// The field that renames this iPhone. Empty means the model name ("iPhone 16 Pro"), which the placeholder shows. `changed` runs with
/// the name now in use, so the standalone phone logs it for the other devices to read on their next sync.
struct DeviceNameRow: View {
    var changed: (String) -> Void = { _ in }
    @State private var text: String

    init(changed: @escaping (String) -> Void = { _ in }) {
        self.changed = changed
        _text = State(initialValue: PhoneDeviceName().custom ?? "")
    }

    var body: some View {
        let name = PhoneDeviceName()
        LabeledContent("Name") {
            TextField(name.model, text: $text)
                .multilineTextAlignment(.trailing)
                .submitLabel(.done)
                .onSubmit(save)
                .onDisappear(perform: save)
                .accessibilityIdentifier("device-name-field")
        }
    }

    private func save() {
        let name = PhoneDeviceName()
        guard PhoneDeviceName.clean(text) != name.custom else { return }
        name.custom = text
        text = name.custom ?? ""
        changed(name.current)
    }
}
