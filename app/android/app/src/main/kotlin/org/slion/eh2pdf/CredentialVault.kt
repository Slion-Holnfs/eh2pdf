package org.slion.eh2pdf

import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

internal fun registerCredentialVault(engine: FlutterEngine) {
    val alias = "org.slion.eh2pdf.credentials.v1"
    MethodChannel(engine.dartExecutor.binaryMessenger, "org.slion.eh2pdf/vault").setMethodCallHandler { call, result ->
        if (call.method != "wrap" && call.method != "unwrap") {
            result.notImplemented()
            return@setMethodCallHandler
        }
        try {
            val input = call.arguments as ByteArray
            val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            val key = store.getKey(alias, null) as? SecretKey ?: run {
                check(call.method == "wrap")
                KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply {
                    init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                        .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                        .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build())
                }.generateKey()
            }
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            if (call.method == "wrap") {
                require(input.size == 32)
                cipher.init(Cipher.ENCRYPT_MODE, key)
                result.success(cipher.iv + cipher.doFinal(input))
            } else {
                require(input.size == 60)
                cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, input, 0, 12))
                result.success(cipher.doFinal(input, 12, input.size - 12))
            }
        } catch (_: Exception) {
            result.error("vault", "Android Keystore could not unlock the credentials", null)
        }
    }
}
