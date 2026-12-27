import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import EventKit
import Foundation
import IronPetCore
import UserNotifications

/// The Mac adapter for `PermissionProbe`: the framework call for each permission. Accessibility, Screen Recording and Input
/// Monitoring answer only granted or not, so a missing grant reads as `denied`.
struct MacPermissionProbe: PermissionProbe {
    init() {}

    func isApplicable(_ permission: SystemPermission) -> Bool {
        switch permission {
        case .automationITerm:
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: SystemPermission.iTermBundleID) != nil
        default:
            true
        }
    }

    func status(_ permission: SystemPermission) async -> PermissionStatus {
        switch permission {
        case .accessibility:
            return AXIsProcessTrusted() ? .granted : .denied
        case .screenRecording:
            return CGPreflightScreenCaptureAccess() ? .granted : .denied
        case .inputMonitoring:
            return CGPreflightListenEventAccess() ? .granted : .denied
        case .microphone:
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: return .granted
            case .denied: return .denied
            case .restricted: return .restricted
            default: return .notDetermined
            }
        case .calendars:
            switch EKEventStore.authorizationStatus(for: .event) {
            case .fullAccess: return .granted
            case .restricted: return .restricted
            case .notDetermined: return .notDetermined
            default: return .denied // `.writeOnly` cannot read events, so it counts as not granted.
            }
        case .reminders:
            switch EKEventStore.authorizationStatus(for: .reminder) {
            case .fullAccess: return .granted
            case .restricted: return .restricted
            case .notDetermined: return .notDetermined
            default: return .denied // `.writeOnly` cannot read reminders, so it counts as not granted.
            }
        case .notifications:
            // `UNUserNotificationCenter.current()` traps outside an app bundle, as under `swift run` and in tests (see `Notifier`).
            guard Bundle.main.isApp else { return .unavailable }
            switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
            case .authorized, .provisional, .ephemeral: return .granted
            case .denied: return .denied
            default: return .notDetermined
            }
        case .automationITerm:
            return await Self.automationStatus(askUserIfNeeded: false)
        }
    }

    func request(_ permission: SystemPermission) async {
        switch permission {
        case .accessibility:
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
        case .inputMonitoring:
            _ = CGRequestListenEventAccess()
        case .microphone:
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        case .calendars:
            _ = await EventKitCalendar.requestAccess()
        case .reminders:
            _ = await EventKitCalendar.requestRemindersAccess()
        case .notifications:
            guard Bundle.main.isApp else { return }
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        case .automationITerm:
            _ = await Self.automationStatus(askUserIfNeeded: true)
        }
    }

    /// `AEDeterminePermissionToAutomateTarget` blocks while the prompt is up, so it runs off the main thread. It cannot answer
    /// for an app that is not running.
    private static func automationStatus(askUserIfNeeded: Bool) async -> PermissionStatus {
        let id = SystemPermission.iTermBundleID
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty else { return .unavailable }
        return await Task.detached {
            let target = NSAppleEventDescriptor(bundleIdentifier: id)
            let wildcard = AEEventClass(0x2A2A_2A2A) // typeWildCard: any event
            let result = AEDeterminePermissionToAutomateTarget(target.aeDesc, wildcard, AEEventID(0x2A2A_2A2A), askUserIfNeeded)
            switch result {
            case noErr: return PermissionStatus.granted
            case OSStatus(errAEEventNotPermitted): return .denied
            case OSStatus(errAEEventWouldRequireUserConsent): return .notDetermined
            default: return .unavailable
            }
        }.value
    }
}
