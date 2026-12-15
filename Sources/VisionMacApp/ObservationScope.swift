import SwiftUI

/// Builds its content inside a view of its own, so whatever the content reads from an `@Observable` model is tracked
/// here and not by the view that wrote it.
///
/// SwiftUI re-runs a view's `body` when anything that body read changes. The chat view's body used to read the
/// transcript directly, so every streamed chunk of a reply re-ran all of it — the composer, its menus, the context
/// gauge — not just the rows. Wrapped in a scope, the transcript's reads belong to the scope: a new chunk re-runs the
/// scope's body alone. (When the outer view does re-run — typing in the composer — the scope re-runs with it, as the
/// content always did.)
struct ObservationScope<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}
