package com.bilibeats.app

import android.content.ContentResolver
import android.content.Context
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.provider.OpenableColumns
import java.io.File
import java.security.MessageDigest
import java.util.UUID

/// Songs from the phone's own storage (设置 → 导入本地歌曲, or a file opened
/// with BiliBeats): each one copied into the app's audio folder, where the
/// library keeps it like a download. The Dart side (LocalSongs) names the
/// copy after its content and adds it to the library.
object LocalAudio {
    /// Larger than any song; a film's soundtrack would be one, not a song.
    private const val MAX_BYTES = 1L shl 30

    /// Album art is shown at phone size: a larger picture is left out.
    private const val MAX_PICTURE_BYTES = 4 shl 20

    private fun audioDir(context: Context): File =
        File(context.getDir("flutter", Context.MODE_PRIVATE), "bilibeat_audio")
            .apply { mkdirs() }

    /// Copies [uri] into the audio folder and reads its tags. The copy is a
    /// `.part` file: a launch clears one only after a week, so a song opened
    /// as the app starts is not swept away before the library takes it. On
    /// failure the map holds only `error` and `name`.
    fun copy(context: Context, uri: Uri): Map<String, Any?> {
        // The sender must share a content URI with a read grant or a public
        // provider. A file URI would be opened with this app's permissions.
        if (uri.scheme != ContentResolver.SCHEME_CONTENT) {
            return failure(null, "unsupported URI")
        }
        val name = displayName(context, uri)
        val target = File(audioDir(context), "incoming_${UUID.randomUUID()}.part")
        var keepFile = false
        try {
            val digest = MessageDigest.getInstance("SHA-1")
            var size = 0L
            val input = context.contentResolver.openInputStream(uri)
                ?: return failure(name, "unreadable")
            input.use { source ->
                target.outputStream().use { sink ->
                    val buffer = ByteArray(1 shl 16)
                    while (true) {
                        val read = source.read(buffer)
                        if (read < 0) break
                        size += read
                        if (size > MAX_BYTES) {
                            return failure(name, "too large")
                        }
                        digest.update(buffer, 0, read)
                        sink.write(buffer, 0, read)
                    }
                }
            }
            if (size == 0L) {
                return failure(name, "empty")
            }
            val retriever = MediaMetadataRetriever()
            try {
                retriever.setDataSource(target.path)
                fun tag(key: Int) = retriever.extractMetadata(key)?.trim()?.ifEmpty { null }
                if (tag(MediaMetadataRetriever.METADATA_KEY_HAS_AUDIO) != "yes") {
                    return failure(name, "not audio")
                }
                val picture = try {
                    retriever.embeddedPicture?.takeIf {
                        it.isNotEmpty() && it.size <= MAX_PICTURE_BYTES
                    }
                } catch (_: Throwable) {
                    null
                }
                val durationMs = tag(MediaMetadataRetriever.METADATA_KEY_DURATION)
                    ?.toLongOrNull()
                    ?.takeIf { it >= 0L }
                keepFile = true
                return mapOf(
                    "path" to target.path,
                    "hash" to digest.digest().joinToString("") { "%02x".format(it) },
                    "name" to name,
                    "title" to tag(MediaMetadataRetriever.METADATA_KEY_TITLE),
                    "artist" to (
                        tag(MediaMetadataRetriever.METADATA_KEY_ARTIST)
                            ?: tag(MediaMetadataRetriever.METADATA_KEY_ALBUMARTIST)
                        ),
                    "album" to tag(MediaMetadataRetriever.METADATA_KEY_ALBUM),
                    "durationMs" to durationMs,
                    "picture" to picture,
                )
            } finally {
                try {
                    retriever.release()
                } catch (_: Throwable) {
                }
            }
        } catch (t: Throwable) {
            return failure(name, t.javaClass.simpleName.ifEmpty { "error" })
        } finally {
            if (!keepFile) {
                try {
                    target.delete()
                } catch (_: Throwable) {
                }
            }
        }
    }

    private fun failure(name: String?, reason: String): Map<String, Any?> =
        mapOf("error" to reason, "name" to name)

    private fun displayName(context: Context, uri: Uri): String? {
        try {
            context.contentResolver.query(
                uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null,
            )?.use { cursor ->
                val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (index >= 0 && cursor.moveToFirst()) {
                    val name = cursor.getString(index)
                    if (!name.isNullOrBlank()) return name
                }
            }
        } catch (_: Throwable) {
        }
        return uri.lastPathSegment?.substringAfterLast('/')
    }
}
