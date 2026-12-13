import 'package:fstapp/components/_shared/editor_file_drop_region.dart';
import 'package:fstapp/widgets/drop_file.dart';
import '../../support/editor_file_drop.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:cross_file/cross_file.dart';
import 'package:file_picker_platform_interface/file_picker_platform_interface.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';
import 'package:html/parser.dart' as html_parser;

import '../../support/fixtures/localization_log_fixture.dart';

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' show PointerDeviceKind;

import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/html/html_strings.dart';
import 'package:fstapp/components/forms/widgets_view/presale_content.dart';
import 'package:fstapp/components/forms/widgets_view/countdown_widget.dart';

import 'package:image/image.dart' as test_image;
import 'package:cached_network_image/cached_network_image.dart';
import 'package:cached_network_image_platform_interface/cached_network_image_platform_interface.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/components/html/editable_html_field.dart';
import 'package:fstapp/components/html/html_media_service.dart';
import 'package:fstapp/components/html/html_gallery.dart';
import 'package:fstapp/components/html/html_gallery_markup.dart';
import 'package:fstapp/components/html/html_view.dart';
import 'package:fstapp/components/html/rich_html_editor.dart';
import 'package:fstapp/components/html/rich_html_editor_dialog.dart';
import 'package:fstapp/components/html/rich_html_editor_controller.dart';
import 'package:super_editor/super_editor.dart';
import 'package:super_editor/super_editor_test.dart';

void insert(RichHtmlEditorController controller, String text) {
  final node = controller.editor.document.first as TextNode;
  controller.editor.execute([
    InsertTextRequest(
      documentPosition: DocumentPosition(
        nodeId: node.id,
        nodePosition: TextNodePosition(offset: node.text.length),
      ),
      textToInsert: text,
      attributions: {},
    ),
  ]);
}

void _ignoreHtml(String _) {}

class _LazyImagePicker extends Fake
    with MockPlatformInterfaceMixin
    implements FilePickerPlatform {
  PlatformFile? selected;
  List<PlatformFile> selectedGallery = const [];
  int calls = 0;
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #pickFile) {
      calls++;
      expect(invocation.namedArguments[#type], FileType.custom);
      expect(invocation.namedArguments[#allowedExtensions], contains('png'));
      return Future<PlatformFile?>.value(selected);
    }
    if (invocation.memberName == #pickFiles) {
      return Future<List<PlatformFile>>.value(selectedGallery);
    }
    return super.noSuchMethod(invocation);
  }
}

base class _LazyImageFile extends PlatformFile {
  _LazyImageFile(this.content);
  final Future<Uint8List> content;
  @override
  String get name => 'picked.png';
  @override
  Uri get uri => Uri.parse('memory:picked.png');
  @override
  XFile get xFile => throw UnsupportedError('Read the platform file lazily');
  @override
  Future<Uint8List> readAsBytes() => content;
  @override
  int? lengthSync() => null;
  @override
  Future<int?> length() async => (await content).length;
  @override
  Stream<Uint8List> readAsByteStream() async* {
    yield await content;
  }
}

void main() {
  testWidgets('edit HTML source from the editor overflow menu', (tester) async {
    final controller = RichHtmlEditorController(
      initialHtml: '<p>Introduction</p>',
      owner: const HtmlMediaOwner.none(),
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(body: RichHtmlEditor(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> openSource() async {
      await tester.tap(find.byIcon(Icons.more_horiz));
      await tester.pumpAndSettle();
      await tester.tap(find.text(HtmlStrings.editHtml));
      await tester.pumpAndSettle();
    }

    final source = find.widgetWithText(TextField, HtmlStrings.htmlSource);
    await openSource();
    expect(tester.widget<TextField>(source).controller!.text,
        '<p>Introduction</p>');
    await tester.enterText(source, '<p>Discarded</p>');
    await tester.tap(find.widgetWithText(TextButton, CommonStrings.storno));
    await tester.pumpAndSettle();
    expect(controller.html, '<p>Introduction</p>');

    await openSource();
    await tester.enterText(source, '<p><strong>Edited</strong></p>');
    await tester.tap(find.widgetWithText(FilledButton, CommonStrings.saveChanges));
    await tester.pumpAndSettle();

    expect(controller.html, '<p><strong>Edited</strong></p>');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('gallery adds dropped and selected photos and reopens the block for edits', (tester) async {
    final original = FilePickerPlatform.instance;
    final picker = _LazyImagePicker();
    FilePickerPlatform.instance = picker;
    addTearDown(() => FilePickerPlatform.instance = original);
    final controller = RichHtmlEditorController(
      initialHtml: '<p>Introduction</p>',
      owner: const HtmlMediaOwner.unit(3),
    );
    addTearDown(controller.dispose);
    final bytes = Uint8List.fromList(
      test_image.encodePng(test_image.Image(width: 1, height: 1)),
    );
    await tester.runAsync(() => controller.media.addBytes(bytes, controller.owner));
    picker.selectedGallery = [_LazyImageFile(Future.value(bytes))];
    await tester.pumpWidget(
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(body: RichHtmlEditor(controller: controller)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(HtmlStrings.insertGallery));
    await tester.pumpAndSettle();
    await pluginDrop(tester, tester.getCenter(find.byType(EditorFileDropRegion)), [
      droppedFile('first.png', bytes),
      droppedFile('second.png', bytes),
    ]);
    await tester.pumpAndSettle();
    expect(find.byType(TextFormField), findsNWidgets(2));
    final uploadSurface = find.byType(FileDropSurface);
    expect(find.descendant(of: uploadSurface, matching: find.byType(OutlinedButton)), findsNothing);
    final uploadBox = tester.getRect(uploadSurface);
    await tester.tapAt(uploadBox.topLeft + const Offset(12, 12));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField).first, 'A first photo');
    await tester.tap(find.text(CommonStrings.save));
    await tester.pumpAndSettle();
    final block = html_parser.parseFragment(controller.html)
        .querySelector('figure.${HtmlGallery.cssClass}')!;
    expect(HtmlGallery.read(block).map((photo) => photo.alt), ['A first photo', '', '']);

    await tester.tap(find.byTooltip(HtmlStrings.editGallery));
    await tester.pumpAndSettle();
    expect(find.text('A first photo'), findsOneWidget);
  });

  testWidgets('gallery opens the tapped photo, navigates and closes', (tester) async {
    final photo = Uri.dataFromBytes(
      test_image.encodePng(test_image.Image(width: 1, height: 1)),
      mimeType: 'image/png',
    ).toString();
    await tester.pumpWidget(
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(
          body: HtmlView(
            offlineOverride: true,
            html: HtmlGallery.encode([
              HtmlGalleryImage(photo, alt: 'First photo'),
              HtmlGalleryImage(photo, alt: 'Second photo'),
            ]),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final gallery = find.byType(HtmlGalleryStrip);
    expect(gallery, findsOneWidget);
    final thumbnails = find.descendant(of: gallery, matching: find.byType(InkWell));
    await tester.tap(thumbnails.last);
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
    await tester.drag(find.byType(PageView), const Offset(-400, 0));
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsNothing);
  });

  for (final scenario in [
    (name: 'caret inside', start: 10, end: 10),
    (name: 'caret at end', start: 14, end: 14),
    (name: 'selected link', start: 7, end: 14),
    (name: 'partial selection', start: 9, end: 12),
  ]) {
    testWidgets('edit existing link from ${scenario.name}', (tester) async {
      final controller = await mountLinkEditor(
        tester,
        start: scenario.start,
        end: scenario.end,
      );
      await tester.tap(find.byIcon(Icons.link).first);
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        oldLinkUrl,
      );
      await tester.enterText(find.byType(TextField), newLinkUrl);
      await tester.tap(find.widgetWithText(TextButton, CommonStrings.save));
      await tester.pumpAndSettle();
      final saved = html_parser.parseFragment(controller.html);
      expect(saved.querySelectorAll('a'), hasLength(2));
      expect(saved.querySelector('a')!.attributes['href'], newLinkUrl);
      expect(saved.querySelector('a')!.text, 'Carpool');
      expect(saved.querySelector('strong')!.text, 'Carpool');
      expect(saved.querySelectorAll('a').last.attributes['href'], otherLinkUrl);
      controller.undo();
      expect(controller.html, linkEditorHtml);
      controller.redo();
      expect(
        html_parser
            .parseFragment(controller.html)
            .querySelector('a')!
            .attributes['href'],
        newLinkUrl,
      );
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
    });
  }
  testWidgets('cancel and unchanged save preserve existing link', (
    tester,
  ) async {
    final controller = await mountLinkEditor(tester);
    for (final action in [CommonStrings.storno, CommonStrings.save]) {
      await tester.tap(find.byIcon(Icons.link).first);
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        oldLinkUrl,
      );
      await tester.tap(find.widgetWithText(TextButton, action));
      await tester.pumpAndSettle();
      expect(controller.html, linkEditorHtml);
      expect(controller.hasUserChanges, isFalse);
    }
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });
  testWidgets('remove link keeps text and bold and supports undo', (
    tester,
  ) async {
    final controller = await mountLinkEditor(tester);
    await tester.tap(find.byIcon(Icons.link).first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('html-remove-link')));
    await tester.pumpAndSettle();
    final saved = html_parser.parseFragment(controller.html);
    expect(saved.querySelectorAll('a'), hasLength(1));
    expect(saved.querySelector('a')!.attributes['href'], otherLinkUrl);
    expect(saved.querySelector('strong')!.text, 'Carpool');
    expect(saved.text, contains('Before Carpool after Other'));
    controller.undo();
    expect(controller.html, linkEditorHtml);
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });
  for (final collapsed in [false, true]) {
    testWidgets(
      'create link with collapsed=$collapsed and reject invalid URL',
      (tester) async {
        final controller = await mountLinkEditor(
          tester,
          start: 7,
          end: collapsed ? 7 : 14,
          initialHtml: '<p>Before Carpool after</p>',
        );
        await tester.tap(find.byIcon(Icons.link).first);
        await tester.pumpAndSettle();
        final field = find.byType(TextField);
        expect(tester.widget<TextField>(field).controller!.text, isEmpty);
        await tester.enterText(field, 'not a URL');
        await tester.pump();
        expect(
          tester
              .widget<TextButton>(
                find.widgetWithText(TextButton, CommonStrings.save),
              )
              .onPressed,
          isNull,
        );
        await tester.enterText(field, newLinkUrl);
        await tester.pump();
        await tester.tap(find.widgetWithText(TextButton, CommonStrings.save));
        await tester.pumpAndSettle();
        final anchor = html_parser
            .parseFragment(controller.html)
            .querySelector('a')!;
        expect(anchor.attributes['href'], newLinkUrl);
        expect(anchor.text, collapsed ? newLinkUrl : 'Carpool');
        controller.undo();
        expect(controller.html, '<p>Before Carpool after</p>');
        await tester.pumpWidget(const SizedBox());
        controller.dispose();
      },
    );
  }
  testWidgets(
    'image picker reads lazy bytes, cancels and ignores disposed editor',
    (tester) async {
      final original = FilePickerPlatform.instance;
      final picker = _LazyImagePicker();
      FilePickerPlatform.instance = picker;
      addTearDown(() => FilePickerPlatform.instance = original);
      final controller = RichHtmlEditorController(
        owner: const HtmlMediaOwner.unit(3),
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(body: RichHtmlEditor(controller: controller)),
        ),
      );
      await tester.pumpAndSettle();
      final bytes = Uint8List.fromList(
        test_image.encodePng(test_image.Image(width: 1, height: 1)),
      );
      // Native image decoding must complete outside the fake widget clock.
      await tester.runAsync(
        () => controller.media.addBytes(bytes, controller.owner),
      );
      final pending = Completer<Uint8List>();
      picker.selected = _LazyImageFile(pending.future);
      await tester.tap(find.byTooltip(HtmlStrings.image));
      await tester.pump();
      expect(controller.html, isNot(contains('<img')));
      pending.complete(bytes);
      await tester.pumpAndSettle();
      expect(controller.html, contains('<img'));
      final saved = controller.html;
      picker.selected = null;
      await tester.tap(find.byTooltip(HtmlStrings.image));
      await tester.pumpAndSettle();
      expect(controller.html, saved);
      final lateBytes = Completer<Uint8List>();
      picker.selected = _LazyImageFile(lateBytes.future);
      await tester.tap(find.byTooltip(HtmlStrings.image));
      await tester.pump();
      await tester.pumpWidget(const SizedBox.shrink());
      lateBytes.complete(bytes);
      await tester.pumpAndSettle();
      expect(controller.html, saved);
      expect(picker.calls, 3);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'countdown renders live inside the editor and moves with controls',
    (tester) async {
      final target = DateTime.now().add(const Duration(days: 2));
      final controller = RichHtmlEditorController(
        initialHtml: '<p>Before</p>$countdownBlockHtml<p>After</p>',
        owner: const HtmlMediaOwner.none(),
        embeddedBlocks: [countdownBlock(target, () {})],
      );
      await tester.pumpWidget(
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: SingleChildScrollView(
              child: RichHtmlEditor(controller: controller),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(CountdownWidget), findsOneWidget);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await tester.ensureVisible(find.byType(CountdownWidget));
      await mouse.moveTo(tester.getCenter(find.byType(CountdownWidget)));
      await tester.pump();
      await tester.tap(find.byTooltip(HtmlStrings.moveUp));
      await tester.pump();
      expect(controller.html, startsWith(countdownBlockHtml));
      await mouse.moveTo(tester.getCenter(find.byType(CountdownWidget)));
      await tester.pump();
      await tester.tap(find.byTooltip(HtmlStrings.moveDown));
      await tester.pump();
      expect(controller.html, '<p>Before</p>$countdownBlockHtml<p>After</p>');
      await tester.pumpWidget(
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: PresaleContent(
              targetTime: target,
              onFinished: () {},
              html: controller.html,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(CountdownWidget), findsOneWidget);
      expect(find.text('Before', findRichText: true), findsOneWidget);
      expect(find.text('After', findRichText: true), findsOneWidget);
      expect(
        tester.getTopLeft(find.text('Before', findRichText: true)).dy,
        lessThan(tester.getTopLeft(find.byType(CountdownWidget)).dy),
      );
      expect(
        tester.getTopLeft(find.text('After', findRichText: true)).dy,
        greaterThan(tester.getBottomLeft(find.byType(CountdownWidget)).dy),
      );
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
    },
  );

  // This suite intentionally uses untranslated key fallback (no catalog).
  setUp(() {
    final logs = LocalizationLogFixture.install(expectedMissingCatalog: true);
    addTearDown(logs.dispose);
  });
  for (final html in ['<br>', '<span></span>']) {
    testWidgets('empty inline markup accepts text and undo: $html', (
      tester,
    ) async {
      final controller = RichHtmlEditorController(
        initialHtml: html,
        owner: const HtmlMediaOwner.none(),
      );
      addTearDown(controller.dispose);
      final original = controller.html;
      expect(controller.editor.document.first, isA<TextNode>());
      insert(controller, 'Draft');
      expect(controller.html, contains('Draft'));
      controller.undo();
      expect(controller.html, original);
    });
  }

  for (final html in [
    '<br>',
    '<span></span>',
    '<table></table>',
    '<table><tr><td>Text</td></tr></table><span></span>',
  ]) {
    testWidgets('decorations never offer a nested editor: $html', (
      tester,
    ) async {
      final controller = RichHtmlEditorController(
        initialHtml: html,
        owner: const HtmlMediaOwner.none(),
      );
      final original = controller.html;
      await tester.pumpWidget(
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(body: RichHtmlEditor(controller: controller)),
        ),
      );
      await tester.pump();
      expect(find.widgetWithIcon(TextButton, Icons.edit), findsNothing);
      expect(controller.html, original);
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
    });
  }

  testWidgets('HTML typography survives inline and fullscreen editing', (
    tester,
  ) async {
    for (final fontSize in [18.0, 24.0]) {
      await tester.pumpWidget(
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          theme: ThemeData(
            brightness: Brightness.dark,
            textTheme: const TextTheme(
              bodyMedium: TextStyle(fontFamily: 'Futura'),
              bodyLarge: TextStyle(fontFamily: 'Roboto', letterSpacing: 0.5),
            ),
          ),
          home: Scaffold(
            body: EditableHtmlField(
              html: '<p>Original</p>',
              fontSize: fontSize,
              onChanged: _ignoreHtml,
            ),
          ),
        ),
      );
      final displayed = tester
          .widget<HtmlWithAppLinksWidget>(find.byType(HtmlWithAppLinksWidget))
          .textStyle!;
      void expectSameTypography() {
        final edited = tester
            .widget<ParagraphComponent>(find.byType(ParagraphComponent).first)
            .viewModel
            .textStyleBuilder({});
        expect(edited.fontSize, displayed.fontSize);
        expect(edited.fontFamily, displayed.fontFamily);
        expect(edited.color, displayed.color);
        expect(edited.letterSpacing, displayed.letterSpacing);
        expect(edited.height, displayed.height);
      }

      await tester.tap(find.byIcon(Icons.edit));
      await tester.pump();
      expectSameTypography();
      await tester.tap(find.byIcon(Icons.open_in_full));
      await tester.pumpAndSettle();
      expectSameTypography();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets(
    'caret follows light and dark theme in inline and fullscreen editor',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final controller = RichHtmlEditorController(
        initialHtml: '<p>Text</p>',
        owner: const HtmlMediaOwner.none(),
      );
      addTearDown(controller.dispose);
      for (final fullscreen in [false, true]) {
        for (final brightness in [Brightness.light, Brightness.dark]) {
          await tester.pumpWidget(
            MaterialApp(
              builder: DependencyMaterialBridge.builder,
              theme: ThemeData(brightness: brightness),
              home: Scaffold(
                body: RichHtmlEditor(
                  controller: controller,
                  fullscreen: fullscreen,
                ),
              ),
            ),
          );
          await tester.pump();
          controller.focusNode.requestFocus();
          await tester.pump(const Duration(milliseconds: 300));
          final caret = tester.widget<CaretDocumentOverlay>(
            find.byType(CaretDocumentOverlay),
          );
          expect(
            caret.caretStyle.color,
            brightness == Brightness.dark ? Colors.white : Colors.black,
          );
        }
      }
      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    },
  );

  testWidgets(
    'inline actions share the toolbar on desktop and Save tracks changes',
    (tester) async {
      var writes = 0;
      await tester.pumpWidget(
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: SingleChildScrollView(
              child: EditableHtmlField(
                html: '<p>Original</p>',
                onChanged: _ignoreHtml,
                onSave: (_) async {
                  writes++;
                },
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byIcon(Icons.edit));
      await tester.pump();
      final controller = tester
          .widget<RichHtmlEditor>(find.byType(RichHtmlEditor))
          .controller;
      final save = find.widgetWithText(FilledButton, 'Common.save');
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      final tools = find.byIcon(Icons.format_bold).first;
      expect(tester.getCenter(save).dy, tester.getCenter(tools).dy);
      await tester.binding.setSurfaceSize(const Size(600, 600));
      await tester.pump();
      expect(tester.getCenter(save).dy, tester.getCenter(tools).dy);
      expect(tester.takeException(), isNull);
      await tester.binding.setSurfaceSize(const Size(450, 600));
      await tester.pump();
      expect(tester.takeException(), isNull);
      await tester.binding.setSurfaceSize(const Size(320, 600));
      await tester.pump();
      expect(
        tester.getBottomLeft(save).dy,
        lessThanOrEqualTo(tester.getTopLeft(tools).dy),
      );
      expect(tester.takeException(), isNull);
      await tester.binding.setSurfaceSize(null);
      await tester.pump();
      insert(controller, ' changed');
      await tester.pump();
      expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
      controller.editor.undo();
      await tester.pump();
      expect(controller.hasUserChanges, isFalse);
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      controller.focusNode.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(RichHtmlEditor), findsNothing);
      expect(find.byType(AlertDialog), findsNothing);
      expect(writes, 0);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'inline Escape and Storno confirm changes and retain declined drafts',
    (tester) async {
      var html = '<p>Original</p>';
      await tester.pumpWidget(
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: EditableHtmlField(
              html: html,
              onChanged: (value) => html = value,
            ),
          ),
        ),
      );
      await tester.tap(find.byIcon(Icons.edit));
      await tester.pump();
      final controller = tester
          .widget<RichHtmlEditor>(find.byType(RichHtmlEditor))
          .controller;
      insert(controller, ' changed');
      controller.focusNode.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('HtmlEditor.discardDraft'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(controller.html, '<p>Original changed</p>');
      expect(controller.focusNode.hasFocus, isTrue);
      await tester.tap(find.text('Common.storno'));
      await tester.pumpAndSettle();
      expect(find.text('HtmlEditor.discardDraft'), findsOneWidget);
      await tester.tap(find.text('Common.ok'));
      await tester.pumpAndSettle();
      expect(find.byType(RichHtmlEditor), findsNothing);
      expect(html, '<p>Original</p>');
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'fullscreen Save tracks edits and Escape confirms before cancelling',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: EditableHtmlField(
              html: '<p>Original</p>',
              onChanged: _ignoreHtml,
            ),
          ),
        ),
      );
      await tester.tap(find.byIcon(Icons.edit));
      await tester.pump();
      final controller = tester
          .widget<RichHtmlEditor>(find.byType(RichHtmlEditor))
          .controller;
      await tester.tap(find.byIcon(Icons.open_in_full));
      await tester.pumpAndSettle();
      final save = find.widgetWithText(FilledButton, 'Common.save');
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      insert(controller, ' changed');
      await tester.pump();
      expect(tester.widget<FilledButton>(save).onPressed, isNotNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('HtmlEditor.discardDraft'), findsOneWidget);
      await tester.tap(find.text('Common.ok'));
      await tester.pumpAndSettle();
      expect(find.byType(RichHtmlEditorDialog), findsNothing);
      expect(find.byType(RichHtmlEditor), findsNothing);
      expect(find.byIcon(Icons.edit), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('selection toolbar formats text and follows selection lifetime', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final controller = RichHtmlEditorController(
      initialHtml: '<p>Selected text</p>',
      owner: const HtmlMediaOwner.none(),
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(body: RichHtmlEditor(controller: controller)),
      ),
    );
    controller.focusNode.requestFocus();
    await tester.pump();
    final node = controller.editor.document.first as TextNode;
    final selection = DocumentSelection(
      base: DocumentPosition(
        nodeId: node.id,
        nodePosition: const TextNodePosition(offset: 0),
      ),
      extent: DocumentPosition(
        nodeId: node.id,
        nodePosition: const TextNodePosition(offset: 8),
      ),
    );
    controller.editor.execute([
      ChangeSelectionRequest(
        selection,
        SelectionChangeType.expandSelection,
        SelectionReason.userInteraction,
      ),
    ]);
    await tester.pump();
    await tester.pump();
    final toolbar = find.byKey(const ValueKey('html-selection-toolbar'));
    expect(toolbar, findsOneWidget);
    await tester.tap(
      find.descendant(of: toolbar, matching: find.byIcon(Icons.format_bold)),
    );
    await tester.pump();
    expect(controller.html, contains('<strong>Selected</strong>'));
    expect(controller.editor.composer.selection, selection);
    expect(controller.focusNode.hasFocus, isTrue);
    controller.editor.execute([
      ChangeSelectionRequest(
        DocumentSelection.collapsed(position: selection.extent),
        SelectionChangeType.placeCaret,
        SelectionReason.userInteraction,
      ),
    ]);
    await tester.pump();
    await tester.pump();
    expect(toolbar, findsNothing);
    await tester.pumpWidget(const SizedBox());
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('existing images reuse the reading view image cache', (
    tester,
  ) async {
    const source = 'https://a.img.festapp.net/images/643/existing.png';
    // Seed the exact provider used by HtmlView, so this checks decoded-cache
    // reuse without starting a real HTTP request in widget-test fake time.
    final image = await tester.runAsync(
      () => decodeImageFromList(
        Uint8List.fromList(
          test_image.encodePng(test_image.Image(width: 1, height: 1)),
        ),
      ),
    );
    final provider = CachedNetworkImageProvider(
      source,
      imageRenderMethodForWeb: ImageRenderMethodForWeb.HttpGet,
    );
    PaintingBinding.instance.imageCache.putIfAbsent(
      provider,
      () =>
          OneFrameImageStreamCompleter(Future.value(ImageInfo(image: image!))),
    );
    addTearDown(() => PaintingBinding.instance.imageCache.evict(provider));
    var fetches = 0;
    final media = HtmlMediaDraft(
      fetch: (_, __) async {
        fetches++;
        throw StateError('Existing preview must use the reading cache');
      },
      owns: (_, __) async => true,
    );
    final controller = RichHtmlEditorController(
      initialHtml: '<p>Original</p><img src="$source">',
      owner: const HtmlMediaOwner.occasion(12),
      media: media,
    );
    addTearDown(controller.dispose);
    addTearDown(media.dispose);
    await tester.pumpWidget(
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(body: RichHtmlEditor(controller: controller)),
      ),
    );
    await tester.pump();
    expect(find.byType(CachedNetworkImage), findsOneWidget);
    expect(fetches, 0);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('writer may remove the field before save completes', (
    tester,
  ) async {
    final complete = Completer<void>();
    final coordinator = HtmlSaveCoordinator();
    addTearDown(coordinator.dispose);
    var visible = true;
    late StateSetter rebuild;
    var changes = 0;
    await tester.pumpWidget(
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(
          body: HtmlEditingScope(
            coordinator: coordinator,
            child: StatefulBuilder(
              builder: (_, setState) {
                rebuild = setState;
                return visible
                    ? EditableHtmlField(
                        html: '<p>Original</p>',
                        onChanged: (_) => changes++,
                        onSave: (_) => complete.future,
                      )
                    : const Text('Refreshed');
              },
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byIcon(Icons.edit));
    await tester.pump();
    final controller = tester
        .widget<RichHtmlEditor>(find.byType(RichHtmlEditor))
        .controller;
    insert(controller, ' saved');
    await tester.pump();
    await tester.tap(find.text('Common.save'));
    await tester.pump();
    rebuild(() => visible = false);
    await tester.pump();
    complete.complete();
    await tester.pump();
    expect(changes, 0);
    expect(tester.takeException(), isNull);
    expect(coordinator.hasDraft, isFalse);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('expand opens a whole page and retains the inline draft', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(
          body: Navigator(
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => const Scaffold(
                body: EditableHtmlField(
                  html: '<p>Original</p>',
                  onChanged: _ignoreHtml,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byIcon(Icons.edit));
    await tester.pump();
    final controller = tester
        .widget<RichHtmlEditor>(find.byType(RichHtmlEditor))
        .controller;
    insert(controller, ' draft');
    await tester.pump();
    controller.focusNode.requestFocus();
    await tester.pump();
    final node = controller.editor.document.first as TextNode;
    controller.editor.execute([
      ChangeSelectionRequest(
        DocumentSelection.collapsed(
          position: DocumentPosition(
            nodeId: node.id,
            nodePosition: const TextNodePosition(offset: 3),
          ),
        ),
        SelectionChangeType.placeCaret,
        SelectionReason.userInteraction,
      ),
    ]);
    await tester.pump();
    final selection = controller.editor.composer.selection;
    expect(controller.focusNode.hasFocus, isTrue);
    final expandButton = find.byIcon(Icons.open_in_full);
    expect(tester.getCenter(expandButton).dx, greaterThan(1100));
    expect(
      tester.getCenter(expandButton).dy,
      tester.getCenter(find.byIcon(Icons.format_bold).first).dy,
    );
    await tester.tap(find.byIcon(Icons.open_in_full));
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final page = find.byType(RichHtmlEditorDialog);
    expect(page, findsOneWidget);
    expect(find.byType(Dialog), findsNothing);
    expect(controller.focusNode.hasFocus, isTrue);
    expect(controller.editor.composer.selection, selection);
    expect(tester.testTextInput.hasAnyClients, isTrue);
    expect(tester.getSize(page), const Size(1200, 800));
    final route = ModalRoute.of(tester.element(page))!;
    expect(route, isA<PageRoute<HtmlEditorFullscreenAction>>());
    expect(route.transitionDuration, Duration.zero);
    expect(route.reverseTransitionDuration, Duration.zero);
    expect(
      tester.widget<RichHtmlEditor>(find.byType(RichHtmlEditor)).controller,
      same(controller),
    );
    await tester.typeImeText('x');
    await tester.pump();
    expect(controller.html, '<p>Orixginal draft</p>');
    insert(controller, ' expanded');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.close_fullscreen));
    await tester.pump();
    await tester.pump(
      route.reverseTransitionDuration + const Duration(milliseconds: 100),
    );
    await tester.pump();
    expect(find.byType(RichHtmlEditorDialog), findsNothing);
    expect(controller.html, '<p>Orixginal draft expanded</p>');
    expect(
      tester.widget<RichHtmlEditor>(find.byType(RichHtmlEditor)).controller,
      same(controller),
    );
    await tester.pumpWidget(const SizedBox());
  });
  for (final save in [true, false]) {
    testWidgets(
      'fullscreen ${save ? "save" : "cancel"} returns original modal HTML to viewing',
      (tester) async {
        var html = '<p>Original</p>';
        var writes = 0;
        await tester.pumpWidget(
          MaterialApp(
            builder: DependencyMaterialBridge.builder,
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => Dialog(
                      child: StatefulBuilder(
                        builder: (context, setState) => EditableHtmlField(
                          html: html,
                          onChanged: (value) => setState(() => html = value),
                          onSave: (_) async {
                            writes++;
                          },
                        ),
                      ),
                    ),
                  ),
                  child: const Text('Open parent modal'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open parent modal'));
        await tester.pumpAndSettle();
        await tester.tap(find.byIcon(Icons.edit));
        await tester.pump();
        final controller = tester
            .widget<RichHtmlEditor>(find.byType(RichHtmlEditor))
            .controller;
        insert(controller, ' changed');
        await tester.pump();
        await tester.tap(find.byIcon(Icons.open_in_full));
        await tester.pump();
        await tester.pump();
        await tester.tap(find.text(save ? 'Common.save' : 'Common.storno'));
        await tester.pumpAndSettle();
        if (!save) {
          await tester.tap(find.text('Common.ok'));
          await tester.pumpAndSettle();
        }
        expect(find.byType(RichHtmlEditorDialog), findsNothing);
        expect(find.byType(RichHtmlEditor), findsNothing);
        expect(find.byType(Dialog), findsOneWidget);
        expect(find.byIcon(Icons.edit), findsOneWidget);
        expect(html, save ? '<p>Original changed</p>' : '<p>Original</p>');
        expect(writes, save ? 1 : 0);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
  testWidgets('modal Escape works before editor focus and close stays right', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => RichHtmlEditorDialog.show(
                context,
                initialHtml: '<p>Original</p>',
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(
      tester.getCenter(find.byIcon(Icons.close)).dx,
      greaterThan(tester.getCenter(find.byIcon(Icons.open_in_full)).dx),
    );
    final controller = tester
        .widget<RichHtmlEditor>(find.byType(RichHtmlEditor))
        .controller;
    expect(controller.focusNode.hasFocus, isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(RichHtmlEditorDialog), findsNothing);

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    final draft = tester
        .widget<RichHtmlEditor>(find.byType(RichHtmlEditor))
        .controller;
    insert(draft, ' draft');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text(HtmlStrings.discardDraft), findsOneWidget);
    await tester.tap(find.text(CommonStrings.ok));
    await tester.pumpAndSettle();
    expect(find.byType(RichHtmlEditorDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('modal editor expands and returns with its draft and caret', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    String? saved;
    await tester.pumpWidget(
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                saved = await RichHtmlEditorDialog.show(
                  context,
                  initialHtml: '<p>Original</p>',
                  title: 'Datagrid',
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsOneWidget);
    final controller = tester
        .widget<RichHtmlEditor>(find.byType(RichHtmlEditor))
        .controller;
    controller.focusNode.requestFocus();
    await tester.pump();
    final selection = controller.editor.composer.selection;
    await tester.tap(find.byIcon(Icons.open_in_full));
    await tester.pump();
    await tester.pump();
    expect(find.byType(Dialog), findsNothing);
    expect(
      tester.getSize(find.byType(RichHtmlEditorDialog)),
      const Size(1200, 800),
    );
    expect(
      tester.widget<RichHtmlEditor>(find.byType(RichHtmlEditor)).fullscreen,
      isTrue,
    );
    expect(controller.focusNode.hasFocus, isTrue);
    expect(controller.editor.composer.selection, selection);
    await tester.typeImeText(' draft');
    await tester.pump();
    expect(controller.html, '<p>Original draft</p>');
    await tester.tap(find.byIcon(Icons.close_fullscreen));
    await tester.pump();
    await tester.pump();
    expect(find.byType(Dialog), findsOneWidget);
    expect(controller.focusNode.hasFocus, isTrue);
    expect(controller.html, '<p>Original draft</p>');
    await tester.tap(find.byIcon(Icons.open_in_full));
    await tester.pump();
    await tester.pump();
    expect(find.byType(Dialog), findsNothing);
    await tester.tap(find.text('Common.save'));
    await tester.pumpAndSettle();
    expect(saved, '<p>Original draft</p>');
    expect(find.byType(RichHtmlEditorDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });
  testWidgets(
    'fullscreen left toolbar stays fixed while the document scrolls',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final html = List.generate(80, (i) => '<p>Paragraph $i</p>').join();
      await tester.pumpWidget(
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: SingleChildScrollView(
              child: EditableHtmlField(html: html, onChanged: _ignoreHtml),
            ),
          ),
        ),
      );
      await tester.tap(find.byIcon(Icons.edit));
      await tester.pump();
      await tester.ensureVisible(find.byIcon(Icons.open_in_full));
      await tester.tap(find.byIcon(Icons.open_in_full));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      final toolbar = find.byIcon(Icons.format_bold);
      final before = tester.getTopLeft(toolbar);
      final italic = tester.getTopLeft(find.byIcon(Icons.format_italic));
      expect(italic.dx, before.dx);
      expect(italic.dy, greaterThan(before.dy));
      final document = find.byType(CustomScrollView);
      expect(document, findsOneWidget);
      final scrollable = tester.state<ScrollableState>(
        find.descendant(of: document, matching: find.byType(Scrollable)).first,
      );
      expect(scrollable.position.maxScrollExtent, greaterThan(300));
      scrollable.position.jumpTo(300);
      await tester.pump();
      expect(scrollable.position.pixels, 300);
      expect(tester.getTopLeft(toolbar), before);
      await tester.tap(find.byIcon(Icons.close));
      await tester.pump();
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
    },
  );
  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.macOS,
  ]) {
    testWidgets(
      '$platform keeps one editor in light/dark compact and desktop layouts',
      (tester) async {
        final controller = RichHtmlEditorController(
          initialHtml: '<p>Český 👩🏽‍💻 text</p>',
          owner: const HtmlMediaOwner.none(),
        );
        addTearDown(controller.dispose);
        for (final brightness in Brightness.values) {
          tester.view.physicalSize = Size(
            brightness == Brightness.light ? 360 : 1000,
            800,
          );
          tester.view.devicePixelRatio = 1;
          await tester.pumpWidget(
            MaterialApp(
              builder: DependencyMaterialBridge.builder,
              theme: ThemeData(brightness: brightness),
              home: Scaffold(
                body: SingleChildScrollView(
                  child: RichHtmlEditor(controller: controller),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(find.byType(SuperEditor), findsOneWidget);
          expect(tester.takeException(), isNull);
          controller.focusNode.requestFocus();
          await tester.pump();
          expect(tester.testTextInput.hasAnyClients, isTrue);
          controller.reset('<p>Reset</p>');
          await tester.pump();
          insert(controller, ' další');
          await tester.pump();
          expect(controller.html, contains('Reset další'));
        }
        await tester.pumpWidget(const SizedBox());
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      },
      variant: TargetPlatformVariant({platform}),
    );
  }
  testWidgets(
    'parent save flushes an active field while Cancel restores its snapshot',
    (tester) async {
      final coordinator = HtmlSaveCoordinator();
      addTearDown(coordinator.dispose);
      var html = '<p>Original</p>';
      var writes = 0;
      await tester.pumpWidget(
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: HtmlEditingScope(
              coordinator: coordinator,
              child: StatefulBuilder(
                builder: (context, setState) => SingleChildScrollView(
                  child: Column(
                    children: [
                      EditableHtmlField(
                        html: html,
                        owner: const HtmlMediaOwner.none(),
                        onChanged: (value) => setState(() => html = value),
                      ),
                      TextButton(
                        onPressed: () => coordinator.save(() async {
                          writes++;
                          coordinator.markSaved();
                        }),
                        child: const Text('Parent Save'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byIcon(Icons.edit));
      await tester.pump();
      final controller = tester
          .widget<RichHtmlEditor>(find.byType(RichHtmlEditor))
          .controller;
      insert(controller, ' changed');
      await tester.pump();
      expect(coordinator.hasDraft, isTrue);
      await tester.tap(find.text('Common.storno'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Common.ok'));
      await tester.pumpAndSettle();
      expect(html, '<p>Original</p>');
      expect(coordinator.hasDraft, isFalse);
      await tester.tap(find.byIcon(Icons.edit));
      await tester.pump();
      insert(controller, ' saved');
      await tester.pump();
      await tester.tap(find.text('Parent Save'));
      await tester.pump();
      expect(writes, 1);
      expect(html, '<p>Original saved</p>');
      expect(find.byType(RichHtmlEditor), findsNothing);
      expect(coordinator.hasDraft, isFalse);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'read field preserves draft on writer failure and awaits a successful retry',
    (tester) async {
      var attempts = 0;
      var html = '<p>Original</p>';
      await tester.pumpWidget(
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => SingleChildScrollView(
                child: EditableHtmlField(
                  html: html,
                  owner: const HtmlMediaOwner.none(),
                  onChanged: (value) => setState(() => html = value),
                  onSave: (value) async {
                    attempts++;
                    if (attempts == 1) throw StateError('Writer failed');
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byIcon(Icons.edit));
      await tester.pump();
      final controller = tester
          .widget<RichHtmlEditor>(find.byType(RichHtmlEditor))
          .controller;
      insert(controller, ' retry');
      await tester.pump();
      await tester.tap(find.text('Common.save'));
      await tester.pumpAndSettle();
      expect(find.byType(RichHtmlEditor), findsOneWidget);
      expect(html, '<p>Original</p>');
      expect(controller.html, '<p>Original retry</p>');
      await tester.tap(find.text('Common.save'));
      await tester.pumpAndSettle();
      expect(attempts, 2);
      expect(html, '<p>Original retry</p>');
      expect(find.byType(RichHtmlEditor), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
}

const oldLinkUrl = 'https://example.org/carpool';
const newLinkUrl = 'https://example.org/new-carpool';
const otherLinkUrl = 'https://example.org/other';
const linkEditorHtml =
    '<p>Before <a href="$oldLinkUrl"><strong>Carpool</strong></a>'
    ' after <a href="$otherLinkUrl">Other</a></p>';

Future<RichHtmlEditorController> mountLinkEditor(
  WidgetTester tester, {
  int start = 10,
  int end = 10,
  String initialHtml = linkEditorHtml,
}) async {
  final controller = RichHtmlEditorController(
    initialHtml: initialHtml,
    owner: const HtmlMediaOwner.none(),
  );
  await tester.pumpWidget(
    MaterialApp(
      builder: DependencyMaterialBridge.builder,
      home: Scaffold(
        body: SingleChildScrollView(
          child: RichHtmlEditor(controller: controller),
        ),
      ),
    ),
  );
  final node = controller.editor.document.first as TextNode;
  controller.editor.execute([
    ChangeSelectionRequest(
      DocumentSelection(
        base: DocumentPosition(
          nodeId: node.id,
          nodePosition: TextNodePosition(offset: start),
        ),
        extent: DocumentPosition(
          nodeId: node.id,
          nodePosition: TextNodePosition(offset: end),
        ),
      ),
      SelectionChangeType.placeCaret,
      SelectionReason.userInteraction,
    ),
  ]);
  await tester.pumpAndSettle();
  return controller;
}
