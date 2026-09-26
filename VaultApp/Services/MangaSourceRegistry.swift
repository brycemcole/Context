import Foundation

/// A live source adapter. Every bundled source implements this so the browse
/// and add-to-library UI can treat all sources uniformly.
protocol MangaSourceAdapter: Sendable {
    var source: MangaSource { get }
    func listingResults(listing: MangaSourceListing, page: Int) async throws -> (items: [MangaSourceItem], hasMore: Bool)
    func search(query: String, page: Int) async throws -> (items: [MangaSourceItem], hasMore: Bool)
    func chapters(for item: MangaSourceItem) async throws -> [MangaSourceChapter]
}

/// Owns the set of sources Context can browse. Ships MangaDex bundled and lets
/// the user add more by pasting a link. Enabled source IDs persist in
/// UserDefaults; the active source set is derived from the known registry.
enum MangaSourceRegistry {
    private static let defaultsKey = "manga.enabledSourceIDs"
    private static let customSourcesKey = "manga.customSources"

    /// All adapters Context knows about. Ordered by name for a stable list.
    static let bundled: [MangaSourceAdapter] = [MangaDexSourceAdapter()]

    static let webSources: [MangaSource] = [
        MangaSource(id: "web.mangaplus", name: "MANGA Plus", url: URL(string: "https://mangaplus.shueisha.co.jp/")!, listings: [], supportsSearch: false, kind: .mangaPlus),
        MangaSource(id: "web.weebcentral", name: "Weeb Central", url: URL(string: "https://weebcentral.com/")!, listings: [], supportsSearch: false, kind: .weebCentral),
        MangaSource(id: "web.mangafire", name: "MangaFire", url: URL(string: "https://mangafire.to/")!, listings: [], supportsSearch: false, kind: .mangaFire)
    ]

    private static func sourceSet(from adapters: [MangaSourceAdapter]) -> [MangaSource] {
        adapters.compactMap { $0.source }
    }

    private static func customSources() -> [MangaSource] {
        guard let data = UserDefaults.standard.data(forKey: customSourcesKey) else { return [] }
        return (try? JSONDecoder().decode([MangaSource].self, from: data)) ?? []
    }

    private static func saveCustomSources(_ sources: [MangaSource]) {
        guard let data = try? JSONEncoder().encode(sources) else { return }
        UserDefaults.standard.set(data, forKey: customSourcesKey)
    }

    /// The currently-enabled sources, preserving the user's preferred order.
    static func enabledSources() -> [MangaSource] {
        let hidden = Set(UserDefaults.standard.stringArray(forKey: "manga.hiddenSourceIDs") ?? [])
        let known = (sourceSet(from: bundled) + webSources + customSources()).filter { !hidden.contains($0.id) }
        guard let ids = UserDefaults.standard.stringArray(forKey: defaultsKey) else { return known }
        let byID = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = ids.compactMap { byID[$0] }
        let orderedIDs = Set(ordered.map(\.id))
        return ordered + known.filter { !orderedIDs.contains($0.id) }
    }

    static func adapter(for source: MangaSource) -> MangaSourceAdapter? {
        bundled.first { $0.source.id == source.id }
    }

    /// Adds a source by pasting a link. Recognizes known hostnames and returns
    /// the matching source. Unknown links are accepted as a custom source but
    /// will surface a reachability note until an adapter exists.
    static func addSource(fromLink raw: String) -> MangaSource? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }

        let kind = MangaSourceKind.from(host: url.host)
        let added: MangaSource
        if kind != .unknown, let matched = (sourceSet(from: bundled) + webSources).first(where: { $0.kind == kind }) {
            added = matched
        } else {
            // Custom source: store a descriptor with no listings. The browser
            // shows a reachability note until a matching adapter ships.
            let custom = MangaSource(
                id: "custom.\(url.absoluteString)",
                name: url.host ?? url.absoluteString,
                url: url,
                listings: [],
                supportsSearch: false,
                kind: .unknown
            )
            var stored = customSources()
            if !stored.contains(where: { $0.id == custom.id }) {
                stored.append(custom)
                saveCustomSources(stored)
            }
            added = custom
        }

        var hidden = UserDefaults.standard.stringArray(forKey: "manga.hiddenSourceIDs") ?? []
        hidden.removeAll { $0 == added.id }
        UserDefaults.standard.set(hidden, forKey: "manga.hiddenSourceIDs")

        // Persist the id so the source survives relaunch.
        var ids = UserDefaults.standard.stringArray(forKey: defaultsKey) ?? sourceSet(from: bundled).map(\.id)
        if !ids.contains(added.id) { ids.append(added.id) }
        UserDefaults.standard.set(ids, forKey: defaultsKey)
        return added
    }

    /// Removes a source from the browse list. Custom sources are forgotten
    /// entirely; bundled sources can be re-added by link.
    static func removeSource(_ source: MangaSource) {
        var hidden = UserDefaults.standard.stringArray(forKey: "manga.hiddenSourceIDs") ?? []
        if !hidden.contains(source.id) { hidden.append(source.id) }
        UserDefaults.standard.set(hidden, forKey: "manga.hiddenSourceIDs")
        var ids = UserDefaults.standard.stringArray(forKey: defaultsKey) ?? sourceSet(from: bundled).map(\.id)
        ids.removeAll { $0 == source.id }
        UserDefaults.standard.set(ids, forKey: defaultsKey)
        saveCustomSources(customSources().filter { $0.id != source.id })
    }
}
