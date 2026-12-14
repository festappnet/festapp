package fstapp.fstapp

import android.os.Build
import android.os.CancellationSignal
import androidx.credentials.CredentialManager
import androidx.credentials.CredentialManagerCallback
import androidx.credentials.GetCredentialRequest
import androidx.credentials.GetCredentialResponse
import androidx.credentials.GetPublicKeyCredentialOption
import androidx.credentials.PublicKeyCredential
import androidx.credentials.exceptions.GetCredentialException
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var passkeyRequest: CancellationSignal? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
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
        val cancellation = CancellationSignal()
        passkeyRequest = cancellation
        try {
            val request = GetCredentialRequest(listOf(GetPublicKeyCredentialOption(options)))
            CredentialManager.create(this).getCredentialAsync(
                this, request, cancellation, mainExecutor,
                object : CredentialManagerCallback<GetCredentialResponse, GetCredentialException> {
                    override fun onResult(response: GetCredentialResponse) {
                        passkeyRequest = null
                        val credential = response.credential as? PublicKeyCredential
                        if (credential == null) result.error("passkey_operation_unavailable", null, null)
                        else result.success(credential.authenticationResponseJson)
                    }

                    override fun onError(error: GetCredentialException) {
                        passkeyRequest = null
                        result.error("passkey_operation_unavailable", null, null)
                    }
                },
            )
        } catch (_: IllegalArgumentException) {
            passkeyRequest = null
            result.error("passkey_operation_unavailable", null, null)
        }
    }

    override fun onDestroy() {
        passkeyRequest?.cancel()
        super.onDestroy()
    }
}
