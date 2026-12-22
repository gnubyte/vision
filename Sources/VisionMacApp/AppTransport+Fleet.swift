import Foundation
import VisionHarnessCore

// MARK: - Subagents across servers
//
// Everything the host adds around a chat's engine so subagents can run next to the chat, and on more than one machine:
//  * the fleet — the main route is the primary, the chat's own server; the other routes that allow subagents (say a
//    second DGX Spark and Amazon Bedrock) are workers. A subagent runs on the least busy worker, or on the primary's
//    own provider when that allows it (the only choice with a single model, overflow when there are workers), and
//    moves to another server if its own dies. No route allows them: the chat has no subagent tools at all
//  * a roster per chat, so the UI can show who is working on what, and where
//  * the agent types a chat offers (built-in plus the user's and the project's agent files)

extension AppTransport {
    // MARK: Fleet

    /// Rebuild the fleet from the configured routes. Called whenever the routes, the main model or the
    /// subagent settings change (see `AppConfig.onRoutesChanged`).
    func refreshFleet() {
        var servers: [FleetServer] = []
        if let main = config.mainRoute {
            servers.append(FleetServer(
                id: main.routeID, label: Self.routeLabel(main), isPrimary: true,
                maxParallel: config.subagentLimit(main), isPrivate: main.isPrivateRoute,
                interactiveOnly: main.isInteractiveOnly,
                takesSubagents: config.allowsSubagents(main), cooldownKey: cooldownKey(for: main),
                // The main route is probed the way the chat probes it (and shares its cache).
                resolve: { [weak self] in
                    guard let self else { throw LLMError.noModel }
                    return try await self.resolvePrimaryTarget()
                }))
        }
        for route in workerRoutes {
            servers.append(FleetServer(
                id: route.routeID, label: Self.routeLabel(route), isPrimary: false,
                maxParallel: config.subagentLimit(route), isPrivate: route.isPrivateRoute,
                interactiveOnly: route.isInteractiveOnly,
                takesSubagents: true, cooldownKey: cooldownKey(for: route),
                resolve: { [weak self] in
                    guard let self else { throw LLMError.noModel }
                    return try await self.resolveWorkerTarget(route)
                }))
        }
        fleet.usePrimaryWhenWorkersBusy = config.subagentsUsePrimary
        fleet.configure(servers)
    }

    /// What a "slow down" from this route's service is filed under: its address and its key, as its clients file it
    /// (see `RouteCooldown`).
    private func cooldownKey(for route: ProviderProfile) -> String { RouteCooldown.key(for: withKey(route)) }

    private func withKey(_ route: ProviderProfile) -> ProviderProfile {
        var profile = route
        let key = config.apiKey(for: route)
        profile.apiKey = key.isEmpty ? nil : key
        return profile
    }

    private func resolvePrimaryTarget() async throws -> FleetTarget {
        // Subagents with a model of their own are looked up on their own: what the chat knows about its model and
        // its window (`resolveRoute`'s cache) must not become the other model's.
        if let main = config.mainRoute, let other = AppConfig.otherSubagentModel(of: main),
           let target = try await resolveOtherModel(other, on: main) {
            return target
        }
        guard let profile = await resolveRoute() else { throw LLMError.noModel }
        return FleetTarget(client: ProviderClients.make(profile), model: profile.model, contextWindow: contextLimit(),
                           vision: visionOn(for: profile), temperature: profile.temperature,
                           maxOutputTokens: profile.maxOutputTokens)
    }

    /// The live client, model and window for a worker, resolved when a lease is granted: a Spark may
    /// have swapped models since the route was configured, so it is asked what it serves right now
    /// (the answer is reused for a minute). A server that names no model at all isn't answering.
    private func resolveWorkerTarget(_ route: ProviderProfile) async throws -> FleetTarget {
        if let other = AppConfig.otherSubagentModel(of: route),
           let target = try await resolveOtherModel(other, on: route) {
            return target
        }
        let profile = withKey(route)
        let client = ProviderClients.make(profile)
        var model = profile.model
        var window = profile.contextWindow
        if profile.kind != .bedrock {
            let info = try await probe(client, key: route.routeID, address: route.baseURL)
            if !info.id.isEmpty { model = info.id }
            window = window ?? info.contextWindow
        }
        return FleetTarget(client: client, model: model,
                           contextWindow: window ?? FallbackContextWindow.limit(for: model) ?? FallbackContextWindow.defaultLimit,
                           vision: visionOn(for: profile), temperature: profile.temperature,
                           maxOutputTokens: profile.maxOutputTokens)
    }

    /// The target for subagents that use another model than the route's own, under the same address and key. Its
    /// window and output limit are the server's figures for that model, or the built-in table's: the route's own are
    /// about its own model. Nil when the route's own model has to do after all: on a server of yours that serves one
    /// model (it is followed, as always) or doesn't list the other one.
    private func resolveOtherModel(_ other: String, on route: ProviderProfile) async throws -> FleetTarget? {
        // (The key first: it is filed under the route's own name and model.)
        var profile = Self.subagentProfile(withKey(route), model: other)
        let client = ProviderClients.make(profile)
        let key = route.routeID + "|" + other
        let info: ModelInfo?
        if profile.kind == .bedrock {
            // (Bedrock's answer comes from a table: there is nothing to ask, and no list of what it serves.)
            info = await client.modelInfo(nil)
        } else {
            let answer: ModelInfo?
            if route.routeID == config.activeRoute {
                // The chat's own: a service that lists no models still answers it, and so its subagents.
                answer = try? await probe(client, key: key, address: route.baseURL)
            } else {
                answer = try await probe(client, key: key, address: route.baseURL)
            }
            if route.isSelfHosted, !Self.serves(answer?.servedModels ?? [], other) { return nil }
            info = answer
        }
        // The name as the server lists it ("vendor/model").
        if let listed = info?.id, !listed.isEmpty { profile.model = listed }
        let window = info?.contextWindow ?? FallbackContextWindow.limit(for: profile.model) ?? FallbackContextWindow.defaultLimit
        // A task takes over the chat's output limit unless its target has one. That one was set for the chat's model,
        // so it is cut to what this model can write, when the server says.
        let chatLimit: Int? = config.mainRoute?.maxOutputTokens
        let output = chatLimit.map { limit in min(limit, info?.maxTokens ?? limit) }
        return FleetTarget(client: ProviderClients.make(profile), model: profile.model, contextWindow: window,
                           vision: visionOn(for: profile), temperature: profile.temperature, maxOutputTokens: output)
    }

    /// A route as subagents use it with another model: the same service, address and key, without the settings that
    /// describe the route's own model (its window, output limit, thinking, and what it takes in pictures).
    nonisolated static func subagentProfile(_ route: ProviderProfile, model: String) -> ProviderProfile {
        var profile = route
        profile.model = model
        profile.contextWindow = nil
        profile.maxOutputTokens = nil
        profile.reasoningEffort = nil
        profile.vision = nil
        profile.imagesPerRequest = nil
        return profile
    }

    /// Whether a server that listed `models` serves `wanted` beside others: with one model there is no choice to make.
    /// Names match as in the server probe: "vendor/model" is "model".
    nonisolated static func serves(_ models: [String], _ wanted: String) -> Bool {
        func base(_ name: String) -> String { name.components(separatedBy: "/").last ?? name }
        return models.count > 1 && models.contains { $0 == wanted || base($0) == base(wanted) }
    }

    /// What a server says it serves, asked at most once a minute per `key`.
    private func probe(_ client: any ProviderClient, key: String, address: String) async throws -> ModelInfo {
        if let known = workerProbe[key], Date().timeIntervalSince(known.at) < 60 { return known.info }
        guard let fresh = await client.modelInfo(nil), !fresh.servedModels.isEmpty else {
            throw LLMError.connection("\(address) didn't answer")
        }
        workerProbe[key] = (fresh, Date())
        return fresh
    }

    /// The models a route's server is known to serve, for the menu of models subagents can use (empty: not asked yet).
    func knownModels(of route: ProviderProfile) -> [String] {
        let own = servedModels(of: route)
        if !own.isEmpty { return own }
        return workerProbe[route.routeID]?.info.servedModels ?? []
    }

    // MARK: Per-chat helpers

    /// This chat's subagent roster (created on first use); its changes are mirrored into the session
    /// so the UI can show who is doing what, and where.
    func roster(for sessionID: String) -> AgentRoster {
        if let existing = rosters[sessionID] { return existing }
        let roster = AgentRoster()
        roster.onChange = { [weak self] run in
            Task { @MainActor [weak self] in
                self?.sessions.first { $0.id == sessionID }?.upsertAgent(run)
            }
        }
        rosters[sessionID] = roster
        return roster
    }

    /// The subagent types this chat offers: the built-in ones plus agent files from the user's folders
    /// and the project's. A file added or edited while the app runs is picked up at the next turn (the
    /// stamp is a few directory listings).
    func agentCatalog(for vm: SessionVM) -> AgentCatalog {
        let key = vm.workspaceURL?.path ?? ""
        // The turn being set up just read the stamp off the main thread (see `prepareTurn`): don't list the folders
        // again here.
        if let checked = agentStampsChecked[key], Date().timeIntervalSince(checked.at) < 5,
           let known = agentCatalogs[key], known.stamp == checked.stamp {
            return known.catalog
        }
        let stamp = AgentCatalog.stamp(workspace: vm.workspaceURL)
        if let known = agentCatalogs[key], known.stamp == stamp { return known.catalog }
        let catalog = AgentCatalog.load(workspace: vm.workspaceURL)
        agentCatalogs[key] = (catalog, stamp)
        return catalog
    }

    /// Changes whenever an agent file is added, removed or edited in this chat's folders — so the engine
    /// (which carries the agent types, their tools and the prompt that lists them) is rebuilt.
    func agentsStamp(for vm: SessionVM) -> String {
        AgentCatalog.stamp(workspace: vm.workspaceURL)
    }

    /// Forget what was learned about the subagent servers (Settings changed, or the user asked). A key may have
    /// changed with it, which the fleet knows its servers by (`cooldownKey`).
    func resetWorkerProbes() {
        workerProbe.removeAll()
        refreshFleet()
    }

    /// The subagent servers and whether each is private, as the main agent is told about them. The primary is one of
    /// them when tasks can end up there because the others are busy. On its own it isn't mentioned: a subagent then
    /// runs where the chat does, and there is nothing to choose or to keep from it.
    var subagentServerEntries: [SubagentServers.Entry] {
        guard !workerRoutes.isEmpty else { return [] }
        return config.subagentRoutes.map { SubagentServers.Entry(name: Self.routeLabel($0), isPrivate: $0.isPrivateRoute) }
    }

    // MARK: Subagents on or off

    /// The tools that start and manage subagents: offered while some provider allows them.
    nonisolated static let subagentTools = [AgentTool.name, DelegateTool.name, AgentStatusTool.name, AgentStopTool.name]

    /// What the coding prompt says about them, and about work in the background.
    nonisolated static let parallelWork = """
        Parallel and background work: when a part of the job stands on its own (independent parts of a bigger change, a \
        long search through the code, a review of what you did), hand it to a subagent with `agent`; `delegate` hands \
        out several such parts at once, and they run side by side. Do small jobs (a question, a quick fix, one file) \
        yourself; that is faster than explaining them. A subagent can't see this conversation or ask you anything, so \
        write each prompt complete: the goal, what you already know, where to look, what to report. Name the `files` \
        each one will change, and give each its own: nobody else can change them until it is done. In `delegate`, tasks \
        that share a file run one after the other, and a task that needs another's result names it in `after`. A report \
        is a claim, not proof: look at what was changed and run the checks before you build on it. With \
        run_in_background: true a subagent works while you continue; you're told when it finishes, and agent_status / \
        agent_stop manage it.
        """ + " " + backgroundWork

    /// The part that holds without subagents too.
    nonisolated static let backgroundWork = """
        Long-running programs go in `process_start`. Follow-up work that can happen later, unattended, goes on the task \
        queue with `queue_task`.
        """

    /// Said when only one subagent works at a time (a local server with one place, or a limit set to 1): handing out
    /// more of them is no faster then, and a small model would do it because the rest of the prompt praises it.
    nonisolated static let oneSubagentAtATime = """
        Only one subagent works at a time here, so handing out several is no faster than doing the work yourself. Use \
        one for a long search or a review, whose reading you don't need in this chat, and do the rest yourself.
        """

    /// A coding prompt for a chat that has no subagents to hand anything to.
    nonisolated static func withoutSubagents(_ prompt: String) -> String {
        prompt.replacingOccurrences(of: parallelWork, with: "Background work: " + backgroundWork)
    }

    // MARK: /agents

    /// The servers part of `/agents`: where subagents run, or that they are off and how to turn them on; then each
    /// server with what it is doing.
    func agentServerLines() -> [String] {
        let servers = fleet.snapshot()
        guard !servers.isEmpty, let summary = config.subagentSummary else { return ["**Model servers:** none configured."] }
        var lines: [String] = []
        if fleet.takesSubagents {
            lines.append("**\(summary.headline).**")
        } else {
            let primary = summary.offer == nil ? "The primary can only chat, so it takes another model."
                : "The primary can take them too, next to the chat."
            lines.append("**Subagents are off:** no model allows them, so this chat has no `agent` or `delegate` tool. To turn them on, tick “Subagent” for a model in Settings ▸ AI Models or under Subagents in the model menu. \(primary)")
        }
        for server in servers {
            lines.append(Self.serverLine(server, route: config.providers.first { $0.routeID == server.id }))
        }
        let others = config.providers.filter { route in
            route.isEnabled && !config.allowsSubagents(route) && !servers.contains { $0.id == route.routeID }
        }
        if fleet.takesSubagents, !others.isEmpty {
            lines.append("- Not used for subagents: \(others.map { Self.routeLabel($0) }.joined(separator: ", ")). Tick “Subagent” for one in Settings ▸ AI Models to add it.")
        }
        return lines
    }

    /// One server in `/agents`: its role, whether it takes subagents, how busy it is, and what holds it back now.
    nonisolated static func serverLine(_ server: FleetStatus, route: ProviderProfile?) -> String {
        var line = "- \(server.isPrimary ? "🖥 primary" : "⚙ subagents") **\(server.label)**"
        if let route {
            line += route.isPrivateRoute ? " · private" : " · not private"
            if server.takesSubagents, let model = AppConfig.otherSubagentModel(of: route) { line += " · subagents use `\(model)`" }
            if server.takesSubagents, route.isInteractiveOnly { line += " · not for the queue or a goal" }
        }
        guard server.takesSubagents else {
            return line + (route?.isGuardianChatOnly == true ? " — chat only, takes no subagents"
                : " — takes no subagents (allow them with “Subagent” in Settings ▸ AI Models)")
        }
        line += " — \(server.inFlight)/\(server.maxParallel) busy, \(server.completed) done"
        if server.failed > 0 { line += ", \(server.failed) failed" }
        if server.currentLimit < server.maxParallel {
            line += " — asked to slow down: \(server.currentLimit) at a time for now"
        }
        if let until = server.restingUntil {
            line += " — no new subagents until \(until.formatted(date: .omitted, time: .shortened))"
        }
        if !server.healthy { line += " — not answering, skipped for a minute" }
        return line
    }

    /// `/agents`: the kinds of subagent, the servers they run on and how busy each is, and what is
    /// running now.
    func agentsCommand(_ vm: SessionVM) {
        var lines = ["**Subagent types** (the agent tool's `agent_type`):"]
        for type in agentCatalog(for: vm).all {
            let origin = type.origin == "built-in" ? "" : " *(\(type.origin))*"
            lines.append("- `\(type.name)` — \(String(type.description.prefix(110)))\(origin)")
        }
        lines.append("")
        lines.append(contentsOf: agentServerLines())
        let running = vm.agentRuns.filter(\.isRunning)
        lines.append("")
        if running.isEmpty {
            lines.append("No subagents running in this chat.")
        } else {
            lines.append("**Running now:**")
            for run in running {
                let where_ = run.server.map { " · \($0)" } ?? ""
                lines.append("- \(run.description) (\(run.agentType)\(where_)) — \(run.activity)")
            }
        }
        vm.note(lines.joined(separator: "\n"))
    }
}
