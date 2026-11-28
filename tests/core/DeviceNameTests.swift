import Foundation
import CoreFoundation

struct RemoteDeviceInfo {
    enum DeviceType: Int32 {
        case unknown = 0, phone, tablet, computer
        static func fromRawValue(value: Int) -> DeviceType { DeviceType(rawValue: Int32(value)) ?? .unknown }
    }
}

@main struct DeviceNameTests {
    static func writePreference(_ suite: String, key: String, value: String?) throws {
        let writer = Process()
        writer.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        writer.arguments = ["--write", suite, key] + (value.map { [$0] } ?? [])
        try writer.run()
        writer.waitUntilExit()
        precondition(writer.terminationStatus == 0)
    }

    static func awaitName(_ expected: String, defaults: UserDefaults) {
        let deadline = Date(timeIntervalSinceNow: 3)
        while AQCurrentHostName(defaults: defaults) != expected && Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        precondition(AQCurrentHostName(defaults: defaults) == expected, "External preference change was not observed")
    }

    static func main() throws {
        let args = CommandLine.arguments
        if args.count >= 4 && args[1] == "--write" {
            let value = args.count == 5 ? args[4] as CFString : nil
            CFPreferencesSetAppValue(args[3] as CFString, value, args[2] as CFString)
            precondition(CFPreferencesAppSynchronize(args[2] as CFString))
            return
        }
        #if AIRQUICK_APP_PUBLIC_TRANSPORT
        let key = AQAppDeviceNameDefaultsKey, ignoredKey = AQTweakDeviceNameDefaultsKey
        #else
        let key = AQTweakDeviceNameDefaultsKey, ignoredKey = AQAppDeviceNameDefaultsKey
        #endif
        let suite = "AirQuickDeviceNameTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            defaults.synchronize()
        }
        let original = AQCurrentHostName(defaults: defaults)
        precondition(!original.isEmpty)
        defaults.set("Other product name", forKey: ignoredKey)
        precondition(AQCurrentHostName(defaults: defaults) == original, "App and tweak names must be isolated")

        for name in ["Quick Share iPhone", "受信用 iPhone 📱", String(repeating: "a", count: 100),
                     String(repeating: "あ", count: 33) + "a", String(repeating: "📱", count: 25)] {
            defaults.set("  \(name)  ", forKey: key)
            precondition(AQCurrentHostName(defaults: defaults) == name)
            let endpoint = EndpointInfo(name: AQCurrentHostName(defaults: defaults), deviceType: .phone).serialize()
            precondition(EndpointInfo(data: endpoint)?.name == name)
        }
        let malformed: [Any] = ["", "  \n  ", "a\nb", "a\tb", "a\u{7f}b", "a\u{85}b", "a\u{0}b",
                                String(repeating: "a", count: 101), String(repeating: "あ", count: 34),
                                String(repeating: "📱", count: 26), ["name"], ["name": "value"], 42, true]
        for value in malformed {
            defaults.set(value, forKey: key)
            precondition(AQCurrentHostName(defaults: defaults) == original, "Malformed name must use the real device name: \(value)")
        }
        defaults.removeObject(forKey: key)
        precondition(AQCurrentHostName(defaults: defaults) == original)

        defaults.set("Initial name", forKey: key)
        precondition(defaults.synchronize())
        precondition(AQCurrentHostName(defaults: defaults) == "Initial name")
        try writePreference(suite, key: key, value: "Changed externally 📱")
        awaitName("Changed externally 📱", defaults: defaults)
        try writePreference(suite, key: key, value: nil)
        awaitName(original, defaults: defaults)
        print("Device name selection, validation, product isolation and external preference update/removal PASS")
    }
}
