package app.amber.core.ai.generative

import app.amber.ai.core.MessageRole
import app.amber.ai.provider.Model
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.core.settings.GenerativeUiSetting
import kotlin.test.Test
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class GenerativeUiPlannerTest {
    @Test
    fun proseKeywordsDoNotForceWidgetRequirementWhileExplicitRouteTagsStillDo() {
        val setting = GenerativeUiSetting(enabled = true)
        val learning = listOf(userMessage("用智能 UI 帮我学习三省六部制，直接翻卡和做选择题"))
        assertFalse(GenerativeUiPlanner.widgetRequirement(setting, learning).required)
        // Prose keywords no longer hard-force legacy SVG / slides repair.
        assertFalse(GenerativeUiPlanner.widgetRequirement(setting, listOf(userMessage("画一个三省六部制流程图"))).required)
        assertFalse(GenerativeUiPlanner.widgetRequirement(setting, listOf(userMessage("做一份 5 页 PPT"))).required)
        // Explicit Layer-0 slash-command route tags still work deterministically.
        val explicitDiagram = listOf(userMessage("[ROUTE:diagram]\n画一个三省六部制流程图"))
        assertTrue(GenerativeUiPlanner.widgetRequirement(setting, explicitDiagram).required)
        assertTrue(GenerativeUiPlanner.buildPrompt(setting, explicitDiagram).contains("show-widget SVG"))
    }

    @Test
    fun shortPromptsAreNotBlanketVetoedWhileGreetingsAndPlainTextOptOutStillAre() {
        val setting = GenerativeUiSetting(enabled = true, enableSemanticGeneration = true)
        // Q5: removed <=8-char blanket veto so concise requests remain eligible.
        assertTrue(GenerativeUiPlanner.shouldOfferAutonomousNativeUi(setting, listOf(userMessage("排班表"))))
        assertTrue(GenerativeUiPlanner.shouldOfferAutonomousNativeUi(setting, listOf(userMessage("对比方案"))))
        assertTrue(GenerativeUiPlanner.shouldOfferAutonomousNativeUi(setting, listOf(userMessage("北京天气"))))
        // Casual greetings & explicit plain-text opt-out remain suppressed.
        assertFalse(GenerativeUiPlanner.shouldOfferAutonomousNativeUi(setting, listOf(userMessage("你好"))))
        assertFalse(GenerativeUiPlanner.shouldOfferAutonomousNativeUi(setting, listOf(userMessage("只用文字解释"))))
    }

    @Test
    fun explicitRouteTagsStillWorkForImageAndSlides() {
        val setting = GenerativeUiSetting(enabled = true)
        val imageMessages = listOf(userMessage("[ROUTE:image]\n画一只猫"))
        val imagePrompt = GenerativeUiPlanner.buildPrompt(
            setting = setting,
            messages = imageMessages,
            hasImageGenTool = true,
        )
        assertTrue(imagePrompt.contains("Call the `generate_image` tool"))

        val slideMessages = listOf(userMessage("[ROUTE:slides]\n做一份 5 页 PPT"))
        val requirement = GenerativeUiPlanner.widgetRequirement(setting, slideMessages)
        assertTrue(requirement.required)
        assertTrue(requirement.expectSlides)
        assertTrue(requirement.expectFullHtmlDeck)
        assertTrue(GenerativeUiPlanner.buildPrompt(setting, slideMessages).contains("renderer \"full_html\""))
    }

    @Test
    fun routeMetadataCanBeHiddenFromTimeline() {
        val text = GenerativeUiPlanner.stripVisualRouteTagsForDisplay("[ROUTE:svg]\n画一只猫")

        assertFalse(text.contains("[ROUTE:"))
        assertTrue(text.contains("画一只猫"))
    }

    @Test
    fun promptCatalogIsDisabledWithSettingAndAddsModelGuidance() {
        assertTrue(GenerativeUiPromptCatalog.build(GenerativeUiSetting(enabled = false), null).isEmpty())

        val prompt = GenerativeUiPromptCatalog.build(
            GenerativeUiSetting(enabled = true),
            Model(modelId = "claude-sonnet", displayName = "Claude Sonnet"),
        )

        assertTrue(prompt.contains("show-widget"))
        assertTrue(prompt.contains("polished, self-contained SVG widget"))
        assertTrue(prompt.contains(GenerativeUiProtocol.LOCAL_MOTION_URL))
        assertTrue(prompt.contains(GenerativeUiProtocol.LOCAL_THREE_URL))
    }

    @Test
    fun motionRequestsAdvertiseSmilAndCssAnimation() {
        val setting = GenerativeUiSetting(enabled = true)

        val catalog = GenerativeUiPromptCatalog.build(setting, null)
        assertTrue(catalog.contains("animateTransform"))
        assertTrue(catalog.contains("@keyframes"))
        assertTrue(catalog.contains("full_html is not limited to decks"))
        assertTrue(catalog.contains("single-page spec.html for fullscreen"))
        assertTrue(catalog.contains("prefer render_live_widget for lightweight simulations, 3D"))

        val diagramPrompt = GenerativeUiPlanner.buildPrompt(
            setting = setting,
            messages = listOf(userMessage("[ROUTE:diagram]\n画一个流程图")),
        )
        assertTrue(diagramPrompt.contains("SMIL or CSS animation"))
    }

    private fun userMessage(text: String) = UIMessage(
        role = MessageRole.USER,
        parts = listOf(UIMessagePart.Text(text)),
    )
}
