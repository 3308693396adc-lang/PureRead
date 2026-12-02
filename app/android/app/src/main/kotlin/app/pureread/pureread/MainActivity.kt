package app.pureread.pureread

import android.app.ActivityManager
import android.content.ComponentCallbacks2
import android.content.Context
import android.os.Build
import android.os.Bundle
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import android.view.Display
import androidx.core.view.WindowCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class MainActivity : FlutterActivity() {
    private var systemChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        MethodChannel(
            messenger,
            "app.pureread/secrets",
            StandardMethodCodec.INSTANCE,
            messenger.makeBackgroundTaskQueue(),
        ).setMethodCallHandler { call, result ->
            try {
                val key = call.argument<String>("key")?.trim().takeIf { !it.isNullOrEmpty() } ?: "api"
                when (call.method) {
                    "read" -> result.success(readSecret(key))
                    "write" -> {
                        writeSecret(call.argument<String>("value") ?: "", key)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (error: Exception) {
                result.error("secret", error.message, null)
            }
        }

        val sysChannel = MethodChannel(messenger, "app.pureread/system")
        systemChannel = sysChannel
        sysChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "isLowRamDevice" -> {
                    val manager = getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
                    result.success(manager.isLowRamDevice)
                }
                "displayInfo" -> {
                    val screen = currentDisplay()
                    result.success(
                        mapOf(
                            "currentHz" to (screen?.refreshRate?.toDouble() ?: 60.0),
                            "supportedHz" to (screen?.supportedModes?.map { it.refreshRate.toDouble() }?.distinct() ?: emptyList<Double>()),
                            "requestedMode" to window.attributes.preferredDisplayModeId,
                        )
                    )
                }
                else -> result.notImplemented()
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        WindowCompat.setDecorFitsSystemWindows(window, false)
        applyPreferredHighRefreshRate()
    }

    override fun onResume() {
        super.onResume()
        applyPreferredHighRefreshRate()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) {
            applyPreferredHighRefreshRate()
        }
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (level >= ComponentCallbacks2.TRIM_MEMORY_RUNNING_MODERATE ||
            level == ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN
        ) {
            runOnUiThread {
                try {
                    systemChannel?.invokeMethod("onTrimMemory", level)
                } catch (_: Exception) {
                }
            }
        }
    }

    private fun currentDisplay(): Display? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            this.display
        } else {
            @Suppress("DEPRECATION")
            windowManager.defaultDisplay
        }
    }

    private fun applyPreferredHighRefreshRate() {
        // Supports 120Hz–185Hz peak displays without forcing continuous idle redraws.
        val screen = currentDisplay() ?: return
        val current = screen.mode ?: return
        val best = screen.supportedModes
            .filter {
                it.physicalWidth == current.physicalWidth &&
                    it.physicalHeight == current.physicalHeight
            }
            .maxByOrNull { it.refreshRate }
            ?: screen.supportedModes.maxByOrNull { it.refreshRate }
        if (best != null && best.refreshRate > 60f) {
            val attrs = window.attributes
            if (attrs.preferredDisplayModeId != best.modeId ||
                attrs.preferredRefreshRate != best.refreshRate
            ) {
                attrs.preferredDisplayModeId = best.modeId
                attrs.preferredRefreshRate = best.refreshRate
                window.attributes = attrs
            }
        }
    }

    override fun onDestroy() {
        systemChannel = null
        super.onDestroy()
    }

    private fun prefs() = getSharedPreferences("pureread_secrets", Context.MODE_PRIVATE)

    private fun secretKey(): SecretKey {
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val existing = keyStore.getKey(KEY_ALIAS, null) as? SecretKey
        if (existing != null) return existing
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        val spec = KeyGenParameterSpec.Builder(
            KEY_ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setRandomizedEncryptionRequired(true)
            .build()
        generator.init(spec)
        return generator.generateKey()
    }

    private fun readSecret(key: String = "api"): String? {
        val stored = prefs().getString(key, null) ?: return null
        val combined = Base64.decode(stored, Base64.NO_WRAP)
        if (combined.size <= 12) return null
        val iv = combined.copyOfRange(0, 12)
        val cipherText = combined.copyOfRange(12, combined.size)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, secretKey(), GCMParameterSpec(128, iv))
        return cipher.doFinal(cipherText).toString(Charsets.UTF_8)
    }

    private fun writeSecret(value: String, key: String = "api") {
        if (value.isEmpty()) {
            prefs().edit().remove(key).apply()
            return
        }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, secretKey())
        val iv = cipher.iv
        val encrypted = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
        val combined = ByteArray(iv.size + encrypted.size)
        System.arraycopy(iv, 0, combined, 0, iv.size)
        System.arraycopy(encrypted, 0, combined, iv.size, encrypted.size)
        prefs().edit().putString(key, Base64.encodeToString(combined, Base64.NO_WRAP)).apply()
    }

    companion object {
        private const val KEY_ALIAS = "pureread_deepseek"
    }
}
