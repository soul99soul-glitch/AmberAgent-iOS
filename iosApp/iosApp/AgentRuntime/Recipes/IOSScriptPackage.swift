import CryptoKit
import Foundation
@preconcurrency import Shared

struct IOSScriptManifest: Codable, Equatable, Sendable {
    let schema: String
    let name: String
    let runtime: String
    let source: String
    var inputs: [String: IOSRecipeInputType]?
    var version: String?
    var description: String?
    var allow_remote: Bool?

    static var runtimes: [String] {
        #if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
        ["js", "ish"]
        #else
        ["js"]
        #endif
    }

    func validate() throws {
        guard schema == "amber.script.v1", IOSRecipeNames.isValidRecipeName(name),
              Self.runtimes.contains(runtime), !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              inputs?.keys.allSatisfy(IOSRecipeNames.isValidMemberName) != false else {
            throw IOSScriptIssue.invalid
        }
    }

    static let managementNames: Set<String> = ["scripts_list", "script_read", "script_write", "script_delete"]
    @MainActor static var declarations: [Tool] {
        let runtimes = Self.runtimes.joined(separator: ", ")
        #if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
        let help = " Foreground ish receives AMBER_INPUTS JSON and supports amber-tool call <name> '<json>' or stdin. Emit JSON on stdout."
        #else
        let help = ""
        #endif
        let fields: [String: Any] = [
            "name": ["type": "string"], "expected_hash": ["type": "string"],
            "script": ["type": "object", "description": "amber.script.v1 manifest with schema, name, runtime (\(runtimes)), source, optional inputs (Recipe v2), version, description and allow_remote (default false). JS function body uses inputs, return, console.log and synchronous amber.call(name,args)." + help]
        ]
        return managementNames.sorted().map { name in
            let write = name == "script_write"
            let delete = name == "script_delete"
            let required = write ? ["script"] : delete ? ["name", "expected_hash"] : name == "script_read" ? ["name"] : []
            let keys = Set(required + (write ? ["expected_hash"] : []))
            let properties = fields.filter { keys.contains($0.key) }
            let schema = IOSWorkspaceStore.json(["type": "object", "properties": properties, "required": required,
                                                 "additionalProperties": false])
            return IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
                toolId: name, version: "1", description: "\(name) local script__ blocks. Updating or deleting requires the current expected_hash. Runtimes: \(runtimes).",
                inputsJson: schema, effectClass: write || delete ? "sideEffect" : "pure")
        }
    }
}

enum IOSScriptIssue: LocalizedError {
    case invalid, conflict, missing
    var errorDescription: String? {
        switch self {
        case .invalid: "脚本格式、名称、参数或运行时无效。"
        case .conflict: "脚本版本已变化，请读取当前 hash 后再操作。"
        case .missing: "本机没有这个脚本。"
        }
    }
}

struct IOSScriptPackage {
    let manifest: IOSScriptManifest
    let bytes: Data
    let hash: String

    init(data: Data) throws {
        guard data.count <= 256 * 1024 else { throw IOSScriptIssue.invalid }
        manifest = try JSONDecoder().decode(IOSScriptManifest.self, from: data)
        try manifest.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        bytes = try encoder.encode(manifest)
        hash = SHA256.hash(data: Data("amber.script.package.v1\0".utf8) + bytes).map { String(format: "%02x", $0) }.joined()
    }

    var summary: [String: Any] {
        ["hash": hash, "name": manifest.name, "runtime": manifest.runtime, "tool": "script__" + manifest.name,
         "allow_remote": manifest.allow_remote == true]
    }

    var descriptor: IOSDynamicRecipeToolDescriptor {
        let id = "script__" + manifest.name
        return IOSDynamicRecipeToolDescriptor(
            toolId: id, recipeName: manifest.name, pluginId: nil, capabilityBroker: nil,
            version: manifest.version ?? "1", manifestHash: hash,
            permissionSummary: IOSDynamicToolRegistry.permissionSummary(for: .sideEffect),
            effectClassRawValue: IOSToolEffectClass.sideEffect.rawValue,
            inputsJSON: IOSPluginJSONSchema.legacyInputSchema(from: manifest.inputs ?? [:]).canonicalJSONString ?? "{}",
            description: manifest.description ?? id, implementation: .script(manifest), outputType: .json,
            timeoutMs: 30_000, maxOutputChars: 32_000, backgroundAllowed: false,
            searchInfoJSON: #"{"source":"custom.script"}"#)
    }
}

extension IOSRecipeToolService {
    func scriptOperation(_ tool: String, args: [String: Any]) async throws -> String {
        var response: [String: Any] = ["ok": true]
        if tool == "scripts_list" {
            response["scripts"] = recipeStore.installedScripts().map(\.summary)
            response["runtimes"] = IOSScriptManifest.runtimes
        } else if tool == "script_read" {
            guard let name = args["name"] as? String else { throw IOSScriptIssue.invalid }
            let package = try recipeStore.readScript(name)
            response["script"] = try JSONSerialization.jsonObject(with: package.bytes)
            response["hash"] = package.hash
        } else {
            let expected = args["expected_hash"] as? String
            guard args["expected_hash"] == nil || expected != nil else { throw IOSScriptIssue.invalid }
            if tool == "script_write", let object = args["script"] as? [String: Any] {
                let candidate = try IOSScriptPackage(data: JSONSerialization.data(withJSONObject: object))
                try recipeStore.replaceScript(candidate.manifest.name, with: candidate, expectedHash: expected)
                response.merge(candidate.summary) { _, new in new }
            } else if tool == "script_delete", let name = args["name"] as? String, let expected {
                try recipeStore.replaceScript(name, with: nil, expectedHash: expected)
            } else { throw IOSScriptIssue.invalid }
            response["catalog_revision"] = await refreshRegistry()?.revision
        }
        return Self.json(response)
    }
}
