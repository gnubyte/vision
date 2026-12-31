import SwiftUI
import VisionHarnessCore

/// The sidebar's "Active Agents" button, and — unfolded — everything working right now in every mode, grouped:
/// chats, code agents, Agent threads, queue tasks and automations, subagents and background agents. A row opens
/// its chat (switching mode if it lives in another) and stops it where it can be stopped on its own. Folded or
/// not is remembered.
struct ActiveAgentsPanel: View {
    @Environment(AppModel.self) private var model
    @State private var registry = ActiveAgentsRegistry()
    @AppStorage("sidebarActiveAgentsCollapsed") private var collapsed = true

    var body: some View {
        let agents = registry.agents
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                header(count: agents.count)
                // Folded, Stop All stays one click away, as the running bar this list replaced had it.
                if collapsed, !agents.isEmpty {
                    Button { model.stopAll() } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 12))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.errorTint)
                    .help("Stop every agent, the queue included (⇧⌘.)")
                    .accessibilityLabel("Stop all agents")
                    .padding(.trailing, 6)
                }
            }
            if !collapsed {
                list(agents)
                    .transition(.opacity)
            }
        }
        .onAppear { registry.start(model.transport) }
        .onDisappear { registry.stop() }
    }

    // MARK: The button

    private func header(count: Int) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) { collapsed.toggle() }
        } label: {
            HStack(spacing: 8) {
                // Still, not a spinner: the count beside it says that work is going on, and the unfolded rows
                // keep their own spinners.
                Image(systemName: "cpu")
                    .font(.system(size: 12))
                    .foregroundStyle(count > 0 ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.secondary))
                    .frame(width: 18, height: 14)
                Text("Active Agents").font(.system(size: 12))
                Spacer()
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Theme.accent, in: Capsule())
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(collapsed ? 0 : 90))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(count == 0 ? "No agents are working" : "\(count) working across every mode — click to \(collapsed ? "show" : "hide") them")
        .accessibilityLabel("Active agents, \(count)")
    }

    // MARK: The list

    @ViewBuilder
    private func list(_ agents: [ActiveAgent]) -> some View {
        if agents.isEmpty {
            Text("Nothing is working right now")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 32)
                .padding(.vertical, 3)
        } else {
            let sections = ActiveAgents.grouped(agents)
            // A short list sits in the sidebar as it is; a long one scrolls, so the chats below stay in reach.
            if agents.count + sections.count > Self.rowsBeforeScrolling {
                ScrollView { rows(sections) }.frame(height: Self.scrollingHeight)
            } else {
                rows(sections)
            }
        }
    }

    /// Rows and headings that fit before the list scrolls: about five agents, so the chats below stay in view.
    private static let rowsBeforeScrolling = 7
    private static let scrollingHeight: CGFloat = 176

    private func rows(_ sections: [ActiveAgents.Section]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(sections) { section in
                Text(section.group.label.uppercased())
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 8)
                    .padding(.top, 4)
                ForEach(section.agents) { agent in
                    ActiveAgentRow(agent: agent)
                }
            }
            HStack {
                Spacer()
                Button("Stop All") { model.stopAll() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.errorTint)
                    .help("Stop every agent, the queue included (⇧⌘.)")
            }
            .padding(.horizontal, 8)
            .padding(.top, 2)
        }
        .padding(.bottom, 4)
    }
}

/// One working agent: what it is, on which model, what it is doing, for how long; click opens its chat. (The
/// menu-bar launcher lists the same rows, bringing the window forward with `onOpen`.)
struct ActiveAgentRow: View {
    @Environment(AppModel.self) private var model
    let agent: ActiveAgent
    var onOpen: (() -> Void)?
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            icon.frame(width: 14, height: 14).padding(.top, 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(agent.title)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let line = subtitle {
                    Text(line)
                        .font(.system(size: 10))
                        .foregroundStyle(agent.needsAttention || agent.quietSince != nil
                                         ? AnyShapeStyle(Theme.noticeTint) : AnyShapeStyle(.tertiary))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 4)
            if [.chats, .code, .agentThreads].contains(agent.group) {
                ModelPickerButton(sessionID: agent.sessionID) {
                    Image(systemName: "cpu")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("Choose the model for this chat only; a running turn changes next turn")
                .accessibilityLabel("Choose model for \(agent.title)")
            }
            if let started = agent.startedAt {
                // The app's one progress clock (it ticks while anything works), not a timer per row.
                Text(max(0, now.timeIntervalSince(started)).formattedDuration)
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.top, 1)
            }
            if agent.stop != nil {
                Button {
                    model.stop(agent)
                } label: {
                    Image(systemName: "stop.circle.fill").font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.errorTint)
                .help(stopHelp)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(hovering ? Color.primary.opacity(0.06) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture {
            model.reveal(agent)
            onOpen?()
        }
        .onHover { hovering = $0 }
        .help(tooltip)
    }

    private var now: Date { max(ProgressClock.shared.now, Date()) }

    /// "glm-4.6 · Execution · Running bash", and "no activity for 3 min" once the turn has gone quiet.
    private var subtitle: String? {
        let parts = [agent.model, agent.phase, agent.inactivity(now: now)].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var tooltip: String {
        var lines = [agent.title]
        if let detail = agent.detail { lines.append(detail) }
        lines.append("Click to open the chat")
        return lines.joined(separator: "\n")
    }

    private var stopHelp: String {
        switch agent.stop {
        case .queue: "Stop the task queue (this task goes back in line)"
        case .backgroundJob: "Stop this background agent"
        default: "Stop this agent"
        }
    }

    @ViewBuilder
    private var icon: some View {
        if agent.needsAttention {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 11))
                .foregroundStyle(Theme.noticeTint)
                .accessibilityLabel("Waiting for your permission")
        } else {
            ProgressView().controlSize(.small).scaleEffect(0.55)
        }
    }
}
