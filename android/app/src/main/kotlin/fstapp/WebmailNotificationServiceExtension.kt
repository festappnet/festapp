package fstapp.webmailnotifications

import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import android.os.Bundle
import android.service.notification.StatusBarNotification
import androidx.annotation.Keep
import androidx.core.app.NotificationCompat
import com.onesignal.OneSignal
import com.onesignal.notifications.INotificationReceivedEvent
import com.onesignal.notifications.INotificationServiceExtension
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject

@Keep
class WebmailNotificationServiceExtension : INotificationServiceExtension {
    override fun onNotificationReceived(event: INotificationReceivedEvent) {
        val data = event.notification.additionalData ?: return
        if (data.optString("kind") != "webmail_incoming") return
        val organization = data.optLong("organization")
        val recipient = data.optString("recipient")
        val mailbox = data.optString("mailbox")
        val message = data.optString("message")
        if (organization <= 0 || recipient.isEmpty() || mailbox.isEmpty() || message.isEmpty()) return

        val metadata = JSONObject()
            .put("kind", "webmail_incoming")
            .put("organization", organization)
            .put("recipient", recipient)
            .put("mailbox", mailbox)
            .put("message", message)
        event.notification.setExtender(NotificationCompat.Extender { builder ->
            builder.addExtras(Bundle().apply { putString(WEBMAIL_EXTRA, metadata.toString()) })
        })
    }
}

private const val WEBMAIL_EXTRA = "fstapp.webmail.notification"

private fun StatusBarNotification.webmailPayload(): Map<String, Any>? {
    // OneSignal can build a group summary from the same NotificationCompat builder.
    if (notification.flags and Notification.FLAG_GROUP_SUMMARY != 0) return null
    val raw = notification.extras.getString(WEBMAIL_EXTRA) ?: return null
    val data = JSONObject(raw)
    return mapOf(
        "identifier" to key,
        "kind" to data.getString("kind"),
        "organization" to data.getLong("organization"),
        "recipient" to data.getString("recipient"),
        "mailbox" to data.getString("mailbox"),
        "message" to data.getString("message"),
    )
}

fun registerWebmailNotificationChannel(context: Context, messenger: BinaryMessenger) {
    val manager = context.getSystemService(NotificationManager::class.java)
    MethodChannel(messenger, "festapp/webmail-notifications").setMethodCallHandler { call, result ->
        when (call.method) {
            "delivered" -> result.success(manager.activeNotifications.mapNotNull { it.webmailPayload() })
            "dismiss" -> {
                val requested = (call.arguments as? List<*>)?.filterIsInstance<Map<*, *>>() ?: emptyList()
                for (notification in manager.activeNotifications) {
                    val payload = notification.webmailPayload() ?: continue
                    val matches = requested.any { entry ->
                        payload.all { (key, value) ->
                            if (key == "organization") (entry[key] as? Number)?.toLong() == value
                            else entry[key] == value
                        }
                    }
                    if (matches) OneSignal.Notifications.removeNotification(notification.id)
                }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }
}
