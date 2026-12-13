package app.amber.core.storage.conversation.sqlite

import app.amber.ai.ui.UIMessagePart
import app.amber.core.model.MessageNode

internal object ConversationSearchText {
    const val MAX_INDEXED_CHARS = 32 * 1024

    /**
     * Extracts searchable plain text from EVERY variant of [node]:
     * - Text parts
     * - Tool input and text-like outputs (recursively)
     * - Document fileName
     * Capped at [maxChars] (32k by contract §2.2).
     */
    fun extract(node: MessageNode, maxChars: Int = MAX_INDEXED_CHARS): String {
        if (maxChars <= 0) return ""
        val builder = StringBuilder()

        fun appendChunk(raw: String) {
            if (builder.length >= maxChars) return
            val trimmed = raw.trim()
            if (trimmed.isEmpty()) return
            if (builder.isNotEmpty()) {
                if (builder.length + 1 >= maxChars) return
                builder.append('\n')
            }
            val remaining = maxChars - builder.length
            if (trimmed.length <= remaining) {
                builder.append(trimmed)
            } else {
                builder.append(trimmed, 0, remaining)
            }
        }

        fun collectPart(part: UIMessagePart) {
            if (builder.length >= maxChars) return
            when (part) {
                is UIMessagePart.Text -> appendChunk(part.text)
                is UIMessagePart.Document -> appendChunk(part.fileName)
                is UIMessagePart.Tool -> {
                    // Blueprint §2.4: skip input indexing ONLY for render display tools
                    // (`render_native_ui`, `render_live_widget`); keep business tool inputs and all outputs indexed.
                    if (part.toolName != "render_native_ui" && part.toolName != "render_live_widget") {
                        appendChunk(part.input)
                    }
                    for (child in part.output) {
                        if (builder.length >= maxChars) break
                        collectPart(child)
                    }
                }
                else -> Unit
            }
        }

        for (message in node.messages) {
            if (builder.length >= maxChars) break
            for (part in message.parts) {
                if (builder.length >= maxChars) break
                collectPart(part)
            }
        }
        return builder.toString()
    }

    /** Escapes a literal query for FTS5 trigram phrase matching (`"..."`). */
    fun toFts5PhraseQuery(rawQuery: String): String {
        val escaped = rawQuery.replace("\"", "\"\"")
        return "\"$escaped\""
    }

    /** Escapes `%`, `_`, and `\` for SQLite `LIKE ? ESCAPE '\'`. */
    fun toLikePattern(rawQuery: String): String {
        val escaped = buildString(rawQuery.length + 4) {
            append('%')
            for (ch in rawQuery) {
                when (ch) {
                    '\\', '%', '_' -> {
                        append('\\')
                        append(ch)
                    }
                    else -> append(ch)
                }
            }
            append('%')
        }
        return escaped
    }
}
