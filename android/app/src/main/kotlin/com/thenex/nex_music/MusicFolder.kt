package com.thenex.nex_music

import android.Manifest
import android.content.ContentValues
import android.content.Context
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import androidx.annotation.RequiresApi
import java.io.File
import java.security.MessageDigest

/**
 * Keeps finished downloads in the shared Music/nexMusic folder, where file
 * managers and other music players can see them.
 *
 * Android 11+ saves through MediaStore and needs no permission; the app can
 * still read and delete the files it created there by path. Android 10 and
 * older write the file directly, which needs storage permission (and, on
 * Android 10, the legacy storage flag in the manifest).
 */
object MusicFolder {
    private const val FOLDER = "nexMusic"

    /** Whether downloads can be saved there without asking the listener. */
    fun ready(context: Context): Boolean =
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.R ||
            context.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) ==
            PackageManager.PERMISSION_GRANTED

    /** Copies [source] into Music/nexMusic as [name] and returns the new file's path. */
    fun save(context: Context, source: File, name: String, mime: String): String {
        require(source.isFile && source.length() > 0) { "The downloaded file is missing." }
        val existing = File(publicFolder(), name)
        // The same song saved earlier is reused rather than copied again.
        if (existing.isFile && existing.length() == source.length() && digest(existing).contentEquals(digest(source))) return existing.absolutePath
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            saveWithMediaStore(context, source, name, mime)
        } else {
            saveDirectly(context, source, name, mime)
        }
    }

    private fun digest(file: File): ByteArray {
        val hash = MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(256 * 1024)
            while (true) {
                val count = input.read(buffer)
                if (count < 0) break
                hash.update(buffer, 0, count)
            }
        }
        return hash.digest()
    }

    @Suppress("DEPRECATION")
    private fun publicFolder(): File =
        File(Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_MUSIC), FOLDER)

    @RequiresApi(Build.VERSION_CODES.R)
    private fun saveWithMediaStore(context: Context, source: File, name: String, mime: String): String {
        val resolver = context.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
            put(MediaStore.MediaColumns.MIME_TYPE, mime)
            put(MediaStore.MediaColumns.RELATIVE_PATH, "${Environment.DIRECTORY_MUSIC}/$FOLDER")
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = resolver.insert(
            MediaStore.Audio.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY),
            values,
        ) ?: error("The Music folder is not available.")
        try {
            val output = resolver.openOutputStream(uri) ?: error("The song file could not be created.")
            output.use { target -> source.inputStream().use { it.copyTo(target, 256 * 1024) } }
            resolver.update(
                uri,
                ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) },
                null,
                null,
            )
        } catch (error: Exception) {
            resolver.delete(uri, null, null)
            throw error
        }
        return pathOf(context, uri) ?: error("The saved song could not be found.")
    }

    /** The file path MediaStore gave [uri], which may carry a " (1)" suffix. */
    @RequiresApi(Build.VERSION_CODES.R)
    private fun pathOf(context: Context, uri: Uri): String? {
        @Suppress("DEPRECATION")
        val columns = arrayOf(
            MediaStore.MediaColumns.DATA,
            MediaStore.MediaColumns.RELATIVE_PATH,
            MediaStore.MediaColumns.DISPLAY_NAME,
        )
        context.contentResolver.query(uri, columns, null, null, null)?.use { cursor ->
            if (!cursor.moveToFirst()) return null
            val data = cursor.getString(0)
            if (!data.isNullOrEmpty()) return data
            val relative = cursor.getString(1) ?: return null
            val name = cursor.getString(2) ?: return null
            @Suppress("DEPRECATION")
            return File(File(Environment.getExternalStorageDirectory(), relative), name).absolutePath
        }
        return null
    }

    private fun saveDirectly(context: Context, source: File, name: String, mime: String): String {
        check(ready(context)) { "Storage permission is needed to save songs in Music." }
        val folder = publicFolder().apply { mkdirs() }
        check(folder.isDirectory) { "The Music folder could not be created." }
        val target = freeName(folder, name)
        try {
            source.copyTo(target)
        } catch (error: Exception) {
            target.delete()
            throw error
        }
        MediaScannerConnection.scanFile(context, arrayOf(target.absolutePath), arrayOf(mime), null)
        return target.absolutePath
    }

    /** [name] in [folder], or "name (1)", "name (2)", … when it is taken. */
    private fun freeName(folder: File, name: String): File {
        val base = name.substringBeforeLast('.')
        val extension = name.substringAfterLast('.', "")
        var candidate = File(folder, name)
        var copy = 1
        while (candidate.exists()) {
            val numbered = if (extension.isEmpty()) "$base ($copy)" else "$base ($copy).$extension"
            candidate = File(folder, numbered)
            copy++
        }
        return candidate
    }
}
