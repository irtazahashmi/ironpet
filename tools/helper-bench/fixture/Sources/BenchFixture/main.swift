import AppKit
import BenchFixtureCore
import CoreGraphics
import SwiftUI

// The fixture app of the helper benchmark. `BenchFixture --session-state` prints the login session's lock state and exits; the runner
// reads it before the bench app runs. Otherwise `--reset <scene>` starts a scene and `--state-dir <folder>` says where `fixture.json` goes
// (default: the BENCH_STATE environment variable, else the current folder).

let arguments = CommandLine.arguments
if arguments.contains("--session-state") {
    print(SessionState(dictionary: CGSessionCopyCurrentDictionary() as? [String: Any]).json)
    exit(0)
}

// `--dismiss-sheet deny` tells the running fixture that the user closed its permission sheet, then exits.
if arguments.contains("--dismiss-sheet") {
    DistributedNotificationCenter.default().postNotificationName(Notification.Name(FixtureNotifications.dismissSheet), object: nil, userInfo: nil,
                                                                 deliverImmediately: true)
    exit(0)
}

func value(after flag: String) -> String? {
    guard let at = arguments.firstIndex(of: flag), arguments.indices.contains(at + 1) else { return nil }
    return arguments[at + 1]
}

let stateFolder = value(after: "--state-dir") ?? ProcessInfo.processInfo.environment["BENCH_STATE"] ?? FileManager.default.currentDirectoryPath
guard let startScene = FixtureScene(rawValue: value(after: "--reset") ?? "buttons") else {
    FileHandle.standardError.write(Data("unknown scene; use one of \(FixtureScene.allCases.map(\.rawValue).joined(separator: ", "))\n".utf8))
    exit(2)
}

let app = NSApplication.shared
let delegate = FixtureDelegate(folder: URL(fileURLWithPath: stateFolder), scene: startScene)
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
