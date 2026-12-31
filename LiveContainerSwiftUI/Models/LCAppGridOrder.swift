import Foundation

struct LCAppFolder: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    var appIDs: [String] = []
}

enum LCAppFolders {
    private static let key = "LCAppFolders"
    private static let defaults = UserDefaults(suiteName: LCSharedUtils.appGroupID()) ?? .standard

    static var all: [LCAppFolder] {
        guard let data = defaults.data(forKey: key),
              let folders = try? JSONDecoder().decode([LCAppFolder].self, from: data) else { return [] }
        return folders
    }

    static func save(_ folders: [LCAppFolder]) {
        guard let data = try? JSONEncoder().encode(folders) else { return }
        defaults.set(data, forKey: key)
    }

    static func folderID(for appID: String) -> UUID? {
        all.first { $0.appIDs.contains(appID) }?.id
    }

    static func assign(_ appID: String, to folderID: UUID?) {
        var folders = all
        for index in folders.indices {
            folders[index].appIDs.removeAll { $0 == appID }
            if folders[index].id == folderID { folders[index].appIDs.append(appID) }
        }
        save(folders)
    }
}

struct LCAppGridOrder {
    let hidden: Bool
    let defaults: UserDefaults
    let canWrite: Bool

    private var key: String {
        hidden ? "LCHiddenAppGridOrder" : "LCAppGridOrder"
    }

    // Distinguish separate installations of the same bundle.
    static func identifier(bundleID: String, relativePath: String) -> String {
        "\(bundleID):\(relativePath)"
    }

    func restore<T>(_ apps: [T], id: (T) -> String) -> [T] {
        let saved = defaults.stringArray(forKey: key)
        let result = saved.map { arrange(apps, id: id, order: $0) } ?? apps
        if canWrite {
            let identifiers = result.map(id)
            if identifiers != saved { save(identifiers) }
        }
        return result
    }

    // Other instances and the share extension may see only a subset of the grid.
    func save(_ identifiers: [String]) {
        guard canWrite else { return }
        defaults.set(identifiers, forKey: key)
    }

    private func arrange<T>(_ apps: [T], id: (T) -> String, order: [String]) -> [T] {
        var remaining = Dictionary(grouping: apps, by: id)
        var result = order.flatMap { remaining.removeValue(forKey: $0) ?? [] }
        result.append(contentsOf: apps.filter { remaining[id($0)] != nil })
        return result
    }
}
