import SwiftUI
import VisionHarnessCore

// What the app says and offers about subagents in more than one place: the card at the top of Settings ▸ AI Models,
// a model's row and its editor, the model menu and `/agents`.

/// Where subagents run, in words.
struct SubagentSummary: Equatable {
    /// One line: where they run and how many at once, or that they are off.
    var headline: String
    /// What that means or what to do about it, when the headline doesn't say it all.
    var detail: String?
    /// The primary, when subagents are off and it could take them: the "Allow on …" button turns it on.
    var offer: ProviderProfile?
    /// What more of them at once does to a plan or a bill, when one is involved.
    var cost: String?
}

extension AppConfig {
    /// Where subagents run right now; nil without a primary model.
    var subagentSummary: SubagentSummary? {
        guard let main = mainRoute else { return nil }
        let lead = Self.routeLabel(main)
        let several = providers.count > 1
        let workers = workerRoutes
        let used = subagentRoutes
        if used.isEmpty {
            if main.isGuardianChatOnly {
                return SubagentSummary(headline: "Subagents are off",
                                       detail: "\(lead) can only chat, so they can't run on it. "
                                           + (several ? "Tick “Subagent” for another model." : "Add another model to use them."))
            }
            return SubagentSummary(headline: "Subagents are off",
                                   detail: "The chat does everything itself. Allow them on \(lead) and it can hand out parts of a job, which run side by side next to the chat.",
                                   offer: main)
        }
        let most = used.reduce(0) { $0 + subagentLimit($1) }
        let count = most == 1 ? "one at a time" : "up to \(most) at a time"
        let cost = Self.subagentCost(of: used)
        if workers.isEmpty {
            let other = Self.otherSubagentModel(of: main).map { " with \($0)" } ?? ""
            return SubagentSummary(headline: "Subagents run on \(lead)\(other), next to the chat, \(count)",
                                   detail: several ? "Tick “Subagent” for another model — a second DGX Spark, or Amazon Bedrock — and side tasks go there first." : nil,
                                   cost: cost)
        }
        let others = workers.count == 1 ? "1 other model" : "\(workers.count) other models"
        return SubagentSummary(headline: "\(lead) leads · subagents run on \(others)\(used.count > workers.count ? " first" : ""), \(count)",
                               cost: cost)
    }

    /// One honest line about more subagents at once on services that bill or have a limit; nil when none of `routes`
    /// does.
    nonisolated static func subagentCost(of routes: [ProviderProfile]) -> String? {
        let metered = routes.filter { isMetered($0) }
        guard !metered.isEmpty else { return nil }
        let names = metered.map { routeLabel($0) }.joined(separator: ", ")
        if metered.allSatisfy({ $0.kind == .bedrock }) {
            return "Subagents on \(names) are billed to your AWS account: more at once, a faster bill."
        }
        if metered.allSatisfy({ $0.isInteractiveOnly }) {
            return "More subagents at once use up your plan faster: \(names)."
        }
        return "More subagents at once use up the plan or the bill faster: \(names)."
    }

    /// For a server of the user's own: Vision can't see how many requests it works on at once.
    nonisolated static let oneSlotAdvice =
        "Choose 1 for a server that works on one request at a time (Ollama or llama.cpp with a single slot): more would only wait in line."

    /// The numbers offered for "how many at once" on a route: never more than its server takes, and always the one
    /// that holds now.
    nonisolated static func subagentChoices(for route: ProviderProfile, leading: Bool) -> [Int] {
        var most = 16
        if let requests = route.maxParallelRequests, requests > 0 { most = min(most, requests) }
        var choices = [1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 16].filter { $0 <= most }
        let current = route.subagentLimit(leading: leading)
        if !choices.contains(current) {
            choices.append(current)
            choices.sort()
        }
        return choices
    }

    /// The other models offered for a route's subagents: what its server is known to serve, and the one that is set.
    nonisolated static func subagentModelChoices(for route: ProviderProfile, served: [String]) -> [String] {
        var choices = served.filter { $0 != route.model && !$0.isEmpty }
        if let current = otherSubagentModel(of: route), !choices.contains(current) { choices.insert(current, at: 0) }
        return choices
    }
}

/// How many subagents at once and which model they use: one line under a route that allows them.
struct SubagentControls: View {
    @Environment(AppModel.self) private var model
    let provider: ProviderProfile
    /// Open the route's editor, for a model that isn't in the menu.
    let edit: () -> Void

    private var config: AppConfig { model.config }
    private var leads: Bool { config.activeRoute == provider.routeID }

    var body: some View {
        let served = model.transport.knownModels(of: provider)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Subagents:").font(.caption).foregroundStyle(.secondary).fixedSize()
                Picker("Subagents at a time", selection: Binding(
                    get: { config.subagentLimit(provider) },
                    set: { config.setSubagentParallel(provider.routeID, $0) })) {
                    ForEach(AppConfig.subagentChoices(for: provider, leading: leads), id: \.self) { count in
                        Text("\(count) at a time").tag(count)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(width: 120)
                .help(limitHelp)
                if showsModel(served) { modelMenu(served) }
            }
            if let note {
                Text(note.text).font(.caption).foregroundStyle(.secondary).help(note.help)
            }
        }
    }

    private var limitHelp: String {
        let help = "How many subagents may work here at the same time."
        return AppConfig.isMetered(provider) ? help : help + " " + AppConfig.oneSlotAdvice
    }

    /// A server of the user's own that serves one model has no other to offer (it is followed, whatever it serves).
    private func showsModel(_ served: [String]) -> Bool {
        AppConfig.otherSubagentModel(of: provider) != nil || !(provider.isSelfHosted && served.count == 1)
    }

    private func modelMenu(_ served: [String]) -> some View {
        let current = AppConfig.otherSubagentModel(of: provider)
        let same = leads ? "Same model as the chat" : "Same model"
        return HStack(spacing: 8) {
            Text("on").font(.caption).foregroundStyle(.secondary).fixedSize()
            Menu {
                Picker("The model subagents use", selection: Binding(
                    get: { current ?? "" },
                    set: { config.setSubagentModel(provider.routeID, $0) })) {
                    Text(same).tag("")
                    ForEach(AppConfig.subagentModelChoices(for: provider, served: served), id: \.self) { name in
                        Text(name).tag(name)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                Divider()
                Button("Another Model…", action: edit)
            } label: {
                Text(current ?? same).lineLimit(1).truncationMode(.middle)
            }
            .controlSize(.small)
            .frame(width: 250)
            .help("The model subagents use on this provider, under the same key: a cheaper or faster one, say")
        }
    }

    /// Why a route that allows subagents may get none, or none of some work.
    private var note: (text: String, help: String)? {
        let workers = model.transport.workerRoutes
        if leads {
            guard !workers.isEmpty, !config.subagentsUsePrimary else { return nil }
            return (text: "Kept free for the chat: the other models take the subagents.",
                    help: "Change that with the box at the top of this page.")
        }
        if workers.contains(where: { $0.routeID == provider.routeID }) {
            guard provider.isInteractiveOnly else { return nil }
            return (text: "Not for the queue or a goal: this plan is for interactive use only.",
                    help: "Unattended work hands its side tasks to the other models that allow subagents. With none, it does everything itself.")
        }
        return (text: "The same server as the primary or another subagent model, so not used.",
                help: "A self-hosted server runs one model at a time (a Spark swaps them); a second route on it would only queue behind the first.")
    }
}
