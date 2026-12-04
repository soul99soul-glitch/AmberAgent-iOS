package app.amber.core.sync.core

import kotlinx.serialization.Serializable

@Serializable
enum class SyncMode {
    STANDARD,
    FULL,
}

@Serializable
data class SyncSettings(
    val googleEnabled: Boolean = false,
    val googleAccountEmail: String = "",
    val googleAccountId: String = "",
    val googleDisplayName: String = "",
    val mode: SyncMode = SyncMode.STANDARD,
    val autoSyncEnabled: Boolean = false,
    val deviceId: String = "",
    val lastLocalExportAt: Long = 0L,
    val lastUploadAt: Long = 0L,
    val lastDownloadAt: Long = 0L,
    val lastRemoteRevision: String = "",
    val lastError: String = "",
    val lastBackupVersionName: String = "",
    val lastBackupVersionCode: Long = 0L,
    val lastBackupDeviceLabel: String = "",
)
