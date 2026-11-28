import AppIntents
import SwiftUI
import WidgetKit

/// The "Start IronPet recording" control for Control Center, the lock screen and the Action button. The switch follows the recording.
@available(iOS 18.0, *)
struct RoomRecordingControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: RecordingControlState.controlKind, provider: RecordingControlValueProvider()) { recording in
            ControlWidgetToggle("Start IronPet recording", isOn: recording, action: SetRoomRecordingIntent()) { isOn in
                Label(isOn ? "Recording" : "Off", systemImage: isOn ? "record.circle.fill" : "record.circle")
            }
        }
        .displayName("Start IronPet recording")
        .description("Records the room and sends the audio to your computer as a meeting.")
    }
}
