import 'package:fstapp/widgets/dependency_material_bridge.dart';
import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'dart:ui' as ui;
import 'package:easy_localization/easy_localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fstapp/components/users/widgets/google_login_panel.dart';
import 'package:fstapp/components/users/widgets/passkey_login_actions.dart';
import 'package:fstapp/widgets/internal_form_fields.dart';
import 'package:fstapp/components/users/user_strings.dart';
import 'package:fstapp/components/users/widgets/account_verification_dialog.dart';
import 'package:fstapp/services/google_auth_service.dart';
import 'package:fstapp/theme_config.dart';

class _Translations extends AssetLoader {
  _Translations(this.catalogs);
  final Map<String, String> catalogs;
  @override
  Future<Map<String, dynamic>> load(String path, Locale locale) async =>
      jsonDecode(catalogs[locale.languageCode]!) as Map<String, dynamic>;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await EasyLocalization.ensureInitialized();
    final font = FontLoader('Futura')
      ..addFont(rootBundle.load('fonts/Futura PT Book.ttf'));
    await font.load();
  });
  test(
      'callback origin and return paths reject cross-origin and encoded routing',
      () {
    for (final path in [
      '//evil.invalid',
      '/%2f%2fevil.invalid',
      '/a/../b',
      '/a?secret=x'
    ]) {
      expect(GoogleAuthService.safeReturnPath(path), '/');
    }
    final passkey = GoogleAuthService.passkeySignInUrl('/udalost');
    expect(passkey.path, '/login');
    expect(passkey.queryParameters, {'passkey': '1', 'redirect': '/udalost'});
    expect(GoogleAuthService.safeReturnPath('/r48vetrkovice2026'),
        '/r48vetrkovice2026');
    expect(
        GoogleAuthService.captureCallback(
            Uri.parse('https://evil.invalid/app/google-auth?google_code=x')),
        isFalse);
  });
  testWidgets(
      'actual Google panel remains usable at all target widths, themes, locales and continuation states',
      (tester) async {
    final export = Platform.environment['FESTAPP_EXPORT_GOOGLE_VISUALS'] == '1';
    final evidenceRoot = Platform.environment['FESTAPP_GOOGLE_AUTH_EVIDENCE_DIR'] ??
        '.codex-artifacts/google-auth/run';
    final output = Directory('$evidenceRoot/implementation');
    if (export) output.createSync(recursive: true);
    final translations = _Translations({
      for (final language in ['cs', 'en'])
        language: File('assets/translations/$language.json').readAsStringSync(),
    });
    final states = <String, GoogleLoginState>{
      'login': const GoogleLoginState(GoogleLoginStatus.idle),
      'passkey-only': const GoogleLoginState(GoogleLoginStatus.idle),
      'passkey-google': const GoogleLoginState(GoogleLoginStatus.idle),
      'last-key': const GoogleLoginState(GoogleLoginStatus.idle),
      'other-key': const GoogleLoginState(GoogleLoginStatus.idle),
      'proof': const GoogleLoginState(GoogleLoginStatus.needsAccountProof,
          result: {
            'status': 'needs_account_proof',
            'email': 'jana@example.com'
          }),
      'unlink': const GoogleLoginState(GoogleLoginStatus.needsAccountProof,
          result: {
            'status': 'needs_account_proof',
            'email': 'jana@example.com',
            'intent': 'unlink'
          }),
      'profile':
          const GoogleLoginState(GoogleLoginStatus.needsProfile, result: {
        'status': 'needs_profile',
        'name': 'Jana Nováková',
        'email': 'jana@example.com',
        'mailboxRequired': false
      }),
      'mailbox':
          const GoogleLoginState(GoogleLoginStatus.needsProfile, result: {
        'status': 'needs_profile',
        'name': 'Jana Nováková',
        'email': 'jana@example.com',
        'mailboxRequired': true
      }),
      'mfa': const GoogleLoginState(GoogleLoginStatus.needsMfa,
          result: {'status': 'needs_mfa'}),
      'mfa-key': const GoogleLoginState(GoogleLoginStatus.needsMfa,
          result: {'status': 'needs_mfa', 'mfaMethod': 'webauthn'}),
      'loading': const GoogleLoginState(GoogleLoginStatus.completing),
      'authenticated': const GoogleLoginState(GoogleLoginStatus.authenticated),
      'error': const GoogleLoginState(GoogleLoginStatus.retryableError,
          error: 'attempt_expired'),
      'passkey-required': const GoogleLoginState(GoogleLoginStatus.retryableError,
          error: 'passkey_required', result: {'returnPath': '/udalost'}),
      'cancelled': const GoogleLoginState(GoogleLoginStatus.cancelled,
          error: 'provider_cancelled'),
    };
    for (final width in [360, 390, 768, 1440]) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width.toDouble(), 1000);
      for (final language in ['cs', 'en']) {
        for (final dark in [false, true]) {
          final theme = dark
              ? ThemeConfig.theme(brightness: Brightness.dark)
              : ThemeConfig.theme();
          // Retain only locale/theme infrastructure. Removing home disposes the
          // previous panel before global login state is reset for a fresh case.
          Future<void> pumpEnvironment(Widget child) =>
              tester.pumpWidget(EasyLocalization(
                key: ValueKey(language),
                supportedLocales: const [Locale('cs'), Locale('en')],
                startLocale: Locale(language),
                saveLocale: false,
                path: 'assets/translations',
                assetLoader: translations,
                child: Builder(
                    builder: (context) => MaterialApp(builder: DependencyMaterialBridge.builder,
                          locale: context.locale,
                          supportedLocales: context.supportedLocales,
                          localizationsDelegates: [...context.localizationDelegates, ...GlobalMaterialLocalizations.delegates],
                          theme: theme,
                          home: child,
                        )),
              ));
          for (final entry in states.entries) {
            await pumpEnvironment(const SizedBox.shrink());
            GoogleAuthService.state.value = entry.key == 'proof'
                ? entry.value
                : const GoogleLoginState(GoogleLoginStatus.idle);
            final boundary = GlobalKey();
            final navigation = Completer<void>();
            GoogleAuthService.navigationClaimed = false;
            final preferLast = entry.key == 'last-key';
            final hasLast = preferLast || entry.key == 'other-key';
            final withPasskey = hasLast ||
                entry.key == 'passkey-only' ||
                entry.key == 'passkey-google';
            final choices = <bool>[];
            final panel = GoogleLoginPanel(
                capability: () async => entry.key != 'passkey-only',
                passkeyActions: withPasskey
                    ? PasskeyLoginActions(
                        hasLast: hasLast,
                        preferLast: preferLast,
                        onSignIn: choices.add,
                      )
                    : null,
                onAuthenticated: () => navigation.future);
            final email = TextEditingController();
            addTearDown(email.dispose);
            final content = RepaintBoundary(
                key: boundary,
                child: Scaffold(
                    body: SafeArea(
                        child: SingleChildScrollView(
                            child: Center(
                                child: ConstrainedBox(
                                    constraints:
                                        const BoxConstraints(maxWidth: 500),
                                    child: Column(children: [
                                      panel,
                                      if (withPasskey)
                                        Padding(
                                          padding: const EdgeInsets.symmetric(horizontal: 16),
                                          child: InternalFormFields.email(email),
                                        ),
                                    ])))))));
            await pumpEnvironment(content);
            await tester.pumpAndSettle();
            final panelContext = tester.element(find.byType(GoogleLoginPanel));
            expect(panelContext.locale, Locale(language));
            expect(Theme.of(panelContext).brightness,
                dark ? Brightness.dark : Brightness.light);
            GoogleAuthService.state.value = entry.value;
            await tester.pump();
            if (export) {
              // Give engine-side image decoding time before reference captures.
              await tester.runAsync(() async {
                await Future<void>.delayed(const Duration(milliseconds: 50));
              });
            }
            await tester.pump(const Duration(milliseconds: 300));
            expect(tester.takeException(), isNull,
                reason: '$width $language $dark ${entry.key}');
            if (withPasskey) {
              final primary = find.byType(FilledButton);
              final button = tester.getRect(primary);
              final field = tester.getRect(find.byType(TextFormField));
              final divider = tester.getRect(find.text(UserStrings.googleOr));
              expect(button.left, field.left);
              expect(button.right, field.right);
              expect(button.height, greaterThanOrEqualTo(48));
              expect(divider.top - button.bottom, greaterThanOrEqualTo(16));
              expect(field.top - divider.bottom, greaterThanOrEqualTo(16));
              if (entry.key == 'passkey-only') {
                expect(find.byType(OutlinedButton), findsNothing);
              } else {
                final google = tester.getRect(find.byType(OutlinedButton));
                expect(google.width, button.width);
                expect(button.top - google.bottom, greaterThanOrEqualTo(8));
              }
              await tester.tap(primary);
              if (hasLast) {
                await tester.tap(find.text(preferLast
                    ? UserStrings.passkeyOther
                    : UserStrings.passkeyLast));
              }
              expect(choices, [preferLast, if (hasLast) !preferLast]);
            }
            if (entry.key == 'login') {
              expect(find.byType(GoogleLoginPanel), findsOneWidget,
                  reason: '$width $language $dark login panel');
              expect(find.byType(OutlinedButton), findsOneWidget,
                  reason:
                      '$width $language $dark state=${GoogleAuthService.state.value.status}');
            }
            if (entry.key == 'passkey-required') {
              await tester.pumpAndSettle();
              final dialog = find.byType(AlertDialog);
              expect(dialog, findsOneWidget);
              expect(find.descendant(
                of: dialog, matching: find.text(UserStrings.passkeySignIn),
              ), findsOneWidget);
              expect(find.text(UserStrings.googleContinue), findsNothing);
              expect(
                find.descendant(
                  of: dialog,
                  matching: find.widgetWithText(FilledButton,
                    UserStrings.accountSecurity('passkeyRequiredOpenBrowser')),
                ),
                findsOneWidget,
              );
              expect(GoogleAuthService.isContinuation, isTrue);
              await tester.tap(find.descendant(
                of: dialog, matching: find.byType(TextButton),
              ));
              await tester.pumpAndSettle();
              expect(dialog, findsNothing);
              expect(find.text(UserStrings.googleContinue), findsOneWidget);
              expect(GoogleAuthService.isContinuation, isFalse);
              if (width == 360 && language == 'cs' && !dark) {
                var attempts = 0;
                final verified = showPasskeyVerification(
                  panelContext,
                  autoStart: true,
                  verify: (_) async {
                    if (++attempts == 1) throw StateError('cancelled');
                    return true;
                  },
                  openBrowser: () async => fail('Browser handoff was unexpected'),
                );
                await tester.pumpAndSettle();
                expect(attempts, 1);
                expect(find.text(UserStrings.accountSecurity('error')), findsOneWidget);
                await tester.tap(find.descendant(
                  of: dialog, matching: find.byType(FilledButton),
                ));
                await tester.pumpAndSettle();
                expect(attempts, 2);
                expect(await verified, isTrue);
                expect(dialog, findsNothing);

                final unsupported = showPasskeyVerification(
                  panelContext,
                  autoStart: true,
                  title: UserStrings.passkeySignIn,
                );
                await tester.pumpAndSettle();
                expect(find.text(UserStrings.accountSecurity('passkeyRequiredBrowser')), findsOneWidget);
                expect(find.descendant(of: dialog, matching: find.byType(FilledButton)), findsNothing);
                await tester.tap(find.descendant(of: dialog, matching: find.byType(TextButton)));
                await tester.pumpAndSettle();
                expect(await unsupported, isFalse);
              }
            }
            if (entry.key == 'mfa') {
              final form = find.byType(AuthenticatorCodeForm);
              expect(form, findsOneWidget);
              final field = find.descendant(
                of: form, matching: find.byType(TextField),
              );
              final submit = find.descendant(
                of: form, matching: find.byType(FilledButton),
              );
              await tester.enterText(field, '12345');
              await tester.pump();
              expect(tester.widget<FilledButton>(submit).onPressed, isNull);
              await tester.enterText(field, '012345');
              await tester.pump();
              expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
              expect(tester.widget<TextField>(field).controller!.text, '012345');
            }
            if (entry.key == 'mfa-key') {
              expect(find.byType(AuthenticatorCodeForm), findsNothing);
              expect(find.byType(OutlinedButton), findsOneWidget);
            }
            if (entry.key == 'proof') {
              final fields =
                  tester.widgetList<TextField>(find.byType(TextField));
              expect(fields.first.controller!.text, 'jana@example.com');
              fields.first.controller!.text = 'chosen@example.com';
              GoogleAuthService.state.value = GoogleLoginState(
                  GoogleLoginStatus.completing,
                  result: entry.value.result);
              GoogleAuthService.state.value = entry.value;
              await tester.pump();
              expect(fields.first.controller!.text, 'chosen@example.com');
            }
            if (entry.key == 'authenticated') {
              expect(GoogleAuthService.isContinuation, isTrue);
              expect(find.byType(CircularProgressIndicator), findsOneWidget);
              expect(find.byType(OutlinedButton), findsNothing);
            }
            if (entry.key == 'authenticated') {
              navigation.complete();
              await tester.pump();
              expect(
                  GoogleAuthService.state.value.status, GoogleLoginStatus.idle);
              expect(GoogleAuthService.isContinuation, isFalse);
            }
            if (export) {
              await tester.runAsync(() async {
                final image = await (boundary.currentContext!.findRenderObject()
                        as RenderRepaintBoundary)
                    .toImage();
                final bytes =
                    await image.toByteData(format: ui.ImageByteFormat.png);
                await File(
                        '${output.path}/flutter-${entry.key}-$language-${dark ? 'dark' : 'light'}-$width.png')
                    .writeAsBytes(bytes!.buffer.asUint8List());
                image.dispose();
              });
            }
          }
        }
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
    GoogleAuthService.state.value =
        const GoogleLoginState(GoogleLoginStatus.idle);
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}
