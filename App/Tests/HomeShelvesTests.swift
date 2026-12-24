import Testing
import TMDBKit

@Test func homeSeparatesLibraryFromDiscoveryAndKeepsFeaturedOrder() {
    let entries = LearningCatalog.allEntries
    let refs = Dictionary(uniqueKeysWithValues: entries.enumerated().map {
        ($0.element.id, TMDBRef(type: $0.element.type, id: $0.offset))
    })
    let shelves = HomeShelves(refs: refs, inLibrary: { $0.id.isMultiple(of: 2) })
    #expect(shelves.heroes == entries.filter(\.featured))
    #expect(shelves.heroes.count == 5)
    #expect(shelves.library == entries.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? $0.element : nil })
    #expect(Set(shelves.library).isDisjoint(with: shelves.discover))
    #expect(Set(shelves.library + shelves.discover) == Set(entries))
}

@Test func homeHandlesPartialCatalogDuplicateMatchesAndEmptyLibrary() {
    let missing = HomeShelves(refs: [:], inLibrary: { _ in false })
    #expect(missing.heroes.isEmpty && missing.library.isEmpty && missing.discover.isEmpty)
    let refs = ["friends": TMDBRef(type: .tv, id: 1), "modern-family": TMDBRef(type: .tv, id: 1),
                "toy-story": TMDBRef(type: .movie, id: 1)]
    let offline = HomeShelves(refs: refs, inLibrary: { _ in false })
    #expect(offline.heroes.map(\.id) == ["friends", "toy-story"])
    #expect(offline.library.isEmpty)
    #expect(offline.discover == offline.heroes)
    let matched = HomeShelves(refs: refs, inLibrary: { _ in true })
    #expect(matched.discover.isEmpty)
    #expect(matched.library == offline.discover)
}
