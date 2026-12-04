package app.amber.feature.office

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

const val DEFAULT_FEISHU_OFFICE_PACKAGE = "com.ss.android.lark.saxmsa667"

@Serializable
data class FeishuOfficeEnhancementSetting(
    val enabled: Boolean = false,
    val targetPackage: String = DEFAULT_FEISHU_OFFICE_PACKAGE,
    val defaultTemplate: FeishuOfficeAnalysisTemplate = FeishuOfficeAnalysisTemplate.WHITEPAPER_SCORE,
    val includeNotificationsByDefault: Boolean = true,
    val includeUsageByDefault: Boolean = true,
    val includeCurrentScreenByDefault: Boolean = false,
    val includeMcpHintsByDefault: Boolean = true,
    val defaultOutputDir: String = "officepro",
    val maxWorkspaceDocs: Int = 6,
    val maxReportChars: Int = 20_000,
    val workDashboard: FeishuWorkDashboardSetting = FeishuWorkDashboardSetting(),
)

@Serializable
data class FeishuWorkDashboardSetting(
    val enabled: Boolean = true,
    val defaultProjectKeywords: List<String> = listOf("Q 代", "MiClaw", "Lhasa", "AI 办公"),
    val projects: List<FeishuWorkProject> = defaultFeishuWorkProjects(),
    val defaultOutputDir: String = "officepro",
    val includeNotifications: Boolean = true,
    val includeCurrentScreen: Boolean = false,
    val includeMcpSources: Boolean = true,
    val includeModelCouncil: Boolean = false,
    val maxSourceDocs: Int = 6,
    val maxReportChars: Int = 20_000,
)

@Serializable
data class FeishuWorkProject(
    val id: String,
    val name: String,
    val keywords: List<String>,
    val currentGoal: String = "",
    val coreSellingPoints: List<String> = emptyList(),
    val risks: List<String> = emptyList(),
    val openQuestions: List<String> = emptyList(),
    val keyDecisions: List<String> = emptyList(),
    val recentChanges: List<String> = emptyList(),
    val sourceRefs: List<String> = emptyList(),
    val updatedAtMs: Long = 0L,
)

fun defaultFeishuWorkProjects(): List<FeishuWorkProject> = listOf(
    FeishuWorkProject(
        id = "q-generation",
        name = "Q 代",
        keywords = listOf("Q 代", "Xiaomi 18", "Q2", "Q3", "Q5", "Q235"),
        currentGoal = "沉淀 Xiaomi 18 / Q 代产品简介、白皮书和卖点共识。",
    ),
    FeishuWorkProject(
        id = "miclaw",
        name = "MiClaw",
        keywords = listOf("MiClaw", "miclaw", "AI Agent", "AgenticOS"),
        currentGoal = "统一 MiClaw / AgenticOS 的 AI First 产品叙事和明星场景。",
    ),
    FeishuWorkProject(
        id = "lhasa",
        name = "Lhasa",
        keywords = listOf("Lhasa", "AI 手机", "Magic V6", "Find N6"),
        currentGoal = "回答 Lhasa 为什么是 AI 手机，并沉淀对标与卖点表达。",
    ),
    FeishuWorkProject(
        id = "ai-office",
        name = "AI 办公",
        keywords = listOf("AI 办公", "办公", "飞书", "小米办公 Pro", "AmberAgent"),
        currentGoal = "把 AI 工具链转化为可日用的产品市场工作流。",
    ),
)

@Serializable
enum class FeishuOfficeAnalysisTemplate(
    val wireName: String,
    val zhLabel: String,
    val prompt: String,
) {
    @SerialName("whitepaper_score")
    WHITEPAPER_SCORE(
        wireName = "whitepaper_score",
        zhLabel = "白皮书质量评分",
        prompt = "按叙事完整度、卖点清晰度、证据强度、竞品差异和 AI First 一致性评分，给出风险、修改建议和下一步。",
    ),

    @SerialName("competitor_digest")
    COMPETITOR_DIGEST(
        wireName = "competitor_digest",
        zhLabel = "竞品简报消化",
        prompt = "提炼友商主打表达、对 Q 代 / MiClaw / Lhasa 的威胁、可反击表达，以及需要补证据的问题。",
    ),

    @SerialName("todo_radar")
    TODO_RADAR(
        wireName = "todo_radar",
        zhLabel = "文档待办雷达",
        prompt = "抽取待确认、风险、负责人、截止时间、下一步动作，并按紧急程度排序。",
    );

    companion object {
        fun fromWireName(raw: String?): FeishuOfficeAnalysisTemplate =
            entries.firstOrNull { it.wireName == raw } ?: WHITEPAPER_SCORE
    }
}
