package org.slion.eh2pdf

import android.content.Context
import android.webkit.CookieManager
import android.webkit.WebStorage
import android.webkit.WebViewDatabase
import androidx.webkit.CookieManagerCompat
import androidx.webkit.WebStorageCompat
import androidx.webkit.WebViewFeature
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

internal fun registerLoginBrowser(engine: FlutterEngine, context: Context) {
    MethodChannel(engine.dartExecutor.binaryMessenger, "org.slion.eh2pdf/login_browser")
        .setMethodCallHandler { call, result ->
            when (call.method) {
                "reset" -> {
                    WebViewDatabase.getInstance(context).clearHttpAuthUsernamePassword()
                    val storage = WebStorage.getInstance()
                    if (WebViewFeature.isFeatureSupported(WebViewFeature.DELETE_BROWSING_DATA)) {
                        WebStorageCompat.deleteBrowsingData(storage) { result.success(null) }
                    } else {
                        CookieManager.getInstance().removeAllCookies {
                            CookieManager.getInstance().flush()
                            storage.deleteAllData()
                            storage.getOrigins { origins ->
                                if (origins.isNullOrEmpty()) result.success(null)
                                else result.error("web_storage", "WebView storage is still in use", null)
                            }
                        }
                    }
                }
                "cookies" -> {
                    val url = call.arguments as String
                    val cookies = CookieManager.getInstance()
                    val details = if (WebViewFeature.isFeatureSupported(WebViewFeature.GET_COOKIE_INFO)) {
                        try {
                            CookieManagerCompat.getCookieInfo(cookies, url)
                        } catch (_: RuntimeException) {
                            emptyList<String>()
                        }
                    } else emptyList<String>()
                    // Some WebView providers return an incomplete attribute list.
                    // Dart fills missing names from the request header for this URL.
                    val header = try {
                        cookies.getCookie(url)
                    } catch (_: RuntimeException) {
                        null
                    }
                    result.success(mapOf("details" to details, "header" to header))
                }
                else -> result.notImplemented()
            }
        }
}
