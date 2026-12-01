package com.androidbridge.shared

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import java.io.File
import java.io.FileNotFoundException

/**
 * Zero-dependency internal ContentProvider serving inbound clipboard PNGs strictly
 * confined to `<cacheDir>/clipboard/` so Mac screenshots never pollute MediaStore/Gallery.
 */
class ClipboardCacheProvider : ContentProvider() {

    companion object {
        const val AUTHORITY = "com.androidbridge.clipboardprovider"
        private const val SUBDIR = "clipboard"
        private const val MAX_AGE_MS = 30 * 60_000L
        private const val MAX_FILES = 3

        fun cacheDir(context: Context): File =
            File(context.applicationContext.cacheDir, SUBDIR).apply { mkdirs() }

        fun uriFor(fileName: String): Uri =
            Uri.parse("content://$AUTHORITY/$fileName")

        fun pruneCache(context: Context) {
            val dir = cacheDir(context)
            val cutoff = System.currentTimeMillis() - MAX_AGE_MS
            val files = dir.listFiles()?.filter { it.isFile }?.sortedByDescending { it.lastModified() } ?: return
            files.forEachIndexed { idx, f ->
                if (idx >= MAX_FILES || f.lastModified() < cutoff) {
                    try {
                        f.delete()
                    } catch (_: Throwable) {
                    }
                }
            }
        }
    }

    override fun onCreate(): Boolean = true

    private fun resolveConfined(uri: Uri): File? {
        val ctx = context ?: return null
        val leaf = uri.lastPathSegment?.takeIf { it.isNotBlank() && it != "." && it != ".." && !it.contains('/') && !it.contains('\\') && !it.contains('\u0000') }
            ?: return null
        val root = cacheDir(ctx).canonicalFile
        val target = File(root, leaf).canonicalFile
        if (!target.path.startsWith("${root.path}/")) return null
        return target
    }

    override fun getType(uri: Uri): String = "image/png"

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?,
    ): Cursor? {
        val file = resolveConfined(uri)?.takeIf { it.exists() && it.isFile } ?: return null
        val cols = projection ?: arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        val cursor = MatrixCursor(cols, 1)
        val row = Array<Any?>(cols.size) { i ->
            when (cols[i]) {
                OpenableColumns.DISPLAY_NAME -> file.name
                OpenableColumns.SIZE -> file.length()
                else -> null
            }
        }
        cursor.addRow(row)
        return cursor
    }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") throw SecurityException("Read-only provider")
        val file = resolveConfined(uri)?.takeIf { it.exists() && it.isFile }
            ?: throw FileNotFoundException("Clipboard image not found")
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = 0
}
