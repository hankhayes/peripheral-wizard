import Foundation

/// Loads and saves mappings to
/// `~/Library/Application Support/PeripheralWizard/mappings.json`.
struct MappingStore {
    let url: URL

    init() {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("PeripheralWizard", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.init(url: dir.appendingPathComponent("mappings.json"))
    }

    /// Designated init — also used by tests to target a temp file.
    init(url: URL) {
        self.url = url
    }

    func load() -> [Mapping] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([Mapping].self, from: data)) ?? []
    }

    func save(_ mappings: [Mapping]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(mappings) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
