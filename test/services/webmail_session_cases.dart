import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/components/organization/views/mobile_webmail_page.dart';
import 'package:fstapp/services/webmail_session.dart';
import 'package:material_ui/material_ui.dart';

void main() {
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
