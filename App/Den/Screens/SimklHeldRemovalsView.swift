import DenKit
import SwiftUI

/// Settings › SIMKL › Held removals: every watchlist removal the removals latch holds, by name, and Approve. More than
/// 20 removals at once are held rather than sent (a bad import and a wiped list look the same), so the person sees
/// each one before they reach SIMKL. Approving writes the latest stamp among exactly these (den-spec library-v4 §9),
/// counts for every device, and can't be undone, so it asks first.
struct SimklHeldRemovalsView: View {
    @Environment(AppModel.self) private var app
    /// TMDB's names for held removals the library no longer names (a removed title's record is gone).
    @State private var names: [MediaIdentifier: String] = [:]
    @State private var pending: HeldRemovals?
    @State private var changed = false

    private var held: HeldRemovals { app.simklAccount.heldRemovals }

    var body: some View {
        SettingsScreen("Held removals", scrollsHeader: true) {
            Form {
                Section {
                    // Whole-row links that open each title, so every one of them can be looked at before approving.
                    ForEach(held.titles, id: \.self) { id in
                        NavigationLink(value: id) { Text(name(id)) }
                            .accessibilityIdentifier("simkl_held_removal_\(id.id.rawValue)")
                    }
                } header: {
                    SettingsScrollingHeader("Held removals",
                                            description: Self.description(count: held.titles.count))
                }
                Section {
                    DestructiveActionButton(title: Self.approveTitle(count: held.titles.count)) { pending = held }
                        .disabled(held.titles.isEmpty)
                        .accessibilityIdentifier("simkl_approve_removals_button")
                } footer: {
                    if changed {
                        Text("The list changed while you were looking at it. Check it again before approving.")
                            .accessibilityIdentifier("simkl_held_removals_changed")
                    }
                }
            }
        }
        .confirmDelete($pending, title: Self.approveTitle(count: held.titles.count) + "?",
                       message: { _ in "They're removed from your SIMKL watchlist. This can't be undone." },
                       perform: { shown in Task { changed = !(await app.approveSimklRemovals(shown)) } })
        .task(id: held.titles) { await nameHeldRemovals() }
        .accessibilityIdentifier("simkl_held_removals_screen")
    }

    nonisolated static func description(count: Int) -> String {
        "Den held back \(count == 1 ? "this watchlist removal" : "these \(count) watchlist removals") instead of "
            + "sending \(count == 1 ? "it" : "them") to SIMKL, because there were so many at once."
    }

    nonisolated static func approveTitle(count: Int) -> String {
        count == 1 ? "Remove 1 title from SIMKL" : "Remove \(count) titles from SIMKL"
    }

    private func name(_ id: MediaIdentifier) -> String {
        let local = app.library.record(id)?.title ?? ""
        let title = local.isEmpty ? names[id] ?? "" : local
        return title.isEmpty ? "\(id.mediaType == .movie ? "Movie" : "Series") \(id.id.rawValue)" : title
    }

    /// Each held removal's name from TMDB, where the library has none; one that can't be looked up keeps its id.
    private func nameHeldRemovals() async {
        for id in held.titles where names[id] == nil {
            guard (app.library.record(id)?.title ?? "").isEmpty else { continue }
            do {
                let title = try await app.discovery.detail(id).detail.title
                if !title.isEmpty { names[id] = title }
            } catch {
                DenLog.shared.notice(.library, "SIMKL held removals: \(id) couldn't be named: \(error)")
            }
        }
    }
}
