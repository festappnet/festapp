import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/components/organization/views/mobile_webmail_page.dart';
import 'package:fstapp/services/offline_mail.dart';
import 'package:fstapp/services/webmail_push_dismissal.dart';
import 'package:fstapp/services/webmail_session.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  group('offline Mail', () {
    const mailbox = 'mailbox';
    const older = '2026-12-10T08:30:00.000000Z';
    const newer = '2026-12-11T08:30:00.000000Z';

    Map<String, dynamic> row(String id, String date) => {
      'id': id,
      'mailboxId': mailbox,
      'date': date,
    };

    test('search finds terms across sender and body without accents', () {
      final message = OfflineMailMessage.fromJson({
        ...row('message', newer),
        'fromName': 'Jana Nováková',
        'subject': 'Pokyny pro účastníky',
        'html': '<p>Sraz u hlavní brány.</p><script>neindexovanytext</script>',
      });
      expect(message.body, contains('Sraz u hlavní brány.'));
      expect(message.matches('NOVAKOVA brany'), isTrue);
      expect(message.matches('novakova nadrazi'), isFalse);
      expect(message.matches('neindexovanytext'), isFalse);
    });

    test('offline reader collects referenced raster images only', () {
      const image = 'e65c5277-e0fe-4302-9802-d9c8b32e7749';
      const svg = 'ac84807e-b411-4873-8839-71976a8bb193';
      const unused = '0135d60c-b5c5-4710-a92f-1a2fc89090cf';
      final message = OfflineMailMessage.fromJson({
        ...row('message', newer),
        'html':
            '<img src="cid:image"><img src="cid:svg">'
            '<img src="https://example.org/tracker.gif">',
        'attachments': [
          {'id': image, 'cid': 'image', 'type': 'image/png'},
          {'id': svg, 'cid': 'svg', 'type': 'image/svg+xml'},
          {'id': unused, 'cid': 'unused', 'type': 'image/jpeg'},
        ],
      });
      expect(message.inlineIds, [image]);
    });

    test('downloads later pages and resumes correctly at tied dates', () async {
      final requests = <Map<String, dynamic>>[];
      final stored = <OfflineMailMessage>[];
      await syncMailboxPages(mailbox, (params) async {
        requests.add(Map.of(params));
        return requests.length == 1
            ? [
                for (var i = 0; i < 97; i++) row('new-$i', newer),
                for (var i = 0; i < 3; i++) row('old-$i', older),
              ]
            : [row('old-3', older)];
      }, (messages) async => stored.addAll(messages));
      expect(stored.length, 101);
      expect(requests, hasLength(2));
      expect(requests.first, containsPair('limit', 100));
      expect(requests.first, containsPair('offset', 0));
      expect(requests.last, containsPair('mailboxId', mailbox));
      expect(requests.last, containsPair('offset', 3));
      expect(
        DateTime.parse(requests.last['before'] as String),
        DateTime.parse(older).add(const Duration(microseconds: 1)),
      );
    });

    test('stops at the newest 1,000 messages in a large mailbox', () async {
      final stored = <OfflineMailMessage>[];
      var requests = 0;
      await syncMailboxPages(mailbox, (params) async {
        requests++;
        expect(requests, lessThanOrEqualTo(10));
        final offset = params['offset'] as int;
        final limit = params['limit'] as int;
        expect(offset, (requests - 1) * 100);
        return [
          for (var index = offset; index < offset + limit; index++)
            row('mail-$index', newer),
        ];
      }, (messages) async => stored.addAll(messages));
      expect(requests, 10);
      expect(stored.length, 1000);
      expect(stored.last.id, 'mail-999');
    });

    test('never writes messages from a different mailbox', () async {
      final stored = <OfflineMailMessage>[];
      await expectLater(
        syncMailboxPages(
          mailbox,
          (_) async => [
            row('permitted', newer),
            {...row('foreign', older), 'mailboxId': 'other'},
          ],
          (messages) async => stored.addAll(messages),
        ),
        throwsFormatException,
      );
      expect(stored, isEmpty);
    });
  });

  Future<void> openMail(
    WidgetTester tester,
    Future<bool> Function()? goBackInWebview, {
    bool showBackButton = false,
  }) async {
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(
        navigatorKey: navigator,
        home: const Scaffold(body: Text('AV')),
      ),
    );
    unawaited(
      navigator.currentState!.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => MobileWebmailScaffold(
            goBackInWebview: goBackInWebview,
            showBackButton: showBackButton,
            body: const Text('Mail'),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'system Back uses Mail history before leaving the Flutter route',
    (tester) async {
      var steps = 0;
      await openMail(tester, () async => ++steps == 1);
      expect(find.byType(BackButton), findsNothing);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Mail'), findsOneWidget);
      expect(steps, 1);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('AV'), findsOneWidget);
      expect(steps, 2);
    },
  );

  testWidgets(
    'the native Back button leaves Mail while WebView history is unresponsive',
    (tester) async {
      final history = Completer<bool>();
      await openMail(tester, () => history.future, showBackButton: true);
      expect(tester.getTopLeft(find.text('Mail')).dy, 0);
      await tester.binding.handlePopRoute();
      await tester.tap(find.byType(BackButton));
      await tester.pumpAndSettle();
      expect(find.text('AV'), findsOneWidget);
      expect(find.text('Mail'), findsNothing);
      history.complete(false);
      await tester.pump();
    },
  );

  testWidgets('system Back leaves Mail when WebView history times out', (
    tester,
  ) async {
    final history = Completer<bool>();
    await openMail(tester, () => history.future);
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(find.text('AV'), findsOneWidget);
    expect(find.text('Mail'), findsNothing);
  });

  testWidgets(
    'a repeated system Back waits for the current Mail history check',
    (tester) async {
      final history = Completer<bool>();
      var steps = 0;
      await openMail(tester, () {
        steps++;
        return history.future;
      });
      await tester.binding.handlePopRoute();
      await tester.binding.handlePopRoute();
      expect(steps, 1);
      history.complete(true);
      await tester.pumpAndSettle();
      expect(find.text('Mail'), findsOneWidget);
    },
  );

  const mailUrl =
      'https://mail.absolventskyvelehrad.cz/'
      '?festapp=1&mobile=android&organization=8&theme=dark&language=cs';
  const mailbox = 'c0d0e162-e061-473c-95c3-4f7711532fcd';
  const message = '9171b929-3fe0-440d-a4b3-e556c6f3e650';
  const notificationUrl =
      '$mailUrl&mailbox=$mailbox&message=$message&action=reply';
  const recipient = '0727c1bc-ee14-4011-8d15-c4fccdc7cab0';
  const other = '27ed09e5-2d60-4f29-b55b-bbdb7ad5459d';
  const unreadMessage = 'b314a206-cd31-45de-ab53-350f80ea3d5d';
  const notification = {
    'identifier': 'matching',
    'kind': 'webmail_incoming',
    'organization': 8,
    'recipient': recipient,
    'mailbox': mailbox,
    'message': message,
  };

  test('dismisses only the current recipient’s read mail push', () async {
    final dismissed = <Map<String, Object>>[];
    await WebmailPushDismissal.reconcile(
      delivered: [
        notification,
        {...notification, 'identifier': 'unread', 'message': unreadMessage},
        {...notification, 'identifier': 'other person', 'recipient': other},
        {...notification, 'identifier': 'different org', 'organization': 3},
        {...notification, 'identifier': 'news', 'kind': 'news'},
      ],
      organization: 8,
      recipient: recipient,
      isCurrent: () => true,
      readItems: (items) async {
        expect(items, [
          {'mailbox': mailbox, 'message': message},
          {'mailbox': mailbox, 'message': unreadMessage},
        ]);
        return [
          {'mailbox': mailbox, 'message': message},
          {'mailbox': other, 'message': unreadMessage},
        ];
      },
      dismiss: (items) async => dismissed.addAll(items),
    );
    expect(dismissed, [notification]);
  });

  test('ignores a read response after the current session changes', () async {
    var current = true;
    await WebmailPushDismissal.reconcile(
      delivered: [notification],
      organization: 8,
      recipient: recipient,
      isCurrent: () => current,
      readItems: (items) async {
        current = false;
        return items;
      },
      dismiss: (_) async => fail('a stale response dismissed a notification'),
    );
  });

  test('keeps refreshing the same document after opening mail and traversing history', () {
    final scope = WebmailDocumentScope(Uri.parse(notificationUrl));
    expect(scope.accepts(notificationUrl), isTrue);
    expect(
      scope.accepts('$mailUrl#mail/8/$mailbox/inbox?message=$message'),
      isTrue,
    );
    expect(scope.accepts('$mailUrl#mail/8/$mailbox/inbox'), isTrue);
    expect(scope.accepts(mailUrl), isTrue);
  });

  test('denies a different origin, path, tenant or untrusted query', () {
    final scope = WebmailDocumentScope(Uri.parse(notificationUrl));
    expect(scope.accepts(mailUrl.replaceFirst('https://', 'http://')), isFalse);
    expect(
      scope.accepts(mailUrl.replaceFirst('.cz/', '.cz.evil.test/')),
      isFalse,
    );
    expect(scope.accepts(mailUrl.replaceFirst('/?', '/different?')), isFalse);
    expect(
      scope.accepts(mailUrl.replaceFirst('organization=8', 'organization=3')),
      isFalse,
    );
    expect(
      scope.accepts(mailUrl.replaceFirst('mobile=android', 'mobile=ios')),
      isFalse,
    );
    expect(scope.accepts('$mailUrl&action=reply'), isFalse);
    expect(scope.accepts('$mailUrl&organization=3'), isFalse);
    expect(scope.accepts('$mailUrl&other=true'), isFalse);
  });
}
