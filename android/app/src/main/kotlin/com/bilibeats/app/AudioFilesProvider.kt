package com.bilibeats.app

import android.content.Context
import android.database.Cursor
import android.database.MatrixCursor
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.provider.DocumentsContract.Root
import android.provider.DocumentsProvider
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileNotFoundException

/// The downloaded songs, shown in the system Files app (and any app that
/// opens documents) as a "BiliBeats" location: one read-only folder of
/// audio files named after the songs. Copy, share or open them from there.
///
/// The audio itself stays where the app keeps it (`app_flutter/
/// bilibeat_audio/audio_<id>.m4a`, private storage no file manager can
/// reach); nothing is copied. Read-only on purpose: a file deleted or
/// replaced behind the app's back would leave a song in the library that
/// no longer plays.
class AudioFilesProvider : DocumentsProvider() {
    companion object {
        const val ROOT_ID = "bilibeats"
        const val FOLDER_ID = "audio"
        private const val FILE_PREFIX = "audio/"

        fun authority(context: Context) = "${context.packageName}.audiofiles"

        private val cacheLock = Any()
        private var namesStamp: Pair<Long, Long>? = null
        private var namesCache: Map<String, String> = emptyMap()

        /// Tells a Files app showing the folder to list it again: a song
        /// was downloaded, deleted or renamed.
        fun notifyChanged(context: Context) {
            synchronized(cacheLock) {
                namesStamp = null
            }
            context.contentResolver.notifyChange(
                DocumentsContract.buildChildDocumentsUri(authority(context), FOLDER_ID),
                null,
            )
        }

        /// The document standing for the song [id].
        fun documentIdOf(id: String) = FILE_PREFIX + id

        /// Whether [id] is a downloaded song, with a file to open.
        fun isSong(context: Context, id: String): Boolean = readyFile(audioDir(context), id) != null

        private fun audioDir(context: Context): File =
            File(context.getDir("flutter", Context.MODE_PRIVATE), "bilibeat_audio")

        private fun readyFile(dir: File, id: String): File? {
            if (!SAFE_ID.matches(id)) return null
            val file = File(dir, "audio_$id.m4a")
            return file.takeIf { it.isFile && File(dir, "audio_$id.ready").isFile }
        }

        private val ROOT_COLUMNS = arrayOf(
            Root.COLUMN_ROOT_ID,
            Root.COLUMN_FLAGS,
            Root.COLUMN_TITLE,
            Root.COLUMN_DOCUMENT_ID,
            Root.COLUMN_ICON,
        )
        private val DOCUMENT_COLUMNS = arrayOf(
            Document.COLUMN_DOCUMENT_ID,
            Document.COLUMN_DISPLAY_NAME,
            Document.COLUMN_MIME_TYPE,
            Document.COLUMN_SIZE,
            Document.COLUMN_LAST_MODIFIED,
            Document.COLUMN_FLAGS,
        )
        private val SAFE_ID = Regex("^[A-Za-z0-9_-]{1,80}$")
        private val UNSAFE_NAME_CHARS = Regex("[\\\\/:*?\"<>|\\x00-\\x1f]")
    }

    override fun onCreate(): Boolean = true

    private fun docs(): File = context!!.getDir("flutter", Context.MODE_PRIVATE)

    private fun audioDir(): File = audioDir(requireNotNull(context))

    /// Downloaded songs: an `.m4a` with its `.ready` marker (a partial or
    /// unverified file is not one), by track id.
    private fun songs(): List<Triple<String, File, Long>> {
        val dir = audioDir()
        val files = dir.listFiles() ?: return emptyList()
        // One listing answers every "is it whole", not a stat per song.
        val names = files.mapTo(HashSet()) { it.name }
        val ready = ArrayList<Triple<String, File, Long>>()
        for (file in files) {
            val name = file.name
            if (!name.startsWith("audio_") || !name.endsWith(".m4a")) continue
            val id = name.removePrefix("audio_").removeSuffix(".m4a")
            if (!SAFE_ID.matches(id)) continue
            if ("audio_$id.ready" !in names) continue
            // Snapshot lastModified before sorting so concurrent writes cannot
            // mutate keys mid-TimSort.
            ready.add(Triple(id, file, file.lastModified()))
        }
        ready.sortByDescending { it.third }
        return ready
    }

    /// "歌名 - 歌手" for each song the library has named, else the video's
    /// title — read from the library file, re-read when it changes.
    private fun names(): Map<String, String> = synchronized(cacheLock) {
        val file = File(docs(), "bilibeat_downloaded.json")
        val exists = file.exists()
        val stamp = if (exists) file.lastModified() to file.length() else 0L to 0L
        if (stamp == namesStamp) return namesCache
        val names = HashMap<String, String>()
        try {
            if (exists) {
                val text = file.readText()
                // Written in an envelope ({"schema_version", "data"}), or bare
                // by versions before it.
                val list: JSONArray? = if (text.trimStart().startsWith("{")) {
                    JSONObject(text).optJSONArray("data")
                } else {
                    JSONArray(text)
                }
                if (list != null) {
                    for (i in 0 until list.length()) {
                        val track = list.optJSONObject(i) ?: continue
                        val id = track.optString("id")
                        val title = track.optString("title").trim()
                        if (id.isEmpty() || title.isEmpty()) continue
                        val artist = track.optString("uploader").trim()
                        val named = track.optBoolean("named") ||
                            title != track.optString("rawTitle").trim()
                        names[id] =
                            if (named && artist.isNotEmpty()) "$title - $artist" else title
                    }
                }
            }
            namesStamp = stamp
            namesCache = names
            return names
        } catch (_: Exception) {
            // Unreadable right now (mid-write): retry on next call.
            return namesCache
        }
    }

    /// What kind of audio each song is, by id: a download is always
    /// MPEG-4, a song imported from the phone whatever it was (it is kept
    /// under the same `.m4a` name; players go by the content).
    private val kinds = HashMap<String, Pair<Pair<Long, Long>, Pair<String, String>>>()

    @Synchronized
    private fun kindOf(
        id: String,
        file: File,
        modified: Long = file.lastModified(),
        length: Long = file.length(),
    ): Pair<String, String> {
        val stamp = modified to length
        kinds[id]?.let { (cachedStamp, kind) ->
            if (cachedStamp == stamp) return kind
        }
        val head = ByteArray(12)
        val read = try {
            file.inputStream().use { it.read(head) }
        } catch (_: Exception) {
            -1
        }
        if (read < 0) return "m4a" to "audio/mp4"
        fun at(offset: Int, text: String) = read >= offset + text.length &&
            String(head, offset, text.length, Charsets.ISO_8859_1) == text
        val syncFrame = read >= 2 && head[0] == 0xFF.toByte()
        val kind = when {
            at(4, "ftyp") -> "m4a" to "audio/mp4"
            syncFrame && (head[1].toInt() and 0xF6) == 0xF0 -> "aac" to "audio/aac"
            at(0, "ID3") ||
                (syncFrame && (head[1].toInt() and 0xE0) == 0xE0) -> "mp3" to "audio/mpeg"
            at(0, "fLaC") -> "flac" to "audio/flac"
            at(0, "OggS") -> "ogg" to "audio/ogg"
            at(0, "RIFF") && at(8, "WAVE") -> "wav" to "audio/wav"
            else -> "m4a" to "audio/mp4"
        }
        kinds[id] = stamp to kind
        return kind
    }

    private data class SongRow(
        val id: String,
        val name: String,
        val mimeType: String,
        val length: Long,
        val modified: Long,
    )

    /// Metadata and unique display names in listing order. Looking up one
    /// document only needs to resolve the names that precede it.
    private fun songRows(): Sequence<SongRow> = sequence {
        val names = names()
        val taken = HashSet<String>()
        val nextSuffix = HashMap<String, Int>()
        for ((id, file, modified) in songs()) {
            val length = file.length()
            val (ext, mimeType) = kindOf(id, file, modified, length)
            val base = (names[id] ?: id)
                .replace(UNSAFE_NAME_CHARS, "_")
                .take(120)
                .ifBlank { id }
            var name = "$base.$ext"
            if (!taken.add(name.lowercase())) {
                // Resume at the first suffix that this spelling has not tried.
                val key = "$base (2).$ext".lowercase()
                var suffix = nextSuffix[key] ?: 2
                do {
                    name = "$base ($suffix).$ext"
                    suffix++
                } while (!taken.add(name.lowercase()))
                nextSuffix[key] = suffix
            }
            yield(SongRow(id, name, mimeType, length, modified))
        }
    }

    private fun fileOf(documentId: String): File {
        if (!documentId.startsWith(FILE_PREFIX)) {
            throw FileNotFoundException(documentId)
        }
        val id = documentId.removePrefix(FILE_PREFIX)
        return readyFile(audioDir(), id) ?: throw FileNotFoundException(documentId)
    }

    override fun queryRoots(projection: Array<out String>?): Cursor {
        val cursor = MatrixCursor(projection ?: ROOT_COLUMNS)
        cursor.newRow()
            .add(Root.COLUMN_ROOT_ID, ROOT_ID)
            .add(Root.COLUMN_FLAGS, Root.FLAG_LOCAL_ONLY)
            .add(Root.COLUMN_TITLE, context?.getString(R.string.app_name))
            .add(Root.COLUMN_DOCUMENT_ID, FOLDER_ID)
            .add(Root.COLUMN_ICON, R.mipmap.ic_launcher)
        return cursor
    }

    private fun addFolder(cursor: MatrixCursor) {
        cursor.newRow()
            .add(Document.COLUMN_DOCUMENT_ID, FOLDER_ID)
            .add(Document.COLUMN_DISPLAY_NAME, context?.getString(R.string.app_name))
            .add(Document.COLUMN_MIME_TYPE, Document.MIME_TYPE_DIR)
            .add(Document.COLUMN_SIZE, null)
            .add(Document.COLUMN_LAST_MODIFIED, audioDir().lastModified())
            .add(Document.COLUMN_FLAGS, 0)
    }

    private fun addSong(cursor: MatrixCursor, song: SongRow) {
        cursor.newRow()
            .add(Document.COLUMN_DOCUMENT_ID, documentIdOf(song.id))
            .add(Document.COLUMN_DISPLAY_NAME, song.name)
            .add(Document.COLUMN_MIME_TYPE, song.mimeType)
            .add(Document.COLUMN_SIZE, song.length)
            .add(Document.COLUMN_LAST_MODIFIED, song.modified)
            .add(Document.COLUMN_FLAGS, 0)
    }

    override fun queryDocument(documentId: String, projection: Array<out String>?): Cursor {
        val cursor = MatrixCursor(projection ?: DOCUMENT_COLUMNS)
        if (documentId == FOLDER_ID) {
            addFolder(cursor)
        } else {
            val file = fileOf(documentId)
            val id = documentId.removePrefix(FILE_PREFIX)
            // Named as in the folder listing, duplicates included.
            val song = songRows().firstOrNull { it.id == id } ?: run {
                val length = file.length()
                val modified = file.lastModified()
                val (extension, mimeType) = kindOf(id, file, modified, length)
                SongRow(id, "$id.$extension", mimeType, length, modified)
            }
            addSong(cursor, song)
        }
        return cursor
    }

    override fun getDocumentType(documentId: String): String =
        if (documentId == FOLDER_ID) {
            Document.MIME_TYPE_DIR
        } else {
            val file = fileOf(documentId)
            kindOf(documentId.removePrefix(FILE_PREFIX), file).second
        }

    override fun queryChildDocuments(
        parentDocumentId: String,
        projection: Array<out String>?,
        sortOrder: String?,
    ): Cursor {
        val cursor = MatrixCursor(projection ?: DOCUMENT_COLUMNS)
        if (parentDocumentId != FOLDER_ID) return cursor
        for (song in songRows()) addSong(cursor, song)
        cursor.setNotificationUri(
            context!!.contentResolver,
            DocumentsContract.buildChildDocumentsUri(
                authority(context!!), FOLDER_ID,
            ),
        )
        return cursor
    }

    override fun isChildDocument(parentDocumentId: String, documentId: String): Boolean {
        if (parentDocumentId != FOLDER_ID || !documentId.startsWith(FILE_PREFIX)) return false
        val id = documentId.removePrefix(FILE_PREFIX)
        val ctx = context ?: return false
        return SAFE_ID.matches(id) && isSong(ctx, id)
    }

    override fun openDocument(
        documentId: String,
        mode: String,
        signal: CancellationSignal?,
    ): ParcelFileDescriptor {
        if (mode != "r") throw FileNotFoundException("read-only: $documentId")
        return ParcelFileDescriptor.open(fileOf(documentId), ParcelFileDescriptor.MODE_READ_ONLY)
    }
}
