import 'dart:async' as notification_helper;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/data_services/auth_service.dart';
import 'package:fstapp/components/news/news_page.dart';
import 'package:fstapp/router_service.dart';
import 'package:fstapp/services/app_logger.dart';
import 'package:fstapp/services/dialog_helper.dart';
import 'package:fstapp/services/platform_helper.dart';
import 'package:fstapp/services/storage_helper.dart';
import 'package:fstapp/services/toast_helper.dart';
import 'package:fstapp/services/webmail_push_navigation.dart';
import 'package:fstapp/services/js/js_interop.dart';
import 'package:onesignal_flutter/onesignal_flutter.dart';
import 'package:fstapp/app_config.dart';

abstract interface class NotificationAudienceClient {
  notification_helper.Future<void> addTags(Map<String, String> tags);
  notification_helper.Future<void> login(String externalId);
  notification_helper.Future<void> optIn();
  notification_helper.Future<void> logout();
  notification_helper.Future<void> setLanguage(String languageCode);
}

class NotificationReconnectCoordinator {
  NotificationReconnectCoordinator({
    required bool startsOffline,
    required this.initialize,
  }) : _wasOffline = startsOffline;

  final notification_helper.Future<void> Function() initialize;
  bool _wasOffline;

  notification_helper.Future<void> connectivityChanged(bool isOffline) async {
    final recovered = _wasOffline && !isOffline;
    _wasOffline = isOffline;
    if (recovered) await initialize();
  }
}

class NotificationAudienceCoordinator {
  NotificationAudienceCoordinator({
    required this.client,
    required this.notificationsSupported,
    required this.notificationPermission,
    required this.isLoggedIn,
    required this.currentUserId,
    required this.occasionLink,
    this.appLanguage,
    this.installationGeneration = AppConfig.effectivePushAppGeneration,
  });

  final NotificationAudienceClient client;
  final bool Function() notificationsSupported;
  final bool Function() notificationPermission;
  final bool Function() isLoggedIn;
  final String Function() currentUserId;
  final String Function() occasionLink;
  final String? Function()? appLanguage;
  final String installationGeneration;

  notification_helper.Future<void> tagCurrentSubscription() async {
    if (!notificationsSupported() || !notificationPermission()) return;
    final occasion = occasionLink();
    if (installationGeneration.isEmpty || occasion.isEmpty) return;
    await client.addTags({
      'app_generation': installationGeneration,
      'occasion': occasion,
    });
  }

  notification_helper.Future<void> loginCurrentUser() async {
    if (!notificationsSupported() || !isLoggedIn()) {
      return;
    }
    await client.login(currentUserId());
    final language = appLanguage?.call();
    if (language != null) await client.setLanguage(language);
  }

  notification_helper.Future<void> activateCurrentInstallation() async {
    if (!notificationsSupported() || !notificationPermission()) return;
    await client.optIn();
    await tagCurrentSubscription();
    await loginCurrentUser();
  }

  notification_helper.Future<void> synchronizeCurrentInstallation({
    required bool? notificationsEnabled,
    required bool subscriptionOptedIn,
  }) async {
    if (notificationsEnabled != false &&
        !subscriptionOptedIn &&
        notificationsSupported() &&
        notificationPermission()) {
      await activateCurrentInstallation();
      return;
    }
    await tagCurrentSubscription();
    await loginCurrentUser();
  }

  notification_helper.Future<void> logoutCurrentUser() async {
    if (!notificationsSupported()) return;
    await client.logout();
  }
}

class _RuntimeNotificationAudienceClient implements NotificationAudienceClient {
  @override
  notification_helper.Future<void> setLanguage(String languageCode) =>
      OneSignal.User.setLanguage(languageCode);

  @override
  notification_helper.Future<void> addTags(Map<String, String> tags) async {
    if (kIsWeb) {
      await NotificationHelper.jsInterop.callFutureMethod(
        'tagCurrentSubscription',
        [],
      );
      return;
    }
    await OneSignal.User.addTags(tags);
  }

  @override
  notification_helper.Future<void> login(String externalId) async {
    if (kIsWeb) {
      await NotificationHelper.jsInterop.callFutureMethod('login', [
        externalId,
      ]);
      return;
    }
    await OneSignal.login(externalId);
  }

  @override
  notification_helper.Future<void> logout() async {
    if (kIsWeb) {
      await NotificationHelper.jsInterop.callFutureMethod('logout', []);
      return;
    }
    OneSignal.logout();
  }

  @override
  notification_helper.Future<void> optIn() =>
      NotificationHelper.optInNotifications();
}

class NotificationHelper {
  static const notificationAllowedAsked = "NotificationAllowed";
  static final JSInterop jsInterop = JSInterop();
  static bool _isNotificationDialogShown = false;
  static String? _nativeAppLanguage;
  static notification_helper.Future<void>? _runtimeInitialization;
  static notification_helper.Future<void> _nativeRegistration =
      notification_helper.Future.value();
  static final NotificationAudienceCoordinator _audience =
      NotificationAudienceCoordinator(
    client: _RuntimeNotificationAudienceClient(),
    notificationsSupported: AppConfig.isNotificationsCurrentlySupported,
    notificationPermission: getNotificationPermission,
    isLoggedIn: AuthService.isLoggedIn,
    currentUserId: AuthService.currentUserId,
    occasionLink: () => AppConfig.forceOccasionLink ?? '',
    appLanguage: () => _nativeAppLanguage,
  );

  static notification_helper.Future<bool> isNotificationOnOff() async {
    var isPermissionOn = getNotificationPermission();
    var isSetupAsOn = await StorageHelper.get(notificationAllowedAsked);
    return isPermissionOn &&
        (isSetupAsOn == 'true' || (!kIsWeb && isSetupAsOn == null));
  }

  static bool getNotificationPermission() {
    if (kIsWeb) {
      return jsInterop.callBoolMethod('getNotificationPermission', []);
    } else {
      return OneSignal.Notifications.permission;
    }
  }

  static notification_helper.Future<void> optInNotifications() async {
    if (kIsWeb) {
      await jsInterop.callFutureMethod('optIn', []);
    } else {
      await OneSignal.User.pushSubscription.optIn();
    }
  }

  static notification_helper.Future<void> optOutNotifications() async {
    if (kIsWeb) {
      await jsInterop.callFutureMethod('optOut', []);
    } else {
      await OneSignal.User.pushSubscription.optOut();
    }
  }

  static notification_helper.Future<void> initialize() async {
    if (!AppConfig.isNotificationsCurrentlySupported()) {
      return;
    }

    await _ensureRuntimeInitialized();
    if (!kIsWeb) {
      await _synchronizeNativeInstallation();
      return;
    }
    await tagCurrentSubscription();
    await _audience.loginCurrentUser();
  }

  static notification_helper.Future<void> _ensureRuntimeInitialized() async {
    var initialization = _runtimeInitialization;
    if (initialization == null) {
      initialization = _initializeRuntime();
      _runtimeInitialization = initialization;
    }
    try {
      await initialization;
    } catch (_) {
      if (identical(_runtimeInitialization, initialization)) {
        _runtimeInitialization = null;
      }
      rethrow;
    }
  }

  static notification_helper.Future<void> _initializeRuntime() async {
    if (kIsWeb) {
      await jsInterop.callFutureMethod('initializeOneSignal', []);
      return;
    }
    await OneSignal.initialize(AppConfig.oneSignalAppId);
    OneSignal.Notifications.addPermissionObserver((allowed) {
      if (allowed) {
        notification_helper.unawaited(
          _synchronizeNativeInstallation().catchError(
            (Object error) => AppLogger.error(
              'Notification registration refresh failed: $error',
            ),
          ),
        );
      }
    });
    OneSignal.Notifications.addClickListener((event) {
      final data = event.notification.additionalData;
      if (data?['kind'] == 'webmail_incoming') {
        WebmailPushNavigation.capture(data!, actionId: event.result.actionId);
        return;
      }
      RouterService.navigateOccasionNoContext(NewsPage.ROUTE);
    });
  }

  static notification_helper.Future<T> _serializeRegistration<T>(
    notification_helper.Future<T> Function() action,
  ) {
    if (kIsWeb) return action();
    final operation = _nativeRegistration.then((_) => action());
    _nativeRegistration = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  static notification_helper.Future<void> _synchronizeNativeInstallation() =>
      _serializeRegistration(() async {
        final enabled = await StorageHelper.get(notificationAllowedAsked);
        await _audience.synchronizeCurrentInstallation(
          notificationsEnabled: enabled == null ? null : enabled == 'true',
          subscriptionOptedIn: OneSignal.User.pushSubscription.optedIn == true,
        );
      });

  static notification_helper.Future<void> checkForNotificationPermission(
    BuildContext context, [
    bool forceAsk = false,
  ]) async {
    if (!PlatformHelper.isPwaInstalledOrNative() && !forceAsk) {
      return;
    }
    var allowed = getNotificationPermission();
    if (!allowed) {
      var wasAsked = await StorageHelper.get(notificationAllowedAsked);
      if (wasAsked == null && !_isNotificationDialogShown) {
        _isNotificationDialogShown = true;
        var dialogResult = await DialogHelper.showNotificationPermissionDialog(
          context,
        );
        _isNotificationDialogShown = false;

        // save default so user don't get ask again, even if later code fails
        await StorageHelper.set(notificationAllowedAsked, false.toString());

        if (!dialogResult) {
          ToastHelper.Show(context, CommonStrings.notificationsDisabled);
          return;
        }
        var requestResult = await turnNotificationOn();
        if (requestResult) {
          ToastHelper.Show(context, CommonStrings.notificationsAllowed);
        } else {
          ToastHelper.Show(context, CommonStrings.notificationsDisabled);
        }
      }
    }
  }

  static notification_helper.Future<bool> turnNotificationOn() =>
      _serializeRegistration(() async {
        if (!kIsWeb) await _ensureRuntimeInitialized();
        var currentPermission = getNotificationPermission();
        if (!currentPermission) {
          currentPermission = await requestNotificationPermission();
        }
        await StorageHelper.set(
          notificationAllowedAsked,
          currentPermission.toString(),
        );
        if (currentPermission) {
          await _audience.activateCurrentInstallation();
        }
        return currentPermission;
      });

  static notification_helper.Future<void> turnNotificationOff() =>
      _serializeRegistration(() async {
        await StorageHelper.set(notificationAllowedAsked, false.toString());
        if (!kIsWeb) await _ensureRuntimeInitialized();
        await optOutNotifications();
      });

  static notification_helper.Future<bool>
      requestNotificationPermission() async {
    if (kIsWeb) {
      return await jsInterop.callFutureBoolMethod(
        'requestNotificationPermission',
        [],
      );
    }
    return await OneSignal.Notifications.requestPermission(false);
  }

  static notification_helper.Future<void> tagCurrentSubscription() =>
      _audience.tagCurrentSubscription();

  static notification_helper.Future<void> loginCurrentUser() =>
      kIsWeb ? _audience.loginCurrentUser() : initialize();

  static notification_helper.Future<void> updateNativeAppLanguage(
    String languageCode,
  ) async {
    if (kIsWeb || _nativeAppLanguage == languageCode) return;
    _nativeAppLanguage = languageCode;
    if (AuthService.isLoggedIn()) await loginCurrentUser();
  }

  static notification_helper.Future<void> logoutCurrentUser() =>
      _serializeRegistration(_audience.logoutCurrentUser);
}
