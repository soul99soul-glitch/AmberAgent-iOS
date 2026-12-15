package app.amber.core.ai.generative

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.core.settings.GenerativeUiSetting

/**
 * Visual-output routing.
 *
 * The assistant has three rendering paths for "make me a visual" requests:
 *
 *  - **SVG / HTML show-widget** (this Planner's original output) — best for
 *    flowcharts, architecture diagrams, mind maps, schematics, line-art logos,
 *    icons, math / data plots. Structural content where precision and
 *    editability matter.
 *  - **`generate_image` tool call** — best for photographic, painted,
 *    illustrated, textured imagery. Aesthetic content where vector code
 *    can't fake depth / lighting / texture.
 *  - **renderer show-widget for slides** — multi-slide presentations.
 *
 * Layer 1 (strong keywords) deterministically classifies obvious requests
 * either way. Layer 3 (the AMBIGUOUS prompt) gives the model criteria to
 * route when keywords disagree.
 */
internal enum class VisualRoute {
    /** Strong diagram / chart / schematic signal — emit show-widget SVG. Tools stay available. */
    DIAGRAM_WIDGET,

    /** Strong photographic / artistic signal — call generate_image (if available). Keep tools enabled. */
    IMAGE_GEN,

    /**
     * Strong "this is a multi-slide presentation" signal — emit show-widget
     * renderer/spec. Different prompt from DIAGRAM_WIDGET because the
     * renderer path explicitly DOES want a renderer/spec block, not an
     * inline SVG.
     */
    SLIDES,

    /**
     * Visual intent detected but neither side has a clean signal ("画一只猫",
     * "make me a picture of X"). Give the model the routing criteria and let
     * it decide — including asking the user a clarifying question when truly
     * stuck. Keep tools enabled; no widget guard.
     */
    AMBIGUOUS_VISUAL,

    /** Not a visual request — answer in normal markdown. */
    PROSE,
}

data class GenerativeUiWidgetRequirement(
    val required: Boolean,
    val expectSlides: Boolean = false,
    val expectFullHtmlDeck: Boolean = false,
) {
    companion object {
        val None = GenerativeUiWidgetRequirement(required = false)
    }
}

object GenerativeUiPlanner {
    fun buildPrompt(
        setting: GenerativeUiSetting,
        messages: List<UIMessage>,
        hasImageGenTool: Boolean = false,
        hasNativeUiTool: Boolean = false,
        allowGenUiFence: Boolean = false,
        hasCompetingPrimarySurface: Boolean = false,
        hasLiveWidgetTool: Boolean = false,
        allowLiveFence: Boolean = false,
    ): String {
        if (!setting.enabled) return ""
        val latestUserText = latestUserText(messages)
        if (latestUserText.isBlank()) return ""

        val route = classifyRoute(latestUserText)
        return buildString {
            appendLine()
            appendLine("**Generative UI Planner**")
            when (route) {
                VisualRoute.DIAGRAM_WIDGET -> {
                    appendLine("The user explicitly routed this turn to an SVG/vector visual (`[ROUTE:svg]` / `[ROUTE:diagram]`). Emit a concise show-widget SVG block to answer.")
                    appendLine("Start with one short sentence, then output the show-widget block immediately.")
                    appendLine("Keep the SVG inside its viewBox with 24px padding; do not draw outside the card.")
                    appendLine("If motion helps, add SMIL or CSS animation inside widget_code.")
                }

                VisualRoute.IMAGE_GEN -> {
                    if (hasImageGenTool) {
                        appendLine("The user explicitly routed this turn to image generation (`[ROUTE:image]`). Call the `generate_image` tool with a detailed English prompt.")
                        appendLine("Specify subject, style, composition, lighting, mood. DO NOT emit a show-widget SVG.")
                    } else {
                        appendLine("The user requested image generation but no image-generation model is configured.")
                        appendLine("Briefly tell them to set one in Settings → 模型 → 生图模型 (or per-assistant), then offer a quick SVG sketch if useful.")
                    }
                }

                VisualRoute.SLIDES -> {
                    appendLine("The user explicitly routed this turn to a multi-slide presentation (`[ROUTE:slides]`). Emit one show-widget with renderer \"${GenerativeUiProtocol.FULL_HTML_RENDERER}\" and a complete HTML deck in spec.html, NOT an inline SVG.")
                    appendLine("For full_html, spec.html must use `<div id=\"deck\">` with `<section class=\"slide ...\">` pages and AmberAgent local Motion/Lucide runtime URLs when needed, not CDN scripts.")
                    appendLine("Pick a sensible deck length (4-8 slides) unless the user specified a count. Keep each slide concise.")
                }

                VisualRoute.AMBIGUOUS_VISUAL, VisualRoute.PROSE -> {
                    val allowAutonomousNative = (hasNativeUiTool || allowGenUiFence) &&
                        shouldOfferAutonomousNativeUi(
                            setting = setting,
                            messages = messages,
                            hasCompetingPrimarySurface = hasCompetingPrimarySurface,
                        )
                    val allowAutonomousLive = (hasLiveWidgetTool || allowLiveFence) &&
                        shouldOfferAutonomousLiveWidget(
                            setting = setting,
                            messages = messages,
                            hasCompetingPrimarySurface = hasCompetingPrimarySurface,
                        )
                    if (allowAutonomousNative || allowAutonomousLive) {
                        appendLine(
                            GenUiCatalog.buildPromptGuidance(
                                hasNativeTool = hasNativeUiTool && allowAutonomousNative,
                                allowFenceFallback = allowGenUiFence && allowAutonomousNative,
                                hasLiveTool = hasLiveWidgetTool && allowAutonomousLive,
                                allowLiveFence = allowLiveFence && allowAutonomousLive,
                            ),
                        )
                    } else if (PLAIN_TEXT_ONLY_REGEX.containsMatchIn(latestUserText.lowercase())) {
                        appendLine("The user asked for plain text. Answer in normal Markdown without creating a widget or card.")
                    } else {
                        appendLine("Decide autonomously whether normal Markdown, `generate_image`, an interactive Native UI/Live Widget, or a `show-widget` visual best serves the user.")
                    }
                }
            }
            appendLine("Never put show-widget JSON, SVG, HTML, renderer/spec, or widget code in hidden reasoning/thinking content.")
            appendLine("Avoid decorative widgets, oversized hero layouts, repeated prose inside the graphic, and visuals that duplicate the surrounding answer.")
        }
    }

    /**
     * Semantic Planner 2.0 (Q5 de-guarded):
     * No blanket `<= 8` char veto and no 250-line keyword forcing.
     * Returns false only when the switch is off, the user explicitly asks for plain text,
     * the message is a trivial greeting / simple lookup, or a competing primary surface owns the turn.
     */
    fun shouldOfferAutonomousNativeUi(
        setting: GenerativeUiSetting,
        messages: List<UIMessage>,
        hasCompetingPrimarySurface: Boolean = false,
    ): Boolean {
        if (!setting.enabled || !setting.enableSemanticGeneration || hasCompetingPrimarySurface) return false
        val text = latestUserText(messages)
        if (text.isBlank()) return false
        val route = classifyRoute(text)
        if (route != VisualRoute.PROSE) return false
        val lower = text.lowercase().trim()
        if (PLAIN_TEXT_ONLY_REGEX.containsMatchIn(lower)) return false
        if (isCasualOrSimpleFact(lower)) return false
        return true
    }

    /**
     * Independent degradation switch & mutually exclusive gate for `render_live_widget` (§4.1, §5).
     * Never offered when `enableLiveWidgets` is false or when the turn is plain-text / casual / competing.
     */
    fun shouldOfferAutonomousLiveWidget(
        setting: GenerativeUiSetting,
        messages: List<UIMessage>,
        hasCompetingPrimarySurface: Boolean = false,
    ): Boolean {
        if (!setting.enableLiveWidgets) return false
        return shouldOfferAutonomousNativeUi(
            setting = setting,
            messages = messages,
            hasCompetingPrimarySurface = hasCompetingPrimarySurface,
        )
    }

    internal fun isCasualOrSimpleFact(lowerTrimmed: String): Boolean {
        val cleaned = lowerTrimmed.trimEnd('。', '.', '!', '！', '?', '？', '~', '～', ' ', '\n')
        if (cleaned.isEmpty()) return true
        if (cleaned in CASUAL_GREETINGS) return true
        val hasDecisionCue = DECISION_OR_INTERACTIVE_CUES.any { it in cleaned }
        if (hasDecisionCue) return false
        if (SIMPLE_FACT_REGEX.containsMatchIn(cleaned) && cleaned.length <= 36) return true
        return false
    }

    /**
     * Only explicit slash-command route tags (`[ROUTE:svg]` / `[ROUTE:diagram]` / `[ROUTE:slides]`)
     * impose a host-side required visual artifact; prose keywords never hard-force widgets.
     */
    fun widgetRequirement(setting: GenerativeUiSetting, messages: List<UIMessage>): GenerativeUiWidgetRequirement {
        if (!setting.enabled) return GenerativeUiWidgetRequirement.None
        val text = latestUserText(messages)
        if (text.isBlank()) return GenerativeUiWidgetRequirement.None
        return when (classifyRoute(text)) {
            VisualRoute.SLIDES -> GenerativeUiWidgetRequirement(
                required = true,
                expectSlides = true,
                expectFullHtmlDeck = true,
            )

            VisualRoute.DIAGRAM_WIDGET -> GenerativeUiWidgetRequirement(required = true)

            else -> GenerativeUiWidgetRequirement.None
        }
    }

    private fun latestUserText(messages: List<UIMessage>): String = messages
        .lastOrNull { it.role == MessageRole.USER }
        ?.parts
        ?.filterIsInstance<UIMessagePart.Text>()
        ?.joinToString("\n") { it.text }
        ?.trim()
        .orEmpty()

    /**
     * Deterministic explicit route tag check only (no keyword heuristics forcing visual medium).
     */
    internal fun classifyRoute(text: String): VisualRoute {
        val lower = text.lowercase()
        return when {
            "[route:image]" in lower -> VisualRoute.IMAGE_GEN
            "[route:svg]" in lower -> VisualRoute.DIAGRAM_WIDGET
            "[route:diagram]" in lower -> VisualRoute.DIAGRAM_WIDGET
            "[route:slides]" in lower -> VisualRoute.SLIDES
            else -> VisualRoute.PROSE
        }
    }

    /**
     * Remove the `[ROUTE:image]` / `[ROUTE:svg]` / `[ROUTE:diagram]` / `[ROUTE:slides]` tags
     * (and any single trailing newline) from text before rendering it in the
     * UI. The Planner / classifyRoute still sees the raw text, but user
     * message bubbles shouldn't expose this routing metadata to the reader.
     */
    fun stripVisualRouteTagsForDisplay(text: String): String =
        ROUTE_TAG_REGEX.replace(text, "")

    private val ROUTE_TAG_REGEX = Regex(
        """\[ROUTE:(?:image|svg|diagram|slides)\]\n?""",
        RegexOption.IGNORE_CASE,
    )

    private val PLAIN_TEXT_ONLY_REGEX = Regex(
        """(?:只用文字|纯文本|只要文字|不用卡片|不要卡片|别用卡片|不要界面|不用界面|别给界面|不要交互|纯文字)|\b(?:plain\s+text|text\s+only|no\s+ui|no\s+cards?|no\s+widgets?)\b""",
        RegexOption.IGNORE_CASE,
    )

    private val CASUAL_GREETINGS = setOf(
        "你好", "您好", "嗨", "哈喽", "早", "早安", "早上好", "中午好", "下午好", "晚上好", "晚安",
        "谢谢", "感谢", "多谢", "好的", "好", "嗯", "嗯嗯", "行", "收到", "明白", "知道了", "没问题",
        "hello", "hi", "hey", "thanks", "thank you", "ok", "okay", "got it", "good morning", "good night",
    )

    private val DECISION_OR_INTERACTIVE_CUES = listOf(
        "预算", "方案", "对比", "比较", "取舍", "规划", "行程", "安排", "选", "挑", "推荐", "配置",
        "表单", "填", "计算", "算一下", "清单", "日程", "待办", "天气", "权衡", "计划",
        "budget", "plan", "compare", "choose", "option", "itinerary", "schedule", "checklist", "estimate", "configure",
    )

    private val SIMPLE_FACT_REGEX = Regex(
        """^(?:什么是|谁是|哪年|几号|几点|多少|首都|定义|解释一下|翻译|what\s+is|who\s+is|when\s+was|where\s+is|define\s+|translate\s+)""",
        RegexOption.IGNORE_CASE,
    )
}
