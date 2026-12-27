import Foundation

enum DesktopTaskRoute: Hashable, Codable, Sendable {
    case call(String)
    case roundtrip(String)

    var path: String {
        switch self {
        case .call(let id): "/v2/devices/calls/\(id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")/progress"
        case .roundtrip(let id): "/v2/handoffs/\(id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")/progress"
        }
    }
}

struct DesktopTaskStep: Codable, Equatable, Sendable {
    let stepId: String
    let title: String
    var status: String

    static func project(_ run: DesktopAgentTask) -> [Self] {
        if var plan = run.recipeSteps, !plan.isEmpty {
            if run.approval != nil, let i = plan.firstIndex(where: { $0.status == "running" }) {
                plan[i].status = "waiting_approval"
            }
            return plan
        }
        var result = [Self]()
        for item in run.transactions {
            let title = DesktopHumanStatusPhrase.stepTitle(item.name)
            let status: String
            if run.approval?.id == item.id { status = "waiting_approval" }
            else if item.state == "finished" {
                status = item.outcome?.hasPrefix("completed") == true ? "done" : "failed"
            } else { status = item.state == "prepared" ? "pending" : "running" }
            if let last = result.last, last.title == title, last.status == "done" {
                result[result.count - 1].status = status
            } else {
                result.append(Self(stepId: "s\(result.count + 1)", title: title, status: status))
            }
        }
        if let approval = run.approval, !result.contains(where: { $0.status == "waiting_approval" }) {
            result.append(Self(stepId: "s\(result.count + 1)", title: DesktopHumanStatusPhrase.stepTitle(approval.name), status: "waiting_approval"))
        }
        return result
    }
}

struct DesktopTaskProgress: Codable, Equatable, Sendable {
    var phase: String
    var workItemId: String?
    var approvalId: String?
    var startedAtMs: Int64
    var updatedAtMs: Int64
    var finishedAtMs: Int64?
    var revision: Int64 = 0
    var steps: [DesktopTaskStep] = []

    var statusLine: String { DesktopHumanStatusPhrase.taskLine(phase: phase, steps: steps) }

    private enum WireKeys: String, CodingKey {
        case phase, statusLine, workItemId, approvalId, startedAtMs, updatedAtMs, finishedAtMs, revision, steps
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: WireKeys.self)
        try values.encode(phase, forKey: .phase)
        try values.encode(statusLine, forKey: .statusLine)
        try values.encodeIfPresent(workItemId, forKey: .workItemId)
        try values.encode(approvalId, forKey: .approvalId)
        try values.encode(startedAtMs, forKey: .startedAtMs)
        try values.encode(updatedAtMs, forKey: .updatedAtMs)
        try values.encode(finishedAtMs, forKey: .finishedAtMs)
        try values.encode(revision, forKey: .revision)
        try values.encode(steps, forKey: .steps)
    }
}

extension DesktopHumanStatusPhrase {
    // Never pass tool arguments, plugin names or query strings to a shared status line.
    static func stepTitle(_ name: String) -> String {
        switch name {
        case "tool_search", "tools_list": return "查找可用方法"
        case "terminal_exec", "terminal_job_start": return "运行命令"
        case "ask_user": return "确认细节"
        case "mcp_list", "mcp_tool_schema": return "查看外部服务"
        case "mcp_call_tool": return "使用外部服务"
        case _ where name.hasPrefix("recipe__"): return "执行预设流程"
        case _ where name.hasPrefix("script__"): return "运行脚本"
        default:
            return DesktopToolActivity(.init(id: "", name: name, status: .running)).title
                .replacingOccurrences(of: "正在", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "…"))
        }
    }

    static func taskLine(phase: String, steps: [DesktopTaskStep]) -> String {
        switch phase {
        case "waiting_approval":
            return steps.first { $0.status == "waiting_approval" }.map { "等你确认 · " + $0.title } ?? "等你确认一下"
        case "completed": return "已经处理好了"
        case "cancelled": return "已停止"
        case "failed": return "这次没能完成"
        default:
            if let step = steps.last(where: { $0.status == "running" }) { return "正在" + step.title }
            if let step = steps.first(where: { $0.status == "pending" }) { return "准备" + step.title }
            return steps.isEmpty ? "正在琢磨…" : "正在整理结果…"
        }
    }
}
