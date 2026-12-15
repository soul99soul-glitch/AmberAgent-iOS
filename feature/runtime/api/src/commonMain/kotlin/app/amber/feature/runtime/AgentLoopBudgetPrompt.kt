package app.amber.feature.runtime

object AgentLoopBudgetPrompt {
    fun build(stepIndex: Int, maxSteps: Int): String {
        val stage = stage(stepIndex, maxSteps) ?: return ""
        val remaining = remainingSteps(stepIndex, maxSteps)
        return when (stage) {
            AgentLoopBudgetStage.FINAL ->
                if (remaining <= 0) {
                    "Loop step limit reached. Provide the final answer from gathered evidence and explicitly note any unfinished items."
                } else {
                    "Final loop step ($remaining step remaining). Provide the final answer from gathered evidence and explicitly note any unfinished items."
                }

            AgentLoopBudgetStage.WARN,
            AgentLoopBudgetStage.TIGHT -> ""
        }
    }

    fun shouldHideTools(stepIndex: Int, maxSteps: Int, hasResumableTools: Boolean): Boolean =
        !hasResumableTools && stage(stepIndex, maxSteps) == AgentLoopBudgetStage.FINAL

    fun stage(stepIndex: Int, maxSteps: Int): AgentLoopBudgetStage? {
        val remaining = remainingSteps(stepIndex, maxSteps)
        return if (remaining <= 1) AgentLoopBudgetStage.FINAL else null
    }

    private fun remainingSteps(stepIndex: Int, maxSteps: Int): Int =
        (maxSteps - stepIndex).coerceAtLeast(0)
}

enum class AgentLoopBudgetStage {
    WARN,
    TIGHT,
    FINAL,
}
