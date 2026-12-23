import SwiftUI
import VisionHarnessCore

/// The plan while a run works on it, one line above the composer: "Step 3 of 6: Wire the flag", and how far the list
/// has got. A click shows the whole plan.
///
/// The composer always holds it; it draws nothing unless the running turn has a plan with open steps. Only this line
/// reads the list, so a tick redraws the line and not the composer.
struct PlanStrip: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM

    var body: some View {
        if let line = Self.line(for: session) {
            strip(line, todos: session.todos)
        }
    }

    /// What the line says; nil when there is nothing to follow. (One item is a note, not a plan.)
    static func line(for session: SessionVM) -> String? {
        guard session.running, session.planIsCurrent, session.todos.count > 1 else { return nil }
        return WorkPlan.currentLine(session.todos)
    }

    private func strip(_ line: String, todos: [TodoItem]) -> some View {
        let open = model.config.planPanelOpen
        let done = todos.count - WorkPlan.open(todos).count
        return Button {
            model.config.planPanelOpen.toggle()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "checklist")
                    .foregroundStyle(Theme.accent)
                    .frame(width: Theme.statusSlot)
                Text(line)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                ProgressView(value: Double(done), total: Double(todos.count))
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .frame(width: 72)
                Text("\(done) of \(todos.count)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .statusStrip()
        .help(open ? "Hide the plan (⇧⌘P)" : "Show the plan (⇧⌘P)")
    }
}
