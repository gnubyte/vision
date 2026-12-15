import SwiftUI
import VisionHarnessCore

/// Above the composer when the chat's last `/goal` didn't finish — stopped,
/// blocked, failed, or cut off by a quit or a crash: how far it got, and a
/// button that picks it back up from there (`/goal-resume`).
struct GoalResumeBanner: View {
    @Environment(AppModel.self) private var model
    let checkpoint: GoalCheckpoint
    let session: SessionVM

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "pause.circle")
                .foregroundStyle(Theme.noticeTint)
            VStack(alignment: .leading, spacing: 1) {
                Text("Goal not finished · \(checkpoint.progressLine.lowercased())")
                    .font(.system(size: 11, weight: .semibold))
                Text(checkpoint.goal)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 6)
            Button("Resume Goal") { _ = model.send("/goal-resume", in: session) }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(session.running)
                .help("Restart this goal where it left off: the agent is told which rounds and steps were already done.")
            Button {
                model.transport.dismissGoalCheckpoint(session)
            } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Forget this goal")
        }
        // The same strip as the folder, worktree and subagent bars stacked beside it.
        .statusStrip(tint: Theme.noticeTint)
    }
}
