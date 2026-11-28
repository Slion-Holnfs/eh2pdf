package org.slion.eh2pdf

import android.app.Activity
import android.app.ActivityManager
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.provider.DocumentsContract
import android.os.Build
import android.os.Environment
import android.os.PersistableBundle
import android.os.storage.StorageManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.io.File
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.ProxySelector
import java.net.URI
import java.util.UUID
import kotlin.concurrent.thread

class MainActivity : FlutterActivity() {
    private var pending: MethodChannel.Result? = null
    private val treeRequest = 8642

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        registerCredentialVault(engine)
        registerLoginBrowser(engine, applicationContext)
        val messenger = engine.dartExecutor.binaryMessenger
        MethodChannel(messenger, "org.slion.eh2pdf/network", StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue()).setMethodCallHandler { call, result ->
            if (call.method != "route") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            try {
                val origin = URI(call.arguments as String)
                val manager = applicationContext.getSystemService(CONNECTIVITY_SERVICE) as ConnectivityManager
                // A process binding takes precedence over the default network
                // for this UID. Other apps may be on a different VPN.
                val network = manager.boundNetworkForProcess ?: manager.activeNetwork
                val vpn = manager.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
                // A failing PAC lookup must not discard this app's VPN route.
                val proxy = try {
                    val route = ProxySelector.getDefault()?.select(origin)?.firstOrNull()
                    val address = route?.address() as? InetSocketAddress
                    if (route != null && address != null && route.type() != Proxy.Type.DIRECT) {
                        URI(if (route.type() == Proxy.Type.SOCKS) "socks5h" else "http", null,
                            address.hostString, address.port, null, null, null).toASCIIString()
                    } else null
                } catch (_: Exception) {
                    null
                }
                result.success(mapOf("network" to "${network?.networkHandle}", "vpn" to vpn, "proxy" to proxy))
            } catch (_: Exception) {
                result.error("network_unavailable", "System route unavailable", null)
            }
        }
        MethodChannel(engine.dartExecutor.binaryMessenger, "org.slion.eh2pdf/device")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "memory" -> {
                        val manager = getSystemService(ACTIVITY_SERVICE) as ActivityManager
                        val memory = ActivityManager.MemoryInfo()
                        manager.getMemoryInfo(memory)
                        result.success(mapOf("totalMiB" to memory.totalMem / (1024 * 1024), "lowRam" to manager.isLowRamDevice))
                    }
                    "storageRoots" -> result.success(storageRoots())
                    "copyPassword" -> {
                        val password = call.arguments as? String
                        if (password.isNullOrEmpty()) {
                            result.error("empty_password", null, null)
                            return@setMethodCallHandler
                        }
                        val clip = ClipData.newPlainText("", password)
                        clip.description.extras = PersistableBundle().apply {
                            putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
                        }
                        try {
                            (getSystemService(CLIPBOARD_SERVICE) as ClipboardManager).setPrimaryClip(clip)
                            result.success(null)
                        } catch (_: RuntimeException) {
                            result.error("clipboard_unavailable", null, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(engine.dartExecutor.binaryMessenger, "org.slion.eh2pdf/local_images")
            .setMethodCallHandler { call, result ->
                if (call.method != "pick") { result.notImplemented(); return@setMethodCallHandler }
                if (pending != null) { result.error("busy", "已有文件夹选择操作", null); return@setMethodCallHandler }
                pending = result
                try {
                    val initial = call.argument<String>("initialDirectory")
                    val volume = if (initial != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        val storage = getSystemService(STORAGE_SERVICE) as StorageManager
                        storage.getStorageVolume(File(initial))
                    } else null
                    val picker = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && volume != null) {
                        volume.createOpenDocumentTreeIntent()
                    } else Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
                    startActivityForResult(picker, treeRequest)
                } catch (e: Exception) { pending = null; result.error("picker", e.message, null) }
            }
    }

    @Suppress("DEPRECATION")
    private fun storageRoots(): List<Map<String, String?>> {
        val storage = getSystemService(STORAGE_SERVICE) as StorageManager
        val roots = linkedMapOf<String, Map<String, String?>>()
        fun add(file: File?, kind: String, volumeName: String? = null) {
            if (file == null || !file.isDirectory || !file.canRead()) return
            val path = file.absolutePath
            roots[path] = mapOf("path" to path, "kind" to kind, "volumeName" to volumeName)
        }
        val primaryName = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            storage.primaryStorageVolume.getDescription(this)
        } else null
        add(Environment.getExternalStorageDirectory(), "shared", primaryName)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            for (volume in storage.storageVolumes) {
                add(volume.directory, "shared", volume.getDescription(this))
            }
        }
        for (file in getExternalFilesDirs(null).filterNotNull()) {
            val volumeName = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                storage.getStorageVolume(file)?.getDescription(this)
            } else null
            add(file, "externalApp", volumeName)
        }
        add(filesDir, "internalApp")
        return roots.values.toList()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != treeRequest) return
        val result = pending ?: return
        pending = null
        val tree = data?.data
        if (resultCode != Activity.RESULT_OK || tree == null) { result.success(null); return }
        // SAF providers may have no filesystem path. Stage read-only copies in app storage.
        thread {
            val staging = File(filesDir, "eh2pdf-imports/${UUID.randomUUID()}")
            try {
                val id = DocumentsContract.getTreeDocumentId(tree)
                val root = DocumentsContract.buildDocumentUriUsingTree(tree, id)
                val name = contentResolver.query(root, arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME), null, null, null)?.use {
                    if (it.moveToFirst()) it.getString(0) else null
                }
                fun safe(value: String?) = value?.replace('/', '_')?.replace('\\', '_')?.takeIf { it.isNotBlank() && it != "." && it != ".." }
                val dir = File(staging, safe(name) ?: safe(id.substringAfterLast(':').substringAfterLast('/')) ?: "图片")
                check(dir.mkdirs())
                val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, id)
                val projection = arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID, DocumentsContract.Document.COLUMN_DISPLAY_NAME, DocumentsContract.Document.COLUMN_MIME_TYPE)
                val extensions = setOf("png","jpg","jpeg","webp","gif","bmp","tif","tiff")
                var imageCount = 0
                checkNotNull(contentResolver.query(children, projection, null, null, null)).use { rows ->
                    while (rows.moveToNext()) {
                        val filename = safe(rows.getString(1)) ?: continue
                        if (rows.getString(2) == DocumentsContract.Document.MIME_TYPE_DIR) continue
                        val metadata = filename.equals("ComicInfo.xml", ignoreCase = true)
                        if (!metadata && filename.substringAfterLast('.', "").lowercase() !in extensions) continue
                        val file = File(dir, filename)
                        if (!file.createNewFile()) {
                            if (metadata) continue
                            error("图片文件名重复：$filename")
                        }
                        val uri = DocumentsContract.buildDocumentUriUsingTree(tree, rows.getString(0))
                        try {
                            checkNotNull(contentResolver.openInputStream(uri)).use { input ->
                                file.outputStream().use { input.copyTo(it) }
                            }
                            if (!metadata) imageCount++
                        } catch (e: Exception) {
                            if (!metadata) throw e
                            file.delete()
                            android.util.Log.w("EH2PDF", "ComicInfo.xml: ${e.javaClass.simpleName}")
                        }
                    }
                }
                check(imageCount > 0) { "文件夹内没有支持的图片" }
                runOnUiThread { result.success(dir.absolutePath) }
            } catch (e: Exception) {
                staging.deleteRecursively()
                runOnUiThread { result.error("read_folder", e.message, null) }
            }
        }
    }
}
