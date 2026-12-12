import Foundation

/// The name this iPhone shows on the other devices. iOS 16 and later return only "iPhone" for `UIDevice.current.name` without Apple's
/// user-assigned device name entitlement, so the name is the model ("iPhone 16 Pro", from the hardware identifier) unless the user typed
/// one in Settings.
public struct PhoneDeviceName {
    public static let customKey = "deviceName.custom"
    public static let maxLength = 60

    /// What the name is when the identifier is not in the table.
    public static let fallback = "iPhone"

    private let defaults: UserDefaults
    private let identifier: () -> String

    /// `identifier` is the hardware identifier ("iPhone17,1"); the default reads it from this device or, in the simulator, from the
    /// model it simulates.
    public init(defaults: UserDefaults = .standard, identifier: @escaping () -> String = { PhoneDeviceName.hardwareIdentifier() }) {
        self.defaults = defaults
        self.identifier = identifier
    }

    /// The name the user typed, trimmed, or nil when there is none.
    public var custom: String? {
        get { Self.clean(defaults.string(forKey: Self.customKey)) }
        nonmutating set {
            if let name = Self.clean(newValue) { defaults.set(name, forKey: Self.customKey) } else { defaults.removeObject(forKey: Self.customKey) }
        }
    }

    /// The model name, such as "iPhone 16 Pro".
    public var model: String { Self.modelName(forIdentifier: identifier()) }

    /// The custom name, or the model name when there is none.
    public var current: String { custom ?? model }

    /// Trims `name` and cuts it to `maxLength`. Nil for a blank one.
    public static func clean(_ name: String?) -> String? {
        guard let name else { return nil }
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxLength))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func modelName(forIdentifier identifier: String) -> String {
        models[identifier] ?? fallback
    }

    /// `utsname.machine`, or in the simulator the identifier of the model it simulates, since `machine` is then the Mac's ("arm64").
    public static func hardwareIdentifier(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let simulated = environment["SIMULATOR_MODEL_IDENTIFIER"], !simulated.isEmpty { return simulated }
        #if os(Windows)
        return "Windows" // No uname on Windows.
        #else
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { buffer in
            String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        }
        #endif
    }

    static let models: [String: String] = [
        "iPhone10,1": "iPhone 8", "iPhone10,4": "iPhone 8",
        "iPhone10,2": "iPhone 8 Plus", "iPhone10,5": "iPhone 8 Plus",
        "iPhone10,3": "iPhone X", "iPhone10,6": "iPhone X",
        "iPhone11,2": "iPhone XS", "iPhone11,4": "iPhone XS Max", "iPhone11,6": "iPhone XS Max", "iPhone11,8": "iPhone XR",
        "iPhone12,1": "iPhone 11", "iPhone12,3": "iPhone 11 Pro", "iPhone12,5": "iPhone 11 Pro Max", "iPhone12,8": "iPhone SE (2nd generation)",
        "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12", "iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max",
        "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max", "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13",
        "iPhone14,6": "iPhone SE (3rd generation)", "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus",
        "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max", "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus",
        "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max", "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus",
        "iPhone17,5": "iPhone 16e",
        "iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max", "iPhone18,3": "iPhone 17", "iPhone18,4": "iPhone Air",
    ]
}
