package app.amber.core.memory.model

import kotlinx.serialization.json.Json
import kotlin.test.Test
import kotlin.test.assertEquals

class MemoryOriginTest {
    @Test fun legacyAndLocalHaveNoLabel() {
        val old = Json.decodeFromString<MemoryRecord>("""{"id":1,"content":"绿茶","scope":"core","kind":"user","assistantId":"x"}""")
        assertEquals("绿茶", old.promptContent("ios"))
        val remote = old.copy(originDeviceId = "mac", originDeviceName = "Mac")
        assertEquals("绿茶", remote.promptContent("mac"))
        assertEquals("[来自 Mac 分身] 绿茶", remote.promptContent("ios"))
    }
}
