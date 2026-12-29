package fstapp.fstapp

import android.os.Build
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import androidx.credentials.Credential
import androidx.credentials.CredentialManager
import androidx.credentials.CredentialManagerCallback
import androidx.credentials.CredentialOption
import androidx.credentials.CustomCredential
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
import com.google.android.libraries.identity.googleid.GetSignInWithGoogleOption
import com.google.android.libraries.identity.googleid.GoogleIdTokenCredential
import com.google.android.libraries.identity.googleid.GoogleIdTokenParsingException
import fstapp.webmailnotifications.registerWebmailNotificationChannel
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executor

class MainActivity : FlutterActivity() {
    private class CredentialRequest(
        val result: MethodChannel.Result,
        val interruptedCode: String,
    ) {
        val cancellation = CancellationSignal()
        lateinit var timeout: Runnable
    }

    private val credentialHandler = Handler(Looper.getMainLooper())
    private var credentialRequest: CredentialRequest? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        registerWebmailNotificationChannel(this, messenger)
        MethodChannel(messenger, "festapp/passkey").setMethodCallHandler { call, result ->
            when (call.method) {
                "isAvailable" -> result.success(Build.VERSION.SDK_INT >= Build.VERSION_CODES.P)
                "getCredential" -> getPasskey(call.arguments as? String, result)
                else -> result.notImplemented()
            }
        }
        MethodChannel(messenger, "festapp/google-sign-in").setMethodCallHandler { call, result ->
            when (call.method) {
                "getIdToken" -> getGoogleIdToken(
                    call.argument<String>("serverClientId"),
                    call.argument<String>("nonce"),
                    result,
                )
                else -> result.notImplemented()
            }
        }
    }

    private fun getPasskey(options: String?, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P || options == null) {
            result.error("passkey_operation_unavailable", null, null)
            return
        }
        requestCredential(
            result = result,
            option = { GetPublicKeyCredentialOption(options) },
            timeoutMs = 100_000,
            timeoutCode = "passkey_timed_out",
            interruptedCode = "passkey_interrupted",
            busyCode = "passkey_operation_unavailable",
            failureCode = "passkey_provider_failed",
            providerError = { error ->
                when (error) {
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
            },
        ) { credential, reply ->
            val passkey = credential as? PublicKeyCredential
            if (passkey == null) reply.error("passkey_response_invalid", null, null)
            else reply.success(passkey.authenticationResponseJson)
        }
    }

    private fun getGoogleIdToken(
        serverClientId: String?,
        nonce: String?,
        result: MethodChannel.Result,
    ) {
        if (serverClientId.isNullOrBlank() || nonce.isNullOrBlank()) {
            result.error("invalid_provider_proof", null, null)
            return
        }
        requestCredential(
            result = result,
            option = { GetSignInWithGoogleOption.Builder(serverClientId).setNonce(nonce).build() },
            timeoutMs = 540_000,
            timeoutCode = "attempt_expired",
            interruptedCode = "provider_cancelled",
            busyCode = "auth_temporarily_unavailable",
            failureCode = "auth_temporarily_unavailable",
            providerError = { error ->
                when (error) {
                    is GetCredentialCancellationException,
                    is GetCredentialInterruptedException -> "provider_cancelled"
                    is NoCredentialException,
                    is GetCredentialProviderConfigurationException,
                    is GetCredentialUnsupportedException -> "provider_unavailable"
                    else -> "auth_temporarily_unavailable"
                }
            },
        ) { credential, reply ->
            if (credential is CustomCredential &&
                credential.type == GoogleIdTokenCredential.TYPE_GOOGLE_ID_TOKEN_CREDENTIAL
            ) {
                try {
                    reply.success(GoogleIdTokenCredential.createFrom(credential.data).idToken)
                } catch (_: GoogleIdTokenParsingException) {
                    reply.error("invalid_provider_proof", null, null)
                }
            } else {
                reply.error("invalid_provider_proof", null, null)
            }
        }
    }

    private fun requestCredential(
        result: MethodChannel.Result,
        option: () -> CredentialOption,
        timeoutMs: Long,
        timeoutCode: String,
        interruptedCode: String,
        busyCode: String,
        failureCode: String,
        providerError: (GetCredentialException) -> String,
        onCredential: (Credential, MethodChannel.Result) -> Unit,
    ) {
        if (credentialRequest != null) {
            result.error(busyCode, null, null)
            return
        }
        val attempt = CredentialRequest(result, interruptedCode)
        attempt.timeout = Runnable { cancelCredential(attempt, timeoutCode) }
        credentialRequest = attempt
        credentialHandler.postDelayed(attempt.timeout, timeoutMs)
        try {
            val request = GetCredentialRequest(listOf(option()))
            CredentialManager.create(this).getCredentialAsync(
                this, request, attempt.cancellation, Executor { credentialHandler.post(it) },
                object : CredentialManagerCallback<GetCredentialResponse, GetCredentialException> {
                    override fun onResult(response: GetCredentialResponse) {
                        finishCredential(attempt) { onCredential(response.credential, it) }
                    }

                    override fun onError(error: GetCredentialException) {
                        finishCredential(attempt) { it.error(providerError(error), null, null) }
                    }
                },
            )
        } catch (_: RuntimeException) {
            finishCredential(attempt) { it.error(failureCode, null, null) }
        }
    }

    private fun finishCredential(attempt: CredentialRequest, reply: (MethodChannel.Result) -> Unit) {
        if (credentialRequest !== attempt) return
        credentialRequest = null
        credentialHandler.removeCallbacks(attempt.timeout)
        reply(attempt.result)
    }

    private fun cancelCredential(attempt: CredentialRequest, code: String) {
        finishCredential(attempt) { it.error(code, null, null) }
        attempt.cancellation.cancel()
    }

    override fun onDestroy() {
        credentialRequest?.let { cancelCredential(it, it.interruptedCode) }
        super.onDestroy()
    }
}
