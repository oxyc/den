import DenKit
import DenLibraryClient
import QuartzCore
import SwiftUI

@MainActor final class MobileCardAdmissionOwner {}

/// Which of a row's or grid's cards are mounted, read one card at a time: each slot observes its own index, so
/// admitting or retiring a card redraws that slot alone, never the container and every other card in it.
@MainActor
final class MobileHydratedIndices {
    @MainActor @Observable final class Cell {
        fileprivate(set) var hydrated: Bool
        init(_ hydrated: Bool) { self.hydrated = hydrated }
    }

    private(set) var indices: Set<Int> = []
    private var cells: [Int: Cell] = [:]

    func cell(_ index: Int) -> Cell {
        if let cell = cells[index] { return cell }
        let cell = Cell(indices.contains(index))
        cells[index] = cell
        return cell
    }

    func replace(with next: Set<Int>) {
        guard next != indices else { return }
        let changed = next.symmetricDifference(indices)
        indices = next
        for index in changed { cells[index]?.hydrated = next.contains(index) }
    }

    func insert(_ index: Int) { replace(with: indices.union([index])) }
    func formIntersection(_ other: Set<Int>) { replace(with: indices.intersection(other)) }
    func removeAll() { replace(with: []) }
}

/// One card's place in a windowed row or grid: the card while it is admitted, else its geometry-only placeholder.
struct MobileHydratedSlot<Content: View, Placeholder: View>: View {
    let cell: MobileHydratedIndices.Cell
    /// VoiceOver reads every card, so all of them stay mounted.
    let always: Bool
    @ViewBuilder let content: () -> Content
    @ViewBuilder let placeholder: () -> Placeholder

    var body: some View {
        if always || cell.hydrated { content() } else { placeholder() }
    }
}

/// One construction clock for every mobile row/grid. Independent per-row sleeps allow every shelf to spend its
/// allowance in the same frame; this round-robin clock caps aggregate SwiftUI card-tree admission instead.
@MainActor
final class MobileCardAdmissionClock {
    static let shared = MobileCardAdmissionClock()
    static let maximumAdmissionsPerFrame = 4
    static let frameBudget: CFTimeInterval = 0.007

    private var jobs: [ObjectIdentifier: () -> Bool] = [:]
    private var order: [ObjectIdentifier] = []
    private var cursor = 0
    private var displayLink: CADisplayLink?

    func schedule(_ owner: MobileCardAdmissionOwner, work: @escaping () -> Bool) {
        let id = ObjectIdentifier(owner)
        if jobs[id] == nil { order.append(id) }
        jobs[id] = work
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(runDisplayFrame))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func cancel(_ owner: MobileCardAdmissionOwner) {
        remove(ObjectIdentifier(owner))
        if order.isEmpty { stop() }
    }

    /// Deterministic seam used by tests; production additionally stops at the wall-clock frame deadline.
    @discardableResult
    func runFrame(maximumWork: Int = maximumAdmissionsPerFrame) -> Int {
        runFrame(maximumWork: maximumWork, deadline: nil)
    }

    @discardableResult
    private func runFrame(maximumWork: Int, deadline: CFTimeInterval?) -> Int {
        var admitted = 0
        while !order.isEmpty, admitted < maximumWork,
              deadline.map({ CACurrentMediaTime() < $0 }) ?? true {
            if cursor >= order.count { cursor = 0 }
            let id = order[cursor]
            guard let job = jobs[id] else { remove(id); continue }
            admitted += 1
            if job() { cursor = (cursor + 1) % order.count } else { remove(id) }
        }
        if order.isEmpty { stop() }
        return admitted
    }

    @objc private func runDisplayFrame() {
        _ = runFrame(
            maximumWork: Self.maximumAdmissionsPerFrame,
            deadline: CACurrentMediaTime() + Self.frameBudget
        )
    }

    private func remove(_ id: ObjectIdentifier) {
        jobs[id] = nil
        guard let index = order.firstIndex(of: id) else { return }
        order.remove(at: index)
        if index < cursor { cursor -= 1 }
        if cursor >= order.count { cursor = 0 }
    }

    private func stop() {
        displayLink?.invalidate(); displayLink = nil; cursor = 0
    }
}

enum MobilePosterMetadata {
    /// Other Versions' per-card line ("2019 · Remake"), worded in the profile's language each render, so a
    /// language change or a replaced shelf never leaves a stale caption.
    static func versionCaptions(_ shelf: DiscoveryShelf, items: [MediaItem],
                                locale: Locale) -> [MediaIdentifier: String] {
        Dictionary(items.compactMap { item in
            shelf.versionNotes[item.identifier].map {
                (item.identifier, AppLocalization.versionCaption(year: item.year, note: $0, locale: locale).text)
            }
        }) { first, _ in first }
    }

    /// The line under a poster's title, in `locale`: the row's own caption, else the year — and for a series its
    /// size, worded from its counts here ("2019 · 2 seasons").
    static func caption(for item: MediaItem, explicit: String? = nil, seriesSize: PosterSeriesSize? = nil,
                        locale: Locale) -> String? {
        if let explicit, !explicit.isEmpty { return AppLocalization.posterCaption(explicit, locale: locale) }
        let year = item.year.map(String.init)
        guard item.mediaType == .tv else { return year }
        return [year, MobileLocalization.seriesSize(seriesSize, locale: locale)].compactMap { $0 }
            .joined(separator: " · ")
    }
}

/// Which series have an episode mark, as the episode store last projected them (`MobileEpisodeCollectionsModel`),
/// read one series at a time: a poster observes its own series, so a mark on another redraws nothing there.
@MainActor
final class MobileSeriesMarks {
    @MainActor @Observable final class Cell {
        fileprivate(set) var marked: Bool
        init(_ marked: Bool) { self.marked = marked }
    }

    private var marked: Set<MediaIdentifier> = []
    private var cells: [MediaIdentifier: Cell] = [:]

    func isMarked(_ id: MediaIdentifier) -> Bool {
        if let cell = cells[id] { return cell.marked }
        let cell = Cell(marked.contains(id))
        cells[id] = cell
        return cell.marked
    }

    func replace(_ next: Set<MediaIdentifier>) {
        guard next != marked else { return }
        let changed = next.symmetricDifference(marked)
        marked = next
        for id in changed { cells[id]?.marked = next.contains(id) }
    }
}

/// Per-series `@Observable` cells for `MobileAppState.newEpisodes`, mirroring `MobileSeriesMarks` so publishing
/// new episodes only invalidates the cards whose new-episode coordinate actually changed.
@MainActor
final class MobileNewEpisodeMarks {
    @MainActor @Observable final class Cell {
        fileprivate(set) var coord: EpisodeCoord?
        init(_ coord: EpisodeCoord?) { self.coord = coord }
    }

    private var coords: [MediaIdentifier: EpisodeCoord] = [:]
    private var cells: [MediaIdentifier: Cell] = [:]

    func coord(for id: MediaIdentifier) -> EpisodeCoord? {
        if let cell = cells[id] { return cell.coord }
        let cell = Cell(coords[id])
        cells[id] = cell
        return cell.coord
    }

    func replace(with episodes: [NewEpisode]) {
        let next = Dictionary(episodes.map { ($0.identifier, $0.coord) }, uniquingKeysWith: { first, _ in first })
        guard next != coords else { return }
        let keys = Set(coords.keys).union(next.keys)
        coords = next
        for id in keys where cells[id]?.coord != next[id] {
            cells[id]?.coord = next[id]
        }
    }
}

enum MobilePosterStanding {
    /// Every poster's standing, whichever shelf draws it: the shared decision Apple TV's posters make
    /// (`TitleStanding.of`), from the title's library record and whether its series has an episode mark.
    @MainActor
    static func resolve(_ id: MediaIdentifier, record: LibraryRecord?, marks: MobileSeriesMarks) -> TitleStanding? {
        TitleStanding.of(record, started: id.mediaType == .tv && marks.isMarked(id))
    }
}

/// Rails use a fixed width so the next poster peeks into view. Grids use flexible whole-card columns: exactly
/// two equal halves on iPhone, and as many evenly filled columns as fit on iPad.
enum MobilePosterGridLayout {
    static let spacing: CGFloat = 16

    static func columns(_ sizeClass: UserInterfaceSizeClass?) -> [GridItem] {
        if sizeClass == .regular {
            return [GridItem(.adaptive(minimum: 164), spacing: spacing)]
        }
        return Array(repeating: GridItem(.flexible(minimum: 0), spacing: spacing), count: 2)
    }
}

/// The browser and tvOS both keep layout slots for far-away cards without retaining their image/navigation
/// graphs. SwiftUI's lazy grids do not promise the same retirement boundary, so mobile grids use this explicit,
/// deterministic near-viewport window as well.
enum MobileGridHydrationWindow {
    static let maximumHydrated = 32

    static func initial(itemCount: Int, count: Int = 12) -> Set<Int> {
        Set(0..<min(max(0, itemCount), max(0, count)))
    }

    static func target(visible: Set<Int>, itemCount: Int) -> Set<Int> {
        guard itemCount > 0, !visible.isEmpty else { return [] }
        let live = Set(visible.filter { (0..<itemCount).contains($0) }.sorted().suffix(maximumHydrated))
        var admitted = live
        for index in live.sorted(by: >) {
            for candidate in max(0, index - 6)..<min(itemCount, index + 13)
                where admitted.count < maximumHydrated {
                admitted.insert(candidate)
            }
        }
        return admitted
    }
}

enum MobileCardIdentityChange {
    static func preservesWindow<ID: Equatable>(previous: [ID], next: [ID]) -> Bool {
        !previous.isEmpty && next.count >= previous.count
            && Array(next.prefix(previous.count)) == previous
    }
}

@MainActor
private final class WindowedScrollBookkeeping<ID: Hashable> {
    var visibleIndices = Set<Int>()
    var generation = 0
    var previousIdentity: [ID] = []
}

/// A geometry-preserving lazy grid that admits card trees in small per-frame batches and retires cards that are
/// no longer near the viewport. The placeholder closure must describe the same outer geometry as `content`.
struct MobileWindowedLazyVGrid<Element, ID: Hashable, Cell: View, Placeholder: View>: View {
    let elements: [Element]
    let id: (Element) -> ID
    let columns: [GridItem]
    let alignment: HorizontalAlignment
    let spacing: CGFloat
    let content: (Element) -> Cell
    let placeholder: (Element) -> Placeholder

    @State private var bookkeeping = WindowedScrollBookkeeping<ID>()
    @State private var hydratedIndices = MobileHydratedIndices()
    @State private var admissionOwner = MobileCardAdmissionOwner()
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    init(
        _ elements: [Element], id: @escaping (Element) -> ID,
        columns: [GridItem], alignment: HorizontalAlignment = .center, spacing: CGFloat,
        @ViewBuilder content: @escaping (Element) -> Cell,
        @ViewBuilder placeholder: @escaping (Element) -> Placeholder
    ) {
        self.elements = elements
        self.id = id
        self.columns = columns
        self.alignment = alignment
        self.spacing = spacing
        self.content = content
        self.placeholder = placeholder
    }

    private var identity: [ID] { elements.map(id) }

    var body: some View {
        LazyVGrid(columns: columns, alignment: alignment, spacing: spacing) {
            ForEach(elements.indices, id: \.self) { index in
                MobileHydratedSlot(cell: hydratedIndices.cell(index), always: voiceOverEnabled) {
                    content(elements[index])
                } placeholder: {
                    placeholder(elements[index])
                        .accessibilityHidden(true)
                }
                .id(id(elements[index]))
                .onScrollVisibilityChange(threshold: 0.01) { visible in
                    updateVisibility(index: index, visible: visible)
                }
            }
        }
        .onAppear { reconcileIdentity() }
        .onChange(of: identity) { _, next in reconcileIdentity(next) }
        .onDisappear { clear() }
    }

    private func reset() {
        bookkeeping.generation &+= 1
        MobileCardAdmissionClock.shared.cancel(admissionOwner)
        bookkeeping.visibleIndices.removeAll()
        hydratedIndices.replace(with: voiceOverEnabled ? Set(elements.indices) : [])
        admit(MobileGridHydrationWindow.initial(itemCount: elements.count))
    }

    private func reconcileIdentity(_ next: [ID]? = nil) {
        let next = next ?? identity
        if !MobileCardIdentityChange.preservesWindow(previous: bookkeeping.previousIdentity, next: next) {
            reset()
        }
        bookkeeping.previousIdentity = next
    }

    private func clear() {
        bookkeeping.generation &+= 1
        MobileCardAdmissionClock.shared.cancel(admissionOwner)
        bookkeeping.visibleIndices.removeAll()
        hydratedIndices.removeAll()
        bookkeeping.previousIdentity = []
    }

    private func updateVisibility(index: Int, visible: Bool) {
        guard !voiceOverEnabled else { return }
        if visible { bookkeeping.visibleIndices.insert(index) } else { bookkeeping.visibleIndices.remove(index) }
        let target = MobileGridHydrationWindow.target(visible: bookkeeping.visibleIndices, itemCount: elements.count)
        guard !target.isEmpty else { return }
        hydratedIndices.formIntersection(target)
        let pending = target.subtracting(hydratedIndices.indices).sorted()
        admit(Set(pending))
    }

    private func admit(_ target: Set<Int>) {
        guard !voiceOverEnabled else { return }
        var pending = target.subtracting(hydratedIndices.indices).sorted()
        guard !pending.isEmpty else { return }
        bookkeeping.generation &+= 1
        let expected = bookkeeping.generation
        MobileCardAdmissionClock.shared.cancel(admissionOwner)
        MobileCardAdmissionClock.shared.schedule(admissionOwner) {
            guard expected == bookkeeping.generation, !pending.isEmpty else { return false }
            hydratedIndices.insert(pending.removeFirst())
            return !pending.isEmpty
        }
    }
}

struct MobilePosterGridPlaceholder: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Color.clear.aspectRatio(2 / 3, contentMode: .fit)
            Color.clear.frame(height: 38)
        }
        .hidden()
        .accessibilityHidden(true)
    }
}

struct MobileWindowedLazyHStack<Element, ID: Hashable, Cell: View, Placeholder: View>: View {
    let elements: [Element]
    let id: (Element) -> ID
    let alignment: VerticalAlignment
    let spacing: CGFloat
    let content: (Element) -> Cell
    let placeholder: (Element) -> Placeholder

    @State private var bookkeeping = WindowedScrollBookkeeping<ID>()
    @State private var hydratedIndices = MobileHydratedIndices()
    @State private var admissionOwner = MobileCardAdmissionOwner()
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    init(
        _ elements: [Element], id: @escaping (Element) -> ID,
        alignment: VerticalAlignment = .center, spacing: CGFloat,
        @ViewBuilder content: @escaping (Element) -> Cell,
        @ViewBuilder placeholder: @escaping (Element) -> Placeholder
    ) {
        self.elements = elements
        self.id = id
        self.alignment = alignment
        self.spacing = spacing
        self.content = content
        self.placeholder = placeholder
    }

    private var identity: [ID] { elements.map(id) }

    var body: some View {
        LazyHStack(alignment: alignment, spacing: spacing) {
            ForEach(elements.indices, id: \.self) { index in
                MobileHydratedSlot(cell: hydratedIndices.cell(index), always: voiceOverEnabled) {
                    content(elements[index])
                } placeholder: {
                    placeholder(elements[index]).accessibilityHidden(true)
                }
                .id(id(elements[index]))
                .onScrollVisibilityChange(threshold: 0.01) { visible in
                    updateVisibility(index: index, visible: visible)
                }
            }
        }
        .onAppear { reconcileIdentity() }
        .onChange(of: identity) { _, next in reconcileIdentity(next) }
        .onDisappear { clear() }
    }

    private func reset() {
        bookkeeping.generation &+= 1
        MobileCardAdmissionClock.shared.cancel(admissionOwner)
        bookkeeping.visibleIndices.removeAll()
        hydratedIndices.replace(with: voiceOverEnabled ? Set(elements.indices) : [])
        admit(Set(0..<min(6, elements.count)))
    }

    private func reconcileIdentity(_ next: [ID]? = nil) {
        let next = next ?? identity
        if !MobileCardIdentityChange.preservesWindow(previous: bookkeeping.previousIdentity, next: next) {
            reset()
        }
        bookkeeping.previousIdentity = next
    }

    private func clear() {
        bookkeeping.generation &+= 1
        MobileCardAdmissionClock.shared.cancel(admissionOwner)
        bookkeeping.visibleIndices.removeAll()
        hydratedIndices.removeAll()
        bookkeeping.previousIdentity = []
    }

    private func updateVisibility(index: Int, visible: Bool) {
        guard !voiceOverEnabled else { return }
        if visible { bookkeeping.visibleIndices.insert(index) } else { bookkeeping.visibleIndices.remove(index) }
        let target = MobilePosterHydrationWindow.target(visible: bookkeeping.visibleIndices, itemCount: elements.count)
        guard !target.isEmpty else { return }
        hydratedIndices.formIntersection(target)
        let pending = target.subtracting(hydratedIndices.indices).sorted()
        admit(Set(pending))
    }

    private func admit(_ target: Set<Int>) {
        guard !voiceOverEnabled else { return }
        var pending = target.subtracting(hydratedIndices.indices).sorted()
        guard !pending.isEmpty else { return }
        bookkeeping.generation &+= 1
        let expected = bookkeeping.generation
        MobileCardAdmissionClock.shared.cancel(admissionOwner)
        MobileCardAdmissionClock.shared.schedule(admissionOwner) {
            guard expected == bookkeeping.generation, !pending.isEmpty else { return false }
            hydratedIndices.insert(pending.removeFirst())
            return !pending.isEmpty
        }
    }
}
