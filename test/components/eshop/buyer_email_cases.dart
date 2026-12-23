import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:auto_route/auto_route.dart';
import 'package:csv/csv.dart';
import 'package:festapp_core/email_templates.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_widget_from_html/flutter_widget_from_html.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/_shared/editor_file_drop_region.dart';
import 'package:fstapp/components/email_templates/email_composition_editor.dart';
import 'package:fstapp/components/email_templates/email_preview_html.dart';
import 'package:fstapp/components/email_delivery/email_delivery_strings.dart';
import 'package:fstapp/components/eshop/buyer_email_strings.dart';
import 'package:fstapp/components/eshop/db_orders.dart';
import 'package:fstapp/components/html/rich_html_editor.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';
import 'package:fstapp/components/occasion/occasion_link_model.dart';
import 'package:fstapp/components/newsletter/newsletter_dialog.dart';
import 'package:fstapp/components/newsletter/newsletter_layout_strings.dart';
import 'package:fstapp/components/newsletter/newsletter_contacts_dialog.dart';
import 'package:fstapp/components/organizer_email/sender_dns_guide.dart';
import 'package:fstapp/components/unit/verification/db_unit_verification.dart';
import 'package:fstapp/components/unit/verification/verification_strings.dart';
import 'package:fstapp/components/single_data_grid/data_grid_strings.dart';
import 'package:fstapp/components/single_data_grid/single_table_data_grid.dart';
import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:fstapp/components/eshop/views/buyer_email_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:super_editor/super_editor.dart'
    show
        ChangeSelectionRequest,
        DocumentKeys,
        DocumentLayout,
        DocumentPosition,
        DocumentSelection,
        SelectionChangeType,
        SelectionReason,
        StandardEditables,
        TextNode,
        TextNodePosition;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../support/fixtures/localization_log_fixture.dart';
import '../../support/fixtures/widget_environment_fixture.dart';
import '../../support/editor_file_drop.dart';

const _batch = {
  'id': 'batch',
  'kind': 'notice',
  'total': 4,
  'createdAt': '2026-12-02T08:00:00Z',
  'counts': {'waiting': 4},
};

Map<String, dynamic> _preview(int count) => {
  'previewId': 'preview',
  'recipients': count,
  'recipientList': [
    for (var index = 1; index <= count; index++)
      {'id': 'recipient-$index', 'address': 'buyer$index@example.invalid'},
  ],
  'missing': 0,
  'suppressed': 0,
  'testAvailable': false,
  'preview': {
    'subject': 'New venue',
    'heading': 'Organizer message',
    'replyTo': 'fixture@example.com',
    'html': '<h2>Organizer message</h2><p>The venue has moved.</p>',
  },
};

void main() {
  WidgetEnvironmentFixture.register();
  setUp(() {
    final logs = LocalizationLogFixture.install(expectedMissingCatalog: true);
    addTearDown(logs.dispose);
  });

  RichHtmlEditor editor(WidgetTester tester, {required bool subject}) =>
      tester.widget<RichHtmlEditor>(
        subject
            ? find.byType(RichHtmlEditor).first
            : find.byType(RichHtmlEditor).last,
      );

  Future<void> open(
    WidgetTester tester,
    BuyerEmailCommand command, {
    ValueNotifier<bool>? allowed,
    Future<void> Function()? refreshRights,
    bool keepDefaultHeading = false,
    bool loadComposition = false,
  }) async {
    tester.view.physicalSize = const Size(1100, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(
          body: ListenableBuilder(
            listenable: allowed ?? ValueNotifier(true),
            builder: (_, _) => BuyerEmailDialog(
              allowed: () => allowed?.value ?? true,
              occasionTitle: 'Spring concert',
              command: command,
              loadComposition: loadComposition,
              refreshRights: refreshRights ?? () async {},
            ),
          ),
        ),
      ),
    );
    await editor(
      tester,
      subject: true,
    ).controller.pasteHtml('<p>New venue</p>');
    if (!keepDefaultHeading) {
      final body = editor(tester, subject: false).controller;
      body.reset('');
      await body.pasteHtml('<p>The venue has moved.</p>');
    }
    await tester.pump();
  }

  Future<void> tap(WidgetTester tester, String label) async {
    final target = find.text(label).first;
    await tester.ensureVisible(target);
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> toggleOptions(WidgetTester tester, String key) async {
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    final header = find
        .descendant(
          of: find.byKey(ValueKey(key)),
          matching: find.byType(ListTile),
        )
        .first;
    await Scrollable.ensureVisible(tester.element(header), alignment: 0.1);
    await tester.pumpAndSettle();
    await tester.tap(header);
    await tester.pumpAndSettle();
  }

  Future<void> chooseTemplate(
    WidgetTester tester,
    EmailCompositionKind kind,
  ) async {
    final gallery = find.byKey(const ValueKey('email-template-options'));
    if (gallery.evaluate().isNotEmpty) {
      final tile = tester.widget<ExpansionTile>(
        find.descendant(of: gallery, matching: find.byType(ExpansionTile)),
      );
      if (!tile.controller!.isExpanded) {
        await toggleOptions(tester, 'email-template-options');
      }
    }
    final card = find.byKey(ValueKey('email-template-${kind.name}'));
    if (card.evaluate().isNotEmpty) {
      await tester.ensureVisible(card);
      await tester.tap(card);
      await tester.pumpAndSettle();
      return;
    }
    final picker = find.descendant(
      of: find.byType(EmailCompositionPicker),
      matching: find.byType(DropdownButton<EmailCompositionKind?>),
    );
    await tester.ensureVisible(picker);
    await tester.tap(picker);
    await tester.pumpAndSettle();
    await tap(tester, emailCompositionText(kind.name));
  }

  Future<void> fillComposition(
    WidgetTester tester,
    Map<EmailCompositionField, String> fields,
  ) async {
    for (final entry in fields.entries) {
      final field = find.byKey(ValueKey(entry.key));
      await tester.ensureVisible(field);
      await tester.enterText(field, entry.value);
    }
    await tester.pump();
  }

  testWidgets('arrival template uses the buyer preview without sending', (
    tester,
  ) async {
    Map<String, dynamic>? draft;
    await open(
      tester,
      (request) async {
        if (request['action'] == 'catalog') {
          return {
            'compositionKinds': ['arrival'],
          };
        }
        expect(request['action'], 'preview');
        draft = Map<String, dynamic>.from(request['draft'] as Map);
        final result = _preview(1);
        result['preview'] = {
          ...result['preview'] as Map,
          'from': 'platform@example.invalid',
          'text': 'Arrival plain-text preview',
        };
        return result;
      },
      keepDefaultHeading: true,
      loadComposition: true,
    );
    await editor(
      tester,
      subject: false,
    ).controller.pasteHtml('<p>Check in at the desk.</p>');
    await tester.pumpAndSettle();
    await chooseTemplate(tester, EmailCompositionKind.arrival);
    expect(draft, isNull);
    await toggleOptions(tester, 'email-palette-options');
    final palette = find.byKey(const ValueKey('email-palette-clean'));
    await tester.ensureVisible(palette);
    await tester.tap(palette);
    await tester.pumpAndSettle();
    await fillComposition(tester, {
      EmailCompositionField.heading: 'Check-in',
      EmailCompositionField.summary: 'The desk opens at 5 PM.',
      EmailCompositionField.when: 'Friday, 5 PM',
      EmailCompositionField.where: 'Main entrance',
    });
    await tap(tester, BuyerEmailStrings.preview);
    expect(draft?['composition'], {
      'kind': 'arrival',
      'heading': 'Check-in',
      'summary': 'The desk opens at 5 PM.',
      'when': 'Friday, 5 PM',
      'where': 'Main entrance',
      'palette': {'primary': '#4465A6', 'secondary': '#4465A6'},
    });
    expect(draft?['body'], isNot(contains('buyerNoticeHeading')));
    expect(find.byType(EmailCompositionPreview), findsOneWidget);
    await tap(tester, emailCompositionText('text'));
    expect(find.text('Arrival plain-text preview'), findsOneWidget);
  });

  testWidgets(
    'newsletter invitation selects the event separately from audience',
    (tester) async {
      tester.view.physicalSize = const Size(1100, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Map? saved;
      Map? liveDraft;
      Map? liveChoicePalette;
      const url = 'https://festival.example.invalid/registration';
      await tester.pumpWidget(
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: NewsletterDialog(
              unitId: 7,
              command: (request) async {
                switch (request['action']) {
                  case 'list':
                    return {
                      'available': true,
                      'livePreviewAvailable': true,
                      'defaultFrom': 'platform@example.invalid',
                      'forms': [
                        {'id': 12, 'title': 'Existing contacts'},
                      ],
                      'compositionKinds': ['invitation', 'information'],
                      'compositionTargets': [
                        {
                          'kind': 'invitation',
                          'occasionId': 42,
                          'occasionTitle': 'Summer festival',
                          'title': 'Registration',
                          'url': url,
                        },
                        {
                          'kind': 'information',
                          'occasionId': 42,
                          'occasionTitle': 'Summer festival',
                          'title': 'Program',
                        },
                      ],
                    };
                  case 'renderDraft':
                    liveDraft = request['draft'] as Map;
                    liveChoicePalette = request['choicePalette'] as Map?;
                    return {
                      'preview': {
                        'from': 'platform@example.invalid',
                        'subject':
                            'Live ${liveDraft!['subject'].toString().trim()}',
                        'html': '<p>Live ${liveDraft!['layout']}</p>',
                        'text': 'Live ${liveDraft!['layout']}',
                      },
                      'templatePreviews': {
                        'blank': '<p>Vlastní ukázka</p>',
                        'invitation': '<p>Ukázka pozvánky</p>',
                      },
                    };
                  case 'save':
                    expect(request['formIds'], [12]);
                    saved = request['draft'] as Map;
                    return {
                      ...request,
                      'id': request['campaignId'],
                      'revision': 1,
                    };
                  default:
                    throw StateError('Unexpected newsletter action');
                }
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(EmailPalettePicker), findsOneWidget);
      final invitationCard = find.byKey(
        const ValueKey('email-template-invitation'),
      );
      expect(invitationCard, findsNothing);
      expect(find.text(emailCompositionText('blank')), findsOneWidget);
      expect(find.text(emailCompositionText('paletteDefault')), findsOneWidget);
      await toggleOptions(tester, 'email-template-options');
      expect(
        find.descendant(
          of: invitationCard,
          matching: find.byType(EmailPreviewHtml),
        ),
        findsOneWidget,
      );
      await toggleOptions(tester, 'email-template-options');
      await toggleOptions(tester, 'email-palette-options');
      final paletteRail = find.descendant(
        of: find.byType(EmailPalettePicker),
        matching: find.byType(ListView),
      );
      await tester.ensureVisible(paletteRail);
      await tester.drag(paletteRail, const Offset(-5000, 0));
      await tester.pumpAndSettle();
      final palette = find.byKey(const ValueKey('email-palette-form-lime'));
      await tester.ensureVisible(palette);
      await tester.tap(palette);
      await tester.pumpAndSettle();
      expect(paletteRail, findsNothing);
      expect(liveChoicePalette, {'primary': '#827717', 'secondary': '#F9FBE7'});
      await tester.enterText(find.byType(TextField).first, 'Invitation');
      await editor(
        tester,
        subject: true,
      ).controller.pasteHtml('<p>Join us</p>');
      await editor(
        tester,
        subject: false,
      ).controller.pasteHtml('<p>Join us for music.</p>');
      await tester.pump();
      await chooseTemplate(tester, EmailCompositionKind.invitation);
      expect(editor(tester, subject: true).controller.singleLine, isTrue);
      final subjectField = find.byKey(const ValueKey('plain-email-subject'));
      expect(tester.widget<TextField>(subjectField).maxLines, 1);
      await tester.enterText(subjectField, 'Velehrad invitation');
      await tester.pump();
      expect(
        editor(tester, subject: true).controller.plainText,
        'Velehrad invitation',
      );
      await tester.ensureVisible(find.byType(DropdownButton<int>));
      await tester.tap(find.byType(DropdownButton<int>));
      await tester.pumpAndSettle();
      await tap(tester, 'Summer festival');
      await fillComposition(tester, {
        EmailCompositionField.heading: 'Summer festival',
        EmailCompositionField.summary: 'Meet us for an evening of music.',
        EmailCompositionField.when: 'Friday, 6 PM',
        EmailCompositionField.where: 'Town square',
      });
      final label = find.byKey(const ValueKey('newsletter-action-label'));
      await tester.ensureVisible(label);
      await tester.enterText(label, 'Register');
      await tester.pumpAndSettle();
      expect(saved, isNull);
      expect(find.text('Live Velehrad invitation'), findsOneWidget);
      expect(liveDraft?['layout'], 'classic');
      final featured = find.byKey(const ValueKey('newsletter-layout-featured'));
      await tester.ensureVisible(featured);
      await tester.tap(featured);
      await tester.pumpAndSettle();
      expect(saved, isNull);
      expect(liveDraft?['layout'], 'featured');
      final classic = find.byKey(const ValueKey('newsletter-layout-classic'));
      await tester.ensureVisible(classic);
      await tester.tap(classic);
      await tester.pumpAndSettle();
      await tap(tester, newsletterText('save'));
      expect(saved?['composition']?['occasionId'], 42);
      expect(saved?['composition']?['palette'], liveChoicePalette);
      expect(saved?['action'], {'label': 'Register', 'url': url});
      await toggleOptions(tester, 'email-template-options');
      final carousel = find.descendant(
        of: find.byType(EmailCompositionCards),
        matching: find.byType(ListView),
      );
      await tester.ensureVisible(carousel);
      await tester.drag(carousel, const Offset(-640, 0));
      await tester.pumpAndSettle();
      final thanks = find.byKey(const ValueKey('email-template-thanks'));
      await tester.ensureVisible(thanks);
      await tester.tap(thanks);
      await tester.pumpAndSettle();
      expect(liveDraft?['composition']?['preset'], 'thanks');
      expect(liveDraft?['body'].toString().trim(), 'Join us for music.');
    },
  );

  Future<void> authorizeSend(WidgetTester tester) async {
    await tap(tester, BuyerEmailStrings.preview);
    await tap(tester, BuyerEmailStrings.purpose);
    await tap(tester, BuyerEmailStrings.confirm(4));
    await tap(tester, BuyerEmailStrings.send);
  }

  testWidgets('locked action opens verification for the current organizer', (
    tester,
  ) async {
    final rights = RightsService.occasionLinkModelNotifier;
    addTearDown(() => rights.value = null);
    final organizer = OccasionLinkModel.fromJson({
      'code': 200,
      'occasion': {'id': 42},
      'unit': {'id': 7},
      'user_info': {'id': 'organizer'},
      'capabilities': {
        AuthorizationCapabilities.unitLegalProfileWrite: true,
        AuthorizationCapabilities.ordersRead: true,
        AuthorizationCapabilities.ordersBuyerEmailSend: true,
      },
    });
    rights.value = organizer;
    var status = 'verified';
    final verification = DbUnitVerification(
      rpc: (name, params) async {
        expect(name, 'get_unit_legal_profile');
        expect(params, {'p_unit': 7});
        return {
          'code': 200,
          'profile': {'unitId': 7, 'revision': 1, 'status': status},
        };
      },
    );
    final router = RootStackRouter.build(
      routes: [
        AutoRoute(
          page: PageInfo(
            'Orders',
            builder: (_) => Scaffold(
              body: BuyerEmailAction(
                occasionId: 42,
                verification: verification,
              ),
            ),
          ),
          path: '/',
        ),
        AutoRoute(
          page: PageInfo(
            'Verification',
            builder: (data) => Scaffold(
              body: Text('Verification for unit ${data.params.getInt('id')}'),
            ),
          ),
          path: '/unit/:id/edit/settings/legal-profile',
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router.config()));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.mail_outline), findsOneWidget);

    rights.value = organizer.copyWith(
      capabilities: {
        ...organizer.capabilities,
        AuthorizationCapabilities.ordersBuyerEmailSend: false,
      },
    );
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.lock_outline), findsOneWidget);
    await tap(tester, BuyerEmailStrings.open);
    expect(find.text(BuyerEmailStrings.unavailable), findsOneWidget);
    expect(find.text(BuyerEmailStrings.verificationRequired), findsNothing);
    expect(find.text(VerificationStrings.text('title')), findsNothing);
    await router.maybePop();
    await tester.pumpAndSettle();

    status = 'unverified';
    await tap(tester, BuyerEmailStrings.open);
    expect(find.text(BuyerEmailStrings.verificationRequired), findsOneWidget);
    expect(find.byType(BuyerEmailDialog), findsNothing);
    expect(find.byType(RichHtmlEditor), findsNothing);
    await tap(tester, VerificationStrings.text('title'));
    expect(find.text('Verification for unit 7'), findsOneWidget);

    await router.maybePop();
    rights.value = organizer.copyWith(
      capabilities: {AuthorizationCapabilities.ordersRead: true},
    );
    await tester.pumpAndSettle();
    expect(find.text(BuyerEmailStrings.open), findsNothing);
  });

  testWidgets(
    'the shared chooser renders an inline variable and invalidates the preview',
    (tester) async {
      final requests = <Map<String, dynamic>>[];
      await open(tester, (request) async {
        requests.add(request);
        return _preview(4);
      });
      await tap(tester, BuyerEmailStrings.preview);
      expect(find.text(BuyerEmailStrings.send), findsOneWidget);

      expect(find.byType(RichHtmlEditor), findsNothing);
      expect(requests.last.containsKey('includeWaitlist'), isFalse);
      await tap(tester, BuyerEmailStrings.editMessage);
      await tap(tester, BuyerEmailStrings.includeWaitlist);
      final body = editor(tester, subject: false).controller;
      final greeting = body.authoring!.entry('greeting')!;
      await tester.tap(find.byIcon(Icons.alternate_email).last);
      await tester.pumpAndSettle();
      await tap(tester, greeting.label);

      expect(find.text(greeting.label), findsOneWidget);
      expect(find.text('{{greeting}}', findRichText: true), findsNothing);
      expect(find.text(BuyerEmailStrings.send), findsNothing);
      await tap(tester, BuyerEmailStrings.preview);
      expect(requests.last['draft']['body'], contains('{{greeting}}'));
      expect(requests.last['includeWaitlist'], isTrue);
    },
  );

  testWidgets('rich clipboard content stays plain in the outgoing draft', (
    tester,
  ) async {
    Map<String, dynamic>? request;
    await open(tester, (value) async {
      request = value;
      return _preview(4);
    });

    final subject = editor(tester, subject: true).controller;
    final body = editor(tester, subject: false).controller;
    subject.reset('<p>{{occasionTitle}}</p>');
    body.reset('<p></p>');
    await tester.pump();
    await body.pasteHtml(
      '<p><b>{{greeting}}</b></p><p><a href="https://example.invalid">'
      'The venue has moved.</a><img src="https://example.invalid/image"></p>',
    );
    await tester.pumpAndSettle();

    expect(find.text('Spring concert'), findsOneWidget);
    expect(find.byIcon(Icons.format_bold), findsNothing);
    expect(find.byIcon(Icons.link), findsNothing);
    await tap(tester, BuyerEmailStrings.preview);
    expect(request!['draft'], {
      'subject': '{{occasionTitle}}',
      'body': '{{greeting}}\nThe venue has moved.',
      'bodyFormat': 'template',
    });
  });

  testWidgets('send requirements stay visible above the desktop actions', (
    tester,
  ) async {
    await open(tester, (_) async {
      final preview = _preview(4);
      (preview['preview'] as Map)['html'] = List.filled(
        25,
        '<p>This long preview must scroll.</p>',
      ).join();
      return preview;
    });
    await tap(tester, BuyerEmailStrings.preview);

    expect(find.text(BuyerEmailStrings.purpose).hitTestable(), findsOneWidget);
    expect(
      find.text(BuyerEmailStrings.confirm(4)).hitTestable(),
      findsOneWidget,
    );
    expect(find.text(BuyerEmailStrings.send).hitTestable(), findsOneWidget);
    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpAndSettle();
    expect(find.text(BuyerEmailStrings.send).hitTestable(), findsOneWidget);
    await tester.ensureVisible(find.text(BuyerEmailStrings.confirm(4)));
    await tester.pumpAndSettle();
    expect(
      find.text(BuyerEmailStrings.confirm(4)).hitTestable(),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('Backspace removes the default heading from the outgoing draft', (
    tester,
  ) async {
    Map<String, dynamic>? request;
    await open(tester, (value) async {
      request = value;
      return _preview(1);
    }, keepDefaultHeading: true);
    final body = editor(tester, subject: false).controller;
    const token = '{{buyerNoticeHeading}}';
    expect(body.templateUsage['buyerNoticeHeading'], 1);
    expect(body.plainText.trim(), token);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, BuyerEmailStrings.preview),
          )
          .onPressed,
      isNull,
    );

    body.focusNode.requestFocus();
    await tester.pumpAndSettle();
    final heading = body.editor.document.whereType<TextNode>().first;
    body.editor.execute([
      ChangeSelectionRequest(
        DocumentSelection.collapsed(
          position: DocumentPosition(
            nodeId: heading.id,
            nodePosition: const TextNodePosition(offset: 1),
          ),
        ),
        SelectionChangeType.placeCaret,
        SelectionReason.userInteraction,
      ),
    ]);
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pumpAndSettle();

    expect(body.templateUsage['buyerNoticeHeading'], isNull);
    expect(body.plainText.trim(), isEmpty);
    await body.pasteHtml('<p>The venue has moved.</p>');
    await tester.pumpAndSettle();
    await tap(tester, BuyerEmailStrings.preview);
    final outgoing = request!['draft'] as Map;
    expect(outgoing['subject'], 'New venue');
    expect((outgoing['body'] as String).trim(), 'The venue has moved.');
    expect(outgoing['bodyFormat'], 'template');
  });

  testWidgets('recipient selection changes the confirmed count and payload', (
    tester,
  ) async {
    Map<String, dynamic>? send;
    await open(tester, (request) async {
      if (request['action'] == 'preview') return _preview(4);
      send = request;
      return _batch;
    });
    await tap(tester, BuyerEmailStrings.preview);
    await tap(tester, BuyerEmailStrings.purpose);
    await tap(tester, BuyerEmailStrings.confirm(4));
    await tap(tester, BuyerEmailStrings.editRecipients);
    await tap(tester, BuyerEmailStrings.excludeAllRecipients);
    expect(find.text(BuyerEmailStrings.recipients(0)), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, BuyerEmailStrings.send),
          )
          .onPressed,
      isNull,
    );
    await tap(tester, BuyerEmailStrings.selectAllRecipients);
    await tap(tester, 'buyer2@example.invalid');
    await tap(tester, BuyerEmailStrings.hideRecipients);

    expect(find.text(BuyerEmailStrings.recipients(3)), findsOneWidget);
    expect(find.text(BuyerEmailStrings.excluded(1)), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, BuyerEmailStrings.send),
          )
          .onPressed,
      isNull,
    );
    await tap(tester, BuyerEmailStrings.confirm(3));
    await tap(tester, BuyerEmailStrings.send);
    expect(send!['confirmedCount'], 3);
    expect(send!['excludedRecipientIds'], ['recipient-2']);
  });

  testWidgets(
    'message preview renders email HTML and rejects untrusted images',
    (tester) async {
      const untrusted = 'https://other.example.invalid/banner.jpg';
      final response = _preview(4);
      final message = response['preview'] as Map;
      message['bannerUrl'] = untrusted;
      message['html'] = '<p>Rendered notice</p><img src="$untrusted">';
      await open(tester, (_) async => response);
      await tap(tester, BuyerEmailStrings.preview);
      final preview = tester.widget<EmailPreviewHtml>(
        find.byType(EmailPreviewHtml),
      );
      expect(preview.html, contains('Rendered notice'));
      expect(preview.allowedRemoteImageSources, isEmpty);

      for (final dark in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            builder: DependencyMaterialBridge.builder,
            theme: dark ? ThemeData.dark() : ThemeData.light(),
            home: const Scaffold(
              body: EmailPreviewHtml(
                preserveMessageColors: true,
                html:
                    '<body data-festapp-dark-style="background-color:#15171b;color:#f2f4f8">'
                    '<div style="overflow:hidden;border:1px solid #d5c4a8;border-radius:24px">'
                    '<table width="100%" cellpadding="0" cellspacing="0" style="width:100%;table-layout:fixed"><tr>'
                    '<td bgcolor="#edf3fa" style="padding:20px">'
                    '<p style="color:#24486b" data-festapp-dark-style="color:#d3e6f9;'
                    'display:none;background-image:url(https://example.invalid/pixel)">Rendered newsletter</p>'
                    '<a href="https://example.invalid" '
                    'style="background:#40336d;color:white">Action</a>'
                    '<div style="background-image:url(https://example.invalid/pixel)"></div>'
                    '</td></tr></table></div></body>',
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final rendered = tester.widget<HtmlWidget>(find.byType(HtmlWidget));
        expect(
          rendered.textStyle?.color,
          dark ? const Color(0xfff2f4f8) : const Color(0xff202124),
        );
        expect(rendered.html, contains('background-color: #edf3fa'));
        expect(rendered.html, contains('color:#24486b'));
        expect(
          rendered.html,
          dark ? contains('color:#d3e6f9') : isNot(contains('color:#d3e6f9')),
        );
        expect(rendered.html, contains('background-color: #40336d'));
        expect(rendered.html, contains('padding:20px'));
        final card = find.byWidgetPredicate(
          (widget) =>
              widget is Container &&
              widget.clipBehavior != Clip.none &&
              widget.decoration ==
                  BoxDecoration(
                    border: Border.all(color: const Color(0xffd5c4a8)),
                    borderRadius: BorderRadius.circular(24),
                  ),
        );
        final cell = find.byWidgetPredicate(
          (widget) =>
              widget is Container &&
              widget.decoration ==
                  const BoxDecoration(color: Color(0xffedf3fa)),
        );
        expect(
          tester.getSize(cell).width,
          closeTo(tester.getSize(card).width - 2, 0.1),
        );
        expect(rendered.html, isNot(contains('display:none')));
        expect(rendered.html, isNot(contains('https://example.invalid')));
      }
    },
  );

  testWidgets(
    'long subjects scroll horizontally and keep their line breaks out',
    (tester) async {
      await open(tester, (_) async => _preview(4));
      final subject = editor(tester, subject: true).controller;
      final field = find.byType(RichHtmlEditor).first;
      final firstPart = List.filled(
        8,
        'Pozvánka na Absolventský Velehrad',
      ).join(' ');
      subject.reset('');
      subject.focusNode.requestFocus();
      await tester.pumpAndSettle();
      await subject.pasteHtml('<p>$firstPart</p><p>Přihlášení je otevřené</p>');
      await tester.pumpAndSettle();
      expect(subject.plainText, '$firstPart Přihlášení je otevřené');

      final node = subject.editor.document.first;
      final layout = subject.layoutKey.currentState! as DocumentLayout;
      final start = layout.getRectForPosition(
        DocumentPosition(nodeId: node.id, nodePosition: node.beginningPosition),
      )!;
      final end = layout.getRectForPosition(
        DocumentPosition(nodeId: node.id, nodePosition: node.endPosition),
      )!;
      final horizontal = find.descendant(
        of: field,
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is SingleChildScrollView &&
              widget.scrollDirection == Axis.horizontal,
        ),
      );
      final position = tester
          .widget<SingleChildScrollView>(horizontal)
          .controller!
          .position;
      expect(end.top, closeTo(start.top, 0.1));
      expect(end.left, greaterThan(position.viewportDimension));
      expect(position.pixels, greaterThan(0));
    },
  );

  testWidgets(
    'the caret follows focus between the subject and body',
    (tester) async {
      await open(tester, (_) async => _preview(4));
      final subject = editor(tester, subject: true).controller;
      final body = editor(tester, subject: false).controller;
      final subjectField = find.byType(RichHtmlEditor).first;
      final bodyField = find.byType(RichHtmlEditor).last;

      for (final (active, activeField, inactiveField) in [
        (subject, subjectField, bodyField),
        (body, bodyField, subjectField),
        (subject, subjectField, bodyField),
      ]) {
        active.focusNode.requestFocus();
        await tester.pumpAndSettle();
        expect(active.focusNode.hasPrimaryFocus, isTrue);
        expect(subject.editor.composer.selection, isNotNull);
        expect(body.editor.composer.selection, isNotNull);
        final caret = find.byKey(DocumentKeys.caret);
        expect(
          find.descendant(of: activeField, matching: caret),
          findsOneWidget,
        );
        expect(
          find.descendant(of: inactiveField, matching: caret),
          findsNothing,
        );
      }
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
      TargetPlatform.macOS,
    }),
  );

  testWidgets('empty audience and lost context disable send', (tester) async {
    final allowed = ValueNotifier(true);
    int commands = 0;
    await open(tester, (_) async {
      commands++;
      return _preview(0);
    }, allowed: allowed);
    await tap(tester, BuyerEmailStrings.preview);
    expect(find.text(BuyerEmailStrings.noRecipients), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, BuyerEmailStrings.send),
          )
          .onPressed,
      isNull,
    );
    allowed.value = false;
    await tester.pumpAndSettle();
    expect(find.text(BuyerEmailStrings.send), findsNothing);
    expect(find.text(BuyerEmailStrings.denied), findsOneWidget);
    expect(commands, 1);
  });

  testWidgets(
    'audience conflict requires a new preview and preserves the draft',
    (tester) async {
      await open(tester, (request) async {
        if (request['action'] == 'preview') return _preview(4);
        throw const FunctionException(
          status: 409,
          details: {'code': 'buyer_email_audience_changed'},
        );
      });
      await authorizeSend(tester);
      expect(find.text(BuyerEmailStrings.changed), findsOneWidget);
      expect(find.text(BuyerEmailStrings.send), findsNothing);
      expect(
        editor(tester, subject: false).controller.plainText,
        'The venue has moved.',
      );
    },
  );

  testWidgets('budget rejection keeps confirmed preview available', (
    tester,
  ) async {
    await open(tester, (request) async {
      if (request['action'] == 'preview') return _preview(4);
      throw const FunctionException(status: 429);
    });
    await authorizeSend(tester);
    expect(find.text(BuyerEmailStrings.limit), findsOneWidget);
    expect(find.text(BuyerEmailStrings.send), findsOneWidget);
  });

  testWidgets(
    'timeout recovers the committed batch using the original request',
    (tester) async {
      String? original;
      await open(tester, (request) async {
        switch (request['action']) {
          case 'preview':
            return _preview(4);
          case 'send':
            original = request['requestId'] as String;
            throw TimeoutException('fixture');
          default:
            expect(request['requestId'], original);
            return _batch;
        }
      });
      await tap(tester, BuyerEmailStrings.includeWaitlist);
      await authorizeSend(tester);
      expect(find.text(BuyerEmailStrings.unknown), findsOneWidget);
      await tap(tester, BuyerEmailStrings.recover);
      expect(find.text(BuyerEmailStrings.queued), findsOneWidget);
      expect(find.text(BuyerEmailStrings.result('waiting', 4)), findsOneWidget);
      await tap(tester, BuyerEmailStrings.newMessage);
      expect(
        tester
            .widget<CheckboxListTile>(
              find.widgetWithText(
                CheckboxListTile,
                BuyerEmailStrings.includeWaitlist,
              ),
            )
            .value,
        isFalse,
      );
      expect(
        editor(tester, subject: true).controller.plainText.trim(),
        isEmpty,
      );
      expect(
        editor(tester, subject: false).controller.plainText.trim(),
        '{{buyerNoticeHeading}}',
      );
    },
  );

  testWidgets('revoked organizer context refreshes and preserves the draft', (
    tester,
  ) async {
    var refreshes = 0;
    await open(
      tester,
      (request) async {
        if (request['action'] == 'preview') return _preview(4);
        throw const FunctionException(status: 403);
      },
      refreshRights: () async {
        refreshes++;
      },
    );
    await authorizeSend(tester);
    expect(find.text(BuyerEmailStrings.denied), findsOneWidget);
    expect(
      editor(tester, subject: false).controller.plainText,
      'The venue has moved.',
    );
    expect(find.text(BuyerEmailStrings.send), findsNothing);
    expect(refreshes, 1);
  });
  testWidgets('newsletter confirms only selected addresses from its preview', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1100, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Map<String, dynamic>? confirmation;
    final forms = <Map<String, dynamic>>[];
    var hasRecipients = false;
    var revision = 0;
    var statusChecks = 0;
    Map<String, dynamic>? deliveryQuery;
    Map<String, dynamic>? savedDraft;
    Future<Map<String, dynamic>> command(Map<String, dynamic> input) async {
      expect(input['unitId'], 7);
      expect(input.containsKey('occasionId'), isFalse);
      final data = switch (input['action']) {
        'list' => {
          'available': true,
          'preferredSenderId': 'sender',
          'defaultFrom': 'platform@example.invalid',
          'senders': [
            {
              'id': 'sender',
              'address': 'custom@example.invalid',
              'verified': true,
            },
          ],
          'forms': forms,
        },
        'save' => {
          ...input,
          'id': input['campaignId'],
          'state': 'draft',
          'revision': ++revision,
        },
        'preview' => {
          'count': hasRecipients ? 9 : 0,
          'recipientList': [
            if (hasRecipients)
              for (var i = 0; i < 9; i++) 'person$i@example.invalid',
          ],
          'previewKey': 'approved',
          'maxRecipients': 0,
          'preview': {
            'from': 'custom@example.invalid',
            'subject': 'New venue',
            'wrapperHtml':
                '<img src="https://img.festapp.net/images/banner.png">',
            'html': '<p>The venue has moved.</p>',
            'imageSources': ['https://img.festapp.net/images/campaign.jpg'],
          },
        },
        'confirm' => {
          'id': input['campaignId'],
          'state': 'queued',
          'canStop': true,
          'counts': {'pending': 7},
        },
        'status' => {
          'id': input['campaignId'],
          'state': 'queued',
          'canStop': false,
          'counts': {++statusChecks == 1 ? 'sending' : 'unknown': 7},
        },
        'deliveryPage' => {
          'rows': [
            {
              'id': 'recipient-1',
              'message_kind': 'newsletter',
              'state': 'bounce',
              'recipient': 'person1@example.invalid',
              'opened_at': '2025-01-01T10:00:00Z',
              'tracking_policy': 'open',
            },
          ],
          'next': null,
        },
        'deliveryDetail' => {
          'message': {
            'tracking_policy': 'open',
            'opened_at': '2025-01-01T10:00:00Z',
          },
          'events': [
            {'type': 'delivery', 'at': '2025-01-01T09:00:00Z'},
            {'type': 'bounce', 'at': '2025-01-01T12:00:00Z'},
          ],
        },
        _ => throw StateError('Unexpected newsletter action'),
      };
      if (input['action'] == 'save') {
        expect(input['senderId'], 'sender');
        expect(input['formIds'], [12]);
        savedDraft = (input['draft'] as Map).cast<String, dynamic>();
      }
      if (input['action'] == 'confirm') confirmation = input;
      if (input['action'] == 'deliveryPage') deliveryQuery = input;
      return data;
    }

    await tester.pumpWidget(
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(body: NewsletterDialog(unitId: 7, command: command)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(newsletterText('noForms')), findsOneWidget);
    expect(find.text(newsletterText('preview')), findsNothing);
    expect(find.text(newsletterText('send')), findsNothing);
    forms.addAll([
      {'id': 12, 'title': 'Spring concert'},
      {'id': 13, 'title': 'Summer concert'},
    ]);
    expect(find.text(newsletterText('refresh')), findsNothing);
    await tester.pump(const Duration(seconds: 30));
    await tester.pumpAndSettle();
    expect(find.text(newsletterText('chooseForms')), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, newsletterText('preview')),
          )
          .onPressed,
      isNull,
    );
    await tap(tester, 'Spring concert');
    expect(
      tester
          .widget<DropdownButton<String>>(find.byType(DropdownButton<String>))
          .value,
      'sender',
    );
    await tester.enterText(find.byType(TextField).first, 'Venue news');
    await editor(
      tester,
      subject: true,
    ).controller.pasteHtml('<p>New venue</p>');
    await editor(
      tester,
      subject: false,
    ).controller.pasteHtml('<p>The venue has moved.</p>');
    await tester.pump();
    final featured = find.byKey(const ValueKey('newsletter-layout-featured'));
    await tester.ensureVisible(featured);
    await tester.tap(featured);
    await tester.pumpAndSettle();
    expect(
      editor(tester, subject: true).controller.plainText.trim(),
      'New venue',
    );
    expect(
      editor(tester, subject: false).controller.plainText.trim(),
      'The venue has moved.',
    );
    await tap(tester, newsletterText('preview'));
    expect(find.text(newsletterText('noRecipients')), findsOneWidget);
    expect(savedDraft?['layout'], 'featured');
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, newsletterText('send')),
          )
          .onPressed,
      isNull,
    );
    expect(confirmation, isNull);
    await tap(tester, newsletterText('editDraft'));
    expect(find.text('Venue news'), findsOneWidget);
    expect(
      editor(tester, subject: true).controller.plainText.trim(),
      'New venue',
    );
    final gallery = find.byKey(const ValueKey('newsletter-layout-gallery'));
    await tester.ensureVisible(gallery);
    await tester.tap(gallery);
    await tester.pumpAndSettle();
    final action = find.byKey(const ValueKey('newsletter-action'));
    await tester.ensureVisible(action);
    await tester.tap(action);
    await tester.pumpAndSettle();
    final actionLabel = find.byKey(const ValueKey('newsletter-action-label'));
    final actionUrl = find.byKey(const ValueKey('newsletter-action-url'));
    await tester.ensureVisible(actionLabel);
    await tester.enterText(actionLabel, 'View event');
    await tester.ensureVisible(actionUrl);
    await tester.enterText(actionUrl, 'https://example.invalid/spring');
    hasRecipients = true;
    await tap(tester, newsletterText('preview'));
    expect(find.text('person0@example.invalid'), findsOneWidget);
    final received = tester.widget<EmailReceivedMessage>(
      find.byType(EmailReceivedMessage),
    );
    expect(find.text(NewsletterLayoutStrings.footer), findsOneWidget);
    expect(savedDraft?['layout'], 'gallery');
    expect(savedDraft?['subject'], 'New venue');
    expect(savedDraft?['body'], 'The venue has moved.');
    expect(savedDraft?['action'], {
      'label': 'View event',
      'url': 'https://example.invalid/spring',
    });
    expect(received.html, '<p>The venue has moved.</p>');
    expect(received.preserveMessageColors, isTrue);
    expect(received.senderAddress, 'custom@example.invalid');
    expect(received.subject, 'New venue');
    expect(received.allowedRemoteImageSources, {
      'https://img.festapp.net/images/banner.png',
      'https://img.festapp.net/images/campaign.jpg',
    });
    tester.view.physicalSize = const Size(390, 740);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    tester.view.physicalSize = const Size(1100, 1200);
    await tester.pumpAndSettle();

    await tap(tester, BuyerEmailStrings.excludeAllRecipients);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, newsletterText('send')),
          )
          .onPressed,
      isNull,
    );
    await tap(tester, BuyerEmailStrings.selectAllRecipients);
    await tap(tester, 'person0@example.invalid');
    await tester.enterText(find.byType(TextField).last, 'person8');
    await tester.pump();
    await tap(tester, 'person8@example.invalid');
    await tap(tester, BuyerEmailStrings.hideRecipients);
    await tap(tester, newsletterText('send'));
    await tester.tap(
      find.widgetWithText(FilledButton, newsletterText('send')).last,
    );
    await tester.pumpAndSettle();
    expect(confirmation?['confirmedCount'], 7);
    expect(confirmation?['excludedRecipientMask'], '0101');
    expect(confirmation?['previewKey'], 'approved');
    expect(jsonEncode(confirmation), isNot(contains('@example.invalid')));
    expect(find.text(newsletterText('result_pending')), findsWidgets);
    expect(find.text(newsletterText('stop')), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.text(newsletterText('result_sending')), findsWidgets);
    expect(find.text(newsletterText('stop')), findsNothing);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.text(newsletterText('result_unknown')), findsWidgets);
    await tester.pump(const Duration(seconds: 5));
    expect(statusChecks, 2);
    await tap(tester, EmailDeliveryStrings.history);
    expect(find.text('person1@example.invalid'), findsOneWidget);
    expect(
      find.text(EmailDeliveryStrings.state('bounce').toUpperCase()),
      findsOneWidget,
    );
    expect(find.text(EmailDeliveryStrings.state('open')), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, 'person1');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(deliveryQuery?['search'], 'person1');
    await tester.tap(find.byTooltip(CommonStrings.detailsLabel).last);
    await tester.pumpAndSettle();
    expect(
      find.textContaining(EmailDeliveryStrings.state('delivery')),
      findsWidgets,
    );
  });

  testWidgets('newsletter imports consent records and previews without forms', (
    tester,
  ) async {
    expect(
      Csv().decode(
        newsletterContactsCsv([
          {
            'email': 'reader@example.invalid',
            'firstName': 'Eva',
            'lastName': 'Nová, "Jr."',
            'consentedAt': '2025-03-20T00:00:00Z',
            'source': '=untrusted()',
            'activityConsentedAt': '2025-03-20T00:00:00Z',
            'activityConsentSource': 'Historical CSV',
          },
        ]),
      ),
      [
        ['email', 'first_name', 'last_name', 'consented_at', 'consent_source'],
        [
          'reader@example.invalid',
          'Eva',
          'Nová, "Jr."',
          '2025-03-20T00:00:00Z',
          "'=untrusted()",
        ],
      ],
    );
    tester.view.physicalSize = const Size(1100, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final external = <Map<String, dynamic>>[];
    var imports = 0;
    var sends = 0;
    var testStatusRequests = 0;
    Future<Map<String, dynamic>> command(Map<String, dynamic> input) async {
      switch (input['action']) {
        case 'list':
          return {
            'available': true,
            'verified': true,
            'externalCount': external.length,
            'forms': [],
          };
        case 'exportContacts':
          return {
            'contacts': external,
            'asOf': '2026-03-20T00:00:00Z',
            'organizerRevision': 1,
          };
        case 'saveContacts':
          expect(input['organizerRevision'], 1);
          expect(input['removals'], isEmpty);
          if ((input['contacts'] as List).isNotEmpty) {
            imports++;
            expect(input['updates'], isEmpty);
            expect(input['consentConfirmed'], isTrue);
            expect(input['contacts'], [
              {
                'email': 'reader@example.invalid',
                'consentedAt': '2025-03-20T00:00:00.000Z',
                'source': 'Sign-up archive',
                'firstName': 'Eva',
                'lastName': 'Horská',
              },
            ]);
            external.add({
              ...(input['contacts'] as List).single as Map<String, dynamic>,
              'id': 'external-contact',
            });
            return {'added': 1, 'skipped': 0};
          }
          expect(input['consentConfirmed'], isFalse);
          expect(input['updates'], [
            {
              'contactId': 'external-contact',
              'firstName': 'Eva',
              'lastName': 'Nová',
              'previousFirstName': 'Eva',
              'previousLastName': 'Horská',
            },
          ]);
          external.single['lastName'] = 'Nová';
          return {'updated': 1};
        case 'save':
          expect(input['includeExternal'], isTrue);
          expect(input['formIds'], isEmpty);
          return {
            ...input,
            'id': input['campaignId'],
            'state': 'draft',
            'revision': 1,
          };
        case 'test':
          return {};
        case 'status':
          testStatusRequests++;
          return {'testState': 'delivery'};
        case 'preview':
          return {
            'testAvailable': true,
            'recipientList': ['reader@example.invalid'],
            'recipientNames': ['Eva Nová'],
            'count': 1,
            'previewKey': 'external-preview',
            'preview': {
              'from': 'platform@example.invalid',
              'subject': 'Concert programme',
              'html': '<p>The programme is ready.</p>',
            },
          };
        case 'confirm':
          sends++;
          throw StateError('The test must not send a newsletter');
        default:
          throw StateError('Unexpected newsletter action');
      }
    }

    await tester.pumpWidget(
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(
          body: NewsletterDialog(occasionId: 42, command: command),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(newsletterContactsText('noForms')), findsOneWidget);
    await tap(tester, newsletterContactsText('manage'));
    expect(find.text(newsletterContactsText('export')), findsOneWidget);
    await tap(tester, newsletterContactsText('add'));
    final addresses = find.widgetWithText(
      TextField,
      newsletterContactsText('address'),
    );
    await tester.enterText(
      addresses,
      'email,consented_at,consent_source\nreader@example.invalid,2025-02-31,Sign-up archive',
    );
    final submit = find.widgetWithText(
      FilledButton,
      newsletterContactsText('import'),
    );
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
    await tap(tester, newsletterContactsText('confirmConsent'));
    await tap(tester, newsletterContactsText('import'));
    expect(imports, 0);
    final dropRegion = find.byType(EditorFileDropRegion);
    await tester.ensureVisible(dropRegion);
    await tester.pumpAndSettle();
    await pluginDrop(tester, tester.getCenter(dropRegion), [
      droppedFile(
        'contacts.csv',
        utf8.encode(
          'email,consented_at,consent_source,Given,Family,activity_consented_at\n'
          'reader@example.invalid,2025-03-20,Sign-up archive,Eva,Horská,discard',
        ),
      ),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('contacts.csv'), findsOneWidget);
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
    for (final (field, choice) in [
      ('firstName', '4 · Given'),
      ('lastName', '5 · Family'),
    ]) {
      final dropdown = find.byKey(ValueKey('newsletter-contact-column-$field'));
      await tester.ensureVisible(dropdown);
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      await tester.tap(find.text(choice).last);
      await tester.pumpAndSettle();
    }
    await tap(tester, newsletterContactsText('confirmConsent'));
    await tap(tester, newsletterContactsText('import'));
    expect(imports, 0);
    expect(external, isEmpty);
    expect(find.text('Eva'), findsOneWidget);
    expect(find.text('Horská'), findsOneWidget);
    await tap(tester, CommonStrings.save);
    expect(imports, 1);
    final grid = tester
        .widget<SingleTableDataGrid>(
          find.byWidgetPredicate((widget) => widget is SingleTableDataGrid),
        )
        .controller;
    final row = grid.stateManager.rows.single;
    grid.stateManager.changeCellValue(row.cells['lastName']!, 'Nová');
    await tester.pumpAndSettle();
    expect(external.single['lastName'], 'Horská');
    await tap(tester, CommonStrings.save);
    expect(external.single['lastName'], 'Nová');
    expect(find.text('Nová'), findsOneWidget);
    expect(find.text('reader@example.invalid'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.delete_forever));
    await tester.pumpAndSettle();
    expect(grid.deletedRows, hasLength(1));
    expect(external, hasLength(1));
    await tap(tester, DataGridStrings.discardChanges);
    await tap(tester, CommonStrings.ok);
    expect(grid.deletedRows, isEmpty);
    expect(external, hasLength(1));
    await tester.tap(find.byTooltip(CommonStrings.close).last);
    await tester.pumpAndSettle();
    await tap(tester, newsletterContactsText('title'));
    await tester.enterText(find.byType(TextField).first, 'Concert programme');
    await editor(
      tester,
      subject: true,
    ).controller.pasteHtml('<p>Concert programme</p>');
    await editor(
      tester,
      subject: false,
    ).controller.pasteHtml('<p>The programme is ready.</p>');
    final body = editor(tester, subject: false);
    final bodyWidget = find.byKey(ObjectKey(body.controller));
    await tester.ensureVisible(bodyWidget);
    await tester.pumpAndSettle();
    final rect = tester.getRect(bodyWidget);
    await tester.tapAt(rect.bottomLeft + const Offset(30, -15));
    await tester.pumpAndSettle();
    expect(body.controller.focusNode.hasFocus, isTrue);
    expect(
      (body.controller.editor.composer.selection?.extent.nodePosition
              as TextNodePosition?)
          ?.offset,
      'The programme is ready.'.length,
    );
    await tester.pump();
    await tap(tester, newsletterText('preview'));
    expect(find.text('reader@example.invalid'), findsOneWidget);
    expect(find.text('Eva Nová'), findsOneWidget);
    await tap(tester, newsletterText('test'));
    expect(find.text('NewsletterCampaign.testStatus'), findsOneWidget);
    final testButton = find.widgetWithText(TextButton, newsletterText('test'));
    expect(tester.widget<TextButton>(testButton).onPressed, isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(testStatusRequests, 1);
    expect(tester.widget<TextButton>(testButton).onPressed, isNotNull);

    await tap(tester, 'reader@example.invalid');
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, newsletterText('send')),
          )
          .onPressed,
      isNull,
    );
    expect(sends, 0);
  });

  testWidgets(
    'sender DNS guide copies exact records and prepares a mail draft',
    (tester) async {
      const txt = '_festapp-newsletter.news.example.invalid';
      const proof = 'proof+change=1&test';
      const dkim = {
        'name': 'abc._domainkey.news.example.invalid',
        'value': 'abc.dkim.amazonses.com',
      };
      final sender = <String, dynamic>{
        'address': 'info@news.example.invalid',
        'dnsName': txt,
        'dnsValue': proof,
        'dkimRecords': <Map<String, String>>[],
      };
      final messenger = tester.binding.defaultBinaryMessenger;
      String? copied;
      String? opened;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = call.arguments['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      tester.view.physicalSize = const Size(390, 740);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final environment = WidgetEnvironmentFixture(
        locale: const Locale('cs'),
        translations: jsonDecode(
          File('assets/translations/cs.json').readAsStringSync(),
        ) as Map<String, dynamic>,
      );
      Future<void> pumpGuide() => environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: SingleChildScrollView(
              child: SenderDnsGuide(
                sender: {...sender},
                openDraft: (url) async {
                  opened = url;
                  return true;
                },
              ),
            ),
          ),
        ),
      );
      Future<void> press(String route) async {
        final button = find.byKey(ValueKey(route));
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
      }

      await pumpGuide();
      expect(find.text(txt), findsOneWidget);
      expect(find.text(dkim['name']!), findsNothing);
      await press('dns-copy-name-0');
      expect(copied, txt);
      await press('dns-copy-value-0');
      expect(copied, proof);

      sender['dkimRecords'] = [dkim];
      await pumpGuide();
      expect(find.text(txt), findsOneWidget);
      expect(find.text(dkim['name']!), findsOneWidget);
      await press('dns-copy-value-1');
      expect(copied, dkim['value']);
      await press('dns-copy-all');
      final instructions = senderDnsInstructions(sender);
      expect(copied, instructions);
      expect(instructions, contains('news.example.invalid'));
      expect(instructions, contains(proof));
      expect(instructions, contains(dkim['value']));
      expect(opened, isNull);

      await press('dns-email');
      final draft = Uri.parse(opened!);
      expect(draft.scheme, 'mailto');
      expect(draft.path, isEmpty);
      expect(
        draft.queryParameters['subject'],
        'Nastavení DNS pro odesílání e-mailů z domény news.example.invalid',
      );
      expect(instructions, contains('DNS only'));
      expect(instructions, contains('CNAME'));
      expect(
        draft.queryParameters['body']?.replaceAll('\r\n', '\n'),
        instructions,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 3));
    },
  );

  test('Orders read retains a standalone product without a ticket', () async {
    await Supabase.initialize(
      url: 'https://fixture.invalid',
      publishableKey: 'fixture',
      authOptions: const FlutterAuthClientOptions(
        autoRefreshToken: false,
        localStorage: EmptyLocalStorage(),
      ),
      httpClient: MockClient((request) async {
        expect(request.url.path, endsWith('/get_orders_tab_data'));
        return http.Response(
          jsonEncode({
            for (final section in [
              'spots',
              'product_types',
              'tickets',
              'payment_info',
              'forms',
              'orders_history',
              'users',
            ])
              section: [],
            'orders': [
              {
                'id': 42,
                'order_sequence': 1,
                'order_symbol': 'FIXTURE',
                'created_at': '2026-12-02T08:00:00Z',
                'state': 'paid',
                'data': {'email': 'buyer@example.invalid'},
              },
            ],
            'products': [
              {'id': 7, 'title': 'Program booklet'},
            ],
            'order_product_ticket': [
              {'id': 1, 'order': 42, 'product': 7, 'ticket': null},
            ],
          }),
          200,
          request: request,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(() => Supabase.instance.dispose());
    final order = (await DbOrders.getOrdersTabData(occasionLink: 'fixture'))
        .orders
        .single;
    expect(order.relatedTickets, isEmpty);
    expect(order.relatedProducts!.single.id, 7);
  });
  testWidgets('Czech send confirmation inflects the exact recipient count', (
    tester,
  ) async {
    final catalog = jsonDecode(
      File('assets/translations/cs.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final environment = WidgetEnvironmentFixture(
      locale: const Locale('cs'),
      translations: catalog,
    );
    await environment.pumpWidget(tester, const SizedBox.shrink());

    expect(
      BuyerEmailStrings.confirm(1, locale: 'cs'),
      'Potvrzuji odeslání 1 příjemci.',
    );
    expect(
      BuyerEmailStrings.confirm(3, locale: 'cs'),
      'Potvrzuji odeslání 3 příjemcům.',
    );
    expect(
      BuyerEmailStrings.confirm(25, locale: 'cs'),
      'Potvrzuji odeslání 25 příjemcům.',
    );
  });
}
