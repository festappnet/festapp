import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/services/webmail_session.dart';

void main() {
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
