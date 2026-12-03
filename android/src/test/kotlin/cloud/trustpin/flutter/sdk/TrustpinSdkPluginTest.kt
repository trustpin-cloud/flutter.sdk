package cloud.trustpin.flutter.sdk

import android.content.Context
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.BinaryMessenger.TaskQueue
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlin.test.Test
import kotlin.test.assertNull
import kotlin.test.assertSame
import org.mockito.Mockito.doReturn
import org.mockito.Mockito.mock
import org.mockito.Mockito.verify

internal class TrustPinSDKPluginTest {

    @Test
    fun onAttachedToEngine_capturesApplicationContext() {
        val plugin = TrustPinSDKPlugin()
        val context = mock(Context::class.java)
        val binding = newBinding(context)

        plugin.onAttachedToEngine(binding)

        assertSame(
            context,
            plugin.applicationContext,
            "Plugin must capture the FlutterPluginBinding.applicationContext " +
                "so handleSetup can chain TrustPinConfiguration.withAndroidStorage(...)."
        )
    }

    @Test
    fun onDetachedFromEngine_clearsApplicationContext() {
        val plugin = TrustPinSDKPlugin()
        val context = mock(Context::class.java)
        val binding = newBinding(context)
        plugin.onAttachedToEngine(binding)

        plugin.onDetachedFromEngine(binding)

        assertNull(
            plugin.applicationContext,
            "Plugin must release the application Context on detach to avoid " +
                "outliving the FlutterEngine."
        )
    }

    /**
     * 8.0.0 removed `verify` and `fetchCertificate` from the native SDKs and
     * from this plugin (AM-230): the channel must answer both as not
     * implemented, before reading any argument.
     */
    @Test
    fun verifyAndFetchCertificateAreNotImplemented() {
        val plugin = TrustPinSDKPlugin()
        for (method in listOf("verify", "fetchCertificate")) {
            val result = mock(MethodChannel.Result::class.java)

            plugin.onMethodCall(MethodCall(method, emptyMap<String, Any>()), result)

            verify(result).notImplemented()
        }
    }

    private fun newBinding(context: Context): FlutterPlugin.FlutterPluginBinding {
        val messenger = mock(BinaryMessenger::class.java)
        val taskQueue = mock(TaskQueue::class.java)
        doReturn(taskQueue).`when`(messenger).makeBackgroundTaskQueue()
        val binding = mock(FlutterPlugin.FlutterPluginBinding::class.java)
        doReturn(context).`when`(binding).applicationContext
        doReturn(messenger).`when`(binding).binaryMessenger
        return binding
    }
}
