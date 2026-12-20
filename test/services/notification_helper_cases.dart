import 'package:auto_route/auto_route.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/app_router.dart';
import 'package:fstapp/services/notification_navigation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:onesignal_flutter/onesignal_flutter.dart';
import 'package:fstapp/services/notification_helper.dart';

class _FakeAudienceClient implements NotificationAudienceClient {
  final addedTags = <Map<String, String>>[];
  final logins = <String>[];
  final languageUpdates = <(String, String)>[];
  var optInCount = 0;
  var logoutCount = 0;

  @override
  Future<void> addTags(Map<String, String> tags) async =>
      addedTags.add(Map.of(tags));

  @override
  Future<void> login(String externalId) async => logins.add(externalId);

  @override
  Future<void> optIn() async => optInCount++;

  @override
  Future<void> logout() async => logoutCount++;

  @override
  Future<void> setLanguage(String languageCode) async =>
      languageUpdates.add((logins.last, languageCode));
}

void main() {
  testWidgets(
    'cold and warm notification clicks render the selected occasion page',
    (tester) async {
      final navigation = NotificationHelper.navigation;
      addTearDown(navigation.detach);
      var currentOccasion = 'old-event';
      final loads = <String>[];
      final router = RootStackRouter.build(
        routes: [
          for (final section in ['event', 'cleaning', 'news'])
            NamedRouteDef(
              name: section,
              path: '/:occasion/$section',
              builder: (_, data) =>
                  Text('$section for ${data.pathParams.getString('occasion')}'),
            ),
        ],
      );
      addTearDown(router.dispose);

      NotificationHelper.handleNativeClick(OSNotificationClickEvent({
        'notification': {
          'notificationId': 'fixture-notification',
          'additionalData': {
            'kind': 'occasion_navigation',
            'occasion': 'notified-event',
            'path': 'cleaning',
          },
        },
        'result': <String, dynamic>{},
      }));
      expect(loads, isEmpty);

      await tester.pumpWidget(
        MaterialApp.router(
          routerConfig: router.config(
            deepLinkBuilder: (_) => const DeepLink.path('/old-event/event'),
            navigatorObservers: () => [
              RoutingObserver(
                onFirstRoute: () {
                  navigation.attach((destination) async {
                    await openOccasionNotification(
                      router,
                      destination as OccasionPushDestination,
                      currentOccasion: currentOccasion,
                      loadOccasion: (requested) async {
                        loads.add(requested);
                        return currentOccasion = 'canonical-event';
                      },
                    );
                  });
                },
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(loads, ['notified-event']);
      expect(router.currentPath, '/canonical-event/cleaning');
      expect(find.text('cleaning for canonical-event'), findsOneWidget);
      expect(find.text('event for old-event'), findsNothing);

      navigation.capture(null);
      await tester.pumpAndSettle();
      expect(loads, ['notified-event']);
      expect(router.currentPath, '/canonical-event/news');
      expect(find.text('news for canonical-event'), findsOneWidget);
    },
    variant: TargetPlatformVariant({TargetPlatform.android, TargetPlatform.iOS}),
  );

  test('the same notification entry preserves the webmail reply intent', () {
    final navigation = NotificationNavigation();
    final selected = <NotificationDestination>[];
    navigation.capture({
      'kind': 'webmail_incoming',
      'organization': 5,
      'recipient': '10000000-0000-4000-8000-000000000001',
      'mailbox': '10000000-0000-4000-8000-000000000002',
      'message': '10000000-0000-4000-8000-000000000003',
    }, actionId: 'webmail_reply');
    expect(selected, isEmpty);
    navigation.attach((destination) async => selected.add(destination));
    expect(
      selected.single,
      isA<WebmailPushDestination>().having(
        (destination) => destination.reply,
        'reply',
        true,
      ),
    );
  });

  test('invalid or unrelated notification data never opens a route', () async {
    final navigation = NotificationNavigation();
    final selected = <NotificationDestination>[];
    navigation.attach((destination) async => selected.add(destination));
    navigation.capture({
      'kind': 'occasion_navigation',
      'occasion': '../unit',
      'path': 'news',
    });
    navigation.capture({
      'kind': 'occasion_navigation',
      'occasion': 'other-event',
      'path': 'admin',
    });
    navigation.capture({'kind': 'webmail_incoming'});
    await Future<void>.delayed(Duration.zero);
    expect(selected, isEmpty);
  });

  late _FakeAudienceClient client;
  late bool supported;
  late bool permitted;
  late bool loggedIn;
  late String? language;
  late NotificationAudienceCoordinator coordinator;

  setUp(() {
    client = _FakeAudienceClient();
    supported = true;
    permitted = true;
    loggedIn = false;
    language = null;
    coordinator = NotificationAudienceCoordinator(
      client: client,
      notificationsSupported: () => supported,
      notificationPermission: () => permitted,
      isLoggedIn: () => loggedIn,
      currentUserId: () => 'user-uuid',
      occasionLink: () => 'csmostrava2026',
      appLanguage: () => language,
      installationGeneration: 'csm_ostrava_2026_v1',
    );
  });

  test('tags an anonymous opted-in CSM subscription', () async {
    await coordinator.tagCurrentSubscription();
    await coordinator.loginCurrentUser();

    expect(client.addedTags, [
      {'app_generation': 'csm_ostrava_2026_v1', 'occasion': 'csmostrava2026'},
    ]);
    expect(client.logins, isEmpty);
  });

  test(
    'authenticated identity login is separate from subscription tags',
    () async {
      loggedIn = true;

      await coordinator.loginCurrentUser();

      expect(client.logins, ['user-uuid']);
      expect(client.addedTags, isEmpty);
    },
  );

  test('permission blocks tags but not authenticated identity login', () async {
    permitted = false;
    loggedIn = true;

    await coordinator.tagCurrentSubscription();
    await coordinator.loginCurrentUser();

    expect(client.addedTags, isEmpty);
    expect(client.logins, ['user-uuid']);
  });

  test('applies the app language to the signed-in push identity', () async {
    language = 'cs';
    await coordinator.loginCurrentUser();
    expect(client.languageUpdates, isEmpty);

    loggedIn = true;
    await coordinator.loginCurrentUser();
    language = 'en';
    await coordinator.loginCurrentUser();

    expect(client.languageUpdates, [('user-uuid', 'cs'), ('user-uuid', 'en')]);
  });

  test(
    'logout clears a stale external identity without an auth session',
    () async {
      await coordinator.logoutCurrentUser();

      expect(client.logoutCount, 1);
    },
  );

  test(
    'omits tenant generation and empty occasion when not configured',
    () async {
      coordinator = NotificationAudienceCoordinator(
        client: client,
        notificationsSupported: () => supported,
        notificationPermission: () => permitted,
        isLoggedIn: () => loggedIn,
        currentUserId: () => 'user-uuid',
        occasionLink: () => '',
        installationGeneration: '',
      );

      await coordinator.tagCurrentSubscription();

      expect(client.addedTags, isEmpty);
    },
  );

  test('does not write a partial tenant audience', () async {
    coordinator = NotificationAudienceCoordinator(
      client: client,
      notificationsSupported: () => supported,
      notificationPermission: () => permitted,
      isLoggedIn: () => loggedIn,
      currentUserId: () => 'user-uuid',
      occasionLink: () => 'csmostrava2026',
      installationGeneration: '',
    );

    await coordinator.tagCurrentSubscription();

    expect(client.addedTags, isEmpty);
  });

  test('activates the complete audience immediately after permission grant',
      () async {
    loggedIn = true;

    await coordinator.activateCurrentInstallation();

    expect(client.optInCount, 1);
    expect(client.addedTags, [
      {'app_generation': 'csm_ostrava_2026_v1', 'occasion': 'csmostrava2026'},
    ]);
    expect(client.logins, ['user-uuid']);
  });

  test(
    'restores a previously enabled installation without another toggle',
    () async {
      loggedIn = true;

      await coordinator.synchronizeCurrentInstallation(
        notificationsEnabled: true,
        subscriptionOptedIn: false,
      );

      expect(client.optInCount, 1);
      expect(client.logins, ['user-uuid']);
    },
  );

  test(
    'system permission enables registration before an in-app choice',
    () async {
      await coordinator.synchronizeCurrentInstallation(
        notificationsEnabled: null,
        subscriptionOptedIn: false,
      );
      await coordinator.synchronizeCurrentInstallation(
        notificationsEnabled: null,
        subscriptionOptedIn: true,
      );

      expect(client.optInCount, 1);
    },
  );

  test(
    'registration sync respects explicit opt-out and system permission',
    () async {
      loggedIn = true;

      await coordinator.synchronizeCurrentInstallation(
        notificationsEnabled: false,
        subscriptionOptedIn: false,
      );
      permitted = false;
      await coordinator.synchronizeCurrentInstallation(
        notificationsEnabled: true,
        subscriptionOptedIn: false,
      );

      expect(client.optInCount, 0);
      expect(client.logins, ['user-uuid', 'user-uuid']);
    },
  );

  test('retries notification initialization when an offline start reconnects',
      () async {
    var initializeCount = 0;
    final reconnect = NotificationReconnectCoordinator(
      startsOffline: true,
      initialize: () async => initializeCount++,
    );

    await reconnect.connectivityChanged(true);
    await reconnect.connectivityChanged(false);
    await reconnect.connectivityChanged(false);

    expect(initializeCount, 1);
  });
}
