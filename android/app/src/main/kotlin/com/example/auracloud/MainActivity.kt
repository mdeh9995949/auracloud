package com.example.auracloud

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.Settings
import android.provider.OpenableColumns
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

// local_auth (biometrics) requires a FragmentActivity.
// The rest receives files other apps share to AuraCloud.
class MainActivity : FlutterFragmentActivity() {
    private var channel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "auracloud/share")
        channel?.setMethodCallHandler { call, result ->
            if (call.method == "take") {
                val uris = takeSharedUris()
                Thread {
                    val files = copyToCache(uris)
                    runOnUiThread { result.success(files) }
                }.start()
            } else if (call.method == "keepOn") {
                // the screen must not sleep in the middle of a video
                val flag = android.view.WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
                if (call.arguments == true) window.addFlags(flag) else window.clearFlags(flag)
                result.success(null)
            } else if (call.method == "allFiles") {
                // WhatsApp's voice notes and documents are only readable with "All files access".
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R || Environment.isExternalStorageManager()) {
                    result.success(true)
                } else {
                    startActivity(Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, Uri.parse("package:$packageName")))
                    result.success(false)
                }
            } else {
                result.notImplemented()
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        channel?.invokeMethod("shared", null)
    }

    /** The shared items, handed out only once. */
    @Suppress("DEPRECATION")
    private fun takeSharedUris(): List<Uri> {
        val current = intent ?: return emptyList()
        if (current.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return emptyList()
        val uris: List<Uri> = when (current.action) {
            Intent.ACTION_SEND -> listOfNotNull(current.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))
            Intent.ACTION_SEND_MULTIPLE ->
                current.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)?.toList() ?: emptyList()
            else -> return emptyList()
        }
        setIntent(Intent(Intent.ACTION_MAIN))
        // Only content:// links: a file path could point at this app's own private data.
        return uris.filter { it.scheme == "content" }
    }

    /** Copies each item into the app cache and returns the paths. */
    private fun copyToCache(uris: List<Uri>): List<String> {
        val root = File(cacheDir, "incoming/${System.currentTimeMillis()}")
        return uris.mapIndexedNotNull { index, uri ->
            try {
                var name = "shared_$index"
                contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                    if (it.moveToFirst()) name = it.getString(0) ?: name
                }
                name = name.replace('/', '_').replace('\\', '_')
                if (name == "." || name == "..") name = "shared_$index"
                val folder = File(root, "$index").apply { mkdirs() }
                val target = File(folder, name)
                val input = contentResolver.openInputStream(uri) ?: return@mapIndexedNotNull null
                input.use { source -> target.outputStream().use { source.copyTo(it) } }
                target.absolutePath
            } catch (e: Exception) {
                null
            }
        }
    }
}
