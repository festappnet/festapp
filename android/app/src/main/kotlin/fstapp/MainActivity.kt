package fstapp.slunovratopava

import android.os.Build
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import androidx.credentials.CredentialManager
import androidx.credentials.CredentialManagerCallback
import androidx.credentials.GetCredentialRequest
import androidx.credentials.GetCredentialResponse
import androidx.credentials.GetPublicKeyCredentialOption
import androidx.credentials.PublicKeyCredential
import androidx.credentials.exceptions.GetCredentialCancellationException
import androidx.credentials.exceptions.GetCredentialException
import androidx.credentials.exceptions.GetCredentialInterruptedException
import androidx.credentials.exceptions.GetCredentialProviderConfigurationException
import androidx.credentials.exceptions.GetCredentialUnsupportedException
import androidx.credentials.exceptions.NoCredentialException
import androidx.credentials.exceptions.domerrors.SecurityError
import androidx.credentials.exceptions.publickeycredential.GetPublicKeyCredentialDomException
import fstapp.webmailnotifications.registerWebmailNotificationChannel
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private class PasskeyRequest(val result: MethodChannel.Result) {
        val cancellation = CancellationSignal()
        lateinit var timeout: Runnable
    }

    private val passkeyHandler = Handler(Looper.getMainLooper())
    private var passkeyRequest: PasskeyRequest? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        registerWebmailNotificationChannel(this, flutterEngine.dartExecutor.binaryMessenger)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "festapp/passkey")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isAvailable" -> result.success(Build.VERSION.SDK_INT >= Build.VERSION_CODES.P)
                    "getCredential" -> getPasskey(call.arguments as? String, result)
                    else -> result.notImplemented()
                }
            }
    }

    private fun getPasskey(options: String?, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P || options == null || passkeyRequest != null) {
            result.error("passkey_operation_unavailable", null, null)
            return
        }
        val attempt = PasskeyRequest(result)
        attempt.timeout = Runnable { cancelPasskey(attempt, "passkey_timed_out") }
        passkeyRequest = attempt
        // The broker's challenge expires after two minutes. Leave time to send
        // the assertion and discard callbacks from a cancelled attempt.
        passkeyHandler.postDelayed(attempt.timeout, 100_000)
        try {
            val request = GetCredentialRequest(listOf(GetPublicKeyCredentialOption(options)))
            CredentialManager.create(this).getCredentialAsync(
                this, request, attempt.cancellation, mainExecutor,
                object : CredentialManagerCallback<GetCredentialResponse, GetCredentialException> {
                    override fun onResult(response: GetCredentialResponse) {
                        val credential = response.credential as? PublicKeyCredential
                        finishPasskey(attempt) { reply ->
                            if (credential == null) reply.error("passkey_response_invalid", null, null)
                            else reply.success(credential.authenticationResponseJson)
                        }
                    }

                    override fun onError(error: GetCredentialException) {
                        val code = when (error) {
                            is GetCredentialCancellationException -> "passkey_cancelled"
                            is GetCredentialInterruptedException -> "passkey_interrupted"
                            is NoCredentialException -> "passkey_no_credential"
                            is GetCredentialProviderConfigurationException,
                            is GetCredentialUnsupportedException -> "passkey_provider_unavailable"
                            is GetPublicKeyCredentialDomException ->
                                if (error.domError is SecurityError) "passkey_provider_security"
                                else "passkey_provider_failed"
                            else -> "passkey_provider_failed"
                        }
                        finishPasskey(attempt) { it.error(code, null, null) }
                    }
                },
            )
        } catch (_: RuntimeException) {
            finishPasskey(attempt) { it.error("passkey_provider_failed", null, null) }
        }
    }

    private fun finishPasskey(attempt: PasskeyRequest, reply: (MethodChannel.Result) -> Unit) {
        if (passkeyRequest !== attempt) return
        passkeyRequest = null
        passkeyHandler.removeCallbacks(attempt.timeout)
        reply(attempt.result)
    }

    private fun cancelPasskey(attempt: PasskeyRequest, code: String) {
        finishPasskey(attempt) { it.error(code, null, null) }
        attempt.cancellation.cancel()
    }

    override fun onDestroy() {
        passkeyRequest?.let { cancelPasskey(it, "passkey_interrupted") }
        super.onDestroy()
    }
}
