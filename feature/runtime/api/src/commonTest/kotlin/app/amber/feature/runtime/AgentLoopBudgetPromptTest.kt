package app.amber.feature.runtime

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNull
import kotlin.test.assertTrue

class AgentLoopBudgetPromptTest {

    @Test
    fun noWarnOrTightNaggingBeforeFinalStepAndNeverHidesToolsOnSecondToLastStep() {
        val maxSteps = 20

        // Previously 12 steps remaining triggered WARN, 6 triggered TIGHT, and 2 triggered FINAL + shouldHideTools.
        assertNull(AgentLoopBudgetPrompt.stage(stepIndex = 8, maxSteps = maxSteps))
        assertEquals("", AgentLoopBudgetPrompt.build(stepIndex = 8, maxSteps = maxSteps))
        assertFalse(AgentLoopBudgetPrompt.shouldHideTools(stepIndex = 8, maxSteps = maxSteps, hasResumableTools = false))

        assertNull(AgentLoopBudgetPrompt.stage(stepIndex = 14, maxSteps = maxSteps))
        assertEquals("", AgentLoopBudgetPrompt.build(stepIndex = 14, maxSteps = maxSteps))
        assertFalse(AgentLoopBudgetPrompt.shouldHideTools(stepIndex = 14, maxSteps = maxSteps, hasResumableTools = false))

        // Second-to-last step (remaining = 2): must NOT hide tools or emit FINAL prompt.
        assertNull(AgentLoopBudgetPrompt.stage(stepIndex = 18, maxSteps = maxSteps))
        assertEquals("", AgentLoopBudgetPrompt.build(stepIndex = 18, maxSteps = maxSteps))
        assertFalse(AgentLoopBudgetPrompt.shouldHideTools(stepIndex = 18, maxSteps = maxSteps, hasResumableTools = false))

        // Final step (remaining = 1): neutral closing prompt, hide tools when no resumable tools.
        assertEquals(AgentLoopBudgetStage.FINAL, AgentLoopBudgetPrompt.stage(stepIndex = 19, maxSteps = maxSteps))
        val finalPrompt = AgentLoopBudgetPrompt.build(stepIndex = 19, maxSteps = maxSteps)
        assertTrue(finalPrompt.isNotBlank())
        assertTrue(AgentLoopBudgetPrompt.shouldHideTools(stepIndex = 19, maxSteps = maxSteps, hasResumableTools = false))
        assertFalse(AgentLoopBudgetPrompt.shouldHideTools(stepIndex = 19, maxSteps = maxSteps, hasResumableTools = true))
    }

    @Test
    fun smallLoopAlsoOnlyClosesOnFinalStep() {
        val maxSteps = 4

        assertNull(AgentLoopBudgetPrompt.stage(stepIndex = 1, maxSteps = maxSteps))
        assertEquals("", AgentLoopBudgetPrompt.build(stepIndex = 1, maxSteps = maxSteps))
        assertNull(AgentLoopBudgetPrompt.stage(stepIndex = 2, maxSteps = maxSteps))
        assertEquals("", AgentLoopBudgetPrompt.build(stepIndex = 2, maxSteps = maxSteps))
        assertFalse(AgentLoopBudgetPrompt.shouldHideTools(stepIndex = 2, maxSteps = maxSteps, hasResumableTools = false))

        assertEquals(AgentLoopBudgetStage.FINAL, AgentLoopBudgetPrompt.stage(stepIndex = 3, maxSteps = maxSteps))
        assertTrue(AgentLoopBudgetPrompt.build(stepIndex = 3, maxSteps = maxSteps).isNotBlank())
        assertTrue(AgentLoopBudgetPrompt.shouldHideTools(stepIndex = 3, maxSteps = maxSteps, hasResumableTools = false))
    }
}
