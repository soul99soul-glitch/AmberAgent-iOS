import Foundation

struct IOSPluginTestContext: Equatable, Sendable {
    let candidateHash: String
    let expectedResult: IOSRecipeJSONValue?

    @MainActor
    func resultJSON(_ output: String) -> String {
        guard var object = ChatToolCallParsing.jsonObject(output) else { return output }
        object["candidate_hash"] = candidateHash
        object["candidate_test"] = true
        object["registered"] = false
        if object["ok"] as? Bool == true, let expectedResult {
            let actual = object["result"] ?? object["outputs"] ?? NSNull()
            do {
                let data = try JSONSerialization.data(withJSONObject: actual, options: [.fragmentsAllowed])
                let value = try JSONDecoder().decode(IOSRecipeJSONValue.self, from: data)
                let matched = value == expectedResult
                object["expected_match"] = matched
                if !matched {
                    object["ok"] = false
                    object["status"] = "test_failed"
                    object["error"] = "实际结果与 expected_result 不一致。"
                }
            } catch {
                object["ok"] = false
                object["status"] = "test_failed"
                object["error"] = "无法比较插件试运行结果：\(error.localizedDescription)"
            }
        }
        return IOSWorkspaceStore.json(object)
    }
}

struct IOSPreparedPluginTest: Equatable, Sendable {
    let descriptor: IOSDynamicRecipeToolDescriptor
    let argumentsJSON: String
    let context: IOSPluginTestContext
}

@MainActor
enum IOSPluginDevelopmentSDK {
    static func response() -> String {
        #if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
        let ishCompiled = true
        #else
        let ishCompiled = false
        #endif
        return IOSWorkspaceStore.json([
            "ok": true,
            "schema": IOSPluginManifest.schemaVersion,
            "workflow": [
                "先用 tool_search / plugins_list 检查已有能力。需要持久复用工具时，在 /workspace 下创建 plugin.json 和脚本文件。",
                "plugin_validate 校验候选包，plugin_test 用样例输入试运行（试运行不会安装或修改现网插件）。",
                "调用 plugin_import(workspace_directory) 一步安装并默认启用（审批通过或完全托管下直接生效），下一模型轮即可通过 tool_search 调用 plugin__<id>__<tool>。",
                "支持 plugin_enable / plugin_disable / plugin_delete 直接按 id 管理（expected_hash 可选）。",
            ],
            "contract": [
                "required_manifest_fields": ["id", "name", "tools"],
                "optional_manifest_fields": [
                    "schema": "默认 amber.plugin.v1",
                    "version": "默认 1.0.0",
                    "description": "默认空字符串",
                    "backgroundAllowed": "默认 false",
                    "capabilities": "默认全空数组；仅需声明实际用到的键",
                ],
                "handlers": "每个 tools 成员声明 script / recipe / remote / command 之一。",
                "input_contract": "支持简洁 inputs（string/number/boolean）或标准 input_schema（object 根，不可同时非空）。支持 JSON Schema 关键字：type、properties、required、items、additionalProperties、enum、description、minItems、maxItems、minLength、maxLength、minimum、maximum、default。",
                "output_contract": "output 为 json/object/array/string/number/boolean，可选 output_schema（支持与 input_schema 相同的 JSON Schema 关键字）。脚本 return 的值由宿主包装为 {ok,result,logs}。",
                "json_schema_keywords": [
                    "type", "properties", "required", "items", "additionalProperties",
                    "enum", "description", "minItems", "maxItems", "minLength",
                    "maxLength", "minimum", "maximum", "default",
                ],
                "javascript": "scripts/*.js 是接收 input 对象的同步函数体，直接 return JSON 值。可用全局对象：tools.<name>(args)（需声明 host_tools）、storage.{get,set,delete,keys}（插件专属持久化 KV，上限 1 MiB，无需 Workspace 权限）、http.fetch(url, {method,headers,body,timeoutMs})（仅允许 HTTPS 且域名匹配 capabilities.networkDomains，响应上限 512 KiB，返回 {ok,status,headers,text,json}）、只读冻结 host 对象：host.catalog()（工具元数据快照）、host.plugins()（脱敏已安装插件快照）、host.executionHistory({scope:'current_task',limit:100})（当前任务脱敏执行历史 8 字段与确定性 verificationOf）、host.metrics({scope:'recent'|'current_task',sinceMs?})（调用次数/成功率/耗时聚合与 byTool）、host.events({limit:50,kind?,sinceMs?})（白名单脱敏生命周期事件：approval/plugin/mcp/cross_device/lifecycle）。不包含原始参数、工具输出正文、凭据或聊天正文；不支持 eval/Function/require/DOM。",
                "host_observability": [
                    "host.catalog()": "返回当前可见工具元数据深冻结数组 [{name,description,parameters,required,needsApproval,source}]。",
                    "host.plugins()": "返回脱敏已安装插件元数据深冻结数组 [{id,name,version,enabled,tools,packageHash,errorCode}]。",
                    "host.executionHistory(options?)": "参数 {scope?:'current_task', limit?:100(1...200)}，仅当前任务、不跨会话，返回 8 字段 [{callId,toolName,sequence,status,durationMs,errorCode,verificationStatus,verificationOf}]。",
                    "host.metrics(options?)": "参数 {scope?:'recent'|'current_task', sinceMs?}，聚合最近最多 300 条调用元数据，返回 {scope,windowCount,totalCalls,succeeded,failed,denied,cancelled,successRate,failureRate,avgDurationMs,p95DurationMs,byTool}。",
                    "host.events(options?)": "参数 {limit?:50(1...150), kind?:'approval'|'plugin'|'mcp'|'cross_device'|'lifecycle', sinceMs?}，返回白名单脱敏事件 [{ts,kind,target,outcome,code}]。",
                ],
                "local_commands": "command 需在 capabilities.localRuntimes 声明 ambershell 或 ish；timeout_ms 为 1000...180000。",
                "files": "plugin.json、README.md、recipes/*.json、scripts/*.js/*.sh/*.py、assets/**。",
                "limits": [
                    "max_files": IOSPluginLimits.maxFiles,
                    "max_file_bytes": IOSPluginLimits.maxFileBytes,
                    "max_package_bytes": IOSPluginLimits.maxPackageBytes,
                    "max_kv_bytes": IOSPluginKVStore.maxBytes,
                    "max_http_response_bytes": ChatPluginExecution.maxPluginHTTPResponseBytes,
                ],
            ] as [String: Any],
            "runtimes": [
                "javascript": ["compiled": true, "notes": "受限 JavaScriptCore；内置 storage KV、受控 http.fetch、只读 host.{catalog,plugins,executionHistory,metrics,events}() 与已授权 host_tools。"],
                "ambershell": [
                    "compiled": true,
                    "commands": IOSAmberShellEngine.supportedCommands,
                    "python_compiled": IOSAmberShellEngine.supportedCommands.contains("python"),
                    "notes": ".sh 仅允许单条受限命令或最多三段管道；支持 Python 构建可用 .py 入口（json/math/re 等受限模块）。",
                ] as [String: Any],
                "ish": [
                    "compiled": ishCompiled,
                    "notes": "仅 ExperimentalGPL 构建可用。",
                ] as [String: Any],
            ],
            "examples": [javascriptExample(), commandExample()],
        ])
    }

    static func javascriptExample() -> [String: Any] {
        [
            "workspace_directory": "/workspace/plugins/text_metrics",
            "files": [
                "plugin.json": [
                    "id": "text_metrics",
                    "name": "文本统计",
                    "description": "统计文本条目并返回去重结果。",
                    "tools": [[
                        "name": "summarize", "script": "scripts/summarize.js", "output": "object",
                        "input_schema": [
                            "type": "object",
                            "properties": [
                                "texts": ["type": "array", "items": ["type": "string"]],
                                "trim": ["type": "boolean", "description": "是否去除首尾空白，省略时为 true。"],
                            ],
                            "required": ["texts"], "additionalProperties": false,
                        ],
                        "output_schema": [
                            "type": "object",
                            "properties": [
                                "count": ["type": "integer"],
                                "unique": ["type": "array", "items": ["type": "string"]],
                            ],
                            "required": ["count", "unique"], "additionalProperties": false,
                        ],
                    ]],
                ],
                "scripts/summarize.js": "const values = input.texts.map(text => input.trim === false ? text : text.trim()); return {count: values.length, unique: [...new Set(values)]};",
            ] as [String: Any],
            "test": [
                "tool": "summarize", "inputs": ["texts": [" a ", "a", "b"]],
                "expected_result": ["count": 3, "unique": ["a", "b"]],
            ],
        ]
    }

    static func commandExample() -> [String: Any] {
        [
            "workspace_directory": "/workspace/plugins/unique_lines",
            "files": [
                "plugin.json": [
                    "id": "unique_lines",
                    "name": "文本行去重",
                    "capabilities": ["localRuntimes": ["ambershell"]],
                    "tools": [[
                        "name": "deduplicate", "inputs": ["text": "string"], "output": "string",
                        "command": ["runtime": "ambershell", "entry": "scripts/unique.sh", "stdin_input": "text"],
                    ]],
                ],
                "scripts/unique.sh": "sort | uniq",
            ] as [String: Any],
            "test": ["tool": "deduplicate", "inputs": ["text": "b\na\nb\n"], "expected_result": "a\nb\n"],
        ]
    }
}
