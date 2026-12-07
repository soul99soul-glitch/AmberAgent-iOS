package app.amber.core.agent.store

import androidx.room.Room
import androidx.sqlite.driver.bundled.BundledSQLiteDriver
import kotlinx.cinterop.BetaInteropApi
import kotlinx.cinterop.ExperimentalForeignApi
import platform.Foundation.NSDocumentDirectory
import platform.Foundation.NSLock
import platform.Foundation.NSSearchPathForDirectoriesInDomains
import platform.Foundation.NSString
import platform.Foundation.NSUserDomainMask
import platform.Foundation.create
import platform.Foundation.stringByStandardizingPath

/**
 * iOS-specific factory for [AgentRuntimeDatabase].
 *
 * Swift must call [createDatabase] instead of `AgentRuntimeDatabaseConstructor.initialize()`
 * to ensure the [BundledSQLiteDriver] and persistent file path are properly configured.
 * The generated constructor alone does not set a driver or a database path.
 */
object IosDatabaseFactory {

    private val lock = NSLock()
    private val sharedDatabasesByPath = mutableMapOf<String, AgentRuntimeDatabase>()

    fun createDatabase(): AgentRuntimeDatabase {
        val dbFilePath = normalizePath(documentDirectory() + "/agent_runtime.db")
        return getOrCreateSharedDatabase(dbFilePath)
    }

    /**
     * 指定路径建库（同一迁移链）。生产默认路径复用全局单例连接池；
     * 隔离测试路径每次返回独立实例，确保测试中 `db.close()` 后按同路径重开不受影响。
     */
    fun createDatabase(atFilePath: String): AgentRuntimeDatabase {
        val normalizedPath = normalizePath(atFilePath)
        val defaultPath = normalizePath(documentDirectory() + "/agent_runtime.db")
        if (normalizedPath == defaultPath) {
            return getOrCreateSharedDatabase(normalizedPath)
        }
        return buildDatabase(normalizedPath)
    }

    private fun getOrCreateSharedDatabase(normalizedPath: String): AgentRuntimeDatabase {
        lock.lock()
        try {
            sharedDatabasesByPath[normalizedPath]?.let { return it }
            val created = buildDatabase(normalizedPath)
            sharedDatabasesByPath[normalizedPath] = created
            return created
        } finally {
            lock.unlock()
        }
    }

    private fun buildDatabase(filePath: String): AgentRuntimeDatabase {
        return Room.databaseBuilder<AgentRuntimeDatabase>(name = filePath)
            .setDriver(BundledSQLiteDriver())
            .addMigrations(MIGRATION_1_2, MIGRATION_2_3, MIGRATION_3_4, MIGRATION_4_5)
            .build()
    }

    @OptIn(ExperimentalForeignApi::class, BetaInteropApi::class)
    private fun normalizePath(path: String): String {
        return NSString.create(string = path).stringByStandardizingPath()
    }

    @OptIn(ExperimentalForeignApi::class)
    private fun documentDirectory(): String {
        return NSSearchPathForDirectoriesInDomains(
            NSDocumentDirectory,
            NSUserDomainMask,
            true,
        ).first() as String
    }
}
