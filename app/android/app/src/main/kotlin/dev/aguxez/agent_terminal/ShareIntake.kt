package dev.aguxez.agent_terminal

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.util.Log
import android.webkit.MimeTypeMap
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.util.concurrent.Executors

/// What other apps share into Redil. Each share is copied into the app's own
/// files, since the sender's grant ends with the activity, and kept there until
/// Dart says the host holds it.
object ShareIntake {
    private val copier = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private val fresh = mutableSetOf<String>()
    private var channel: MethodChannel? = null
    private var swept = false

    private const val TAG = "redil/share"
    private const val FOLDER = "shared"
    private const val MANIFEST = "item.json"

    /// The most one shared file may weigh before it is not worth copying; the
    /// host's own limits are lower and are applied by Dart.
    private const val COPY_LIMIT = 70L * 1024 * 1024

    fun attach(context: Context, messenger: BinaryMessenger) {
        val app = context.applicationContext
        sweep(app)
        channel = MethodChannel(messenger, "redil/share").also {
            it.setMethodCallHandler { call, result ->
                when (call.method) {
                    "take" -> copier.execute {
                        val items = pending(app)
                        main.post { result.success(items) }
                    }
                    "done" -> {
                        val id = call.arguments as? String
                            ?: return@setMethodCallHandler result.error("share", "no id", null)
                        copier.execute {
                            File(folder(app), File(id).name).deleteRecursively()
                            main.post { result.success(null) }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    fun detach() {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    /// Takes the share in [intent], when it holds one.
    fun take(activity: Activity, intent: Intent) {
        if (intent.action != Intent.ACTION_SEND && intent.action != Intent.ACTION_SEND_MULTIPLE) return
        // Reopened from the recents list: it was taken the first time.
        if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
        val subject = intent.getStringExtra(Intent.EXTRA_SUBJECT)
        val uris = streams(intent)
        if (text.isNullOrBlank() && uris.isEmpty()) return
        val from = sender(activity)
        val app = activity.applicationContext
        val id = "${System.currentTimeMillis()}-${System.nanoTime()}"
        copier.execute {
            val dir = File(folder(app), id)
            if (!dir.mkdirs()) return@execute
            val files = JSONArray()
            var unread = 0
            uris.forEachIndexed { i, uri ->
                val copied = runCatching { copy(app, uri, dir, i) }
                    .onFailure { Log.w(TAG, "could not copy a shared file", it) }
                    .getOrNull()
                if (copied == null) unread++ else files.put(copied)
            }
            val manifest = JSONObject()
                .put("text", text ?: "")
                .put("subject", subject ?: "")
                .put("from", from ?: "")
                .put("unread", unread)
                .put("files", files)
            // Renamed into place, so a share half written is never read.
            val half = File(dir, "$MANIFEST.part")
            half.writeText(manifest.toString())
            if (!half.renameTo(File(dir, MANIFEST))) return@execute
            synchronized(fresh) { fresh.add(id) }
            main.post { channel?.invokeMethod("arrived", null) }
        }
    }

    private fun folder(context: Context) = File(context.filesDir, FOLDER)

    /// Clears what a process that died while copying left behind. Runs before
    /// this process copies anything.
    private fun sweep(context: Context) {
        if (swept) return
        swept = true
        copier.execute {
            folder(context).listFiles()?.forEach { if (!File(it, MANIFEST).exists()) it.deleteRecursively() }
        }
    }

    /// The shares held, oldest first, as the JSON array Dart reads.
    private fun pending(context: Context): String {
        val items = JSONArray()
        (folder(context).listFiles() ?: emptyArray()).sortedBy { it.name }.forEach { dir ->
            val manifest = File(dir, MANIFEST)
            if (!manifest.exists()) return@forEach
            val item = runCatching { JSONObject(manifest.readText()) }.getOrNull() ?: return@forEach
            items.put(item.put("id", dir.name).put("fresh", synchronized(fresh) { fresh.remove(dir.name) }))
        }
        return items.toString()
    }

    @Suppress("DEPRECATION")
    private fun streams(intent: Intent): List<Uri> =
        if (intent.action == Intent.ACTION_SEND_MULTIPLE) {
            intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM).orEmpty()
        } else {
            listOfNotNull(intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
        }

    /// Only content another app handed over: a file path in a share could name
    /// this app's own files.
    private fun copy(context: Context, uri: Uri, dir: File, index: Int): JSONObject? {
        if (uri.scheme != "content" || uri.authority?.startsWith(context.packageName) == true) return null
        val resolver = context.contentResolver
        val mime = resolver.getType(uri) ?: "application/octet-stream"
        var name: String? = null
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { row ->
            if (row.moveToFirst() && !row.isNull(0)) name = row.getString(0)
        }
        val extension = MimeTypeMap.getSingleton().getExtensionFromMimeType(mime) ?: "bin"
        val said = name?.substringAfterLast('/')?.takeLast(120)?.ifBlank { null } ?: "shared.$extension"
        val target = File(dir, "$index")
        var total = 0L
        resolver.openInputStream(uri)?.use { input ->
            target.outputStream().use { output ->
                val buffer = ByteArray(64 * 1024)
                while (true) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    total += read
                    if (total > COPY_LIMIT) break
                    output.write(buffer, 0, read)
                }
            }
        } ?: return null
        if (total > COPY_LIMIT) {
            target.delete()
            return null
        }
        return JSONObject().put("path", target.absolutePath).put("name", said).put("mime", mime)
    }

    /// The sending app by its label, where Android says who it was.
    private fun sender(activity: Activity): String? {
        val referrer = activity.referrer ?: return null
        if (referrer.scheme != "android-app") return null
        val name = referrer.host ?: return null
        if (name == activity.packageName) return null
        return runCatching {
            val packages = activity.packageManager
            @Suppress("DEPRECATION")
            packages.getApplicationLabel(packages.getApplicationInfo(name, 0)).toString()
        }.getOrNull()
    }
}
