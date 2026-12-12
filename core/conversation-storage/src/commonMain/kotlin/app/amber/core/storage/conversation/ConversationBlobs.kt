package app.amber.core.storage.conversation

import app.amber.ai.ui.UIMessagePart
import app.amber.core.agent.utils.JsonInstant
import app.amber.core.model.Conversation
import app.amber.core.model.MessageNode
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlin.io.encoding.Base64
import kotlin.uuid.Uuid

/**
 * Large inline image data URLs (automation screenshots are ~1 MB of base64 each and made
 * conversation files 20+ MB) are stored outside the conversation JSON:
 *
 *   {baseDir}/{conversationId}.blobs/{sha256}.{ext}   # decoded bytes, content-addressed, write-once
 *
 * and the JSON stores `amber-blob://{sha256}.{ext}` in the image part's `url`.
 *
 * Scope is deliberately confined to the storage layer: [ConversationBlobCodec.resolve] turns
 * references back into the exact original `data:` URL on load, so every upper layer keeps
 * seeing inline data URLs. Only [UIMessagePart.Image] parts are externalized (top-level
 * message parts and tool outputs, recursively), and only when the URL is exactly
 * `data:<known image mime>;base64,<canonical base64>` above [INLINE_DATA_URL_THRESHOLD_CHARS];
 * anything else stays inline untouched, so the round trip is byte-identical by construction.
 *
 * A reference that cannot be resolved (blob absent, unreadable or corrupt) loads as
 * [MISSING_BLOB_PLACEHOLDER_URL] (a valid 1x1 PNG, safe to render or send to a provider) with
 * the original reference kept in the part metadata under [MISSING_BLOB_METADATA_KEY]. Saving an
 * untouched placeholder writes the original reference back (also when an upper layer rebuilt
 * the part without metadata, matched by message id + part position), and a blob that failed to
 * resolve in this process is never deleted, so a transient read failure cannot become data loss.
 */
@InternalConversationStorageApi
const val BLOB_URL_SCHEME = "amber-blob://"
@InternalConversationStorageApi
const val BLOB_DIRECTORY_SUFFIX = ".blobs"
internal const val INLINE_DATA_URL_THRESHOLD_CHARS = 16 * 1024

/**
 * Stable public contract: metadata key present on every placeholder image part produced by
 * storage for an unresolvable blob, at any nesting depth (message parts and tool outputs).
 * The value is the original `amber-blob://` reference string.
 */
const val MISSING_BLOB_METADATA_KEY = "amberMissingBlobRef"

/** Stable public contract: the url every missing-blob placeholder image part carries. */
const val MISSING_BLOB_PLACEHOLDER_URL =
    "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="

/** Stable public contract: placeholder urls when a video/audio blob cannot be resolved. */
const val MISSING_VIDEO_BLOB_PLACEHOLDER_URL = "amber-missing-blob://video"
const val MISSING_AUDIO_BLOB_PLACEHOLDER_URL = "amber-missing-blob://audio"

/** Bijective mime <-> extension map; the extension must reproduce the exact data URL header. */
private val EXTENSION_BY_MIME = mapOf(
    "image/png" to "png",
    "image/jpeg" to "jpeg",
    "image/gif" to "gif",
    "image/webp" to "webp",
    "image/heic" to "heic",
    "video/mp4" to "mp4",
    "video/quicktime" to "mov",
    "video/webm" to "webm",
    "video/mpeg" to "mpeg",
    "video/3gpp" to "3gp",
    "audio/mpeg" to "mp3",
    "audio/wav" to "wav",
    "audio/aac" to "aac",
    "audio/mp4" to "m4a",
    "audio/ogg" to "ogg",
    "audio/flac" to "flac",
    "audio/webm" to "weba",
)
private val MIME_BY_EXTENSION = EXTENSION_BY_MIME.entries.associate { (mime, ext) -> ext to mime }
private val BLOB_NAME_PATTERN = Regex("^[0-9a-f]{64}\\.(png|jpeg|gif|webp|heic|mp4|mov|webm|mpeg|3gp|mp3|wav|aac|m4a|ogg|flac|weba)$")
private const val BASE64_MARKER = ";base64,"

@InternalConversationStorageApi
fun isValidBlobName(name: String): Boolean = BLOB_NAME_PATTERN.matches(name)

@InternalConversationStorageApi
data class ParsedBlobRef(
    val conversationId: Uuid?,
    val blobName: String,
)

/**
 * Parses both canonical on-disk refs (`amber-blob://{sha256}.{ext}`) and
 * lazy in-memory refs (`amber-blob://{conversationId}/{sha256}.{ext}`).
 */
@InternalConversationStorageApi
fun parseBlobRef(url: String): ParsedBlobRef? {
    if (!url.startsWith(BLOB_URL_SCHEME)) return null
    val body = url.removePrefix(BLOB_URL_SCHEME)
    val slashIndex = body.indexOf('/')
    if (slashIndex < 0) {
        return if (isValidBlobName(body)) ParsedBlobRef(null, body) else null
    }
    if (body.indexOf('/', slashIndex + 1) >= 0) return null
    val convPart = body.substring(0, slashIndex)
    val namePart = body.substring(slashIndex + 1)
    if (!isValidBlobName(namePart)) return null
    val convId = runCatching { Uuid.parse(convPart) }.getOrNull() ?: return null
    return ParsedBlobRef(convId, namePart)
}

@InternalConversationStorageApi
fun qualifiedBlobRef(conversationId: Uuid, blobName: String): String =
    "$BLOB_URL_SCHEME$conversationId/$blobName"

/**
 * Extracts all canonical blob file names (`{sha256}.{ext}`) referenced by image parts
 * (including nested tool outputs) inside [node].
 */
@InternalConversationStorageApi
fun extractNodeBlobNames(node: MessageNode, ownerConversationId: Uuid? = null): Set<String> {
    val result = mutableSetOf<String>()
    fun collect(part: UIMessagePart) {
        when (part) {
            is UIMessagePart.Image, is UIMessagePart.Video, is UIMessagePart.Audio -> {
                val url = when (part) {
                    is UIMessagePart.Image -> part.url
                    is UIMessagePart.Video -> part.url
                    is UIMessagePart.Audio -> part.url
                }
                val parsed = parseBlobRef(url) ?: return
                if (ownerConversationId == null || parsed.conversationId == null || parsed.conversationId == ownerConversationId) {
                    result += parsed.blobName
                }
            }
            is UIMessagePart.Tool -> part.output.forEach(::collect)
            else -> Unit
        }
    }
    for (message in node.messages) {
        for (part in message.parts) {
            collect(part)
        }
    }
    return result
}

/**
 * data URL -> blob reference for one conversation, so consecutive saves do not re-decode and
 * re-hash every screenshot. Keyed by a sampled fingerprint and confirmed with full string
 * equality (identity short-circuits it), so a fingerprint collision can never map an image
 * to the wrong blob. Holds the same String instances as the cached conversation, so it adds
 * no meaningful memory.
 */
@InternalConversationStorageApi
class BlobRefMemo(private val maxEntries: Int = DEFAULT_MAX_ENTRIES) {
    class Entry(
        val ref: String,
        /** The file version whose bytes were verified against [ref]. */
        val validatedVersion: ConversationFileVersion?,
    )

    private class MemoKey(
        val fingerprint: Long,
        val url: String,
    ) {
        override fun hashCode(): Int = fingerprint.hashCode()
        override fun equals(other: Any?): Boolean =
            other is MemoKey && fingerprint == other.fingerprint && (url === other.url || url == other.url)
    }

    private val entries = LinkedHashMap<MemoKey, Entry>()

    val size: Int get() = entries.size

    fun getEntry(url: String): Entry? {
        val key = MemoKey(fingerprint(url), url)
        val entry = entries.remove(key) ?: return null
        entries[key] = entry
        return entry
    }

    fun put(url: String, ref: String, validatedVersion: ConversationFileVersion? = null) {
        if (maxEntries <= 0) return
        val key = MemoKey(fingerprint(url), url)
        entries.remove(key)
        entries[key] = Entry(ref, validatedVersion)
        val iterator = entries.entries.iterator()
        while (entries.size > maxEntries && iterator.hasNext()) {
            iterator.next()
            iterator.remove()
        }
    }

    private fun fingerprint(value: String): Long {
        var hash = value.length.toLong()
        if (value.isEmpty()) return hash
        val step = maxOf(1, value.length / 64)
        var index = 0
        while (index < value.length) {
            hash = hash * 31 + value[index].code
            index += step
        }
        return hash * 31 + value[value.length - 1].code
    }

    companion object {
        const val DEFAULT_MAX_ENTRIES = 16
    }
}

/**
 * True when this image part is a storage placeholder for a blob that could not be loaded.
 * Checks the url as well as the marker, so it still works after an upper layer dropped metadata.
 */
fun UIMessagePart.Image.isMissingBlobPlaceholder(): Boolean =
    url == MISSING_BLOB_PLACEHOLDER_URL || metadata?.containsKey(MISSING_BLOB_METADATA_KEY) == true

fun UIMessagePart.Video.isMissingBlobPlaceholder(): Boolean =
    url == MISSING_VIDEO_BLOB_PLACEHOLDER_URL || metadata?.containsKey(MISSING_BLOB_METADATA_KEY) == true

fun UIMessagePart.Audio.isMissingBlobPlaceholder(): Boolean =
    url == MISSING_AUDIO_BLOB_PLACEHOLDER_URL || metadata?.containsKey(MISSING_BLOB_METADATA_KEY) == true

@InternalConversationStorageApi
class ConversationBlobCodec(private val baseDir: ConversationFile) {

    class Prepared(
        /** What gets encoded to JSON: large data URLs replaced with blob references. */
        val forDisk: Conversation,
        /** Blob file names the JSON for [forDisk] references. */
        val referenced: Set<String>,
        val memo: BlobRefMemo,
        /** Some part is still a missing-blob placeholder: do not cache or prune. */
        val containsPlaceholder: Boolean,
    )

    class PreparedNode(
        val forDisk: MessageNode,
        val referenced: Set<String>,
        val containsPlaceholder: Boolean,
        /**
         * False when the input `node` is already in exact lazy-hydrated form for `conversationId`
         * (no inline->blob externalization, no placeholder/marker edits, and every `amber-blob://`
         * ref is already qualified for this conversation), allowing callers to keep the original
         * `node` reference without re-allocating via [hydrateLazyNode].
         */
        val needsLazyRehydration: Boolean = true,
    )

    class ResolvedNode(
        val node: MessageNode,
        val memo: BlobRefMemo,
        val diskRefs: Set<String>,
        val hadFailures: Boolean,
    )

    class Resolved(
        val conversation: Conversation,
        val memo: BlobRefMemo,
        /** Blob names the decoded JSON referenced (resolved or not). */
        val diskRefs: Set<String>,
        /** At least one reference could not be resolved; the result must not be cached. */
        val hadFailures: Boolean,
    )

    class LazyResolved(
        /** Conversation with canonical refs qualified as `amber-blob://{conversationId}/{sha256}.{ext}`. */
        val conversation: Conversation,
        /** Blob file names belonging to this conversation that the decoded JSON referenced. */
        val diskRefs: Set<String>,
    )

    /** conversation -> (message id + part path) -> original reference, for placeholders handed out. */
    private val placeholderRefs = HashMap<Uuid, HashMap<String, String>>()

    /** conversation -> blob names that failed to resolve in this process; never deleted by pruning. */
    private val unresolvedBlobs = HashMap<Uuid, HashSet<String>>()

    fun protectedConversationIds(): Set<Uuid> =
        HashSet<Uuid>(placeholderRefs.size + unresolvedBlobs.size).apply {
            addAll(placeholderRefs.keys)
            addAll(unresolvedBlobs.keys)
        }

    fun blobDirectory(id: Uuid): ConversationFile = baseDir.child("$id$BLOB_DIRECTORY_SUFFIX")

    /**
     * Writes every needed blob durably *before* returning, so the caller can only ever write
     * a JSON that references blobs already on disk. A blob that cannot be written keeps its
     * data URL inline instead of failing the save.
     */
    fun externalize(conversation: Conversation, previousMemo: BlobRefMemo?): Prepared {
        val memo = BlobRefMemo()
        val referenced = mutableSetOf<String>()
        var containsPlaceholder = false
        val nodes = conversation.messageNodes.mapPreservingIdentity { node ->
            val prepared = externalizeNode(conversation.id, node, previousMemo = previousMemo, memo = memo)
            referenced.addAll(prepared.referenced)
            if (prepared.containsPlaceholder) containsPlaceholder = true
            prepared.forDisk
        }
        val forDisk = if (nodes === conversation.messageNodes) conversation else conversation.copy(messageNodes = nodes)
        return Prepared(forDisk, referenced, memo, containsPlaceholder)
    }

    /** Per-node externalize for SQLite row-level diffing; shares the exact same rules as [externalize]. */
    fun externalizeNode(
        conversationId: Uuid,
        node: MessageNode,
        previousMemo: BlobRefMemo?,
        memo: BlobRefMemo = BlobRefMemo(),
    ): PreparedNode {
        val directory = blobDirectory(conversationId)
        val referenced = mutableSetOf<String>()
        var containsPlaceholder = false
        var needsLazyRehydration = false
        val knownPlaceholders = placeholderRefs[conversationId]

        data class BlobValidation(
            val matches: Boolean,
            val version: ConversationFileVersion?,
        )

        data class ExternalizedUrl(
            val url: String,
            val metadata: JsonObject?,
            val changed: Boolean,
        )

        fun keepReference(url: String, ref: String, metadata: JsonObject?, originalMetadata: JsonObject?): ExternalizedUrl {
            ref.removePrefix(BLOB_URL_SCHEME).takeIf(::isValidBlobName)?.let { referenced += it }
            return ExternalizedUrl(ref, metadata, changed = url != ref || metadata !== originalMetadata)
        }

        fun validateBlob(file: ConversationFile, ref: String, expectedSize: Int? = null): BlobValidation {
            val name = ref.removePrefix(BLOB_URL_SCHEME)
            if (!isValidBlobName(name)) return BlobValidation(false, null)
            val before = file.fileVersion() ?: return BlobValidation(false, null)
            val bytes = file.readBytesOrNull() ?: return BlobValidation(false, null)
            val after = file.fileVersion()
            if (after == null || before != after) return BlobValidation(false, null)
            if (expectedSize != null && bytes.size != expectedSize) return BlobValidation(false, after)
            return BlobValidation(sha256Hex(bytes) == name.substringBeforeLast('.'), after)
        }

        fun externalizeMediaUrl(
            url: String,
            metadata: JsonObject?,
            placeholderUrl: String,
            position: String,
        ): ExternalizedUrl {
            val missingRef = metadata?.get(MISSING_BLOB_METADATA_KEY)
                ?.let { runCatching { it.jsonPrimitive.contentOrNull }.getOrNull() }
            if (missingRef != null) {
                needsLazyRehydration = true
                val metadataWithoutMarker = metadata
                    .let { JsonObject(it - MISSING_BLOB_METADATA_KEY) }
                    .takeIf { it.isNotEmpty() }
                if (url == placeholderUrl) {
                    // Untouched placeholder: keep the original reference on disk.
                    containsPlaceholder = true
                    return keepReference(url, missingRef, metadataWithoutMarker, metadata)
                }
                // An upper layer replaced the media; the marker no longer applies.
                return externalizeMediaUrl(url, metadataWithoutMarker, placeholderUrl, position)
            }
            if (url == placeholderUrl) {
                // Placeholder rebuilt without metadata: recover the reference by position.
                containsPlaceholder = true
                needsLazyRehydration = true
                val ref = knownPlaceholders?.get(position) ?: return ExternalizedUrl(url, metadata, changed = false)
                return keepReference(url, ref, metadata, metadata)
            }
            if (url.startsWith(BLOB_URL_SCHEME)) {
                val parsed = parseBlobRef(url) ?: return ExternalizedUrl(url, metadata, changed = false)
                val canonicalRef = BLOB_URL_SCHEME + parsed.blobName
                if (parsed.conversationId != conversationId) {
                    needsLazyRehydration = true
                }
                if (parsed.conversationId != null && parsed.conversationId != conversationId) {
                    // Forked or copied from another conversation: copy blob into this conversation's directory.
                    val sourceFile = blobDirectory(parsed.conversationId).child(parsed.blobName)
                    val targetFile = directory.child(parsed.blobName)
                    if (!validateBlob(targetFile, canonicalRef).matches) {
                        val bytes = sourceFile.readBytesOrNull()
                        if (bytes == null || sha256Hex(bytes) != parsed.blobName.substringBeforeLast('.')) {
                            throw ConversationStorageException("Cannot copy conversation media: ${parsed.blobName}")
                        }
                        val copied = runCatching {
                            directory.mkdirs()
                            targetFile.writeBytesDurably(bytes)
                        }.isSuccess
                        if (!copied) {
                            val mime = MIME_BY_EXTENSION.getValue(parsed.blobName.substringAfterLast('.'))
                            val inlined = "data:$mime$BASE64_MARKER${Base64.encode(bytes)}"
                            return ExternalizedUrl(inlined, metadata, changed = true)
                        }
                    }
                }
                referenced += parsed.blobName
                return if (url == canonicalRef) ExternalizedUrl(url, metadata, changed = false)
                else ExternalizedUrl(canonicalRef, metadata, changed = true)
            }
            if (url.length < INLINE_DATA_URL_THRESHOLD_CHARS || !url.startsWith("data:")) {
                return ExternalizedUrl(url, metadata, changed = false)
            }

            val knownEntry = memo.getEntry(url) ?: previousMemo?.getEntry(url)
            if (knownEntry != null) {
                val knownRef = knownEntry.ref
                val name = knownRef.removePrefix(BLOB_URL_SCHEME)
                val file = directory.child(name)
                val currentVersion = file.fileVersion()
                val verifiedByMemo = currentVersion != null
                    && currentVersion.size > 0L
                    && knownEntry.validatedVersion != null
                    && currentVersion == knownEntry.validatedVersion
                val validation = if (verifiedByMemo) {
                    BlobValidation(true, currentVersion)
                } else {
                    validateBlob(file, knownRef)
                }
                if (validation.matches || writeBlob(file, url) != null) {
                    memo.put(url, knownRef, if (validation.matches) validation.version else file.fileVersion())
                    referenced += name
                    needsLazyRehydration = true
                    return ExternalizedUrl(knownRef, metadata, changed = true)
                }
                return ExternalizedUrl(url, metadata, changed = false)
            }

            val markerIndex = url.indexOf(BASE64_MARKER)
            if (markerIndex < 0) return ExternalizedUrl(url, metadata, changed = false)
            val ext = EXTENSION_BY_MIME[url.substring("data:".length, markerIndex)]
                ?: return ExternalizedUrl(url, metadata, changed = false)
            val payload = url.substring(markerIndex + BASE64_MARKER.length)
            val bytes = runCatching { Base64.decode(payload) }.getOrNull()
                ?: return ExternalizedUrl(url, metadata, changed = false)
            // Only canonical base64 is externalized, so resolve() reproduces the exact string.
            if (bytes.isEmpty() || Base64.encode(bytes) != payload) {
                return ExternalizedUrl(url, metadata, changed = false)
            }
            val name = "${sha256Hex(bytes)}.$ext"
            val file = directory.child(name)
            val ok = runCatching {
                if (!validateBlob(file, BLOB_URL_SCHEME + name, bytes.size).matches) {
                    directory.mkdirs()
                    file.writeBytesDurably(bytes)
                }
            }.isSuccess
            if (!ok) return ExternalizedUrl(url, metadata, changed = false)
            val ref = BLOB_URL_SCHEME + name
            memo.put(url, ref, file.fileVersion())
            referenced += name
            needsLazyRehydration = true
            return ExternalizedUrl(ref, metadata, changed = true)
        }

        fun externalizePart(part: UIMessagePart, position: String): UIMessagePart = when (part) {
            is UIMessagePart.Image -> {
                val res = externalizeMediaUrl(part.url, part.metadata, MISSING_BLOB_PLACEHOLDER_URL, position)
                if (!res.changed && res.metadata === part.metadata) part else part.copy(url = res.url, metadata = res.metadata)
            }
            is UIMessagePart.Video -> {
                val res = externalizeMediaUrl(part.url, part.metadata, MISSING_VIDEO_BLOB_PLACEHOLDER_URL, position)
                if (!res.changed && res.metadata === part.metadata) part else part.copy(url = res.url, metadata = res.metadata)
            }
            is UIMessagePart.Audio -> {
                val res = externalizeMediaUrl(part.url, part.metadata, MISSING_AUDIO_BLOB_PLACEHOLDER_URL, position)
                if (!res.changed && res.metadata === part.metadata) part else part.copy(url = res.url, metadata = res.metadata)
            }
            is UIMessagePart.Tool -> {
                val output = part.output.mapIndexedPreservingIdentity { index, child ->
                    externalizePart(child, "$position/o$index")
                }
                if (output === part.output) part else part.copy(output = output)
            }
            else -> part
        }

        val forDisk = node.mapNodeParts(::externalizePart)
        return PreparedNode(forDisk, referenced, containsPlaceholder, needsLazyRehydration)
    }

    /** Re-writes a blob from a data URL whose reference was memoized but whose file vanished. */
    private fun writeBlob(file: ConversationFile, url: String): Unit? {
        val markerIndex = url.indexOf(BASE64_MARKER)
        if (markerIndex < 0) return null
        val bytes = runCatching { Base64.decode(url.substring(markerIndex + BASE64_MARKER.length)) }.getOrNull()
            ?: return null
        if (bytes.isEmpty()) return null
        return runCatching {
            ConversationFile(file.path.substringBeforeLast(separatorChar())).mkdirs()
            file.writeBytesDurably(bytes)
        }.getOrNull()
    }

    /**
     * Lazy hydration: keeps `amber-blob://` references off disk by rewriting canonical
     * `amber-blob://{sha256}.{ext}` references to `amber-blob://{conversationId}/{sha256}.{ext}`
     * purely in memory (zero disk reads, zero SHA-256, zero Base64).
     */
    fun hydrateLazy(conversation: Conversation): LazyResolved {
        val diskRefs = mutableSetOf<String>()
        val nodes = conversation.messageNodes.mapPreservingIdentity { node ->
            hydrateLazyNodeInternal(conversation.id, node, diskRefs)
        }
        val qualified = if (nodes === conversation.messageNodes) conversation else conversation.copy(messageNodes = nodes)
        return LazyResolved(conversation = qualified, diskRefs = diskRefs)
    }

    fun hydrateLazyNode(conversationId: Uuid, node: MessageNode): MessageNode =
        hydrateLazyNodeInternal(conversationId, node, null)

    private fun hydrateLazyNodeInternal(
        conversationId: Uuid,
        node: MessageNode,
        diskRefs: MutableSet<String>?,
    ): MessageNode {
        fun qualifyUrl(url: String): String {
            if (!url.startsWith(BLOB_URL_SCHEME)) return url
            val parsed = parseBlobRef(url) ?: return url
            val ownerId = parsed.conversationId ?: conversationId
            if (diskRefs != null && ownerId == conversationId) {
                diskRefs += parsed.blobName
            }
            return qualifiedBlobRef(ownerId, parsed.blobName)
        }

        fun qualifyPart(part: UIMessagePart, @Suppress("UNUSED_PARAMETER") position: String): UIMessagePart = when (part) {
            is UIMessagePart.Image -> {
                val qualified = qualifyUrl(part.url)
                if (qualified == part.url) part else part.copy(url = qualified)
            }
            is UIMessagePart.Video -> {
                val qualified = qualifyUrl(part.url)
                if (qualified == part.url) part else part.copy(url = qualified)
            }
            is UIMessagePart.Audio -> {
                val qualified = qualifyUrl(part.url)
                if (qualified == part.url) part else part.copy(url = qualified)
            }
            is UIMessagePart.Tool -> {
                val output = part.output.mapIndexedPreservingIdentity { index, child ->
                    qualifyPart(child, "$position/o$index")
                }
                if (output === part.output) part else part.copy(output = output)
            }
            else -> part
        }

        return node.mapNodeParts(::qualifyPart)
    }

    /**
     * Turns blob references back into the exact data URLs the conversation was saved with.
     * With [failOnUnreadable], an unreadable or corrupt blob throws instead of becoming
     * a placeholder, so export cannot silently include damaged screenshot data.
     */
    fun resolve(conversation: Conversation, failOnUnreadable: Boolean = false): Resolved {
        val memo = BlobRefMemo()
        val diskRefs = mutableSetOf<String>()
        var hadFailures = false
        val nodes = conversation.messageNodes.mapPreservingIdentity { node ->
            val resolvedNode = resolveNode(conversation.id, node, failOnUnreadable = failOnUnreadable, memo = memo)
            diskRefs.addAll(resolvedNode.diskRefs)
            if (resolvedNode.hadFailures) hadFailures = true
            resolvedNode.node
        }
        val resolved = if (nodes === conversation.messageNodes) conversation else conversation.copy(messageNodes = nodes)
        return Resolved(resolved, memo, diskRefs, hadFailures = hadFailures)
    }

    fun resolveNode(
        conversationId: Uuid,
        node: MessageNode,
        failOnUnreadable: Boolean = false,
        memo: BlobRefMemo = BlobRefMemo(),
    ): ResolvedNode {
        val directory = blobDirectory(conversationId)
        val diskRefs = mutableSetOf<String>()
        val failures = HashMap<String, String>()

        data class ResolvedMedia(val url: String, val metadata: JsonObject?, val changed: Boolean)

        fun resolveMediaUrl(
            url: String,
            metadata: JsonObject?,
            placeholderUrl: String,
            position: String,
        ): ResolvedMedia {
            if (!url.startsWith(BLOB_URL_SCHEME)) return ResolvedMedia(url, metadata, changed = false)
            val parsed = parseBlobRef(url)
            val name = parsed?.blobName ?: url.removePrefix(BLOB_URL_SCHEME)
            val valid = parsed != null
            val targetDir = parsed?.conversationId?.let(::blobDirectory) ?: directory
            val canonicalRef = if (valid) BLOB_URL_SCHEME + name else url
            if (valid && (parsed.conversationId == null || parsed.conversationId == conversationId)) {
                diskRefs += name
            }
            val mime = if (valid) MIME_BY_EXTENSION[name.substringAfterLast('.')] else null
            val file = targetDir.child(name)
            val beforeVersion = file.fileVersion()
            val bytes = mime?.let { file.readBytesOrNull() }
            if (mime != null && bytes != null) {
                if (sha256Hex(bytes) == name.substringBeforeLast('.')) {
                    val dataUrl = "data:$mime$BASE64_MARKER${Base64.encode(bytes)}"
                    val afterVersion = file.fileVersion()
                    val validatedVersion = beforeVersion?.takeIf { it == afterVersion }
                    memo.put(dataUrl, canonicalRef, validatedVersion)
                    return ResolvedMedia(dataUrl, metadata, changed = true)
                }
                if (failOnUnreadable) {
                    throw ConversationStorageException("Blob content hash mismatch: ${file.path}")
                }
            }
            if (failOnUnreadable && mime != null && bytes == null && file.exists()) {
                throw ConversationStorageException("Blob exists but could not be read: ${file.path}")
            }
            failures[position] = canonicalRef
            val updatedMetadata = JsonObject((metadata ?: emptyMap()) + (MISSING_BLOB_METADATA_KEY to JsonPrimitive(canonicalRef)))
            return ResolvedMedia(placeholderUrl, updatedMetadata, changed = true)
        }

        fun resolvePart(part: UIMessagePart, position: String): UIMessagePart = when (part) {
            is UIMessagePart.Image -> {
                val res = resolveMediaUrl(part.url, part.metadata, MISSING_BLOB_PLACEHOLDER_URL, position)
                if (!res.changed) part else part.copy(url = res.url, metadata = res.metadata)
            }
            is UIMessagePart.Video -> {
                val res = resolveMediaUrl(part.url, part.metadata, MISSING_VIDEO_BLOB_PLACEHOLDER_URL, position)
                if (!res.changed) part else part.copy(url = res.url, metadata = res.metadata)
            }
            is UIMessagePart.Audio -> {
                val res = resolveMediaUrl(part.url, part.metadata, MISSING_AUDIO_BLOB_PLACEHOLDER_URL, position)
                if (!res.changed) part else part.copy(url = res.url, metadata = res.metadata)
            }
            is UIMessagePart.Tool -> {
                val output = part.output.mapIndexedPreservingIdentity { index, child ->
                    resolvePart(child, "$position/o$index")
                }
                if (output === part.output) part else part.copy(output = output)
            }
            else -> part
        }

        val resolved = node.mapNodeParts(::resolvePart)
        if (failures.isNotEmpty()) {
            placeholderRefs.getOrPut(conversationId) { HashMap() }.putAll(failures)
            val names = failures.values.map { it.removePrefix(BLOB_URL_SCHEME) }.filter(::isValidBlobName)
            unresolvedBlobs.getOrPut(conversationId) { HashSet() }.addAll(names)
        }
        return ResolvedNode(resolved, memo, diskRefs, hadFailures = failures.isNotEmpty())
    }

    /**
     * Deletes blobs the previous on-disk JSON referenced ([previousDiskRefs]) that the JSON just
     * committed no longer references. Blobs this instance never saw referenced (crash orphans,
     * blobs of another writer) and blobs that failed to resolve in this process are never
     * touched; they are reclaimed when the conversation is deleted. Call only after the new
     * JSON is committed, under the storage mutex.
     */
    fun prune(id: Uuid, previousDiskRefs: Set<String>, referenced: Set<String>) {
        val protected = unresolvedBlobs[id].orEmpty()
        val removable = previousDiskRefs - referenced - protected
        if (removable.isEmpty()) return
        val directory = blobDirectory(id)
        removable.forEach { name -> runCatching { directory.child(name).delete() } }
        if (referenced.isEmpty() && directory.listChildNames().isEmpty()) {
            runCatching { directory.delete() }
        }
    }

    /** Deletes already-verified unreferenced blob files for [id], respecting [unresolvedBlobs]. */
    fun deleteUnreferencedBlobs(id: Uuid, candidates: Collection<String>, hasRemainingRefs: Boolean) {
        if (candidates.isEmpty()) return
        val protected = unresolvedBlobs[id].orEmpty()
        val removable = candidates.filter { it !in protected }
        if (removable.isEmpty()) return
        val directory = blobDirectory(id)
        removable.forEach { name -> runCatching { directory.child(name).delete() } }
        if (!hasRemainingRefs && directory.listChildNames().isEmpty()) {
            runCatching { directory.delete() }
        }
    }

    fun deleteAll(id: Uuid) {
        placeholderRefs.remove(id)
        unresolvedBlobs.remove(id)
        blobDirectory(id).deleteRecursively()
    }

    data class OrphanDirectory(val id: Uuid, val directory: ConversationFile, val version: ConversationFileVersion)

    /**
     * Finds `{id}.blobs` directories whose conversation is gone: no `{id}.json` and no other
     * `{id}.*` file (import staging/backup), not seen by this process, and untouched for at
     * least [minAgeSeconds] (directory mtime moves on every blob write or delete).
     * Uses an O(N) HashSet prefix index so lock-free maintenance scales cleanly with 261+ sessions.
     */
    fun findOrphanDirectories(
        nowEpochSeconds: Long,
        minAgeSeconds: Long,
        protectedIds: Set<Uuid>,
    ): List<OrphanDirectory> {
        val names = baseDir.listChildNames()
        if (names.isEmpty()) return emptyList()
        val activePrefixes = HashSet<String>(names.size)
        val blobDirs = ArrayList<Pair<String, Uuid>>()
        for (name in names) {
            if (name.endsWith(BLOB_DIRECTORY_SUFFIX)) {
                val idText = name.removeSuffix(BLOB_DIRECTORY_SUFFIX)
                runCatching { Uuid.parse(idText) }.getOrNull()?.let { blobDirs.add(name to it) }
            } else {
                val dotIndex = name.indexOf('.')
                if (dotIndex > 0) {
                    activePrefixes.add(name.substring(0, dotIndex).lowercase())
                }
            }
        }
        return blobDirs.mapNotNull { (dirName, id) ->
            if (id.toString().lowercase() in activePrefixes || id in protectedIds) return@mapNotNull null
            val directory = baseDir.child(dirName)
            val version = directory.fileVersion() ?: return@mapNotNull null
            if (nowEpochSeconds - version.modifiedSeconds < minAgeSeconds) return@mapNotNull null
            OrphanDirectory(id, directory, version)
        }
    }

    /** Revalidate after the unlocked scan, under the same mutex as conversation writers. */
    fun deleteOrphanDirectories(candidates: List<OrphanDirectory>) {
        if (candidates.isEmpty()) return
        val protected = protectedConversationIds()
        for ((id, directory, version) in candidates) {
            if (id in protected || baseDir.child("$id.json").exists()) continue
            if (directory.fileVersion() == version) runCatching { directory.deleteRecursively() }
        }
    }
}

private fun MessageNode.mapNodeParts(transform: (UIMessagePart, String) -> UIMessagePart): MessageNode {
    val mappedMessages = messages.mapPreservingIdentity { message ->
        val parts = message.parts.mapIndexedPreservingIdentity { index, part ->
            transform(part, "${message.id}/p$index")
        }
        if (parts === message.parts) message else message.copy(parts = parts)
    }
    return if (mappedMessages === messages) this else copy(messages = mappedMessages)
}

private fun Conversation.mapParts(transform: (UIMessagePart, String) -> UIMessagePart): Conversation {
    val nodes = messageNodes.mapPreservingIdentity { node ->
        node.mapNodeParts(transform)
    }
    return if (nodes === messageNodes) this else copy(messageNodes = nodes)
}

private inline fun <T> List<T>.mapPreservingIdentity(transform: (T) -> T): List<T> =
    mapIndexedPreservingIdentity { _, item -> transform(item) }

/** Maps a list, returning the same instance when no element changed (by identity). */
private inline fun <T> List<T>.mapIndexedPreservingIdentity(transform: (Int, T) -> T): List<T> {
    var result: ArrayList<T>? = null
    for (index in indices) {
        val original = this[index]
        val mapped = transform(index, original)
        if (result == null && mapped !== original) {
            result = ArrayList(size)
            for (previous in 0 until index) result.add(this[previous])
        }
        result?.add(mapped)
    }
    return result ?: this
}

/**
 * For backup/export paths that read conversation files directly: returns [documentText]
 * with every blob reference inlined back to its data URL, so the exported document is
 * self-contained and readable by app versions that predate blob storage. Text without
 * references is returned unchanged.
 *
 * Never silently drops a screenshot: a document that contains references but cannot be
 * decoded or re-encoded, or a blob that exists but cannot be read, throws (the backup fails
 * visibly and can be retried). A blob that is genuinely absent is already lost locally; it
 * exports as the placeholder with its reference kept under [MISSING_BLOB_METADATA_KEY].
 *
 * Reads blobs without the storage mutex; a blob pruned by a concurrent save is one the
 * current conversation no longer references.
 */
@Throws(Throwable::class)
fun inlineConversationBlobsForExport(conversationFilePath: String, documentText: String): String {
    if (!documentText.contains(BLOB_URL_SCHEME)) return documentText
    val conversation = try {
        JsonInstant.decodeFromString<Conversation>(documentText)
    } catch (error: Throwable) {
        throw ConversationStorageException("Cannot decode conversation for export: $conversationFilePath", error)
    }
    val directory = ConversationFile(conversationFilePath.substringBeforeLast(separatorChar()))
    val resolved = ConversationBlobCodec(directory).resolve(conversation, failOnUnreadable = true)
    if (resolved.hadFailures) {
        println("[AA-STORE] export: missing blobs kept as placeholders in $conversationFilePath")
    }
    if (resolved.conversation === conversation) return documentText
    return try {
        JsonInstant.encodeToString(resolved.conversation)
    } catch (error: Throwable) {
        throw ConversationStorageException("Cannot encode conversation for export: $conversationFilePath", error)
    }
}
