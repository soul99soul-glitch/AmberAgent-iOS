import CryptoKit
import Foundation
@preconcurrency import Shared

/// Direct adapters for legacy hosts with no nested kernel, including restricted
/// background plugins. Foreground workflows dispatch through the run's kernel.
enum IOSRecipePrimitiveRoute {
    case workspace
    case search
    case ish
    case webMount
    case memory
    case sessionRead
    case discovery
    case skill
    case advanced
    case recipeImport
    case unsupported
}

enum IOSRecipePrimitiveCatalog {
    static let advancedNames: Set<String> = Set([
            "mcp_call", "subagent_dispatch", "model_council_run",
            IOSSoulToolCatalog.toolName,
            "phone_add_app",
            "spawn_agent", "list_agents", "interrupt_agent",
            "send_message", "followup_task", "wait_agent",
        ])
        .union(IOSAppleAgentToolCatalog.toolNames)
        .union(AgentSoulToolCatalog.toolNames)
        .union(BotCollaborationToolCatalog.toolNames)
        .union(IOSMiniAppTools.names)
        .union([IOSMessageReactionToolCatalog.toolName, IOSQuoteReply.name])
        .union(IOSCurrentTimeToolCatalog.supportedToolNames)
        .union([CurrentLocationTool.name])
        .union(PersonalTodoToolCatalog.toolNames)
        .union([LeaveNoteToolCatalog.toolName])
        .union(IOSRelayToolCatalog.toolNames)
        .union(IOSWakeToolCatalog.toolNames)
        .union(IOSShortcutAuthoringToolCatalog.toolNames)
        .union(IOSShortcutRunnerToolCatalog.toolNames)
        .union(IOSSkillToolCatalog.toolNames)
        .union(IOSMcpManagementToolCatalog.toolNames)
        .union(IOSNearbyTools.names)
        .union(IOSEditableTool.names)
        .union(IOSProviderConfigToolCatalog.toolNames)
        .union(IOSThemePackToolCatalog.toolNames)
        // SSH profile & key CRUD（读写同一 SettingsStore：见 IOSSSHProfileTools / IOSSSHKeyTools）。
        .union(IOSSSHProfileToolCatalog.toolNames)
        .union(IOSSSHKeyToolCatalog.toolNames)
        // Wave B2: recipe_import & plugin management tools（deferred 池）。
        .union(IOSRecipeToolCatalog.toolNames)
        .union(IOSPluginToolCatalog.toolNames)

    static func route(for tool: String) -> IOSRecipePrimitiveRoute {
        if IOSWorkspaceToolCatalog.supportedToolNames.contains(tool) { return .workspace }
        if IOSSearchExecutor.supportedToolNames.contains(tool) { return .search }
        if IOSIshToolCatalog.supportedToolNames
            .union(IOSEmbeddedIshToolCatalog.supportedToolNames)
            .union(IOSAmberShellToolCatalog.supportedToolNames)
            .contains(tool) {
            return .ish
        }
        // Recipe steps run with isUserInitiated after their own gate. Site-memory
        // proposals need the dedicated card showing each change on every call.
        if tool == "wm_site_memory" { return .unsupported }
        if IOSWebMountToolCatalog.supportedToolNames.contains(tool) { return .webMount }
        if tool == "memory_tool" { return .memory }
        if ["session_search", "session_read", "history_search", "history_fetch", ChatEpisodeRecallTool.name].contains(tool) { return .sessionRead }
        // runtime_status 同为本地只读自省（无会话 store 依赖），复用 .sessionRead
        // 路由：dispatchSessionReadToolCall 内按名字先分流。
        if tool == "runtime_status" { return .sessionRead }
        if tool == "tool_search" || tool == "tools_list" { return .discovery }
        if IOSSkillToolCatalog.toolNames.contains(tool), tool != "skill_import" { return .skill }
        if AgentSoulToolCatalog.toolNames.contains(tool) { return .advanced }
        if IOSProviderConfigToolCatalog.toolNames.contains(tool),
           !IOSProviderConfigToolCatalog.highRiskToolNames.contains(tool) {
            return .advanced
        }
        if IOSThemePackToolCatalog.toolNames.contains(tool), tool != "theme_pack_import" {
            return .advanced
        }
        if tool == "mcp_call"
            || IOSNearbyTools.names.contains(tool)
            || IOSAppleAgentToolCatalog.toolNames
                .subtracting(IOSAppleAgentToolCatalog.pickerToolNames)
                .contains(tool)
            || tool == "subagent_dispatch" || tool == "model_council_run"
            || tool == "spawn_agent" || tool == "list_agents" || tool == "interrupt_agent"
            || tool == "send_message" || tool == "followup_task" || tool == "wait_agent"
            || tool == "exec" || tool == "wait" {
            return .advanced
        }
        if tool == "recipe_import" { return .recipeImport }
        return .unsupported
    }

    static func catalogEntry(for tool: String) -> IOSRecipeCatalogEntry? {
        switch route(for: tool) {
        case .recipeImport, .unsupported:
            guard advancedNames.contains(tool) || PeerDirectExecutionArbiter.iosCallableTools.contains(tool)
                    || IOSAgentTerminalToolCatalog.supportedToolNames.contains(tool)
                    || IOSWebMountToolCatalog.supportedToolNames.contains(tool)
                    || IOSPhoneControlToolCatalog.toolNames.contains(tool)
                    || ["generate_image", "ask_user"].contains(tool) else { return nil }
            return IOSRecipeCatalogEntry(exists: true, minVersion: nil, effectClass: IOSToolEffectClassMapping.forToolName(tool, input: "{}"))
        default:
            return IOSRecipeCatalogEntry(
                exists: true,
                minVersion: "1.0.0",
                effectClass: IOSToolEffectClassMapping.forToolName(tool, input: "{}")
            )
        }
    }
}

// MARK: - IOSDynamicToolRegistry (Phase 1 Wave B1; §9.5 / §13.2 / §13.3 / §16)
//
// Versioned dynamic tool registry that turns the recipe store's ACTIVE set
// into immutable, revisioned catalog snapshots whose declarations are handed
// to the KMP exposure bridge at the round boundary.
//
// Design decisions (contract, §9.5):
// 1. Snapshot-embedded manifests. A `IOSDynamicToolCatalogSnapshot` carries an
//    IMMUTABLE copy of each active recipe's manifest (a recipe package is one
//    small JSON file), so version pinning is structural: an in-flight call
//    that holds a v1 snapshot reference holds the v1 implementation, and a
//    later promotion publishes a new revision without touching the old
//    snapshot (§13.3). No manual lease bookkeeping is required — ARC releases
//    the old revision when the last reference drops.
// 2. `IOSDynamicToolLease` exists as a value type for ledger attribution only
//    (toolId / toolVersion / catalogRevision / executorKey). The next wave's
//    `recipe__*` route resolves a lease from the snapshot the round pinned;
//    this wave only guarantees that declarations and manifests come from the
//    SAME snapshot (§16.1 last bullet — declaration and execution
//    availability can never diverge by revision).
// 3. The registry is an actor; the revision is monotonically increasing within
//    the process. Across restarts the snapshot is rebuilt from the store's
//    CURRENT active set (a fresh launch sequences revision 1 from store state;
//    revisions are not persisted).
// 4. Dynamic workflows are not resident: their declarations are part of the
//    bridge's FULL catalog and are deferred behind tool_search when lazy
//    exposure is active. The existing small-catalog eager bypass can expose
//    the whole catalog by design, so "non-resident" is the invariant here.
// 5. Background execution is an explicit plugin-only allowlist: a process-
//    local pinned snapshot may carry declarative/remote pure or network-read
//    handlers that opted in. Restricted JS, mutating handlers, standalone
//    recipes and cold-restored name-only payloads remain unavailable.
// 6. Broken recipes fail closed: an active recipe that fails semantic
//    validation (e.g. references a primitive that no longer exists) is not
//    declared and is logged — never half-declared.
// 7. The synchronous warm cache (lock-protected holder) exists so the
//    run-start assembly (`ChatViewModel.makeTextGenerationParams`, a
//    synchronous path) can read the current snapshot without an actor hop;
//    all REVISION sequencing happens inside the actor (`refresh()`).

// MARK: - Snapshot / lease value types (§9.5)

/// One active recipe as the registry pins it. `manifest` is the immutable
/// copy used for in-flight pinning (§13.3); the other fields are the
/// declaration/search inputs derived from that same manifest.
struct IOSDynamicRecipeToolDescriptor: Sendable, Equatable {
    /// The model-facing ToolId: `recipe__<name>`.
    let toolId: String
    let recipeName: String
    /// Non-nil for `plugin__<id>__<tool>` descriptors.
    let pluginId: String?
    /// Runtime broker pinned with the same package snapshot.
    let capabilityBroker: IOSPluginCapabilityBroker?
    /// Manifest `version` string (e.g. "1.0.0").
    let version: String
    /// Store package hash of the exact manifest bytes (invariant 5).
    let manifestHash: String
    /// Human-readable permission summary derived from the envelope effect
    /// class (I-10, §16.3).
    let permissionSummary: String
    /// Envelope `IOSToolEffectClass` rawValue; the KMP declaration factory
    /// maps it to approval flags (a mutation envelope is never advertised as
    /// auto-approvable).
    let effectClassRawValue: String
    /// Legacy input map or an explicit object schema forwarded to KMP.
    let inputsJSON: String
    /// Manifest `description`, verbatim (declaration description).
    let description: String
    /// Immutable handler copy — the in-flight pinning anchor.
    let implementation: IOSPluginToolImplementation
    let outputType: IOSPluginOutputType
    let timeoutMs: Int
    let maxOutputChars: Int
    /// Explicit manifest opt-in. Runtime still restricts this further to
    /// declarative/remote read-only handlers.
    let backgroundAllowed: Bool
    /// `{"version":...,"permission_summary":...,"source":"custom.recipe"}`
    /// merged into `tool_search` results (§16.3: no manifest body is carried).
    let searchInfoJSON: String
    var inputSchema: IOSPluginJSONSchema? = nil
    var outputSchema: IOSPluginJSONSchema? = nil
}

/// Immutable catalog snapshot for one revision. Value type: callers (rounds,
/// runs) hold the snapshot they saw; a promotion publishes a new revision and
/// never mutates an old snapshot (§13.3).
struct IOSDynamicToolCatalogSnapshot: Sendable, Equatable {
    let revision: Int64
    let recipeTools: [IOSDynamicRecipeToolDescriptor]
    /// Deterministic hash of the active recipe set (sorted
    /// toolId|version|manifestHash lines) — revision bumps exactly when this
    /// changes.
    let contentHash: String

    /// KMP `Tool` declarations for this snapshot's recipes. Conversion happens
    /// at the bridge seam (MainActor) so the actor never transports KMP
    /// objects; the declarations are a pure function of the descriptors, i.e.
    /// of the same snapshot that carries the manifests (§16.1).
    func entry(for tool: String) -> IOSRecipeCatalogEntry? {
        guard let descriptor = recipeTools.first(where: { $0.toolId == tool }) else { return nil }
        return .init(exists: true, minVersion: descriptor.version,
                     effectClass: IOSToolEffectClass(rawValue: descriptor.effectClassRawValue) ?? .sideEffect)
    }

    func recipeDeclarations(available: Set<String>? = nil) -> [Tool] {
        recipeTools.compactMap { descriptor in
            if let available, case .script(let script) = descriptor.implementation,
               !available.contains(script.runtime == "js" ? "exec" : "ios_ish_execute") { return nil }
            return IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
                toolId: descriptor.toolId,
                version: descriptor.version,
                description: descriptor.description,
                inputsJson: descriptor.inputsJSON,
                effectClass: descriptor.effectClassRawValue
            )
        }
    }

    /// toolId → searchInfoJSON, for the bridge's recipe search enrichment.
    var searchInfoByName: [String: String] {
        Dictionary(uniqueKeysWithValues: recipeTools.map { ($0.toolId, $0.searchInfoJSON) })
    }

    var backgroundEligibleDescriptors: [IOSDynamicRecipeToolDescriptor] {
        recipeTools.filter(\.isBackgroundEligible)
    }
}

extension IOSDynamicRecipeToolDescriptor {
    var isBackgroundEligible: Bool {
        guard pluginId != nil, backgroundAllowed,
              effectClassRawValue == IOSToolEffectClass.pure.rawValue
                || effectClassRawValue == IOSToolEffectClass.networkRead.rawValue else {
            return false
        }
        switch implementation {
        case .recipe, .remote:
            return true
        case .script, .javascript, .command:
            return false
        }
    }
}

/// Value-type lease used for ledger attribution only (§9.5). Next wave: the
/// recipe route resolves `recipe__*` calls through the pinned snapshot and
/// records a lease per call; ARC (not lease accounting) releases old
/// revisions.
struct IOSDynamicToolLease: Sendable, Equatable {
    let toolId: String
    let toolVersion: String
    let catalogRevision: Int64
    let executorKey: String
}

// MARK: - Lock-protected snapshot cache

/// Synchronous read cache for the run-start assembly path. The actor owns all
/// revision sequencing; the holder only mirrors the LATEST published snapshot
/// for nonisolated readers (ChatViewModel's synchronous catalog assembly).
final class IOSDynamicToolSnapshotHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var boxed: IOSDynamicToolCatalogSnapshot?

    var value: IOSDynamicToolCatalogSnapshot? {
        get { lock.withLock { boxed } }
        set { lock.withLock { boxed = newValue } }
    }
}

// MARK: - Registry

actor IOSDynamicToolRegistry {
    /// App-scoped registry over the recipe store in the documents directory
    /// (same base-directory convention as the skill store). Warm cache is
    /// seeded synchronously so the first run-start assembly sees the current
    /// active set without an actor hop.
    static let shared: IOSDynamicToolRegistry = {
        let baseDirectory = (try? FileManager.default.url(
            for: .documentDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? FileManager.default.temporaryDirectory
        let registry = IOSDynamicToolRegistry(baseDirectory: baseDirectory)
        // Seed the synchronous cache with the store's current state at
        // revision 1 (deterministic; no-op when the store is unreadable).
        if let content = IOSDynamicToolRegistry.readCatalogContent(
            store: IOSRecipeFileStore(baseDirectory: baseDirectory),
            pluginStore: IOSPluginFileStore(baseDirectory: baseDirectory)
        ) {
            registry.holder.value = IOSDynamicToolCatalogSnapshot(
                revision: 1,
                recipeTools: content.recipeTools,
                contentHash: content.contentHash
            )
        }
        return registry
    }()

    /// Base directory of the recipe store this registry mirrors. The store is
    /// a non-Sendable value type (holds FileManager), so it is constructed
    /// inside the actor at refresh time instead of being sent across the
    /// boundary; reads are stateless, so a fresh instance per refresh is
    /// equivalent to holding one for the actor's lifetime.
    private let baseDirectory: URL
    /// Lock-protected mirror of the latest published snapshot; accessed from
    /// both actor-isolated (`refresh`) and nonisolated (`currentSnapshot`)
    /// contexts. The holder supplies its own lock and is `Sendable`.
    nonisolated private let holder = IOSDynamicToolSnapshotHolder()
    /// Next revision to issue for genuinely new content. Starts at 2 so the
    /// app-scoped `shared` instance never reissues the warm-seeded revision 1
    /// (see `shared`'s initializer). Non-shared instances (tests) never seed
    /// revision 1 and simply start their sequence at 2 — only monotonicity is
    /// load-bearing, not the absolute value.
    private var nextRevision: Int64 = 2
    /// Content hash the actor last sequenced (authoritative for bumping).
    private var sequencedContentHash: String?
    init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory
    }

    private var store: IOSRecipeFileStore {
        IOSRecipeFileStore(baseDirectory: baseDirectory)
    }

    private var pluginStore: IOSPluginFileStore {
        IOSPluginFileStore(baseDirectory: baseDirectory)
    }

    /// Latest published snapshot (nil only when the store was unreadable and
    /// no snapshot could ever be built). Nonisolated: synchronous readers
    /// (run-start assembly) use this; the actor's `refresh()` stays the only
    /// revision sequencer.
    nonisolated var currentSnapshot: IOSDynamicToolCatalogSnapshot? {
        holder.value
    }

    /// Round-boundary refresh (§13.2 seam, §16.1): re-reads the store's
    /// active set and publishes a NEW revision only when the content hash
    /// changed (recipe promotion/rollback since the last check). Callers
    /// compare `revision` with the previous round's value to decide whether
    /// to rebuild their exposure bridge.
    func refresh() async -> IOSDynamicToolCatalogSnapshot? {
        guard let content = Self.readCatalogContent(store: store, pluginStore: pluginStore) else {
            // Store unreadable: keep serving the last known snapshot rather
            // than dropping the catalog mid-run.
            return holder.value
        }
        if content.contentHash != sequencedContentHash {
            if sequencedContentHash == nil,
               let cached = holder.value, cached.contentHash == content.contentHash {
                // First sequencing after the warm: identical content keeps the
                // warm revision (no spurious bump on the first round).
                sequencedContentHash = content.contentHash
                nextRevision = cached.revision + 1
            } else {
                let revision = nextRevision
                nextRevision = revision + 1
                sequencedContentHash = content.contentHash
                holder.value = IOSDynamicToolCatalogSnapshot(
                    revision: revision,
                    recipeTools: content.recipeTools,
                    contentHash: content.contentHash
                )
            }
        }
        return holder.value
    }

    // MARK: Catalog content reading (deterministic, synchronous)

    struct CatalogContent: Sendable {
        let recipeTools: [IOSDynamicRecipeToolDescriptor]
        let contentHash: String

        static let empty = CatalogContent(recipeTools: [], contentHash: IOSDynamicToolRegistry.emptyContentHash)
    }

    static let emptyContentHash = {
        var hasher = SHA256()
        hasher.update(data: Data("".utf8))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }()

    /// Reads the store's active recipe set and produces validated descriptors.
    /// Returns nil only when the store is unreadable (fail-safe: keep the last
    /// known snapshot). A missing recipes directory is a valid EMPTY catalog.
    static func readCatalogContent(
        store: IOSRecipeFileStore,
        pluginStore: IOSPluginFileStore? = nil
    ) -> CatalogContent? {
        let fileManager = FileManager.default
        let recipesDirectory = store.recipesDirectory
        var isDirectory: ObjCBool = false
        let names: [String]
        if fileManager.fileExists(atPath: recipesDirectory.path, isDirectory: &isDirectory), isDirectory.boolValue {
            do {
                names = try fileManager.contentsOfDirectory(atPath: recipesDirectory.path)
                    .filter { !$0.hasPrefix(".") }
                    .sorted()
            } catch {
                return nil
            }
        } else {
            names = []
        }

        var recipes: [(IOSRecipeManifest, String)] = []
        for name in names {
            guard IOSRecipeNames.isValidRecipeName(name) else { continue }
            guard store.isRecipeEnabled(name: name) else { continue }
            guard let package = try? store.readLiveRecipe(name: name),
                  let manifest = try? IOSRecipeManifest.decode(package.canonicalJSON) else {
                NSLog("[IOSDynamicToolRegistry] active recipe \(name) unreadable; not declared.")
                continue
            }
            guard manifest.name == name else { continue }
            recipes.append((manifest, package.hash))
        }
        var descriptors = store.installedScripts().map(\.descriptor)
        if let pluginStore {
            var seen = Set(descriptors.map(\.toolId))
            for installed in pluginStore.listInstalledPlugins() where installed.isEnabled {
                let package = installed.package
                for tool in package.tools.sorted(by: { $0.toolId < $1.toolId }) {
                    guard seen.insert(tool.toolId).inserted else {
                        NSLog("[IOSDynamicToolRegistry] duplicate dynamic tool \(tool.toolId); plugin skipped.")
                        continue
                    }
                    if let descriptor = pluginDescriptor(tool: tool, package: package) {
                        descriptors.append(descriptor)
                    }
                }
            }
        }
        // Resolve against all declarations, independent of directory order. An invalid
        // dependency removes its callers too. Cycles are path-dependent at execution.
        let installed = IOSDynamicToolCatalogSnapshot(revision: 0, recipeTools: descriptors, contentHash: "")
        let declared = Set(recipes.map { "recipe__" + $0.0.name })
        let lookup: IOSRecipeCatalogLookup = { tool in
            if declared.contains(tool) { return .init(exists: true, minVersion: nil, effectClass: .sideEffect) }
            if tool.hasPrefix("mcp__") { return .init(exists: true, minVersion: nil, effectClass: .sideEffect) }
            return installed.entry(for: tool) ?? IOSRecipePrimitiveCatalog.catalogEntry(for: tool)
        }
        for (manifest, hash) in recipes {
            let validation = IOSRecipeValidator.validate(manifest: manifest, catalog: lookup)
            guard validation.isValid, let envelope = validation.permissionEnvelope else {
                NSLog("[IOSDynamicToolRegistry] active recipe \(manifest.name) fails semantic validation; not declared: \(validation.issues.map { $0.code.rawValue })")
                continue
            }
            let toolId = "recipe__\(manifest.name)"
            let permissionSummary = Self.permissionSummary(for: envelope)
            guard let inputsJSON = (manifest.isV2 ? IOSPluginJSONSchema.legacyInputSchema(from: manifest.inputs).canonicalJSONString : Self.inputsJSON(from: manifest.inputs)),
                  let searchInfoJSON = Self.recipeSearchInfoJSON(
                      version: manifest.version,
                      permissionSummary: permissionSummary
                  ) else {
                NSLog("[IOSDynamicToolRegistry] active recipe \(manifest.name) skipped (search/schema payload not encodable).")
                continue
            }
            descriptors.append(IOSDynamicRecipeToolDescriptor(
                toolId: toolId,
                recipeName: manifest.name,
                pluginId: nil,
                capabilityBroker: nil,
                version: manifest.version,
                manifestHash: hash,
                permissionSummary: permissionSummary,
                effectClassRawValue: envelope.rawValue,
                inputsJSON: inputsJSON,
                description: manifest.description,
                implementation: .recipe(manifest),
                outputType: .json,
                timeoutMs: 30_000,
                maxOutputChars: 32_000,
                backgroundAllowed: false,
                searchInfoJSON: searchInfoJSON
            ))
        }

        var ids = Set(descriptors.map(\.toolId))
        while true {
            descriptors.removeAll { descriptor in
                if let broker = descriptor.capabilityBroker,
                   broker.primitiveTools.contains(where: { isDynamicWorkflowToolName($0) && !ids.contains($0) }) { return true }
                guard case .recipe(let manifest) = descriptor.implementation else { return false }
                return manifest.steps.contains { isDynamicWorkflowToolName($0.tool) && !ids.contains($0.tool) }
            }
            if descriptors.count == ids.count { break }
            ids = Set(descriptors.map(\.toolId))
        }
        return CatalogContent(recipeTools: descriptors, contentHash: Self.contentHash(of: descriptors))
    }

    /// Candidate tests and installed tools use the same validated, pinned implementation.
    static func pluginDescriptor(
        tool: IOSPluginResolvedTool,
        package: IOSPluginPackage
    ) -> IOSDynamicRecipeToolDescriptor? {
        let permissionSummary = permissionSummary(for: tool.effectClass)
        guard let inputsJSON = tool.inputSchema?.canonicalJSONString ?? inputsJSON(from: tool.inputs),
              let searchInfoJSON = pluginSearchInfoJSON(
                  pluginId: package.manifest.id,
                  version: package.manifest.version,
                  permissionSummary: permissionSummary,
                  backgroundAllowed: package.manifest.backgroundAllowed
              ) else { return nil }
        return IOSDynamicRecipeToolDescriptor(
            toolId: tool.toolId,
            recipeName: tool.toolId,
            pluginId: package.manifest.id,
            capabilityBroker: IOSPluginCapabilityBroker(
                pluginId: package.manifest.id,
                primitiveTools: tool.primitiveTools,
                capabilities: package.manifest.capabilities
            ),
            version: package.manifest.version,
            manifestHash: package.hash,
            permissionSummary: permissionSummary,
            effectClassRawValue: tool.effectClass.rawValue,
            inputsJSON: inputsJSON,
            description: tool.description,
            implementation: tool.implementation,
            outputType: tool.output,
            timeoutMs: tool.timeoutMs,
            maxOutputChars: tool.maxOutputChars,
            backgroundAllowed: package.manifest.backgroundAllowed,
            searchInfoJSON: searchInfoJSON,
            inputSchema: tool.inputSchema,
            outputSchema: tool.outputSchema
        )
    }

    /// Existence + effect-class oracle for recipe validation. This is the same
    /// routing oracle used by execution, so a declared static tool with no
    /// recipe adapter cannot pass validation and fail only at runtime.
    // A package can be installed before its recipe dependency. Only the second
    // registry pass may publish it, once the target is enabled and valid.
    static func pluginDependency(_ toolName: String) -> IOSRecipeCatalogEntry? {
        if isRecipeToolName(toolName), IOSRecipeNames.isValidRecipeName(String(toolName.dropFirst(8))) {
            return .init(exists: true, minVersion: nil, effectClass: .sideEffect)
        }
        return IOSRecipePrimitiveCatalog.catalogEntry(for: toolName)
    }

    static func primitiveCatalogEntry(for toolName: String) -> IOSRecipeCatalogEntry? {
        if isDynamicWorkflowToolName(toolName) { return shared.currentSnapshot?.entry(for: toolName) }
        return IOSRecipePrimitiveCatalog.catalogEntry(for: toolName)
    }

    /// `recipe__<name>` — the model-facing prefix (validator already rejects
    /// recipes referencing recipes; this marks the whole class).
    static func isRecipeToolName(_ toolName: String) -> Bool {
        toolName.hasPrefix("recipe__")
    }

    static func isPluginToolName(_ toolName: String) -> Bool {
        toolName.hasPrefix("plugin__")
    }

    static func isDynamicWorkflowToolName(_ toolName: String) -> Bool {
        isRecipeToolName(toolName) || isPluginToolName(toolName) || toolName.hasPrefix("script__")
    }

    static func permissionSummary(for effectClass: IOSToolEffectClass) -> String {
        switch effectClass {
        case .pure:
            "read-only; no side effects (pure)"
        case .networkRead:
            "read-only network access (networkRead)"
        case .idempotent:
            "local idempotent changes; replay-safe (idempotent)"
        case .sideEffect:
            "may change state; existing approval policy applies (sideEffect)"
        }
    }

    // MARK: Private helpers

    private static func inputsJSON(from inputs: [String: IOSRecipeInputType]) -> String? {
        let object = Dictionary(uniqueKeysWithValues: inputs.map { ($0.key, $0.value.rawValue) })
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func recipeSearchInfoJSON(version: String, permissionSummary: String) -> String? {
        let object: [String: Any] = [
            "version": version,
            "permission_summary": permissionSummary,
            "source": "custom.recipe",
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func pluginSearchInfoJSON(
        pluginId: String,
        version: String,
        permissionSummary: String,
        backgroundAllowed: Bool
    ) -> String? {
        let object: [String: Any] = [
            "version": version,
            "permission_summary": permissionSummary,
            "source": "custom.plugin",
            "plugin_id": pluginId,
            "background_allowed": backgroundAllowed,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private static func contentHash(of descriptors: [IOSDynamicRecipeToolDescriptor]) -> String {
        var hasher = SHA256()
        let lines = descriptors.map {
            "\($0.toolId)|\($0.version)|\($0.manifestHash)|\($0.searchInfoJSON)"
        }
            .joined(separator: "\n")
        hasher.update(data: Data(lines.utf8))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Round-boundary bridge rebuild (§13.2.3)

/// Rebuilds the run's exposure bridge over a new catalog snapshot while
/// carrying the already-exposed tool-name set forward ("rebuild bridge and
/// take the exposed set along" — the KMP bridge's `exposeToolNames` is the
/// seed mechanism; names that no longer exist in the new catalog are dropped
/// by the bridge itself, so a rolled-back recipe loses visibility and every
/// surviving tool keeps it).
@MainActor
enum IOSDynamicToolBridgeRebuilder {
    /// In-place counterpart used by the live engine. Keeping bridge identity
    /// stable is important because tool_search and nested executors retain the
    /// run-scoped bridge while its Recipe slice changes between model rounds.
    static func apply(
        snapshot: IOSDynamicToolCatalogSnapshot,
        to bridge: IosToolExposureBridge
    ) {
        let staticTools = bridge.fullToolDeclarations()
            .filter { !IOSDynamicToolRegistry.isDynamicWorkflowToolName($0.name) }
        bridge.replaceFullCatalog(
            tools: staticTools + snapshot.recipeDeclarations(available: Set(staticTools.map(\.name))),
            recipeSearchInfo: snapshot.searchInfoByName
        )
    }

    static func rebuiltBridge(
        from oldBridge: IosToolExposureBridge?,
        snapshot: IOSDynamicToolCatalogSnapshot
    ) -> IosToolExposureBridge {
        // Static declarations are preserved from the previous bridge (they do
        // not change mid-run); only the recipe slice is replaced by the new
        // snapshot's — declaration and execution availability stay aligned
        // with the SAME snapshot revision (§16.1).
        let oldStatic = (oldBridge?.fullToolDeclarations() ?? [])
            .filter { !IOSDynamicToolRegistry.isDynamicWorkflowToolName($0.name) }
        let bridge = IosToolExposureBridge(
            tools: oldStatic + snapshot.recipeDeclarations(available: Set(oldStatic.map(\.name))),
            recipeSearchInfo: snapshot.searchInfoByName
        )
        bridge.exposeToolNames(names: oldBridge?.visibleTools().map(\.name) ?? [])
        return bridge
    }
}
