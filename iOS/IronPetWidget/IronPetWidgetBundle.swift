import SwiftUI
import WidgetKit

@main
struct IronPetWidgetBundle: WidgetBundle {
    var body: some Widget {
        PetStatusWidget()
        PetLiveActivity()
        MeetingRecordingLiveActivity()
        VoiceListeningLiveActivity()
        if #available(iOS 18.0, *) { RoomRecordingControl() }
    }
}
