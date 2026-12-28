import XCTest
@testable import IronPet
@testable import IronPetCore
import IronPetMacServer

/// Builds an `IronPetAPI` over in-memory stores, so an area's tests drive it only through the API. Each step adds its own
/// stores here as its namespace appears.
@MainActor
enum APITestSupport {
    /// The API over in-memory stores. `now` is the clock the task store uses, and `database` its database when a test shares one.
    static func makeAPI(events: APIEventBus? = nil, now: @escaping () -> Date = Date.init, database: Database? = nil,
                        automations: [Automation] = [], clock: AutomationTestClock = AutomationTestClock(),
                        signals: SignalStore? = nil, bubbles: BubbleStore? = nil, notifications: NotificationStore? = nil, sessions: SessionStore? = nil, chat: ChatSession? = nil,
                        meeting: MeetingRecorder? = nil, meetingLibrary: MeetingLibrary? = nil, config: ConfigStore? = nil, speech: SpeechOutput? = nil, petAssets: PetAssets? = nil,
                        files: FileIntake? = nil, usage: UsageStore? = nil, agents: AgentRegistry? = nil,
                        configureAutomations: ((AutomationService) -> Void)? = nil) -> IronPetAPI {
        TestMemory.isolate()
        let tasks = TaskStore(database: database ?? memoryDatabase(), now: now)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ironpet-api-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        APITempFolders.shared.track(dir)
        let paths = AutomationPaths(file: dir.appendingPathComponent("automations.json"), directory: dir.appendingPathComponent("automations"))
        let store = AutomationStore(paths: paths, defaults: { automations }, watch: false)
        let service = AutomationService(store: store, engine: AutomationEngine(env: clock.environment))
        service.runShell = { _, _ in CommandResult(code: 0, stdout: "ok") }
        configureAutomations?(service)
        let chat = chat ?? ChatSession(restore: false, speech: SpeechPlayer())
        return IronPetAPI(stores: .init(tasks: tasks, automations: service, signals: signals ?? SignalStore(), bubbles: bubbles ?? BubbleStore(), notifications: notifications ?? NotificationStore(database: memoryDatabase()), sessions: sessions ?? SessionStore(), chat: chat,
                                 meeting: meeting ?? MeetingController(), meetingLibrary: meetingLibrary ?? MeetingLibrary(root: dir.appendingPathComponent("meetings")),
                                 config: config ?? ConfigStore(memory: Config()),
                                 speech: speech ?? chat.speech,
                                 petAssets: petAssets ?? MacPetAssets(library: dir.appendingPathComponent("pets"), bundled: nil,
                                                                      backgrounds: dir.appendingPathComponent("backgrounds")),
                                 files: files ?? FolderFileIntake(directory: dir.appendingPathComponent("attachments")),
                                 usage: usage ?? UsageStore(database: memoryDatabase()), agents: agents,
                                 dashboards: DashboardStore(paths: DashboardPaths(root: dir.appendingPathComponent("dashboards")), watch: false)),
                          events: events)
    }

    static func memoryDatabase() -> Database {
        Database.open(path: nil, migrations: AppMigrations.all).database
    }
}

/// Removes the `ironpet-api-*` folders `makeAPI` creates once the test that asked for them finishes, pass or fail.
/// XCTest calls `testCaseDidFinish` after teardown, so the API objects are done with the folder by then.
final class APITempFolders: NSObject, XCTestObservation, @unchecked Sendable {
    static let shared = APITempFolders()
    private let lock = NSLock()
    private var folders: [URL] = []
    private var registered = false

    func track(_ folder: URL) {
        lock.lock()
        defer { lock.unlock() }
        if !registered {
            registered = true
            XCTestObservationCenter.shared.addTestObserver(self)
        }
        folders.append(folder)
    }

    func testCaseDidFinish(_ testCase: XCTestCase) {
        lock.lock()
        let done = folders
        folders = []
        lock.unlock()
        for folder in done { try? FileManager.default.removeItem(at: folder) }
    }
}
