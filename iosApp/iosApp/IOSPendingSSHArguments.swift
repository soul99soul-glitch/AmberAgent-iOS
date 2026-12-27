import Foundation

/// Owned by one ChatToolRuntime. Raw arguments never enter messages or durable checkpoints.
@MainActor
final class IOSPendingSSHArguments {
    struct Entry {
        let arguments: String
        let reviewedCloud: IOSCloudConfigSnapshot?
    }

    private var runs: [String: [String: Entry]] = [:]

    func stageBatch(runId: String, inputs: [(String, String)]) {
        for (id, input) in inputs {
            stage(runId: runId, toolCallId: id, arguments: input)
        }
    }

    func stage(runId: String, toolCallId: String, arguments: String, retainForApproval: Bool = false,
               reviewedCloud: IOSCloudConfigSnapshot? = nil) {
        guard !IOSSecretArgumentRedaction.containsRedactedSecretArgument(arguments),
              retainForApproval || IOSSecretArgumentRedaction.redactedArgumentsJSON(arguments) != arguments else { return }
        runs[runId, default: [:]][toolCallId] = Entry(arguments: arguments, reviewedCloud: reviewedCloud)
    }

    func take(runId: String, toolCallId: String) -> String? {
        takeEntry(runId: runId, toolCallId: toolCallId)?.arguments
    }

    func takeEntry(runId: String, toolCallId: String) -> Entry? {
        let value = runs[runId]?.removeValue(forKey: toolCallId)
        if runs[runId]?.isEmpty == true { runs.removeValue(forKey: runId) }
        return value
    }

    func discard(runId: String) { runs.removeValue(forKey: runId) }

    var count: Int { runs.values.reduce(0) { $0 + $1.count } }
}
