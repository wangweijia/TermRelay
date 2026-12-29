package com.termrelay.android.core.peer

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import android.util.Base64
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import com.termrelay.android.core.network.RemoteFailure
import com.termrelay.android.core.network.json
import com.termrelay.android.core.network.uuid
import java.io.DataInputStream
import java.io.File
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject

internal data class PeerAttachment(val id: String, val name: String, val mimeType: String, val size: Int) {
    fun encode() = json("id" to id, "name" to name, "mimeType" to mimeType, "size" to size)
}

internal fun decodeAttachment(value: JSONObject) = PeerAttachment(value.getString("id"), value.getString("name"),
    value.getString("mimeType"), value.getInt("size"))

private const val maxAttachment = 20 * 1024 * 1024
private const val attachmentChunk = 24 * 1024

internal suspend fun PeerWorkbench.uploadAttachment(
    context: Context, uri: Uri, workspaceId: String, sessionId: String, progress: (Int) -> Unit,
): PeerAttachment {
    val resolver = context.contentResolver
    val cached = withContext(Dispatchers.IO) { File.createTempFile("termrelay-attachment-", ".tmp", context.cacheDir) }
    val id = uuid()
    var started = false
    try {
        val metadata = withContext(Dispatchers.IO) {
            val name = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                if (it.moveToFirst()) it.getString(0) else null
            } ?: throw RemoteFailure("无法读取附件名称。")
            if (name.length !in 1..255 || name.any { it == '/' || it == '\\' || it.isISOControl() }) {
                throw RemoteFailure("附件名称无效。")
            }
            val mime = when (name.substringAfterLast('.').lowercase()) {
                "png" -> "image/png"
                "jpg", "jpeg" -> "image/jpeg"
                "webp" -> "image/webp"
                "pdf" -> "application/pdf"
                "txt" -> "text/plain"
                "md", "markdown" -> "text/markdown"
                else -> throw RemoteFailure("仅支持 PNG、JPEG、WebP、PDF、TXT 和 Markdown。")
            }
            val source = resolver.openInputStream(uri) ?: throw RemoteFailure("无法打开附件。")
            var size = 0
            source.use { input ->
                cached.outputStream().use { output ->
                    val buffer = ByteArray(attachmentChunk)
                    while (true) {
                        val read = input.read(buffer)
                        if (read < 0) break
                        size += read
                        if (size > maxAttachment) throw RemoteFailure("单个附件最多 20 MiB。")
                        output.write(buffer, 0, read)
                    }
                }
            }
            if (size == 0) throw RemoteFailure("无法上传空文件。")
            PeerAttachment(id, name, mime, size)
        }
        withContext(Dispatchers.IO) {
            DataInputStream(cached.inputStream()).use { input ->
                var offset = 0
                while (offset < metadata.size) {
                    val bytes = ByteArray(minOf(attachmentChunk, metadata.size - offset))
                    input.readFully(bytes)
                    val next = offset + bytes.size
                    started = true
                    attachmentTransfer("upload", workspaceId, sessionId, id, offset) {
                        put("attachment", metadata.encode())
                        put("data", Base64.encodeToString(bytes, Base64.NO_WRAP))
                        put("final", next == metadata.size)
                    }
                    offset = next
                    withContext(Dispatchers.Main) { progress(offset * 100 / metadata.size) }
                }
            }
        }
        return metadata
    } catch (reason: Exception) {
        if (started && reason !is kotlinx.coroutines.CancellationException) {
            try { deleteAttachment(workspaceId, sessionId, id) }
            catch (cleanup: Exception) {
                if (cleanup is kotlinx.coroutines.CancellationException) throw cleanup
                reason.addSuppressed(cleanup)
            }
        }
        throw reason
    } finally { cached.delete() }
}

internal suspend fun PeerWorkbench.deleteAttachment(workspaceId: String, sessionId: String, id: String) {
    attachmentTransfer("delete", workspaceId, sessionId, id, 0) {}
}

internal suspend fun PeerWorkbench.attachmentThumbnail(workspaceId: String, sessionId: String, id: String): Bitmap =
    withContext(Dispatchers.IO) {
        val result = attachmentTransfer("thumbnail", workspaceId, sessionId, id, 0) {}
        val image = result.optionalString("data") ?: throw RemoteFailure("远端未提供图片预览。")
        val bytes = Base64.decode(image, Base64.NO_WRAP)
        val dimensions = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size, dimensions)
        if (dimensions.outWidth !in 1..1600 || dimensions.outHeight !in 1..1600) {
            throw RemoteFailure("远端图片预览尺寸无效。")
        }
        BitmapFactory.decodeByteArray(bytes, 0, bytes.size) ?: throw RemoteFailure("无法解码远端图片预览。")
    }

internal suspend fun PeerWorkbench.attachmentTransfer(
    operation: String, workspaceId: String, sessionId: String, id: String, offset: Int, extra: JSONObject.() -> Unit,
): JSONObject {
    val requestId = uuid()
    val result = workspaceCall("session.attachment", sessionId, requestId) {
        put("attachment", json("requestId" to requestId, "workspaceId" to workspaceId, "operation" to operation,
            "attachmentId" to id, "offset" to offset).apply(extra))
    }.getJSONObject("attachmentResult")
    if (!result.getString("requestId").equals(requestId, ignoreCase = true)) throw RemoteFailure("附件回执与请求不匹配。")
    if (result.getString("status") != "ok") throw RemoteFailure(result.optionalString("message") ?: "远端附件操作失败。")
    return result
}
