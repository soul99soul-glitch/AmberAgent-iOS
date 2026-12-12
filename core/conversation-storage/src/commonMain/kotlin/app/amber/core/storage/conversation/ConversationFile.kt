package app.amber.core.storage.conversation

import kotlinx.coroutines.CoroutineDispatcher

/**
 * 平台抽象文件句柄，供 [JsonConversationStorage] 做 per-file JSON 持久化。
 *
 * 设计参照 feature/task/TaskFile：每个平台提供 `actual` 包装原生文件类型：
 * - iOS（真实使用方）：NSFileManager，Documents/conversations/ 下原子写。
 * - JVM（仅为编译通过）：java.io.File。
 *
 * 操作集合刻意最小化——只覆盖 storage 实际需要的：mkdirs/exists/read/write/delete/list。
 * 文本 IO 全 UTF-8；写操作由实现保证原子性（iOS 用 writeToFile(atomically:)，
 * JVM 用 File.writeText 的 tmp+rename，避免半写损坏）。
 */
expect class ConversationFile(path: String) {

    /** 绝对路径。 */
    val path: String

    /** 创建目录（含父级）。已存在返回 true。 */
    fun mkdirs(): Boolean

    /** 文件/目录是否存在。 */
    fun exists(): Boolean

    /** 删除。不存在返回 false。 */
    fun delete(): Boolean

    /** 写入文本（UTF-8，原子写）。 */
    fun writeText(text: String)

    /** 读文本（UTF-8）；不存在或读失败返回 null。 */
    fun readText(): String?

    /** 列出本目录下扩展名等于 [ext]（不含点）的子文件。非目录/不存在返回空。 */
    fun listFilesByExtension(ext: String): List<ConversationFile>
}

/**
 * Internal conversation storage building blocks exposed strictly for `:core:conversation-store-sqlite`
 * (D1 fallback when bundled SQLite is not available on `macosArm64`).
 */
@RequiresOptIn(
    message = "Internal conversation storage building blocks exposed strictly for :core:conversation-store-sqlite.",
    level = RequiresOptIn.Level.ERROR,
)
@Retention(AnnotationRetention.BINARY)
annotation class InternalConversationStorageApi

/**
 * 文件内容的廉价版本指纹。读不到完整元数据时返回 null，调用方必须放弃缓存。
 *
 * iOS 仅采集稳定字段（inode + size + mtime），省略易受重启/备份/xattr 抖动影响的
 * `st_dev` 与 `st_ctimespec`；默认值保持为 0 以兼容历史缓存文件与 JVM 实现。
 */
@InternalConversationStorageApi
@kotlinx.serialization.Serializable
data class ConversationFileVersion(
    val device: Long = 0L,
    val inode: Long,
    val size: Long,
    val modifiedSeconds: Long,
    val modifiedNanoseconds: Long,
    val changedSeconds: Long = 0L,
    val changedNanoseconds: Long = 0L,
)

/** 返回文件版本；平台无法取得完整指纹时返回 null，不缓存该文件。 */
@InternalConversationStorageApi
expect fun ConversationFile.fileVersion(): ConversationFileVersion?

/** Atomically move a prepared file over [destination] on the same filesystem. */
internal expect fun ConversationFile.moveTo(destination: ConversationFile)

/** 拼接子文件路径。 */
fun ConversationFile.child(name: String): ConversationFile =
    ConversationFile(this.path + separatorChar() + name)

/** 平台路径分隔符。 */
expect fun separatorChar(): Char

/**
 * Durably write [bytes]: temp file in the same directory, fsync, then atomic rename.
 * Readers observe either the previous file or the complete new one; after return the
 * data has been handed to stable storage before the name became visible. Throws on failure.
 */
@InternalConversationStorageApi
expect fun ConversationFile.writeBytesDurably(bytes: ByteArray)

/** Read the whole file; missing or unreadable returns null. */
@InternalConversationStorageApi
expect fun ConversationFile.readBytesOrNull(): ByteArray?

/** Delete a file or a directory tree. Missing returns false; failure throws. */
@InternalConversationStorageApi
expect fun ConversationFile.deleteRecursively(): Boolean

/** Migration must distinguish an empty directory from a failed enumeration. */
@InternalConversationStorageApi
expect fun ConversationFile.listChildNamesOrNull(): List<String>?

/** Names (not paths) of direct children; non-directory or missing returns empty. */
@InternalConversationStorageApi
expect fun ConversationFile.listChildNames(): List<String>

/** Lowercase hex SHA-256 of [bytes]. */
@InternalConversationStorageApi
expect fun sha256Hex(bytes: ByteArray): String

/** Canonical directory scans run at background priority on Apple platforms. */
@InternalConversationStorageApi
expect val conversationMaintenanceDispatcher: CoroutineDispatcher
