import Foundation

/// Track H-2: Cross-device read-only health tools backed by Amber Cloud's
/// `GET /v2/health/summary` and `GET /v2/health/detail` endpoints (`health-sync-contract-v1.md`).
enum DesktopCloudHealthTools {
    static let summaryToolName = "health_summary_read"
    static let detailToolName = "health_detail_read"
    static let allToolNames: Set<String> = [summaryToolName, detailToolName]

    static let canonicalDomains: [String] = [
        "sleep_stages",
        "heart_rate_series",
        "hrv_series",
        "workouts_detail",
        "vitals",
        "body_composition",
        "nutrition",
        "activity_hourly",
    ]
    static let canonicalDomainSet: Set<String> = Set(canonicalDomains)

    static let summaryDeclaration = DesktopToolDeclaration(
        name: summaryToolName,
        description: "只读读取已同步到 Amber 云端的 iPhone 全项每日健康概览（最近 90 天缓存：活动、心率/HRV/体征、睡眠分期、身体/营养/正念、训练概览）；免审批。若云端未配对、未开启健康同步或暂无数据，会如实返回原因，严禁自行编造健康指标。",
        parametersJSON: #"{"type":"object","properties":{"days":{"type":"integer","minimum":1,"maximum":365,"description":"最近天数，默认 7（云端缓存 90 天）；传入 start_date 或 end_date 时忽略"},"start_date":{"type":"string","description":"可选开始日期 YYYY-MM-DD"},"end_date":{"type":"string","description":"可选结束日期 YYYY-MM-DD"},"include_workouts":{"type":"boolean","description":"是否包含训练概览，默认 true"},"device_id":{"type":"string","description":"可选：指定来源设备 ID"}},"additionalProperties":false}"#,
        needsApproval: false
    )

    static let detailDeclaration = DesktopToolDeclaration(
        name: detailToolName,
        description: "只读读取已同步到 Amber 云端的按域健康明细（最近 30 天缓存：sleep_stages 睡眠分期、heart_rate_series 心率序列、hrv_series HRV 序列、workouts_detail 训练明细、vitals 体征、body_composition 体成分、nutrition 营养正念、activity_hourly 每小时活动）；免审批。无数据或未开启同步时如实返回原因，严禁编造。",
        parametersJSON: #"{"type":"object","properties":{"domain":{"type":"string","enum":["sleep_stages","heart_rate_series","hrv_series","workouts_detail","vitals","body_composition","nutrition","activity_hourly"],"description":"必填：要读取的健康明细域"},"date":{"type":"string","description":"可选单日 YYYY-MM-DD；未传起止日期时默认今天"},"start_date":{"type":"string","description":"可选开始日期 YYYY-MM-DD（单次最多 31 天）"},"end_date":{"type":"string","description":"可选结束日期 YYYY-MM-DD（单次最多 31 天）"},"workout_id":{"type":"string","description":"可选训练 UUID（仅用于 workouts_detail 过滤）"},"bucket_minutes":{"type":"integer","minimum":5,"maximum":60,"description":"可选心率分桶分钟数 5..60，默认 15"},"limit":{"type":"integer","minimum":1,"maximum":200,"description":"可选明细条数上限 1..200，默认 50"},"device_id":{"type":"string","description":"可选：指定来源设备 ID"}},"required":["domain"],"additionalProperties":false}"#,
        needsApproval: false
    )

    static let declarations: [DesktopToolDeclaration] = [summaryDeclaration, detailDeclaration]

    static func domainDisplayName(_ domain: String?) -> String? {
        guard let raw = domain?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        switch raw {
        case "sleep_stages": return "睡眠分期"
        case "heart_rate_series": return "心率曲线"
        case "hrv_series": return "HRV 序列"
        case "workouts_detail": return "训练明细"
        case "vitals": return "体征记录"
        case "body_composition": return "体成分"
        case "nutrition": return "营养与饮水"
        case "activity_hourly": return "每小时活动"
        default: return nil
        }
    }

    static func isValidISODate(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 10 else { return false }
        let parts = trimmed.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1970...2100).contains(year), (1...12).contains(month), (1...31).contains(day) else {
            return false
        }
        return true
    }

    static func summaryEndpointPath(
        days: Int?,
        startDate: String?,
        endDate: String?,
        includeWorkouts: Bool?,
        deviceId: String?
    ) -> String {
        var components = URLComponents()
        components.path = "/v2/health/summary"
        var items: [URLQueryItem] = []
        if let days, startDate == nil, endDate == nil {
            items.append(URLQueryItem(name: "days", value: String(days)))
        }
        if let startDate, !startDate.isEmpty {
            items.append(URLQueryItem(name: "startDate", value: startDate))
        }
        if let endDate, !endDate.isEmpty {
            items.append(URLQueryItem(name: "endDate", value: endDate))
        }
        if let includeWorkouts {
            items.append(URLQueryItem(name: "includeWorkouts", value: includeWorkouts ? "true" : "false"))
        }
        if let deviceId, !deviceId.isEmpty {
            items.append(URLQueryItem(name: "deviceId", value: deviceId))
        }
        if !items.isEmpty {
            components.queryItems = items
        }
        return components.string ?? "/v2/health/summary"
    }

    static func detailEndpointPath(
        domain: String,
        date: String?,
        startDate: String?,
        endDate: String?,
        workoutId: String?,
        deviceId: String?
    ) -> String {
        var components = URLComponents()
        components.path = "/v2/health/detail"
        var items: [URLQueryItem] = [URLQueryItem(name: "domain", value: domain)]
        if let date, !date.isEmpty {
            items.append(URLQueryItem(name: "date", value: date))
        }
        if let startDate, !startDate.isEmpty {
            items.append(URLQueryItem(name: "startDate", value: startDate))
        }
        if let endDate, !endDate.isEmpty {
            items.append(URLQueryItem(name: "endDate", value: endDate))
        }
        if let workoutId, !workoutId.isEmpty {
            items.append(URLQueryItem(name: "workoutId", value: workoutId))
        }
        if let deviceId, !deviceId.isEmpty {
            items.append(URLQueryItem(name: "deviceId", value: deviceId))
        }
        components.queryItems = items
        return components.string ?? "/v2/health/detail?domain=\(domain)"
    }

    /// Enriches raw cloud `/v2/health/summary` or `/v2/health/detail` JSON with honest coverage notes
    /// when cloud health sync is disabled/empty or dates fall outside the cache window.
    static func normalizeCloudResponse(
        toolName: String,
        domain: String? = nil,
        limit: Int? = nil,
        rawData: Data
    ) -> String {
        guard var object = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] else {
            return encodeJSON([
                "ok": false,
                "tool": toolName,
                "error": "invalid_response",
                "message": "云端健康接口返回了无法解析的数据格式，请勿编造健康数据。",
            ])
        }
        object["tool"] = toolName
        object["source"] = "cloud_health_sync"

        let sourceDevices = object["sourceDevices"] as? [[String: Any]] ?? []
        let outsideCacheWindow = object["outsideCacheWindow"] as? Bool ?? false

        if toolName == summaryToolName {
            let cacheDays = object["cacheWindowDays"] as? Int ?? 90
            let days = object["days"] as? [[String: Any]] ?? []
            if sourceDevices.isEmpty && days.isEmpty {
                object["coverage_note"] = "云端目前尚未收到任何已同步的健康数据。请在 iPhone「设置 → 健康摘要」中开启「同步健康数据到 Amber 云端」并授权对应 HealthKit 项目，不要自行推测或编造健康指标。"
            } else if outsideCacheWindow {
                object["coverage_note"] = "云端仅缓存最近 \(cacheDays) 天健康概览；所查日期超出缓存窗口，缺失日期请如实说明，不要编造。"
            } else if days.isEmpty {
                object["coverage_note"] = "所查日期范围内云端暂无已同步的健康概览记录（云端缓存窗口 \(cacheDays) 天），请如实告知用户，不要编造。"
            }
        } else if toolName == detailToolName {
            let cacheDays = object["cacheWindowDays"] as? Int ?? 30
            var items = object["items"] as? [[String: Any]] ?? []
            if let limit, limit > 0 {
                items = items.map { applyLimit(limit, toDetailItem: $0) }
                object["items"] = items
            }
            let domainLabel = domainDisplayName(domain) ?? domain ?? "健康明细"
            if sourceDevices.isEmpty && items.isEmpty {
                object["coverage_note"] = "云端目前尚未收到任何已同步的健康数据。请在 iPhone「设置 → 健康摘要」中开启「同步健康数据到 Amber 云端」并授权对应 HealthKit 项目，不要自行推测或编造健康指标。"
            } else if outsideCacheWindow {
                object["coverage_note"] = "云端仅缓存最近 \(cacheDays) 天「\(domainLabel)」明细；所查日期超出缓存窗口，缺失日期请如实说明，不要编造。"
            } else if items.isEmpty {
                object["coverage_note"] = "所查日期范围内云端暂无已同步的「\(domainLabel)」明细记录（云端明细缓存窗口 \(cacheDays) 天；可能是 iPhone 端尚未记录或未授权该类健康数据），请如实说明，不要编造。"
            }
        }
        return encodeJSON(object)
    }

    private static func applyLimit(_ limit: Int, toDetailItem item: [String: Any]) -> [String: Any] {
        guard var payload = item["payload"] as? [String: Any] else { return item }
        var changed = false
        for arrayKey in ["segments", "buckets", "samples", "workouts", "entries", "hours"] {
            if let arr = payload[arrayKey] as? [Any], arr.count > limit {
                payload[arrayKey] = Array(arr.prefix(limit))
                payload["truncated"] = true
                changed = true
            }
        }
        guard changed else { return item }
        var updated = item
        updated["payload"] = payload
        return updated
    }

    static func encodeJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"error":"encode_failed"}"#
        }
        return text
    }
}

extension DesktopCloudClient {
    func fetchHealthSummary(
        days: Int? = nil,
        startDate: String? = nil,
        endDate: String? = nil,
        includeWorkouts: Bool? = nil,
        deviceId: String? = nil
    ) async throws -> Data {
        let path = DesktopCloudHealthTools.summaryEndpointPath(
            days: days,
            startDate: startDate,
            endDate: endDate,
            includeWorkouts: includeWorkouts,
            deviceId: deviceId
        )
        return try await send("GET", path)
    }

    func fetchHealthDetail(
        domain: String,
        date: String? = nil,
        startDate: String? = nil,
        endDate: String? = nil,
        workoutId: String? = nil,
        deviceId: String? = nil
    ) async throws -> Data {
        let path = DesktopCloudHealthTools.detailEndpointPath(
            domain: domain,
            date: date,
            startDate: startDate,
            endDate: endDate,
            workoutId: workoutId,
            deviceId: deviceId
        )
        return try await send("GET", path)
    }
}

@MainActor
extension DesktopCloudSelfStore {
    func executeHealthTool(name: String, argumentsJSON: String) async -> String {
        guard DesktopCloudHealthTools.allToolNames.contains(name) else {
            return DesktopCloudHealthTools.encodeJSON([
                "ok": false,
                "tool": name,
                "error": "unknown_health_tool",
                "message": "不支持的健康查询工具：\(name)",
            ])
        }
        guard let client = activeCloudClient else {
            return DesktopCloudHealthTools.encodeJSON([
                "ok": false,
                "tool": name,
                "error": "cloud_not_paired",
                "message": "当前 Mac 尚未连接 Amber 云端，无法读取 iPhone 同步的健康数据。请先在设置中配对 Amber 云端，并在 iPhone「设置 → 健康摘要」开启「同步健康数据到 Amber 云端」。",
            ])
        }

        let args = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any] ?? [:]
        func optString(_ keys: String...) -> String? {
            keys.lazy
                .compactMap { (args[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
        }
        func optInt(_ keys: String...) -> Int? {
            for key in keys {
                if let val = args[key] as? Int { return val }
                if let num = args[key] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                    return num.intValue
                }
            }
            return nil
        }
        func optBool(_ keys: String...) -> Bool? {
            for key in keys {
                if let val = args[key] as? Bool { return val }
            }
            return nil
        }

        let startDate = optString("start_date", "startDate")
        let endDate = optString("end_date", "endDate")
        if let startDate, !DesktopCloudHealthTools.isValidISODate(startDate) {
            return DesktopCloudHealthTools.encodeJSON([
                "ok": false, "tool": name, "error": "invalid_start_date",
                "message": "start_date 格式须为 YYYY-MM-DD。",
            ])
        }
        if let endDate, !DesktopCloudHealthTools.isValidISODate(endDate) {
            return DesktopCloudHealthTools.encodeJSON([
                "ok": false, "tool": name, "error": "invalid_end_date",
                "message": "end_date 格式须为 YYYY-MM-DD。",
            ])
        }
        let deviceId = optString("device_id", "deviceId")

        do {
            switch name {
            case DesktopCloudHealthTools.summaryToolName:
                let days = optInt("days")
                if let days, !(1...365).contains(days) {
                    return DesktopCloudHealthTools.encodeJSON([
                        "ok": false, "tool": name, "error": "invalid_days",
                        "message": "days 须在 1 到 365 之间。",
                    ])
                }
                let includeWorkouts = optBool("include_workouts", "includeWorkouts")
                let data = try await client.fetchHealthSummary(
                    days: days,
                    startDate: startDate,
                    endDate: endDate,
                    includeWorkouts: includeWorkouts,
                    deviceId: deviceId
                )
                guard activeCloudClient === client else {
                    return DesktopCloudHealthTools.encodeJSON([
                        "ok": false, "tool": name, "error": "connection_changed",
                        "message": "云端连接已变更，请重新查询。",
                    ])
                }
                return DesktopCloudHealthTools.normalizeCloudResponse(toolName: name, rawData: data)

            case DesktopCloudHealthTools.detailToolName:
                guard let domain = optString("domain")?.lowercased(),
                      DesktopCloudHealthTools.canonicalDomainSet.contains(domain) else {
                    return DesktopCloudHealthTools.encodeJSON([
                        "ok": false,
                        "tool": name,
                        "error": "invalid_health_domain",
                        "message": "domain 必填且须为以下之一：\(DesktopCloudHealthTools.canonicalDomains.joined(separator: ", "))。",
                    ])
                }
                let date = optString("date")
                if let date, !DesktopCloudHealthTools.isValidISODate(date) {
                    return DesktopCloudHealthTools.encodeJSON([
                        "ok": false, "tool": name, "error": "invalid_date",
                        "message": "date 格式须为 YYYY-MM-DD。",
                    ])
                }
                let workoutId = optString("workout_id", "workoutId")
                let rawLimit = optInt("limit")
                let limit = rawLimit.map { min(200, max(1, $0)) }
                let data = try await client.fetchHealthDetail(
                    domain: domain,
                    date: date,
                    startDate: startDate,
                    endDate: endDate,
                    workoutId: workoutId,
                    deviceId: deviceId
                )
                guard activeCloudClient === client else {
                    return DesktopCloudHealthTools.encodeJSON([
                        "ok": false, "tool": name, "error": "connection_changed",
                        "message": "云端连接已变更，请重新查询。",
                    ])
                }
                return DesktopCloudHealthTools.normalizeCloudResponse(
                    toolName: name,
                    domain: domain,
                    limit: limit,
                    rawData: data
                )

            default:
                return DesktopCloudHealthTools.encodeJSON([
                    "ok": false, "tool": name, "error": "unknown_health_tool",
                ])
            }
        } catch DesktopCloudError.notFound {
            return DesktopCloudHealthTools.encodeJSON([
                "ok": false,
                "tool": name,
                "error": "unsupported",
                "message": "当前 Amber 云端版本暂不支持跨端健康数据同步接口，请更新云端后重试。",
            ])
        } catch DesktopCloudError.unauthorized {
            if activeCloudClient === client {
                _ = forgetIfRevoked(DesktopCloudError.unauthorized)
            }
            return DesktopCloudHealthTools.encodeJSON([
                "ok": false,
                "tool": name,
                "error": "unauthorized",
                "message": "当前云端配对授权已失效，请重新配对后再读取健康数据。",
            ])
        } catch DesktopCloudError.unreachable {
            return DesktopCloudHealthTools.encodeJSON([
                "ok": false,
                "tool": name,
                "error": "cloud_unreachable",
                "message": "暂时无法连接 Amber 云端，无法读取已同步的健康数据，请检查网络后重试。",
            ])
        } catch {
            return DesktopCloudHealthTools.encodeJSON([
                "ok": false,
                "tool": name,
                "error": "health_query_failed",
                "message": "读取云端健康数据失败：\(error.localizedDescription)",
            ])
        }
    }
}
