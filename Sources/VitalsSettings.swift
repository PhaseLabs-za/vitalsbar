// VitalsSettings.swift — settings store shared by VitalsBar AND Starter
// (both binaries compile this file; the starter's menu reads/flip-writes
// the same settings.json the app obeys at launch).

import Foundation

struct VitalsSettings: Codable {
    var compact: Bool = false
}

enum VitalsSettingsStore {
    static let path =
        NSHomeDirectory() + "/Library/Application Support/VitalsBar/settings.json"

    static func load() -> VitalsSettings {
        let def = VitalsSettings()
        guard let data = FileManager.default.contents(atPath: path) else {
            write(def)
            return def
        }
        return (try? JSONDecoder().decode(VitalsSettings.self, from: data)) ?? def
    }

    @discardableResult
    static func toggleCompact() -> Bool {
        var s = load()
        s.compact.toggle()
        write(s)
        return s.compact
    }

    static func write(_ s: VitalsSettings) {
        guard let data = try? JSONEncoder().encode(s) else { return }
        try? data.write(to: URL(fileURLWithPath: path))
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: path)
    }
}
