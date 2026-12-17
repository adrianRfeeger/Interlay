import AppIntents
import SwiftUI
import WidgetKit

@main
struct InterlayControls: WidgetBundle {
    var body: some Widget {
        SwitchDeviceControl()
        NowPlayingControl()
        RingControl()
        ClipboardControl()
        SendFilesControl()
        PlaybackControl()
    }
}

private protocol DeviceControl: ControlWidget {
    var action: InterlayControlAction { get }
    var title: LocalizedStringResource { get }
    var icon: String { get }
}

private extension DeviceControl {

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.adrianfeeger.Interlay.controls." + action.rawValue) {
            ControlWidgetButton(action: NativeControlIntent(action)) {
                Label(String(localized: title), systemImage: icon)
            }
        }
        .displayName(title)
        .description("Use this action on the device selected in Interlay.")
    }
}

private struct RingControl: DeviceControl {
    let action = InterlayControlAction.ring
    let title: LocalizedStringResource = "Ring Phone"
    let icon = "bell"
}

private struct ClipboardControl: DeviceControl {
    let action = InterlayControlAction.clipboard
    let title: LocalizedStringResource = "Send Clipboard"
    let icon = "doc.on.clipboard"
}

private struct SendFilesControl: DeviceControl {
    let action = InterlayControlAction.sendFiles
    let title: LocalizedStringResource = "Send Files"
    let icon = "paperplane"
}

private struct PlaybackControl: DeviceControl {
    let action = InterlayControlAction.playback
    let title: LocalizedStringResource = "Play or Pause"
    let icon = "playpause"
}

private struct SwitchDeviceControl: DeviceControl {
    let action = InterlayControlAction.switchDevice
    let title: LocalizedStringResource = "Switch Device"
    let icon = "ipad.and.iphone"
}

private struct NowPlayingControl: DeviceControl {
    let action = InterlayControlAction.nowPlaying
    let title: LocalizedStringResource = "Now Playing on Phone"
    let icon = "music.note"
}
