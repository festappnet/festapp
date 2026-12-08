import 'package:fstapp/components/ticket_layout/views/ticket_color_suggestions.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:fstapp/components/images/image_control_client.dart';
import 'package:fstapp/components/ticket_layout/ticket_preview_assets.dart';

import '../../support/editor_file_drop.dart';

import 'package:fstapp/components/images/image_area.dart';
import 'package:fstapp/services/import_file.dart';
import 'package:fstapp/widgets/app_dialog.dart';

import '../../support/fixtures/localization_log_fixture.dart';
import '../../support/fixtures/widget_environment_fixture.dart';

import 'dart:math' as math;

import 'package:fstapp/components/ticket_layout/views/ticket_canvas_color_dialog.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/components/fonts/ticket_font_ids.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:fstapp/theme_config.dart';
import 'package:fstapp/components/ticket_layout/ticket_snapping.dart';
import 'package:flutter/rendering.dart';
import 'package:fstapp/components/occasion/occasion_link_model.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_colorpicker/flutter_colorpicker.dart';
import 'package:fstapp/components/fonts/font_family_picker.dart';
import 'package:fstapp/components/fonts/ticket_font_catalog.dart';
import 'package:fstapp/components/ticket_layout/views/ticket_canvas_settings.dart';
import 'package:fstapp/components/ticket_layout/models/ticket_layout.dart';
import 'package:fstapp/components/ticket_layout/ticket_layout_controller.dart';
import 'package:fstapp/components/ticket_layout/ticket_layout_service.dart';
import 'package:fstapp/components/ticket_layout/ticket_text.dart';
import 'package:fstapp/components/ticket_layout/views/ticket_layout_canvas.dart';
import 'package:fstapp/components/ticket_layout/views/ticket_layout_editor.dart';
import 'package:fstapp/components/ticket_layout/views/ticket_layout_properties.dart';
import 'package:fstapp/components/features/ticket_feature.dart';
import 'package:fstapp/components/ticket_layout/views/ticket_settings.dart';
import 'package:fstapp/components/eshop/ticket_code_helper.dart';
import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:url_launcher/link.dart';

late WidgetEnvironmentFixture _environment;

final fixture = jsonDecode(
  File('test/fixtures/ticket_layout/resolve.json').readAsStringSync(),
) as Map;
TicketTemplate document() => TicketTemplate.fromJson(fixture['template']);
TicketLayoutResources resources({
  ui.Image? background,
  TicketTemplate? template,
}) => TicketLayoutResources(
  background: background,
  fonts: legacyTicketFontIds.map(
    (name, id) => MapEntry(
      id,
      TicketFontResource(
        id,
        {
          'futura': 'Futura PT',
          'robotoSlab': 'Roboto Slab (legacy)',
          'roboto': 'Roboto (legacy)',
          'russoOne': 'Russo One (legacy)',
        }[name]!,
        400,
        TicketFontMetrics.fromJson(fixture['metrics']),
        'TicketFont_${id.split(':').last}',
      ),
    ),
  ),
  catalog: (fixture['catalog'] as List)
      .map((j) => TicketProductType.fromJson(j))
      .toList(),
  template: template ?? document(),
  preset: document(),
  presets: (fixture['presets'] as Map).map(
    (key, value) => MapEntry(key as String, TicketTemplate.fromJson(value)),
  ),
  scenarios: (fixture['scenarios'] as Map).map(
    (k, v) => MapEntry(k as String, Map<String, String?>.from(v as Map)),
  ),
  metrics: TicketFontMetrics.fromJson(fixture['metrics']),
  qrSize: fixture['qrMatrix']['size'],
  qrModules: (fixture['qrMatrix']['data'] as List).cast<int>(),
);

class SettingsService extends TicketLayoutService {
  String? resolvedType;
  int resolveCalls = 0;
  Completer<TicketLayoutResources>? pendingResolve;
  @override
  Future<bool> openTemplatePickerOnce(
    int occasionId,
    String userId, {
    required bool configured,
  }) async => false;
  @override
  Future<TicketLayoutResources> resolve(
    int occasionId,
    String type,
    Map<String, dynamic>? layout,
    String? background, {
    bool borrowResourcesOnly = false,
    bool readOnly = false,
  }) async {
    resolvedType = type;
    resolveCalls++;
    if (pendingResolve != null) return pendingResolve!.future;
    return resources();
  }
}

class FakeService extends TicketLayoutService {
  final fontResponses = <String, Completer<TicketFontResource>>{};
  @override
  Future<TicketFontResource> font(int occasionId, String id) =>
      fontResponses[id]!.future;
  int pdfCalls = 0;
  Completer<({Uint8List bytes, List<String> warnings})>? pending;
  @override
  Future<({Uint8List bytes, List<String> warnings})> preview(
    int occasionId,
    String type,
    Map<String, dynamic> layout,
    String scenario,
    String? background,
  ) async {
    pdfCalls++;
    if (pending != null) return pending!.future;
    throw StateError('offline');
  }
}

class BackgroundDropService extends FakeService {
  int uploads = 0;
  bool fail = false;
  final uploadPending = Completer<String?>();
  @override
  Future<String?> uploadBackground(Uint8List bytes, int occasionId) {
    uploads++;
    if (fail) throw StateError('upload failed');
    return uploadPending.future;
  }

  @override
  Future<TicketLayoutResources> resolve(
    int occasionId,
    String type,
    Map<String, dynamic>? layout,
    String? background, {
    bool borrowResourcesOnly = false,
    bool readOnly = false,
  }) async => resources();
}

void main() {
  test('table seat appearance survives persistence and undo', () {
    final original = document();
    final controller = TicketLayoutController(original);
    expect(original.showSeat, isFalse);
    controller.replace(original.withShowSeat(true));
    final restored = TicketTemplate.fromJson(controller.document.toJson());
    expect(restored.showSeat, isTrue);
    expect(restored.validate('wide'), isEmpty);
    controller.undo();
    expect(controller.document.showSeat, isFalse);
    controller.dispose();
  });

  test(
    'private image reads keep credentials on the configured Worker origin',
    () async {
      final requests = <http.Request>[];
      final client = ImageControlClient(
        endpoint: 'https://image-api.festapp.net',
        projectId: 'default',
        httpClient: MockClient((r) async {
          requests.add(r);
          return http.Response.bytes([1, 2, 3], 200);
        }),
      );
      await client.download(
        'https://image-api.festapp.net/private/test?projectId=default',
        accessToken: 'synthetic-token',
      );
      expect(
        requests.single.headers['Authorization'],
        'Bearer synthetic-token',
      );
      expect(requests.single.followRedirects, false);
      await client.download(
        'https://img.festapp.net/images/test.jpg',
        accessToken: 'synthetic-token',
      );
      expect(requests.last.headers['Authorization'], null);
      await expectLater(
        client.download(
          'https://other.invalid/private/test',
          accessToken: 'synthetic-token',
        ),
        throwsFormatException,
      );
      expect(requests.length, 2);
    },
  );
  test('unsupported metadata never retries legacy resolve; late identity changes fail closed', () async {
    var calls = 0;
    final unsupported = TicketLayoutService(
      transport: (body) async {
        calls++;
        return {};
      },
    );
    await expectLater(
      unsupported.resolve(7, 'wide', null, null),
      throwsFormatException,
    );
    expect(calls, 1);
    final old = RightsService.occasionLinkModelNotifier.value;
    addTearDown(() => RightsService.occasionLinkModelNotifier.value = old);
    final pending = Completer<Map<String, dynamic>>();
    final service = TicketLayoutService(transport: (_) => pending.future);
    final result = service.resolve(7, 'wide', null, null);
    RightsService.occasionLinkModelNotifier.value = OccasionLinkModel.fromJson({
      'capabilities': {'ticket_layouts.read': true},
    });
    // Returning to the same scope must not revive an earlier request.
    RightsService.occasionLinkModelNotifier.value = old;
    pending.complete({'resourceProtocol': 3});
    await expectLater(result, throwsStateError);
    RightsService.occasionLinkModelNotifier.value = old;
  });

  testWidgets(
    'local preview raster evidence uses production canvas and exact generated resources',
    (tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() async {
        final dir = Platform.environment['TICKET_PREVIEW_EVIDENCE_DIR'];
        if (dir == null) return;
        final cases =
            jsonDecode(File('$dir/contexts.json').readAsStringSync()) as List;
        for (final item in cases) {
          final service = TicketLayoutService(
            transport: (body) async => Map<String, dynamic>.from(item['reply']),
          );
          final r = await service.resolve(7, 'wide', null, null);
          final c = TicketLayoutController(r.template);
          final recorder = ui.PictureRecorder();
          final painter = TicketLayoutPainter(
            c,
            r,
            r.previewData(r.template, item['scenario']),
          );
          painter.paint(Canvas(recorder), r.template.page);
          final picture = recorder.endRecording();
          final image = await picture.toImage(
            r.template.page.width.ceil(),
            r.template.page.height.ceil(),
          );
          final png = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('$dir/${item['name']}-canvas.png')
              .writeAsBytes(png!.buffer.asUint8List());
          image.dispose();
          picture.dispose();
          c.dispose();
          r.dispose();
        }
        expect(
          cases.length,
          (await TicketPreviewAssets.shared.manifest)['presets'].length + 2,
        );
      });
    },
    skip: Platform.environment['TICKET_PREVIEW_EVIDENCE_DIR'] == null,
  );

  test(
    'metadata transport loads active resources only and gallery stays local',
    () async {
      final calls = <Map<String, dynamic>>[];
      final base = document();
      final service = TicketLayoutService(
        transport: (body) async {
          calls.add(body);
          expect(body['mode'], 'resolve');
          expect(body['resourceProtocol'], 3);
          return {
            'resourceProtocol': 3,
            'template': base.toJson(),
            'preset': base.toJson(),
            'fontIds': [legacyTicketFontIds[base.font]],
            'scenarios': fixture['scenarios'],
            'catalog': [],
            'backgroundUrl': null,
            'logoUrl': null,
          };
        },
      );
      final parallel = await Future.wait([
        service.resolve(7, 'wide', null, null),
        service.resolve(7, 'wide', null, null),
      ]);
      final r = parallel.first;
      parallel.last.dispose();
      expect(r.artworks.values.every((a) => a.image == null), true);
      expect(r.fonts.length, 1);
      final manifest = await TicketPreviewAssets.shared.manifest;
      expect(r.presets.keys, (manifest['presets'] as Map).keys);
      await r.prepareStyle('concert_stub');
      final image = r.artworks['concert_stub']!.image;
      expect(image, isNotNull);
      final same = await TicketPreviewAssets.shared.image(
        r.artworks['concert_stub']!.background!,
      );
      expect(same!.isCloneOf(image!), true);
      same.dispose();
      await r.prepareStyle('concert_stub');
      expect(identical(image, r.artworks['concert_stub']!.image), true);
      expect(calls.length, 1);
      final clone = r.clone();
      r.dispose();
      expect(clone.artworks['concert_stub']!.image!.width, greaterThan(0));
      clone.dispose();
      expect(clone.isValid, false);
    },
  );

  test('editor resolves a missing logo while saved preview stays strict', () async {
    const logoUrl = 'https://a.img.festapp.net/editor/missing-logo.png';
    final template = document();
    var status = 404;
    final images = ImageControlClient(
      endpoint: 'https://image-api.festapp.net',
      projectId: 'default',
      httpClient: MockClient((request) async {
        expect(request.url.toString(), logoUrl);
        return http.Response('', status);
      }),
    );
    final service = TicketLayoutService(
      downloadImage: images.download,
      transport: (_) async => {
        'resourceProtocol': 3,
        'template': template.toJson(),
        'preset': template.toJson(),
        'fontIds': [legacyTicketFontIds[template.font]],
        'scenarios': fixture['scenarios'],
        'catalog': [],
        'logoUrl': logoUrl,
      },
    );

    for (final missingStatus in [404, 410]) {
      status = missingStatus;
      final preview = await service.resolve(7, 'wide', null, null);
      addTearDown(preview.dispose);
      expect(preview.logo, isNull);
      expect(preview.qrSize, greaterThan(0));
    }

    status = 404;
    await expectLater(
      service.resolve(7, 'wide', null, null, readOnly: true),
      throwsA(
        isA<ImageDownloadException>().having((e) => e.status, 'status', 404),
      ),
    );

    status = 500;
    await expectLater(
      service.resolve(7, 'wide', null, null),
      throwsA(
        isA<ImageDownloadException>().having((e) => e.status, 'status', 500),
      ),
    );
  });

  test('draft ticket preview context scopes resolve and PDF but not catalog or saved previews', () async {
    final calls = <Map<String, dynamic>>[];
    final service =
        TicketLayoutService(
          transport: (body) async {
            calls.add(body);
            if (body['mode'] == 'pdf')
              return {'file': '', 'warnings': <String>[]};
            if (body['mode'] == 'catalog') return {'catalog': <dynamic>[]};
            throw StateError('captured resolve');
          },
        ).withPreviewOccasion(
          TicketPreviewOccasion(
            title: 'Podzimní ples',
            startTime: DateTime.utc(2026, 11, 7, 18),
            placeName: 'Sokolovna',
          ),
        );
    await expectLater(service.resolve(7, 'wide', null, null), throwsStateError);
    await service.preview(7, 'wide', {}, 'normal', null);
    await service.catalog(7);
    await expectLater(
      service.resolve(7, 'wide', null, null, readOnly: true),
      throwsStateError,
    );
    expect(calls.map((c) => c['occasionId']), everyElement(7));
    expect(calls[0]['previewOccasion'], {
      'title': 'Podzimní ples',
      'start_time': '2026-11-07T18:00:00.000Z',
      'end_time': null,
      'data': {'place_name': 'Sokolovna'},
    });
    expect(calls[1]['previewOccasion'], calls[0]['previewOccasion']);
    expect(calls[2].containsKey('previewOccasion'), isFalse);
    expect(calls[3].containsKey('previewOccasion'), isFalse);
  });
  testWidgetsWithEnvironment(
    () => _environment,
    'table seat switch updates preview and supports undo',
    (tester) async {
      final r = resources();
      addTearDown(r.dispose);
      r.scenarios['normal']!['spotGroupWithSeat'] = 'Stůl: 12, Místo: 3';
      final base = document();
      final c = TicketLayoutController(base.withElements([
        ...base.elements,
        const TicketElement(id: 'spotGroup', binding: 'spotGroup', box: Rect.fromLTWH(10, 180, 160, 20)),
      ]))..select('spotGroup');
      addTearDown(c.dispose);
      await _environment.pumpWidget(tester, MaterialApp(
        builder: DependencyMaterialBridge.builder,
        theme: ThemeData.light(),
        home: Scaffold(body: SingleChildScrollView(
          child: TicketLayoutProperties(controller: c),
        )),
      ));
      final toggle = find.widgetWithText(SwitchListTile, 'Zobrazit místo u stolu');
      expect(toggle, findsOneWidget);
      await tester.tap(toggle);
      await tester.pump();
      expect(c.document.showSeat, isTrue);
      expect(r.previewData(c.document, 'normal')['spotGroup'], 'Stůl: 12, Místo: 3');
      c.undo();
      await tester.pump();
      expect(c.document.showSeat, isFalse);
      expect((tester.widget<SwitchListTile>(toggle)).value, isFalse);
      expect(find.text('Místo konání'), findsNothing);
      expect('TicketLayout.occasionPlace'.tr(), 'Místo konání');
    },
  );
  WidgetEnvironmentFixture.register();
  final localizationWarnings = <String>[];
  late LocalizationLogFixture localizationLogs;
  setUp(() {
    localizationWarnings.clear();
    localizationLogs = LocalizationLogFixture.install(
      observeDiagnostic: localizationWarnings.add,
    );
    addTearDown(localizationLogs.dispose);
  });
  tearDown(() {
    expect(
      localizationWarnings,
      isEmpty,
      reason: 'Editor tests must resolve real translations without warnings.',
    );
  });
  for (final previous in <String?>[null, 'https://example.test/old.png']) {
    testWidgetsWithEnvironment(
      () => _environment,
      'background drop imports once with nested picker, previous=$previous',
      (tester) async {
        tester.view.physicalSize = const Size(1600, 1000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('PonnamKarthik/fluttertoast'),
          (_) async => true,
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            const MethodChannel('PonnamKarthik/fluttertoast'),
            null,
          ),
        );
        final previousRights = RightsService.occasionLinkModel;
        addTearDown(
          () => RightsService.occasionLinkModelNotifier.value = previousRights,
        );
        RightsService.occasionLinkModelNotifier.value =
            OccasionLinkModel.fromJson({
              'occasion': {'id': 1},
              'capabilities': {
                'ticket_layouts.write': true,
                'ticket_layouts.read': true,
              },
            });
        final service = BackgroundDropService();
        await _environment.pumpWidget(
          tester,
          MaterialApp(
            builder: DependencyMaterialBridge.builder,
            home: TicketLayoutEditor(
              occasionId: 1,
              type: 'wide',
              resources: resources(),
              background: previous,
              service: service,
            ),
          ),
        );
        await tester.pumpAndSettle();
        final dynamic state = tester.state(find.byType(TicketLayoutEditor));
        final area = find.byType(ImageArea);
        expect(area, findsOneWidget);
        await tester.ensureVisible(area);
        await tester.pumpAndSettle();
        final point = tester.getCenter(area);
        final bytes = <int>[137, 80, 78, 71, 13, 10, 26, 10];
        await pluginDrop(tester, point, [droppedFile('background.png', bytes)]);
        await pluginDrop(tester, point, [droppedFile('background.png', bytes)]);
        expect(service.uploads, 1);
        expect(state.background, previous);
        // Save/discard cannot race the pending import.
        await state.apply();
        await state.cancel();
        expect(find.byType(TicketLayoutEditor), findsOneWidget);
        service.uploadPending.complete('https://example.test/new.png');
        await tester.pumpAndSettle();
        expect(state.background, 'https://example.test/new.png');
        expect(state.dirty, isTrue);
        expect(find.text('TicketLayout.aspectChange'.tr()), findsOneWidget);
        await tester.tap(find.text('TicketLayout.keep'.tr()));
        await tester.pumpAndSettle();
        service.fail = true;
        await state.upload(
          ImportFile.fromData(Uint8List.fromList(bytes), name: 'fail.png'),
        );
        await tester.pumpAndSettle();
        expect(service.uploads, 2);
        expect(state.background, 'https://example.test/new.png');
        expect(state.imageBusy, isFalse);
        final oversized = OversizedEditorImage();
        await state.upload(oversized);
        expect(oversized.read, isFalse);
        expect(service.uploads, 2);
        RightsService.occasionLinkModelNotifier.value = null;
        await state.upload(
          ImportFile.fromData(Uint8List.fromList(bytes), name: 'denied.png'),
        );
        expect(service.uploads, 2);
        await tester.pump(const Duration(seconds: 4));
      },
    );
  }
  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgetsWithEnvironment(
      () => _environment,
      'image removal uses a neutral circular close button in ${brightness.name}',
      (tester) async {
        var removed = 0;
        final capture = GlobalKey();
        await _environment.pumpWidget(tester, MaterialApp(
          theme: ThemeConfig.theme(brightness: brightness),
          home: Scaffold(body: Center(child: RepaintBoundary(key: capture, child: SizedBox(width: 360,
            child: ImageArea(
              imageUrl: 'https://img.festapp.net/example.png',
              preview: const SizedBox(height: 120),
              onFileSelected: (_) async => null,
              onRemove: () => removed++,
            ),
          )))),
        ));
        final finder = find.widgetWithIcon(IconButton, Icons.close);
        expect(finder, findsOneWidget);
        expect(find.byIcon(Icons.delete_outline), findsNothing);
        final button = tester.widget<IconButton>(finder);
        final colors = Theme.of(tester.element(finder)).colorScheme;
        expect(button.style!.shape!.resolve({}), isA<CircleBorder>());
        expect(button.style!.backgroundColor!.resolve({}), colors.surfaceContainerHighest);
        expect(button.style!.foregroundColor!.resolve({}), colors.onSurface);
        expect(tester.getSize(finder), const Size(48, 48));
        final output = Platform.environment['IMAGE_CLOSE_CAPTURE_DIR'];
        if (brightness == Brightness.light && output != null) {
          final boundary = capture.currentContext!.findRenderObject() as RenderRepaintBoundary;
          final image = (await tester.runAsync(() => boundary.toImage()))!;
          final bytes = (await tester.runAsync(() => image.toByteData(format: ui.ImageByteFormat.png)))!;
          Directory(output).createSync(recursive: true);
          File('$output/image-close-light.png').writeAsBytesSync(bytes.buffer.asUint8List());
          image.dispose();
        }
        await tester.tap(finder);
        expect(removed, 1);
      },
    );
  }
  testWidgetsWithEnvironment(
    () => _environment,
    'selected tools and dimensions dialog use the editor dark palette',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          theme: ThemeConfig.theme(brightness: Brightness.dark),
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'wide',
            resources: resources(),
            service: FakeService(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final button = tester.widget<TextButton>(
        find.widgetWithText(TextButton, 'TicketLayout.snap'.tr()),
      );
      final foreground = button.style!.foregroundColor!.resolve({})!;
      final background = button.style!.backgroundColor!.resolve({})!;
      final a = foreground.computeLuminance(),
          b = background.computeLuminance();
      expect(
        ((a > b ? a : b) + .05) / ((a < b ? a : b) + .05),
        greaterThanOrEqualTo(4.5),
      );
      final editorTheme = Theme.of(tester.element(find.byType(Scaffold)));
      await tester.tap(find.text('TicketLayout.canvasSize'.tr()).first);
      await tester.pumpAndSettle();
      final dialogTheme = Theme.of(
        tester.element(find.byType(TicketCanvasSettings)),
      );
      expect(dialogTheme.colorScheme, editorTheme.colorScheme);
      expect(dialogTheme.useMaterial3, isTrue);
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'inline paper settings preserve content and validate margins',
    (tester) async {
      final raw = document().withPaper(true).toJson()..remove('pageMargin');
      final c = TicketLayoutController(TicketTemplate.fromJson(raw));
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: SizedBox(
              width: 340,
              child: TicketCanvasSettings(
                controller: c,
                onEditElement: (_) {},
                onPaperChanged: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(c.document.pageMargin, TicketTemplate.defaultPageMargin);
      final elements = c.document.elements;
      final marginField = find.widgetWithText(
        TextField,
        'TicketLayout.marginMm'.tr(),
      );
      for (final value in ['5', '0']) {
        await tester.enterText(marginField, value);
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(
          c.document.pageMargin,
          closeTo(double.parse(value) * 72 / 25.4, .001),
        );
        expect(c.document.elements, elements);
      }
      final valid = c.document;
      await tester.enterText(marginField, '-1');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(c.document, same(valid));
      expect(find.text('TicketLayout.invalidMargin'.tr()), findsOneWidget);
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('TicketLayout.paperA4'.tr()).last);
      await tester.pumpAndSettle();
      expect(c.document.page, const Size(595.28, 841.89));
      expect(c.document.elements, elements);
      await _environment.pumpWidget(tester, const SizedBox());
      c.dispose();
    },
  );

  testWidgetsWithEnvironment(
    () => _environment,
    'canvas settings keep the preview visible on phone and desktop',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      for (final screen in [const Size(390, 844), const Size(1400, 1000)]) {
        for (final brightness in Brightness.values) {
          tester.view.physicalSize = screen;
          final capture = GlobalKey();
          await _environment.pumpWidget(
            tester,
            RepaintBoundary(
              key: capture,
              child: MaterialApp(
                builder: DependencyMaterialBridge.builder,
                theme: ThemeConfig.theme(brightness: brightness),
                home: TicketLayoutEditor(
                  occasionId: 1,
                  type: 'named',
                  resources: resources(),
                  service: FakeService(),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          if (screen.width < 900) {
            await tester.tap(find.text('TicketLayout.properties'.tr()).last);
            await tester.pumpAndSettle();
          }
          await tester.tap(find.text('TicketLayout.canvasSize'.tr()).first);
          await tester.pumpAndSettle();
          expect(find.byType(AlertDialog), findsNothing);
          expect(find.byType(BottomSheet), findsNothing);
          final preview = tester.getRect(find.byType(TicketLayoutCanvas));
          final settings = tester.getRect(find.byType(TicketCanvasSettings));
          expect(preview.height, greaterThan(150));
          expect(preview.overlaps(settings), isFalse);
          expect(tester.takeException(), isNull);
          final output = Platform.environment['TICKET_SETTINGS_CAPTURE_DIR'];
          if (output != null) {
            final boundary =
                capture.currentContext!.findRenderObject()
                    as RenderRepaintBoundary;
            final image = (await tester.runAsync(() => boundary.toImage()))!;
            final bytes = (await tester.runAsync(
              () => image.toByteData(format: ui.ImageByteFormat.png),
            ))!;
            File('$output/${screen.width.toInt()}-${brightness.name}.png')
                .writeAsBytesSync(bytes.buffer.asUint8List());
            image.dispose();
          }
          await _environment.pumpWidget(tester, const SizedBox());
        }
      }
    },
  );
  test(
    'paper margins round-trip, preserve content, and reject invalid contracts',
    () {
      final original = document();
      final bordered = original.withPaper(true, margin: 9);
      expect(bordered.validate('wide'), isEmpty);
      expect(bordered.area.topLeft, const Offset(9, 9));
      expect(
        bordered.page,
        Size(original.area.width + 18, original.area.height + 18),
      );
      expect(bordered.elements, original.elements);
      expect(
        TicketTemplate.fromJson(bordered.toJson()).toJson(),
        bordered.toJson(),
      );
      final resized = bordered.resizeArea(bordered.area.size * .9);
      expect(resized.validate('wide'), isEmpty);
      expect(resized.page.width, resized.area.width + 18);
      expect(
        bordered.withPaper(false).appearance.containsKey('pageMargin'),
        isFalse,
      );
      for (final value in [-1, 73, '9', null]) {
        expect(
          TicketTemplate.fromJson(bordered.toJson()..['pageMargin'] = value)
              .validate('wide'),
          contains('geometry'),
        );
      }
    },
  );
  test(
    'all image handles preserve aspect and opposite anchor with one undo step',
    () {
      const image = Size(400, 200);
      for (var corner = 0; corner < 4; corner++) {
        final c = TicketLayoutController(document());
        final original = c.document;
        final box = original.backgroundRect(image);
        final corners = [
          box.topLeft,
          box.topRight,
          box.bottomRight,
          box.bottomLeft,
        ];
        final anchor = corners[(corner + 2) % 4];
        final drag = (anchor - corners[corner]) * .1;
        c.beginGesture();
        c.transformBackground(image, drag, corner: corner, snap: false);
        c.transformBackground(image, drag, corner: corner, snap: false);
        c.endGesture();
        final next = c.document.backgroundRect(image);
        expect(next.width, closeTo(box.width * .8, .001));
        expect(next.width / next.height, closeTo(2, .001));
        expect(
          ([
                    next.topLeft,
                    next.topRight,
                    next.bottomRight,
                    next.bottomLeft,
                  ][(corner + 2) % 4] -
                  anchor)
              .distance,
          lessThan(.001),
        );
        expect(c.document.elements, original.elements);
        c.undo();
        expect(c.document.toJson(), original.toJson());
        c.redo();
        c.beginGesture();
        c.transformBackground(image, drag, corner: corner, snap: false);
        c.cancelGesture();
        expect(c.document.backgroundRect(image), next);
        c.dispose();
      }
    },
  );
  test(
    'image snapping accumulates slow drag and respects disabled magnets',
    () {
      const image = Size(400, 200);
      final c = TicketLayoutController(document());
      final box = c.document.backgroundRect(image);
      c.beginGesture();
      c.transformBackground(image, const Offset(2, 0), zoom: 1);
      expect(c.document.backgroundRect(image).left, closeTo(box.left, .001));
      for (var i = 0; i < 12; i++) {
        c.transformBackground(image, const Offset(1, 0), zoom: 1);
      }
      expect(c.document.backgroundRect(image).left, greaterThan(box.left + 5));
      c.cancelGesture();
      c.beginGesture();
      c.transformBackground(image, const Offset(2, 0), snap: false);
      expect(
        c.document.backgroundRect(image).left,
        closeTo(box.left + 2, .001),
      );
      c.cancelGesture();
      c.dispose();
    },
  );
  test(
    'shared resize magnets snap to elements and grid while preserving aspect',
    () {
      final element = snapTicketBox(
        const Rect.fromLTWH(0, 0, 98, 49),
        const Size(500, 300),
        [const Rect.fromLTWH(100, 100, 40, 30)],
        zoom: 1,
        anchor: Offset.zero,
      );
      expect(element.box, const Rect.fromLTWH(0, 0, 100, 50));
      expect(element.x, 100);
      final grid = snapTicketBox(
        const Rect.fromLTWH(12, 13, 86, 43),
        const Size(500, 300),
        [],
        zoom: 1,
        gridStep: 20,
        anchor: const Offset(12, 13),
      );
      expect(grid.box.right, 100);
      expect(grid.box.width / grid.box.height, 2);
      final zoomed = snapTicketBox(
        const Rect.fromLTWH(0, 0, 98, 49),
        const Size(500, 300),
        [const Rect.fromLTWH(100, 100, 40, 30)],
        zoom: 4,
        anchor: Offset.zero,
      );
      expect(zoomed.box.width, 98);
    },
  );
  test('crop corners, bounded movement, serialization, cancel and undo preserve the source', () {
    const image = Size(400, 200);
    for (var corner = 0; corner < 4; corner++) {
      final c = TicketLayoutController(document());
      final original = c.document;
      final full = original.backgroundRect(image);
      final corners = [
        full.topLeft,
        full.topRight,
        full.bottomRight,
        full.bottomLeft,
      ];
      final drag = (corners[(corner + 2) % 4] - corners[corner]) * .25;
      c.beginGesture();
      c.cropBackground(image, drag, corner: corner, snap: false);
      c.endGesture();
      expect(c.document.backgroundCrop.width, closeTo(.75, .000001));
      expect(c.document.backgroundCrop.height, closeTo(.75, .000001));
      expect(c.document.backgroundRect(image), full);
      expect(c.document.elements, original.elements);
      expect(c.document.validate('wide'), isEmpty);
      final saved = TicketTemplate.fromJson(c.document.toJson());
      expect(saved.backgroundCrop, c.document.backgroundCrop);
      c.beginGesture();
      c.cropBackground(
        image,
        Offset(
          saved.backgroundCrop.left > 0 ? -9999 : 9999,
          saved.backgroundCrop.top > 0 ? -9999 : 9999,
        ),
        snap: false,
      );
      c.endGesture();
      expect(
        c.document.backgroundCrop.left,
        closeTo(saved.backgroundCrop.left > 0 ? 0 : .25, .000001),
      );
      expect(
        c.document.backgroundCrop.top,
        closeTo(saved.backgroundCrop.top > 0 ? 0 : .25, .000001),
      );
      c.undo();
      expect(c.document.toJson(), saved.toJson());
      c.beginGesture();
      c.cropBackground(image, drag, corner: corner, snap: false);
      c.cancelGesture();
      expect(c.document.toJson(), saved.toJson());
      c.undo();
      expect(c.document.toJson(), original.toJson());
      c.dispose();
    }
    for (final crop in [
      null,
      {},
      {'x': -.1, 'y': 0, 'width': 1, 'height': 1},
      {'x': 0, 'y': 0, 'width': 0, 'height': 1},
      {'x': .5, 'y': 0, 'width': 1, 'height': 1},
    ]) {
      expect(
        TicketTemplate.fromJson(document().toJson()..['backgroundCrop'] = crop)
            .validate('wide'),
        contains('background'),
      );
    }
  });
  test('cropped artwork resizes around its visible opposite corner', () {
    const image = Size(400, 200), crop = Rect.fromLTWH(.2, .1, .5, .6);
    for (var corner = 0; corner < 4; corner++) {
      final c = TicketLayoutController(document().withBackgroundCrop(crop));
      final visible = c.document.croppedBackgroundRect(image);
      final corners = [
        visible.topLeft,
        visible.topRight,
        visible.bottomRight,
        visible.bottomLeft,
      ];
      final anchor = corners[(corner + 2) % 4];
      c.beginGesture();
      c.transformBackground(
        image,
        (corners[corner] - anchor) * .5,
        corner: corner,
        snap: false,
      );
      c.endGesture();
      final next = c.document.croppedBackgroundRect(image);
      expect(next.width, closeTo(visible.width * 1.5, .000001));
      expect(
        ([
                  next.topLeft,
                  next.topRight,
                  next.bottomRight,
                  next.bottomLeft,
                ][(corner + 2) % 4] -
                anchor)
            .distance,
        lessThan(.000001),
      );
      expect(c.document.backgroundCrop, crop);
      c.undo();
      expect(c.document.croppedBackgroundRect(image), visible);
      c.dispose();
    }
  });
  testWidgetsWithEnvironment(
    () => _environment,
    'moving cropped artwork does not paint discarded pixels',
    (tester) async {
      final recorder = ui.PictureRecorder();
      Canvas(
        recorder,
      ).drawRect(const Rect.fromLTWH(0, 0, 8, 8), Paint()..color = Colors.red);
      final picture = recorder.endRecording();
      final source = (await tester.runAsync(() => picture.toImage(8, 8)))!;
      picture.dispose();
      final json = document().toJson();
      for (final element in json['elements']) {
        element['visible'] = false;
      }
      final doc = TicketTemplate.fromJson(json)
          .withBackgroundCrop(const Rect.fromLTWH(.25, .25, .5, .5));
      final c = TicketLayoutController(doc);
      final r = resources(background: source);
      final paintRecorder = ui.PictureRecorder();
      TicketLayoutPainter(
        c,
        r,
        {},
        editBackground: true,
      ).paint(Canvas(paintRecorder), doc.page);
      final resultPicture = paintRecorder.endRecording();
      final rendered = (await tester.runAsync(
        () => resultPicture.toImage(
          doc.page.width.ceil(),
          doc.page.height.ceil(),
        ),
      ))!;
      final bytes = (await tester.runAsync(
        () => rendered.toByteData(format: ui.ImageByteFormat.rawRgba),
      ))!;
      final full = doc.backgroundRect(const Size(8, 8)).shift(doc.area.topLeft);
      List<int> pixel(Offset point) {
        final i = (point.dy.floor() * rendered.width + point.dx.floor()) * 4;
        return bytes.buffer.asUint8List().sublist(i, i + 3);
      }

      expect(pixel(full.topLeft + Offset(full.width * .1, full.height * .1)), [
        230,
        230,
        230,
      ]);
      expect(pixel(full.center), [244, 67, 54]);
      rendered.dispose();
      resultPicture.dispose();
      r.dispose();
      c.dispose();
    },
  );
  test('crop magnets snap to ticket edges and can be disabled', () {
    const image = Size(400, 200);
    final c = TicketLayoutController(document().withBackground(2, Offset.zero));
    final full = c.document.backgroundRect(image);
    c.beginGesture();
    c.cropBackground(image, Offset(2 - full.left, 0), corner: 0);
    expect(c.document.croppedBackgroundRect(image).left, closeTo(0, .000001));
    c.cancelGesture();
    c.beginGesture();
    c.cropBackground(image, Offset(2 - full.left, 0), corner: 0, snap: false);
    expect(c.document.croppedBackgroundRect(image).left, closeTo(2, .000001));
    c.cancelGesture();
    c.dispose();
  });
  test('paper and artwork edits retain element geometry and undo together', () {
    final original = document();
    final placed = original.withBackground(2, const Offset(-.3, .2));
    final restored = TicketTemplate.fromJson(placed.toJson());
    expect(restored.backgroundScale, 2);
    expect(restored.backgroundOffset, const Offset(-.3, .2));
    final ticket = placed.withPaper(true);
    expect(ticket.page, placed.area.size);
    expect(ticket.area.topLeft, Offset.zero);
    expect(ticket.withPaper(false).page, const Size(595.28, 841.89));
    expect(ticket.elements, placed.elements);
    expect(ticket.validate('wide'), isEmpty);
    final c = TicketLayoutController(original);
    c.beginGesture();
    c.changeBackground(2, const Offset(-.3, .2));
    c.changeBackground(3, const Offset(-.4, .2));
    c.endGesture();
    c.undo();
    expect(c.document.toJson(), original.toJson());
    c.redo();
    expect(c.document.backgroundScale, 3);
    c.beginGesture();
    c.changeBackground(.5, Offset.zero);
    c.cancelGesture();
    expect(c.document.backgroundScale, 3);
    for (final value in [
      null,
      {},
      {'scale': 0, 'x': 0, 'y': 0},
      {'scale': 1, 'x': 11, 'y': 0},
    ]) {
      final raw = original.toJson()..['backgroundTransform'] = value;
      expect(
        TicketTemplate.fromJson(raw).validate('wide'),
        contains('background'),
      );
    }
    c.dispose();
  });
  testWidgetsWithEnvironment(
    () => _environment,
    'editor follows dark theme and moves only artwork in image mode',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final image = await tester.runAsync(() async {
        final codec = await ui.instantiateImageCodec(
          File('test/fixtures/ticket_layout/background.png').readAsBytesSync(),
        );
        final image = (await codec.getNextFrame()).image;
        codec.dispose();
        return image;
      });
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          theme: ThemeData.dark(),
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'wide',
            background: 'fixture.png',
            resources: resources(background: image),
            service: FakeService(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        Theme.of(tester.element(find.byType(Scaffold))).brightness,
        Brightness.dark,
      );
      final dynamic state = tester.state(find.byType(TicketLayoutEditor));
      final before = state.controller.document.elements
          .map((e) => e.toJson())
          .toList();
      final positionButton = find.widgetWithText(
        TextButton,
        'TicketLayout.positionImage'.tr(),
      );
      final cropButton = find.widgetWithText(
        TextButton,
        'TicketLayout.cropImage'.tr(),
      );
      final positionRect = tester.getRect(positionButton),
          cropRect = tester.getRect(cropButton);
      expect(cropRect.top - positionRect.bottom, greaterThanOrEqualTo(12));
      expect(cropRect.left, positionRect.left);
      expect(cropRect.width, positionRect.width);
      await tester.ensureVisible(find.text('TicketLayout.positionImage'.tr()));
      await tester.tap(find.text('TicketLayout.positionImage'.tr()));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(TicketLayoutCanvas), const Offset(40, 20));
      await tester.pumpAndSettle();
      expect(state.controller.document.backgroundOffset, isNot(Offset.zero));
      expect(
        state.controller.document.elements.map((e) => e.toJson()).toList(),
        before,
      );
      state.controller.undo();
      expect(state.controller.document.backgroundOffset, Offset.zero);
      await tester.pumpAndSettle();
      final view = tester.widget<TicketLayoutCanvas>(
        find.byType(TicketLayoutCanvas),
      );
      final box = view.controller.document.backgroundRect(
        Size(image!.width.toDouble(), image.height.toDouble()),
      );
      final scene = box.bottomRight + view.controller.document.area.topLeft;
      final point =
          MatrixUtils.transformPoint(view.transform.value, scene) +
          tester.getTopLeft(find.byType(TicketLayoutCanvas));
      await tester.dragFrom(point, const Offset(-60, -30));
      await tester.pumpAndSettle();
      expect(view.controller.document.backgroundScale, lessThan(1));
      expect(
        view.controller.document.elements.map((e) => e.toJson()).toList(),
        before,
      );
      view.controller.undo();
      expect(view.controller.document.backgroundScale, 1);
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.widgetWithText(TextButton, 'TicketLayout.cropImage'.tr()).last,
      );
      await tester.tap(
        find.widgetWithText(TextButton, 'TicketLayout.cropImage'.tr()).last,
      );
      await tester.pumpAndSettle();
      final cropPoint =
          MatrixUtils.transformPoint(view.transform.value, scene) +
          tester.getTopLeft(find.byType(TicketLayoutCanvas));
      await tester.dragFrom(cropPoint, const Offset(-60, -30));
      await tester.pumpAndSettle();
      expect(view.controller.document.backgroundCrop.width, lessThan(1));
      final thumbnail = tester.widget<CustomPaint>(
        find.byWidgetPredicate(
          (w) =>
              w is CustomPaint && w.painter is TicketBackgroundPreviewPainter,
        ),
      );
      expect(
        (thumbnail.painter! as TicketBackgroundPreviewPainter).crop,
        view.controller.document.backgroundCrop,
      );

      expect(view.controller.document.backgroundScale, 1);
      expect(
        view.controller.document.elements.map((e) => e.toJson()).toList(),
        before,
      );
      await tester.tap(find.text('TicketLayout.resetCrop'.tr()));
      await tester.pumpAndSettle();
      expect(
        view.controller.document.backgroundCrop,
        const Rect.fromLTWH(0, 0, 1, 1),
      );
      await _environment.pumpWidget(tester, const SizedBox());
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'editor shows one font picker and a contrasting Apply action',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          theme: ThemeData(
            appBarTheme: const AppBarTheme(backgroundColor: Color(0xFF0D1323)),
          ),
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'named',
            resources: resources(),
            service: FakeService(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final dynamic state = tester.state(find.byType(TicketLayoutEditor));
      await tester.runAsync(() async {
        await state.fontCatalog;
      });
      state.controller.select('food');
      await tester.pumpAndSettle();
      expect(find.byType(FontFamilyPicker), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      final button = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'TicketLayout.apply'.tr()),
      );
      expect(button.onPressed, isNotNull);
      final buttonContext = tester.element(
        find.widgetWithText(FilledButton, 'TicketLayout.apply'.tr()),
      );
      final style = button.defaultStyleOf(buttonContext);
      final background =
          button.style?.backgroundColor?.resolve({}) ??
          style.backgroundColor!.resolve({})!;
      final foreground =
          button.style?.foregroundColor?.resolve({}) ??
          style.foregroundColor!.resolve({})!;
      final luminances = [
        foreground.computeLuminance(),
        background.computeLuminance(),
      ]..sort();
      final dark = luminances.first;
      final light = luminances.last;
      final theme = Theme.of(buttonContext);
      expect(
        theme.appBarTheme.backgroundColor!.computeLuminance(),
        lessThan(.05),
      );
      expect(theme.appBarTheme.foregroundColor, Colors.white);
      expect(
        theme.filledButtonTheme.style!.shape!.resolve({}),
        isA<StadiumBorder>(),
      );
      expect((light + .05) / (dark + .05), greaterThanOrEqualTo(4.5));
      expect(
        background,
        isNot(Theme.of(buttonContext).appBarTheme.backgroundColor),
      );
      expect(find.text('TicketLayout.elementFont'.tr()), findsNothing);
      expect(find.text('TicketLayout.downloadPdf'.tr()), findsNothing);
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'font A/B race preserves draft, commits one undo step, isolates editors, blocks pending PDF and Apply',
    (tester) async {
      final catalog =
          jsonDecode(
                File(
                  'supabase/functions/_shared/ticket-assets/font-catalog.json',
                ).readAsStringSync(),
              )['fonts']
              as List;
      final a = (catalog.firstWhere((f) => f['family'] == 'Roboto') as Map)
          .cast<String, dynamic>();
      final b = (catalog.firstWhere((f) => f['family'] == 'Russo One') as Map)
          .cast<String, dynamic>();
      final service = FakeService();
      service.fontResponses[a['id']] = Completer();
      service.fontResponses[b['id']] = Completer();
      final separate = TicketLayoutController(document());
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'named',
            resources: resources(),
            service: service,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final dynamic state = tester.state(find.byType(TicketLayoutEditor));
      final before = state.controller.document.toJson();
      final first = state.selectFont(a) as Future<void>;
      final second = state.selectFont(b) as Future<void>;
      await tester.pump();
      expect(state.fontBusy, true);
      expect(state.controller.document.toJson(), before);
      await state.preview();
      state.apply();
      expect(service.pdfCalls, 0);
      expect(find.byType(TicketLayoutEditor), findsOneWidget);
      TicketFontResource resource(Map asset) => TicketFontResource(
        asset['id'],
        asset['family'],
        400,
        resources().metrics,
        'TicketFont_${asset['id'].split(':').last}',
      );
      service.fontResponses[b['id']]!.complete(resource(b));
      await second;
      await tester.pump();
      expect(state.controller.document.fontId, b['id']);
      expect(state.fontBusy, false);
      service.fontResponses[a['id']]!.complete(resource(a));
      await first;
      await tester.pump();
      expect(state.controller.document.fontId, b['id']);
      expect(separate.document.fontId, isNull);
      state.controller.undo();
      expect(state.controller.document.toJson(), before);
      expect(state.controller.canUndo, false);
      state.controller.redo();
      expect(state.controller.document.fontId, b['id']);
      await state.selectFont(a);
      expect(state.controller.document.fontId, a['id']);
      state.controller.select('ticketSymbol');
      state.controller.change(
        state.controller.selection.copyWith(locked: true),
      );
      await state.selectFont(b, elementId: 'ticketSymbol');
      expect(state.controller.selection.fontId, isNull);
      final failed = Completer<TicketFontResource>();
      service.fontResponses[b['id']] = failed;
      final pending = state.selectFont(b) as Future<void>;
      final failure = expectLater(pending, throwsStateError);
      failed.completeError(StateError('offline'));
      await failure;
      expect(state.controller.document.fontId, a['id']);
      expect(state.fontBusy, false);
      final disposed = Completer<TicketFontResource>();
      service.fontResponses[b['id']] = disposed;
      final last = state.selectFont(b) as Future<void>;
      await _environment.pumpWidget(tester, const SizedBox());
      disposed.complete(resource(b));
      await last;
      expect(tester.takeException(), isNull);
      separate.dispose();
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'Cancel invalidates pending font and leaves original untouched',
    (tester) async {
      final asset =
          (jsonDecode(
                        File(
                          'supabase/functions/_shared/ticket-assets/font-catalog.json',
                        ).readAsStringSync(),
                      )['fonts']
                      as List)
                  .firstWhere((f) => f['family'] == 'Roboto')
              as Map;
      final service = FakeService();
      final loaded = Completer<TicketFontResource>();
      service.fontResponses[asset['id']] = loaded;
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDialog(
                context: context,
                builder: (_) => Dialog.fullscreen(
                  child: TicketLayoutEditor(
                    occasionId: 1,
                    type: 'named',
                    resources: resources(),
                    service: service,
                  ),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      final dynamic state = tester.state(find.byType(TicketLayoutEditor));
      final pending =
          state.selectFont(asset.cast<String, dynamic>()) as Future<void>;
      await state.cancel();
      await tester.pumpAndSettle();
      loaded.complete(
        TicketFontResource(
          asset['id'],
          asset['family'],
          400,
          resources().metrics,
          'TicketFont_${asset['id'].split(':').last}',
        ),
      );
      await pending;
      expect(find.byType(TicketLayoutEditor), findsNothing);
      expect(state.controller.document.fontId, isNull);
      expect(tester.takeException(), isNull);
    },
  );
  test(
    'private font access is reauthorized across service instances',
    () async {
      // These real fixture faces belong only to this registration scenario.
      // Roboto is also loaded by blueprint groups, so it is not a cold-cache input.
      final assets = <String, Map<String, dynamic>>{};
      for (final file in ['Roboto-Slab.ttf', 'Roboto-Slab-variable.ttf']) {
        final bytes = File('test/fixtures/ticket_fonts/$file')
            .readAsBytesSync();
        final id = 'gf:${sha256.convert(bytes)}';
        assets[id] = {
          'id': id,
          'family': 'Roboto Slab',
          'weight': 400,
          'font': base64Encode(bytes),
          'metrics': fixture['metrics'],
        };
      }
      final calls = <String>[];
      Future<Map<String, dynamic>> transport(
        Map<String, dynamic> request,
      ) async {
        expect(request['mode'], 'font');
        expect(request['fontProtocol'], 2);
        final id = request['fontId'] as String;
        calls.add(id);
        return assets[id]!;
      }

      final first = TicketLayoutService(transport: transport),
          second = TicketLayoutService(transport: transport);
      final a = assets.keys.first, b = assets.keys.last;
      final concurrent = await Future.wait([
        first.font(1, a),
        second.font(1, a),
      ]);
      expect(identical(concurrent[0], concurrent[1]), false);
      await first.font(1, b);
      expect(identical(await first.font(1, a), concurrent[0]), false);
      expect(calls, [a, a, b, a]);
      expect(concurrent[0].loaderName, 'TicketFont_${a.split(':').last}');
    },
  );

  test('template picker opens once per user and occasion, including after cancelling', () async {
    final preferences = <String, String>{};
    TicketLayoutService service() => TicketLayoutService(
      readPreference: (key) async => preferences[key],
      writePreference: (key, value) async {
        preferences[key] = value;
      },
    );
    expect(
      await service().openTemplatePickerOnce(7, 'user', configured: false),
      isTrue,
    );
    // A new service instance models leaving and reopening the settings page.
    expect(
      await service().openTemplatePickerOnce(7, 'user', configured: false),
      isFalse,
    );
    expect(
      await service().openTemplatePickerOnce(8, 'user', configured: true),
      isFalse,
    );
    expect(
      await service().openTemplatePickerOnce(8, 'user', configured: false),
      isFalse,
    );
    expect(
      await service().openTemplatePickerOnce(9, 'user', configured: false),
      isTrue,
    );
    expect(
      await service().openTemplatePickerOnce(
        7,
        'another-user',
        configured: false,
      ),
      isTrue,
    );
  });
  test(
    'custom QR colors use white-background contrast rather than a palette',
    () {
      for (final color in ['445566', '5A245A', '003F88', '767676']) {
        expect(ticketQrColorReadable(color), isTrue);
      }
      for (final color in ['777777', 'FFFFFF', 'FFFF00', 'oops']) {
        expect(ticketQrColorReadable(color), isFalse);
      }
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'mobile palettes align left and scroll on one row',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final c = TicketLayoutController(document())..select('occasionTitle');
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          theme: ThemeData(useMaterial3: false),
          home: Scaffold(
            body: SingleChildScrollView(
              child: TicketLayoutProperties(controller: c),
            ),
          ),
        ),
      );
      await tester.tap(find.text('TicketLayout.color'.tr()));
      await tester.pumpAndSettle();
      final first = find.byKey(
        const ValueKey('editor-color-Basic colors-000000'),
      );
      final last = find.byKey(
        const ValueKey('editor-color-Basic colors-FFFFFF'),
      );
      expect(tester.getTopLeft(first).dy, tester.getTopLeft(last).dy);
      expect(
        tester.getTopLeft(find.text('TicketLayout.usedColors'.tr())).dx,
        tester.getTopLeft(find.text('TicketLayout.basicColors'.tr())).dx,
      );
      final row = find
          .ancestor(
            of: last,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is SingleChildScrollView &&
                  widget.scrollDirection == Axis.horizontal,
            ),
          )
          .first;
      final previousX = tester.getCenter(last).dx;
      await tester.drag(row, const Offset(-220, 0));
      await tester.pumpAndSettle();
      expect(tester.getCenter(last).dx, lessThanOrEqualTo(previousX));
      expect(
        tester.getRect(row).contains(tester.getCenter(last)),
        isTrue,
        reason: 'The final swatch must be reachable, including when all compact swatches fit without scrolling',
      );
      await tester.tap(last);
      await tester.pump();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'FFFFFF',
      );
      expect(tester.takeException(), isNull);
      await _environment.pumpWidget(tester, const SizedBox());
      c.dispose();
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'palette paints its colors in Material 2 and 3, light and dark',
    (tester) async {
      for (final material3 in [false, true]) {
        for (final brightness in Brightness.values) {
          final c = TicketLayoutController(document())..select('occasionTitle');
          final boundaryKey = GlobalKey();
          await _environment.pumpWidget(
            tester,
            RepaintBoundary(
              key: boundaryKey,
              child: MaterialApp(
                builder: DependencyMaterialBridge.builder,
                theme: ThemeData(
                  useMaterial3: material3,
                  brightness: brightness,
                ),
                home: Scaffold(
                  body: SingleChildScrollView(
                    child: TicketLayoutProperties(controller: c),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('TicketLayout.color'.tr()));
          await tester.pumpAndSettle();
          final boundary =
              boundaryKey.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          for (final hex in ticketQrColors) {
            final swatch = find.byTooltip('#$hex').last;
            await tester.ensureVisible(swatch);
            await tester.pumpAndSettle();
            final image = (await tester.runAsync(() => boundary.toImage()))!;
            final pixels = (await tester.runAsync(
              () => image.toByteData(format: ui.ImageByteFormat.rawRgba),
            ))!;
            final rect = tester.getRect(swatch);
            final point = boundary.globalToLocal(
              Offset(rect.center.dx, rect.top + 12),
            );
            final offset =
                (point.dy.toInt() * image.width + point.dx.toInt()) * 4;
            final rgb =
                (pixels.getUint8(offset) << 16) |
                (pixels.getUint8(offset + 1) << 8) |
                pixels.getUint8(offset + 2);
            expect(
              rgb,
              int.parse(hex, radix: 16),
              reason: '$hex material3=$material3 brightness=$brightness',
            );
            image.dispose();
          }
          final navy = find.byTooltip('#17365D').last;
          await tester.ensureVisible(navy);
          await tester.tap(navy);
          await tester.pump();
          expect(
            tester.widget<TextField>(find.byType(TextField)).controller!.text,
            '17365D',
          );
          await _environment.pumpWidget(tester, const SizedBox());
          c.dispose();
        }
      }
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'text and QR share the color picker and HEX entry',
    (tester) async {
      for (final binding in ['qr', 'occasionTitle']) {
        final c = TicketLayoutController(document())..select(binding);
        final recorder = ui.PictureRecorder();
        Canvas(recorder).drawColor(const Color(0xFF204060), BlendMode.src);
        final picture = recorder.endRecording();
        final image = (await tester.runAsync(() => picture.toImage(8, 8)))!;
        picture.dispose();
        await _environment.pumpWidget(
          tester,
          MaterialApp(
            builder: DependencyMaterialBridge.builder,
            home: Scaffold(
              body: SingleChildScrollView(
                child: TicketLayoutProperties(
                  controller: c,
                  backgroundImage: image,
                ),
              ),
            ),
          ),
        );
        await tester.tap(
          find.text(
            binding == 'qr'
                ? 'TicketLayout.qrColors'.tr()
                : 'TicketLayout.color'.tr(),
          ),
        );
        await tester.pumpAndSettle();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pumpAndSettle();
        expect(find.byType(ColorPicker), findsOneWidget);
        expect(find.text('TicketLayout.usedColors'.tr()), findsOneWidget);
        expect(find.text('TicketLayout.imageColors'.tr()), findsOneWidget);
        await tester.ensureVisible(find.byTooltip('#204060'));
        await tester.tap(find.byTooltip('#204060'));
        await tester.pump();
        expect(
          tester.widget<TextField>(find.byType(TextField)).controller!.text,
          '204060',
        );
        await tester.enterText(find.byType(TextField), 'FFFFFF');
        await tester.pump();
        final apply = find.widgetWithText(
          FilledButton,
          'TicketLayout.apply'.tr(),
        );
        expect(
          tester.widget<FilledButton>(apply).onPressed == null,
          binding == 'qr',
        );
        await tester.enterText(find.byType(TextField), '445566');
        await tester.pump();
        await tester.tap(apply);
        await tester.pumpAndSettle();
        expect(c.selection!.color, '445566');
        await _environment.pumpWidget(tester, const SizedBox());
        c.dispose();
        image.dispose();
      }
    },
  );
  test('styled text fitting matches the PDF renderer fixtures', () {
    final cases = jsonDecode(
      File('test/fixtures/ticket_layout/text-emphasis.json').readAsStringSync(),
    ) as List;
    final r = resources();
    for (final item in cases) {
      final e = TicketElement.fromJson(item['element']);
      final fit = fitTicketText(item['text'], e, r.metrics);
      expect(fit.size, item['expected']['size']);
      expect(fit.lines, item['expected']['lines']);
      for (var i = 0; i < fit.widths.length; i++) {
        expect(fit.widths[i], closeTo(item['expected']['widths'][i], .000001));
      }
    }
    r.dispose();
  });
  test(
    'group movement preserves relative placement, bounds and one undo step',
    () {
      final c = TicketLayoutController(document());
      c.select('qr');
      c.select('ticketSymbol', additive: true);
      final before = {for (final e in c.selections) e.id: e.box};
      c.beginGesture();
      c.move(const Offset(-10, -10), snap: false);
      c.move(const Offset(-1000, -1000), snap: false);
      c.endGesture();
      final shifts = c.selections
          .map((e) => e.box.topLeft - before[e.id]!.topLeft)
          .toSet();
      expect(shifts.length, 1);
      for (final e in c.selections) {
        expect(e.box.left, greaterThanOrEqualTo(0));
        expect(e.box.top, greaterThanOrEqualTo(0));
      }
      final q = c.document.elements.firstWhere((e) => e.binding == 'qr');
      expect(q.box.width, q.box.height);
      c.undo();
      expect(c.document.toJson(), document().toJson());
      expect(c.canUndo, isFalse);
      c.redo();
      expect(c.document.toJson(), isNot(document().toJson()));
      c.dispose();
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'selection marquee and shift-click move QR and code together',
    (tester) async {
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'named',
            resources: resources(),
            service: FakeService(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final state = tester.state<TicketLayoutCanvasState>(
        find.byType(TicketLayoutCanvas),
      );
      final c = state.widget.controller;
      Offset screen(Offset p) =>
          tester.getTopLeft(find.byType(InteractiveViewer)) +
          MatrixUtils.transformPoint(
            state.widget.transform.value,
            c.document.area.topLeft + p,
          );
      final qr = c.document.elements.firstWhere((e) => e.binding == 'qr');
      final code = c.document.elements.firstWhere(
        (e) => e.binding == 'ticketSymbol',
      );
      await tester.tapAt(screen(qr.box.center));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.tapAt(screen(code.box.center));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      expect(c.selectedIds, {'qr', 'ticketSymbol'});
      final drag = await tester.startGesture(screen(qr.box.center));
      await drag.moveBy(const Offset(-24, -24));
      await drag.up();
      await tester.pump();
      expect(c.selectedIds, {'qr', 'ticketSymbol'});
      expect(
        c.document.elements.firstWhere((e) => e.id == qr.id).box,
        isNot(qr.box),
      );
      c.undo();
      c.select(null);
      await tester.pump();
      final bounds = qr.box.expandToInclude(code.box).inflate(2);
      final marquee = await tester.startGesture(screen(bounds.topLeft));
      await marquee.moveTo(screen(bounds.bottomRight));
      await marquee.up();
      await tester.pump();
      expect(c.selectedIds, containsAll(['qr', 'ticketSymbol']));
      await tester.tap(find.byTooltip('TicketLayout.viewOptions'.tr()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('TicketLayout.multiSelect'.tr()));
      await tester.pumpAndSettle();
      final previous = c.document;
      final touchDrag = await tester.startGesture(screen(qr.box.center));
      await touchDrag.moveBy(const Offset(-24, -24));
      await touchDrag.up();
      await tester.pump();
      expect(c.selectedIds, containsAll(['qr', 'ticketSymbol']));
      expect(c.document.toJson(), isNot(previous.toJson()));
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'text emphasis round trips, updates the editor and supports undo',
    (tester) async {
      final c = TicketLayoutController(document())..select('occasionTitle');
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: SingleChildScrollView(
              child: TicketLayoutProperties(controller: c),
            ),
          ),
        ),
      );
      for (final style in ['bold', 'italic', 'underline']) {
        await tester.tap(find.byTooltip('TicketLayout.$style'.tr()));
        await tester.pump();
        expect(c.selection!.toJson()['style'][style], isTrue);
      }
      final restored = TicketElement.fromJson(c.selection!.toJson());
      expect(restored.bold && restored.italic && restored.underline, isTrue);
      c.undo();
      expect(c.selection!.underline, isFalse);
      await _environment.pumpWidget(tester, const SizedBox());
      c.dispose();
    },
  );
  test('A4 template stays printable in the legacy named slot', () {
    final layouts = jsonDecode(
      File('test/fixtures/ticket_layout/layouts.json').readAsStringSync(),
    );
    final layout = TicketTemplate.fromJson(
      layouts['valid'][0]['templates']['wide'],
    );
    expect(layout.page, const Size(595.28, 841.89));
    expect(layout.validate('named'), isEmpty);
    expect(layout.fitPageToTicket, isFalse);
  });

  testWidgetsWithEnvironment(
    () => _environment,
    'scanner settings link replaces the legacy editor without changing feature flags',
    (tester) async {
      final previous = RightsService.occasionLinkModel;
      addTearDown(
        () => RightsService.occasionLinkModelNotifier.value = previous,
      );
      RightsService.occasionLinkModelNotifier.value = OccasionLinkModel(
        capabilities: {AuthorizationCapabilities.scannerSettingsWrite: true},
      );
      final feature = TicketFeature(
        code: 'ticket',
        canScanManually: true,
        showHiddenNote: true,
      );
      final original = feature.toJson();
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: SingleChildScrollView(
              child: TicketSettings(
                feature: feature,
                occasionId: 7,
                service: SettingsService(),
                showPreview: false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Povolit ruční skenování vstupenek'), findsNothing);
      expect(find.text('Skrytá poznámka'), findsNothing);
      final link = tester.widget<Link>(find.byType(Link));
      expect(link.uri?.path, '/scan/settings');
      expect(link.uri?.queryParameters['occasion'], '7');
      expect(link.target, LinkTarget.blank);
      expect(feature.toJson(), original);
      final uri = TicketCodeHelper.scannerSettingsUri(
        occasionId: 7,
        returnUri: Uri.parse(
          'https://example.invalid/event/reservations/settings?tab=tickets',
        ),
      );
      expect(
        uri.queryParameters['returnTo'],
        '/event/reservations/settings?tab=tickets',
      );
    },
  );

  testWidgetsWithEnvironment(
    () => _environment,
    'a superseded ticket preview refreshes without a spurious error toast',
    (tester) async {
      final previous = RightsService.occasionLinkModel;
      addTearDown(
        () => RightsService.occasionLinkModelNotifier.value = previous,
      );
      final toasts = <String>[];
      const channel = MethodChannel('PonnamKarthik/fluttertoast');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        toasts.add((call.arguments as Map)['msg'] as String);
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      RightsService.occasionLinkModelNotifier.value = OccasionLinkModel(
        capabilities: {AuthorizationCapabilities.ticketLayoutsWrite: true},
      );
      final pending = Completer<TicketLayoutResources>();
      final service = SettingsService()..pendingResolve = pending;
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: SingleChildScrollView(
              child: TicketSettings(
                feature: TicketFeature(code: 'ticket', ticketType: 'named'),
                occasionId: 7,
                service: service,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(service.resolveCalls, 1);
      RightsService.invalidateCapabilities();
      RightsService.occasionLinkModelNotifier.value = OccasionLinkModel(
        capabilities: {AuthorizationCapabilities.ticketLayoutsWrite: true},
      );
      service.pendingResolve = null;
      pending.completeError(StateError('Ticket context changed'));
      await tester.pumpAndSettle();
      expect(toasts, isEmpty);
      expect(service.resolveCalls, 2);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgetsWithEnvironment(
    () => _environment,
    'settings expose templates without a second type selector',
    (tester) async {
      for (final type in <String?>['named', 'wide', null]) {
        final feature = TicketFeature(code: 'ticket', ticketType: type);
        final service = SettingsService();
        await _environment.pumpWidget(
          tester,
          MaterialApp(
            builder: DependencyMaterialBridge.builder,
            home: Scaffold(
              body: SingleChildScrollView(
                child: TicketSettings(
                  key: UniqueKey(),
                  feature: feature,
                  occasionId: 7,
                  service: service,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(DropdownButtonFormField<String>), findsNothing);
        expect(find.text('TicketLayout.edit'.tr()), findsOneWidget);
        final paint = tester
            .widgetList<CustomPaint>(find.byType(CustomPaint))
            .firstWhere((paint) => paint.painter is TicketLayoutPainter);
        expect(paint.size, document().area.size);
        expect((paint.painter as TicketLayoutPainter).cropToTicket, isTrue);
        expect(service.resolvedType, type == 'named' ? 'named' : 'wide');
        expect(feature.ticketType, type);
        expect(feature.layout, isNull);
      }
    },
  );

  testWidgetsWithEnvironment(
    () => _environment,
    'returning from the editor keeps its button ready while only changed thumbnails reload',
    (tester) async {
      RightsService.occasionLinkModelNotifier.value =
          OccasionLinkModel.fromJson({
            'occasion': {'id': 1},
            'capabilities': {
              'ticket_layouts.write': true,
              'ticket_layouts.read': true,
            },
          });
      addTearDown(() => RightsService.occasionLinkModelNotifier.value = null);
      final service = SettingsService();
      final feature = TicketFeature(code: 'ticket', ticketType: 'named');
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: SingleChildScrollView(
              child: TicketSettings(
                feature: feature,
                occasionId: 7,
                service: service,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final edit = find.widgetWithText(FilledButton, 'TicketLayout.edit'.tr());
      expect(service.resolveCalls, 1);
      await tester.ensureVisible(edit);
      await tester.tap(edit);
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(
        find.byType(TicketLayoutEditor),
        findsNothing,
        reason: 'system back closes a clean editor',
      );
      expect(
        service.resolveCalls,
        1,
        reason: 'cancel does not reload the thumbnail',
      );
      expect(tester.widget<FilledButton>(edit).onPressed, isNotNull);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await tester.ensureVisible(edit);
      await tester.tap(edit);
      await tester.pumpAndSettle();
      final editorController = tester
          .widget<TicketLayoutCanvas>(find.byType(TicketLayoutCanvas))
          .controller;
      editorController.replace(document().withFont('roboto'));
      await tester.pump();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(TicketLayoutEditor), findsOneWidget);
      expect(find.text('TicketLayout.discard'.tr()), findsWidgets);
      await tester.tap(
        find.widgetWithText(TextButton, 'TicketLayout.cancel'.tr()).last,
      );
      await tester.pumpAndSettle();
      service.pendingResolve = Completer<TicketLayoutResources>();
      final changed = document().withFont('roboto');
      Navigator.of(tester.element(find.byType(TicketLayoutEditor)))
          .pop(TicketLayoutResult(changed, null));
      await tester.pumpAndSettle();
      expect(service.resolveCalls, 2);
      expect(
        tester.widget<FilledButton>(edit).onPressed,
        isNotNull,
        reason: 'thumbnail refresh must not block editing',
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      service.pendingResolve!.complete(resources());
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await _environment.pumpWidget(tester, const SizedBox());
    },
  );

  testWithWidgetEnvironment(
    () => _environment,
    'artwork selection and geometry share undo history',
    () {
      final original = document();
      final controller = TicketLayoutController(original, artworkKey: 'cream');
      controller.replace(original, artworkKey: 'forest');
      expect(controller.dirty, isTrue);
      final element = controller.document.elements.first;
      controller.change(element.copyWith(locked: !element.locked));
      controller.undo();
      expect(controller.artworkKey, 'forest');
      expect(controller.document.toJson(), original.toJson());
      controller.undo();
      expect(controller.artworkKey, 'cream');
      expect(controller.dirty, isFalse);
      controller.redo();
      expect(controller.artworkKey, 'forest');
      controller.redo();
      expect(controller.document.elements.first.locked, !element.locked);
      controller.dispose();
    },
  );
  test('narrow canvas hides optional content without scaling artwork or required elements', () {
    final base = TicketTemplate.fromJson(
      fixture['presetsByType']['wide']['classic'],
    );
    final qr = base.elements.firstWhere((e) => e.binding == 'qr');
    final code = base.elements.firstWhere((e) => e.binding == 'ticketSymbol');
    final note = base.elements.firstWhere((e) => e.binding == 'note');
    final original = base
        .replace(qr.copyWith(box: const Rect.fromLTWH(400, 10, 60, 60)))
        .replace(code.copyWith(box: const Rect.fromLTWH(400, 75, 100, 15)))
        .replace(
          note.copyWith(
            visible: true,
            box: const Rect.fromLTWH(20, 200, 180, 20),
          ),
        );
    final c = TicketLayoutController(original)..beginGesture();
    const image = Size(1600, 900);
    final artwork = original.backgroundRect(image);
    c.resizeCanvas(
      Offset(0, 100 - original.area.height),
      handle: 1,
      snap: false,
      backgroundImage: image,
    );
    expect(c.document.area.height, closeTo(100, .001));
    expect(
      c.document.elements.firstWhere((e) => e.id == note.id).visible,
      false,
    );
    expect(c.canvasHidden, contains(note.id));
    expect(
      c.document.elements.firstWhere((e) => e.id == qr.id).box,
      const Rect.fromLTWH(400, 10, 60, 60),
    );
    expect(c.document.backgroundRect(image).left, closeTo(artwork.left, .001));
    expect(
      c.document.backgroundRect(image).height,
      closeTo(artwork.height, .001),
    );
    expect(c.document.validate('wide'), isEmpty);
    c.resizeCanvas(
      const Offset(0, -50),
      handle: 1,
      snap: false,
      backgroundImage: image,
    );
    expect(c.document.area.height, closeTo(90, .001));
    expect(c.canvasBlockers, contains(code.id));
    c.endGesture();
    c.undo();
    expect(c.document.toJson(), original.toJson());
    expect(c.canvasHidden, isEmpty);
    c.dispose();
  });

  test('ticket-code boxes expand before becoming an unsavable draft', () {
    final base = document();
    final metrics = TicketFontMetrics.fromJson(fixture['metrics']);
    final code = base.elements.firstWhere((e) => e.binding == 'ticketSymbol');
    final c = TicketLayoutController(
      base,
      prepareDocument: (doc) => ensureTicketCodeFits(doc, metrics),
    );
    c.change(
      code.copyWith(box: Rect.fromLTWH(code.box.left, code.box.top, 12, 2)),
    );
    final repaired = c.document.elements.firstWhere((e) => e.id == code.id);
    expect(repaired.box.width, greaterThan(12));
    expect(
      () => fitTicketText('XXXX9W9W9W', repaired, metrics),
      returnsNormally,
    );
    expect(c.document.validate('named'), isEmpty);
    c.undo();
    expect(c.document.toJson(), base.toJson());
    c.dispose();
  });

  testWithWidgetEnvironment(
    () => _environment,
    'canvas colors round-trip, validate and share undo',
    () {
      final original = document();
      final c = TicketLayoutController(original);
      for (final color in ['123ABC', 'transparent', 'FFFFFF']) {
        final next = original.withCanvasColor(color);
        expect(next.validate('named'), isEmpty);
        expect(TicketTemplate.fromJson(next.toJson()).canvasColor, color);
        c.replace(next);
        c.undo();
        expect(c.document.toJson(), original.toJson());
      }
      for (final value in ['#FFFFFF', 'FF00', '', 'transparentx']) {
        expect(
          original.withCanvasColor(value).validate('named'),
          contains('canvasColor'),
        );
      }
      c.dispose();
    },
  );

  testWidgetsWithEnvironment(
    () => _environment,
    'canvas color dialog cancels with Escape or outside click',
    (tester) async {
      String? result;
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                child: const Text('choose canvas'),
                onPressed: () async {
                  result = await showDialog<String>(
                    context: context,
                    builder: (_) =>
                        const TicketCanvasColorDialog(value: 'FFFFFF'),
                  );
                },
              ),
            ),
          ),
        ),
      );
      for (final escape in [true, false]) {
        await tester.tap(find.text('choose canvas'));
        await tester.pumpAndSettle();
        tester.widget<Slider>(find.byType(Slider)).onChanged!(.5);
        await tester.pumpAndSettle();
        if (escape) {
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        } else {
          await tester.tapAt(const Offset(5, 5));
        }
        await tester.pumpAndSettle();
        expect(find.byType(TicketCanvasColorDialog), findsNothing);
        expect(result, isNull);
      }
    },
  );

  test('canvas bounds and movement use the price actually displayed after hidden flow rows', () {
    var base = TicketTemplate.fromJson(
      fixture['presetsByType']['wide']['classic'],
    );
    for (final e in base.elements.toList()) {
      if (e.binding == 'qr')
        base = base.replace(
          e.copyWith(box: const Rect.fromLTWH(400, 10, 60, 60)),
        );
      if (e.binding == 'ticketSymbol')
        base = base.replace(
          e.copyWith(box: const Rect.fromLTWH(400, 75, 100, 15)),
        );
      final i = [
        'spotGroup',
        'productType',
        'note',
        'price',
      ].indexOf(e.binding);
      if (i >= 0)
        base = base.replace(
          e.copyWith(
            box: Rect.fromLTWH(40, 80 + i * 40, 140, 20),
            visible: !['productType', 'note'].contains(e.binding),
          ),
        );
    }
    base = TicketTemplate(
      fitPageToTicket: base.fitPageToTicket,
      area: base.area,
      page: base.page,
      elements: base.elements,
      appearance: {
        ...base.appearance,
        'flow': ['spotGroup', 'food', 'note', 'price'],
        'flowStep': 40,
      },
    );
    final data = <String, String?>{'spotGroup': 'Stůl', 'price': 'Cena'};
    final price = base
        .positionedElements(data)
        .firstWhere((e) => e.binding == 'price');
    final c = TicketLayoutController(base, geometryData: () => data)
      ..beginGesture();
    c.resizeCanvas(
      Offset(0, price.box.bottom + 2 - base.area.height),
      handle: 1,
      snap: true,
    );
    expect(c.document.area.height, closeTo(price.box.bottom, .001));
    expect(
      c.document.elements.firstWhere((e) => e.id == price.id).visible,
      true,
    );
    expect(c.guideY, price.box.bottom);
    c.endGesture();
    c.undo();
    expect(c.document.toJson(), base.toJson());
    c.select(price.id);
    c.beginGesture();
    c.move(const Offset(0, 10), snap: false);
    expect(
      c.document
          .positionedElements(data)
          .firstWhere((e) => e.id == price.id)
          .box
          .top,
      closeTo(price.box.top + 10, .001),
    );
    c.cancelGesture();
    const image = Size(1000, 200);
    final edge = base.croppedBackgroundRect(image).bottom;
    c.beginGesture();
    c.resizeCanvas(
      Offset(0, edge + 2 - base.area.height),
      handle: 1,
      backgroundImage: image,
    );
    expect(c.document.area.height, closeTo(edge, .001));
    expect(c.guideY, closeTo(edge, .001));
    c.cancelGesture();
    c.beginGesture();
    c.resizeCanvas(
      Offset(0, edge + 2 - base.area.height),
      handle: 1,
      backgroundImage: image,
      snap: false,
    );
    expect(c.document.area.height, closeTo(edge + 2, .001));
    c.dispose();
  });

  testWidgetsWithEnvironment(
    () => _environment,
    'canvas colors preview immediately and cancel restores one transaction',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'named',
            resources: resources(),
            service: FakeService(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final c = tester
          .widget<TicketLayoutCanvas>(find.byType(TicketLayoutCanvas))
          .controller;
      final before = c.document.toJson();
      await tester.tap(find.text('TicketLayout.canvasColor'.tr()));
      await tester.pumpAndSettle();
      tester.widget<Slider>(find.byType(Slider)).onChanged!(.4);
      await tester.pump();
      expect(c.document.canvasOpacity, closeTo(.6, .001));
      expect(c.canUndo, false);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(c.document.toJson(), before);
      expect(c.canUndo, false);
    },
  );

  test(
    'ticket height can shrink while a minimum-size QR remains printable',
    () {
      final original = TicketTemplate.fromJson(
        fixture['presetsByType']['wide']['classic'],
      );
      final qr = original.elements.firstWhere((e) => e.binding == 'qr');
      final template = original.replace(
        qr.copyWith(box: Rect.fromLTWH(qr.box.left, qr.box.top, 60, 60)),
      );
      expect(template.validate('wide'), isEmpty);
      final resized = template.resizeArea(Size(template.area.width, 250));
      expect(resized.validate('wide'), isEmpty);
      expect(
        resized.elements.firstWhere((e) => e.binding == 'qr').box.size,
        const Size(60, 60),
      );
    },
  );

  test(
    'canvas handles resize independently, snap, undo and keep valid bounds',
    () {
      final original = document().withPaper(true, margin: 0);
      final c = TicketLayoutController(original)..beginGesture();
      c.resizeCanvas(const Offset(24, 12), handle: 0, snap: false);
      expect(c.document.area.width, original.area.width + 24);
      expect(c.document.area.height, original.area.height);
      c.endGesture();
      c.undo();
      expect(c.document.toJson(), original.toJson());
      c.beginGesture();
      final target = ((original.area.height + 30) / 10).round() * 10.0;
      c.resizeCanvas(
        Offset(0, target - original.area.height - 2),
        handle: 1,
        gridStep: 10,
      );
      expect(c.document.area.height, target);
      expect(c.guideY, target);
      c.cancelGesture();
      expect(c.document.toJson(), original.toJson());
      c.beginGesture();
      c.resizeCanvas(const Offset(-10000, -10000), handle: 2, snap: false);
      expect(c.document.validate('named'), isEmpty);
      c.cancelGesture();
      c.dispose();
    },
  );

  testWithWidgetEnvironment(
    () => _environment,
    'left and top canvas edges preserve content and artwork, snap and undo',
    () {
      final original = document().withPaper(true, margin: 6.25);
      const image = Size(400, 200);
      final c = TicketLayoutController(original);
      c.beginGesture();
      c.resizeCanvas(
        const Offset(-10, -15),
        handle: 5,
        snap: false,
        backgroundImage: image,
      );
      expect(
        c.document.area.size,
        Size(original.area.width + 10, original.area.height + 15),
      );
      for (final e in original.elements) {
        expect(
          c.document.elements.firstWhere((n) => n.id == e.id).box,
          e.box.shift(const Offset(10, 15)),
        );
      }
      final artwork = original
          .backgroundRect(image)
          .shift(const Offset(10, 15));
      expect(
        (c.document.backgroundRect(image).topLeft - artwork.topLeft).distance,
        lessThan(.001),
      );
      expect(c.document.validate('named'), isEmpty);
      c.endGesture();
      c.undo();
      expect(c.document.toJson(), original.toJson());
      final required = original.elements.where(
        (e) => ['qr', 'ticketSymbol'].contains(e.binding),
      );
      final left = required.map((e) => e.box.left).reduce(math.min);
      c.beginGesture();
      c.resizeCanvas(Offset(left + 100, 0), handle: 3, snap: false);
      expect(c.canvasOrigin.dx, closeTo(left, .001));
      expect(c.canvasBlockers, isNotEmpty);
      expect(c.document.validate('named'), isEmpty);
      c.cancelGesture();
      c.beginGesture();
      c.resizeCanvas(const Offset(-2, 0), handle: 3, snap: true);
      expect(c.document.area.size, original.area.size);
      c.cancelGesture();
      c.dispose();
    },
  );

  test('canvas handles respond immediately after reversing at a limit', () {
    final c = TicketLayoutController(document().withPaper(true, margin: 6.25));
    c.beginGesture();
    c.resizeCanvas(const Offset(0, -1000), handle: 1, snap: false);
    final limitedHeight = c.document.area.height;
    c.resizeCanvas(const Offset(0, 10), handle: 1, snap: false);
    expect(c.document.area.height, closeTo(limitedHeight + 10, .001));
    c.dispose();
  });

  test('canvas restores automatically hidden content after a new drag', () {
    final original = document().withPaper(true, margin: 6.25);
    final footer = original.elements.firstWhere((e) => e.binding == 'footer');
    final c = TicketLayoutController(original);
    c.beginGesture();
    c.resizeCanvas(const Offset(0, -35), handle: 1, snap: false);
    c.endGesture();
    expect(
      c.document.elements.firstWhere((e) => e.id == footer.id).visible,
      isFalse,
    );
    c.beginGesture();
    c.resizeCanvas(const Offset(0, 35), handle: 1, snap: false);
    c.endGesture();
    final restored = c.document.elements.firstWhere((e) => e.id == footer.id);
    expect(restored.visible, isTrue);
    expect(restored.box, footer.box);
    c.dispose();
  });

  test('every canvas handle releases both hard limits without a dead zone', () {
    for (var handle = 0; handle < 8; handle++) {
      for (final direction in [-1.0, 1.0]) {
        final c = TicketLayoutController(
          document().withPaper(true, margin: 6.25),
        );
        c.beginGesture();
        c.resizeCanvas(
          Offset(2000 * direction, 2000 * direction),
          handle: handle,
          snap: false,
        );
        final atLimit = c.document.area.size;
        c.resizeCanvas(
          Offset(-20 * direction, -20 * direction),
          handle: handle,
          snap: false,
        );
        if (![1, 4].contains(handle)) {
          expect(
            (c.document.area.width - atLimit.width).abs(),
            closeTo(20, .002),
            reason: 'handle $handle, direction $direction',
          );
        }
        if (![0, 3].contains(handle)) {
          expect(
            (c.document.area.height - atLimit.height).abs(),
            closeTo(20, .002),
            reason: 'handle $handle, direction $direction',
          );
        }
        expect(c.document.validate('named'), isEmpty);
        c.dispose();
      }
    }
  });

  test(
    'canvas recovery preserves manual hiding, left/top positions and history',
    () {
      var original = document().withPaper(true, margin: 6.25);
      final footer = original.elements.firstWhere((e) => e.binding == 'footer');
      original = original.replace(footer.copyWith(visible: false));
      final c = TicketLayoutController(original);
      c.beginGesture();
      c.resizeCanvas(const Offset(9, 100), handle: 5, snap: false);
      c.endGesture();
      final smaller = c.document;
      c.undo();
      c.redo();
      expect(c.document.toJson(), smaller.toJson());
      c.beginGesture();
      c.resizeCanvas(const Offset(-9, -100), handle: 5, snap: false);
      expect(
        c.document.elements.map((e) => e.toJson()),
        original.elements.map((e) => e.toJson()),
      );
      c.cancelGesture();
      expect(c.document.toJson(), smaller.toJson());
      // An unrelated color edit must not discard off-canvas recovery data.
      c.replace(c.document.withCanvasColor('FFFFFF'));
      c.beginGesture();
      c.resizeCanvas(const Offset(-9, -100), handle: 5, snap: false);
      c.endGesture();
      expect(
        c.document.elements.map((e) => e.toJson()),
        original.elements.map((e) => e.toJson()),
      );
      c.dispose();
    },
  );

  testWidgetsWithEnvironment(
    () => _environment,
    'canvas handle scale tracks zoom without another pointer event',
    (tester) async {
      final c = TicketLayoutController(document());
      final transform = TransformationController();
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: TicketLayoutCanvas(
              controller: c,
              resources: resources(),
              data: resources().scenarios['normal']!,
              transform: transform,
              editCanvas: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final painting = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is TicketLayoutPainter,
      );
      for (final scale in [.5, 3.0, 1.0]) {
        transform.value = Matrix4.identity()..scaleByDouble(scale, scale, 1, 1);
        await tester.pump();
        final painter =
            tester.widget<CustomPaint>(painting).painter!
                as TicketLayoutPainter;
        expect(painter.zoom, closeTo(scale, .0001));
      }
      await _environment.pumpWidget(tester, const SizedBox());
      transform.dispose();
      c.dispose();
    },
  );

  testWidgetsWithEnvironment(
    () => _environment,
    'ticket canvas edge handles resize the design live',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'named',
            resources: resources(),
            service: FakeService(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('TicketLayout.resizeCanvas'.tr()));
      await tester.pumpAndSettle();
      final state = tester.state<TicketLayoutCanvasState>(
        find.byType(TicketLayoutCanvas),
      );
      final c = state.widget.controller;
      c.replace(c.document.withPaper(true, margin: 6.25));
      await tester.pump();
      final original = c.document;
      final point =
          tester.getTopLeft(find.byType(InteractiveViewer)) +
          MatrixUtils.transformPoint(
            state.widget.transform.value,
            original.area.centerRight,
          );
      final gesture = await tester.startGesture(point);
      await gesture.moveBy(const Offset(20, 0));
      await tester.pump();
      expect(c.document.area.width, greaterThan(original.area.width));
      expect(c.document.area.height, original.area.height);
      await gesture.up();
      c.undo();
      expect(c.document.toJson(), original.toJson());
      await tester.pump();
      Offset screenPoint(Offset point) =>
          tester.getTopLeft(find.byType(InteractiveViewer)) +
          MatrixUtils.transformPoint(state.widget.transform.value, point);
      final qr = c.document.elements.firstWhere((e) => e.binding == 'qr');
      final attempt = await tester.startGesture(
        screenPoint(c.document.area.topLeft + qr.box.center),
      );
      await attempt.moveBy(const Offset(20, 10));
      await attempt.up();
      await tester.pumpAndSettle();
      expect(c.document.toJson(), original.toJson());
      expect(find.text('TicketLayout.finishCanvasFirst'.tr()), findsOneWidget);
      final leftPoint = screenPoint(c.document.area.centerLeft);
      final leftDrag = await tester.startGesture(leftPoint);
      await leftDrag.moveBy(const Offset(-10, 0));
      await tester.pump();
      await leftDrag.moveBy(const Offset(-10, 0));
      await tester.pump();
      expect(c.document.area.width, greaterThan(original.area.width));
      final actualLeft = screenPoint(c.document.area.centerLeft);
      expect(actualLeft.dx, closeTo(leftPoint.dx - 20, 1));
      await leftDrag.up();
      await tester.tap(find.byKey(const ValueKey('finish-canvas-resize')));
      await tester.pumpAndSettle();
      expect(state.widget.editCanvas, isFalse);
    },
  );

  testWidgetsWithEnvironment(
    () => _environment,
    'direct save waits for persistence and prevents duplicate clicks',
    (tester) async {
      final pending = Completer<void>();
      var calls = 0;
      TicketLayoutResult? result;
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                child: const Text('open save'),
                onPressed: () async {
                  result = await showDialog<TicketLayoutResult>(
                    context: context,
                    builder: (_) => Dialog.fullscreen(
                      child: TicketLayoutEditor(
                        occasionId: 1,
                        type: 'named',
                        resources: resources(),
                        service: FakeService(),
                        onSave: (_) {
                          calls++;
                          return pending.future;
                        },
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open save'));
      await tester.pumpAndSettle();
      final save = find.widgetWithText(FilledButton, 'Common.save'.tr());
      await tester.tap(save);
      await tester.pump();
      expect(calls, 1);
      expect(result, isNull);
      expect(find.byType(TicketLayoutEditor), findsOneWidget);
      expect(tester.widget<FilledButton>(save).onPressed, isNull);
      pending.complete();
      await tester.pumpAndSettle();
      expect(result, isNotNull);
      expect(find.byType(TicketLayoutEditor), findsNothing);
    },
  );

  test(
    'portrait millimeter resize keeps QR dimensions exactly square in JSON',
    () {
      final catalog = jsonDecode(
        File('test/fixtures/ticket_layout/historical/catalog.json')
            .readAsStringSync(),
      ) as List;
      final portrait = TicketTemplate.fromJson(
        catalog.firstWhere((v) => v['id'] == 'portrait')['template'],
      );
      final resized = portrait.resizeArea(
        Size(90 * (72 / 25.4), 160 * (72 / 25.4)),
      );
      expect(resized.validate('wide'), isEmpty);
      expect(resized.page, resized.area.size);
      expect(resized.toJson()['pageFit'], 'ticket');
      final q = resized.toJson()['elements'].firstWhere(
        (e) => e['binding'] == 'qr',
      )['box'];
      expect(q['width'], q['height']);
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'inline dimensions leave preview visible and jump to a blocker',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'named',
            resources: resources(),
            service: FakeService(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('TicketLayout.canvasSize'.tr()).first);
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(
        tester.getRect(find.byType(TicketCanvasSettings)).left,
        greaterThanOrEqualTo(
          tester.getRect(find.byType(TicketLayoutCanvas)).right,
        ),
      );
      final view = tester.widget<TicketLayoutCanvas>(
        find.byType(TicketLayoutCanvas),
      );
      expect(view.wholePage, isTrue);
      final original = view.controller.document;
      await tester.enterText(
        find.widgetWithText(TextField, 'TicketLayout.widthMm'.tr()),
        '71',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(
        view.controller.document.area.width,
        closeTo(71 * 72 / 25.4, .001),
      );
      view.controller.undo();
      await tester.pump();
      expect(view.controller.document.toJson(), original.toJson());
      await tester.enterText(
        find.widgetWithText(TextField, 'TicketLayout.widthMm'.tr()),
        '20',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      final symbol = original.elements.firstWhere(
        (e) => e.binding == 'ticketSymbol',
      );
      final action = find.widgetWithIcon(OutlinedButton, Icons.open_with).last;
      await tester.ensureVisible(action);
      await tester.tap(action);
      await tester.pumpAndSettle();
      final active = tester.widget<TicketLayoutCanvas>(
        find.byType(TicketLayoutCanvas),
      );
      expect(active.editCanvas, isFalse);
      expect(active.controller.selected, symbol.id);
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'new ticket opens the template picker first',
    (tester) async {
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'named',
            resources: resources(),
            service: FakeService(),
            showTemplatePicker: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('TicketLayout.style_compact'.tr()), findsOneWidget);
    },
  );
  test('canvas resize preserves square QR and shares geometry undo', () {
    final original = document();
    final resized = original.resizeArea(
      Size(original.area.width * .9, original.area.height * .9),
    );
    expect(resized.validate('named'), isEmpty);
    expect(resized.page, original.page);
    final qr = resized.elements.firstWhere((e) => e.binding == 'qr');
    expect(qr.box.width, qr.box.height);
    final controller = TicketLayoutController(original)..replace(resized);
    controller.undo();
    expect(controller.document.toJson(), original.toJson());
    expect(
      original.resizeArea(const Size(800, 900)).validate('named'),
      isNotEmpty,
    );
    controller.dispose();
  });
  testWidgetsWithEnvironment(
    () => _environment,
    'text color picker applies one undoable edit and cancel preserves color',
    (tester) async {
      final controller = TicketLayoutController(document())
        ..select('orderName');
      final before = controller.selection!.color;
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(body: TicketLayoutProperties(controller: controller)),
        ),
      );
      await tester.tap(find.text('TicketLayout.color'.tr()));
      await tester.pumpAndSettle();
      expect(find.byType(ColorPicker), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'AA1122');
      await tester.tap(find.text('TicketLayout.cancel'.tr()));
      await tester.pumpAndSettle();
      expect(controller.selection!.color, before);
      await tester.tap(find.text('TicketLayout.color'.tr()));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'AA1122');
      await tester.tap(find.text('TicketLayout.apply'.tr()));
      await tester.pumpAndSettle();
      expect(controller.selection!.color, 'AA1122');
      controller.undo();
      expect(controller.selection!.color, before);
      await _environment.pumpWidget(tester, const SizedBox());
      controller.dispose();
    },
  );
  setUpAll(() async {
    await TicketPreviewAssets.shared.manifest;
    if (Platform.environment['TICKET_PREVIEW_EVIDENCE_DIR'] != null) {
      final m = await TicketPreviewAssets.shared.manifest;
      for (final id in (m['fonts'] as Map).keys)
        await TicketLayoutService().font(7, id);
    }
    // Load the same catalog used by the app. An uninitialized translator returns
    // raw keys and floods otherwise passing widget tests with missing-key warnings.
    _environment = WidgetEnvironmentFixture(
      locale: const Locale('cs'),
      translations: jsonDecode(
        File('assets/translations/cs.json').readAsStringSync(),
      ) as Map<String, dynamic>,
    );
    // Immutable font/catalog resources belong to the suite, outside each
    // tester's fake-async clock. Mutable controllers/resources remain per case.
    await TicketFontCatalog.load();
    for (final entry in {
      'TicketLayoutFont': 'supabase/functions/_shared/ticket-assets/font.ttf',
      'Futura': 'fonts/Futura PT Book.ttf',
      'MaterialIcons': 'build/unit_test_assets/fonts/MaterialIcons-Regular.otf',
    }.entries) {
      final bytes = await File(entry.value).readAsBytes();
      await (FontLoader(
        entry.key,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
  });
  test('shared valid and invalid geometry fixtures agree with Dart', () {
    final fixtures = jsonDecode(
      File('test/fixtures/ticket_layout/layouts.json').readAsStringSync(),
    );
    for (final layout in fixtures['valid']) {
      for (final entry in (layout['templates'] as Map).entries) {
        final d = TicketTemplate.fromJson(entry.value);
        expect(d.validate(entry.key), isEmpty);
        final expected = copyTicketJson(
          (entry.value as Map).cast<String, dynamic>(),
        );
        // Flutter Rect stores coordinates as Float32. Preserve the contract's
        // exact fields/text while allowing sub-millipoint round-trip rounding.
        void rect(Map box, double tolerance) {
          for (final field in ['x', 'y', 'width', 'height']) {
            box[field] = closeTo((box[field] as num).toDouble(), tolerance);
          }
        }

        rect(expected['ticketArea'] as Map, .001);
        for (final element in (expected['elements'] as List).cast<Map>()) {
          rect(element['box'] as Map, .001);
        }
        if (expected['backgroundCrop'] != null)
          rect(expected['backgroundCrop'] as Map, .000001);
        expect(d.toJson(), expected);
      }
    }
    final allowed =
        (jsonDecode(
                  File(
                    'supabase/functions/_shared/ticket-assets/font-catalog.json',
                  ).readAsStringSync(),
                )['fonts']
                as List)
            .map((f) => f['id'] as String)
            .toSet();
    for (final entry in (fixtures['invalid'] as Map).entries)
      expect(
        () => validateTicketLayout(
          (entry.value as Map).cast<String, dynamic>(),
          allowedFontIds: allowed,
        ),
        throwsFormatException,
        reason: entry.key,
      );
  });
  test('a drag is one undo step with immediate notifications and zoom independent coordinates', () {
    final c = TicketLayoutController(document())..select('qr');
    var notifications = 0;
    c.addListener(() => notifications++);
    final before = c.selection!.box;
    c.beginGesture();
    c.move(const Offset(3, 1), zoom: 2, snap: false);
    expect(c.selection!.box, before.shift(const Offset(3, 1)));
    expect(notifications, greaterThan(0));
    expect(c.canUndo, isFalse);
    c.move(const Offset(2, 1), zoom: .5, snap: false);
    c.endGesture();
    c.undo();
    expect(c.selection!.box, before);
    c.redo();
    expect(c.selection!.box, before.shift(const Offset(5, 2)));
    c.dispose();
  });
  test('QR resize stays square, text resize changes font, locked elements do not move', () {
    final c = TicketLayoutController(document())..select('qr');
    c.beginGesture();
    c.resize(const Offset(10, 10));
    c.endGesture();
    expect(c.selection!.box.width, c.selection!.box.height);
    expect(c.selection!.box.width, greaterThan(100));
    c.select('occasionTitle');
    final size = c.selection!.fontSize;
    c.resize(const Offset(10, 10));
    expect(c.selection!.fontSize, greaterThan(size));
    c.resize(const Offset(-1000, -1000));
    expect(
      c.selection!.fontSize,
      greaterThanOrEqualTo(c.selection!.minFontSize),
    );
    c.change(c.selection!.copyWith(locked: true));
    final b = c.selection!.box;
    c.move(const Offset(10, 10));
    expect(c.selection!.box, b);
    c.dispose();
  });
  test(
    'resize magnets support every corner and side with fixed opposite anchors',
    () {
      const box = Rect.fromLTWH(102, 102, 96, 96);
      for (final handle in TicketResizeHandle.values) {
        final result = snapTicketBox(
          box,
          const Size(500, 500),
          [],
          zoom: 1,
          gridStep: 50,
          anchor: handle.anchor(box),
          resizeDirection: Offset(handle.x, handle.y),
        );
        expect(result.box.width, greaterThan(box.width));
        expect(result.box.width, closeTo(result.box.height, .001));
        expect(
          (handle.anchor(result.box) - handle.anchor(box)).distance,
          lessThan(.001),
        );
      }
      final left = snapTicketBox(
        box,
        const Size(500, 500),
        [],
        zoom: 1,
        gridStep: 50,
        anchor: box.centerRight,
        resizeDirection: const Offset(-1, 0),
        widthOnly: true,
      );
      expect(left.box.left, 100);
      expect(left.box.right, box.right);
      expect(left.box.height, box.height);
    },
  );
  for (final handle in TicketResizeHandle.values) {
    testWidgetsWithEnvironment(
      () => _environment,
      'ticket resize from ${handle.name} keeps opposite anchor',
      (tester) async {
        final c = TicketLayoutController(document())..select('qr');
        final transform = TransformationController();
        await _environment.pumpWidget(
          tester,
          MaterialApp(
            builder: DependencyMaterialBridge.builder,
            home: Scaffold(
              body: TicketLayoutCanvas(
                controller: c,
                resources: resources(),
                data: resources().scenarios.values.first,
                transform: transform,
                snap: false,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final before = c.selection!.box;
        final origin = tester.getTopLeft(find.byType(InteractiveViewer));
        final start =
            origin +
            MatrixUtils.transformPoint(
              transform.value,
              c.document.area.topLeft + handle.position(before),
            );
        await tester.dragFrom(start, Offset(-handle.x * 24, -handle.y * 24));
        await tester.pump();
        final after = c.selection!.box;
        expect(after.width, lessThan(before.width));
        expect(after.width, closeTo(after.height, .001));
        expect(
          (handle.anchor(after) - handle.anchor(before)).distance,
          lessThan(.01),
        );
        c.undo();
        expect(c.selection!.box, before);
        await _environment.pumpWidget(tester, const SizedBox.shrink());
        c.dispose();
        transform.dispose();
      },
    );
  }
  testWidgetsWithEnvironment(
    () => _environment,
    'Shift selects a group and its shared handle scales every element',
    (tester) async {
      final c = TicketLayoutController(document());
      final transform = TransformationController();
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: TicketLayoutCanvas(
              controller: c,
              resources: resources(),
              data: resources().scenarios.values.first,
              transform: transform,
              snap: false,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Offset screen(Offset point) =>
          tester.getTopLeft(find.byType(InteractiveViewer)) +
          MatrixUtils.transformPoint(
            transform.value,
            c.document.area.topLeft + point,
          );
      final qr = c.document.elements.firstWhere((e) => e.binding == 'qr');
      final text = c.document.elements.firstWhere(
        (e) => e.binding == 'ticketSymbol',
      );
      await tester.tapAt(screen(qr.box.center));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.tapAt(screen(text.box.center));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(c.selectedIds, {qr.id, text.id});
      final before = c.document.toJson();
      final bounds = c.selectionBounds!;
      await tester.dragFrom(screen(bounds.bottomRight), const Offset(-24, -24));
      await tester.pump();
      expect(
        c.document.elements.firstWhere((e) => e.id == qr.id).box.width,
        lessThan(qr.box.width),
      );
      expect(
        c.document.elements.firstWhere((e) => e.id == text.id).fontSize,
        lessThan(text.fontSize),
      );
      c.undo();
      expect(c.document.toJson(), before);
      await _environment.pumpWidget(tester, const SizedBox.shrink());
      c.dispose();
      transform.dispose();
    },
  );

  testWithWidgetEnvironment(
    () => _environment,
    'left text resize preserves font size and right edge',
    () {
      final c = TicketLayoutController(document())..select('occasionTitle');
      final before = c.selection!;
      c.resize(const Offset(8, 0), handle: TicketResizeHandle.left);
      expect(c.selection!.box.width, lessThan(before.box.width));
      expect(c.selection!.box.right, closeTo(before.box.right, .001));
      expect(c.selection!.fontSize, before.fontSize);
      c.resize(const Offset(-10000, 0), handle: TicketResizeHandle.left);
      expect(c.selection!.box.left, greaterThanOrEqualTo(0));
      c.dispose();
    },
  );
  test('draft baseline and serialization survive failure and become clean only after success', () {
    final f = TicketFeature.fromJson({
      'code': 'ticket',
      'is_enabled': true,
      'layout': {
        'schemaVersion': 3,
        'templates': {'named': document().toJson()},
      },
    });
    expect(f.layoutChange, isNull);
    final expected = copyTicketJson(f.layout!);
    f.layout!['templates']['named']['elements'][0]['box']['x'] = 70;
    expect(f.layoutChange!['expected'], expected);
    expect(f.toJson().containsKey('ticket_layout_change'), isFalse);
    expect(f.layoutChange, isNotNull);
    f.markLayoutSaved();
    expect(f.layoutChange, isNull);
  });
  test(
    'long text and missing data use bounded boxes without leaking hidden notes',
    () {
      final d = document();
      final e = d.elements.firstWhere((e) => e.binding == 'orderName');
      final r = resources();
      final fit = fitTicketText(
        List.filled(50, 'PřílišDlouhéSlovoBezMezer').join(),
        e,
        r.metrics,
      );
      expect(fit.overflow, isTrue);
      expect(fit.lines.last.endsWith('…'), isTrue);
      expect(fit.widths.every((w) => w <= e.box.width), isTrue);
      r.dispose();
    },
  );
  test(
    'long occasion titles preserve complete text below the preferred minimum',
    () {
      final title = document().elements.firstWhere(
        (e) => e.binding == 'occasionTitle',
      );
      final r = resources();
      final text = List.filled(50, 'LongOccasionTitle').join();
      final fit = fitTicketText(text, title, r.metrics);
      expect(fit.overflow, isFalse);
      expect(fit.size, lessThan(title.minFontSize));
      expect(fit.lines.join(), text);
      expect(fit.widths.every((width) => width <= title.box.width), isTrue);
      r.dispose();
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'global history removes an added field after dialog focus restoration',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final outerFocus = FocusNode();
      addTearDown(outerFocus.dispose);
      final r = resources(
        template: document()
            .withPaper(true)
            .resizeCanvasArea(const Size(200, 600)),
      );
      r.scenarios['normal']!['occasionStartTime'] = '19:00';
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Focus(
            focusNode: outerFocus,
            child: TicketLayoutEditor(
              occasionId: 1,
              type: 'named',
              resources: r,
              service: FakeService(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final c = tester
          .widget<TicketLayoutCanvas>(find.byType(TicketLayoutCanvas))
          .controller;
      await tester.tap(find.text('TicketLayout.addElement'.tr()).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('TicketLayout.occasionStartTime'.tr()));
      await tester.pumpAndSettle();
      expect(
        c.document.elements.any((e) => e.binding == 'occasionStartTime'),
        isTrue,
      );
      outerFocus.requestFocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(
        c.document.elements.any((e) => e.binding == 'occasionStartTime'),
        isFalse,
      );
      await _environment.pumpWidget(tester, const SizedBox());
    },
  );

  testWidgetsWithEnvironment(
    () => _environment,
    'font size slider restores history shortcuts after dialog focus restoration',
    (tester) async {
      tester.view.physicalSize = const Size(1800, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final dialogFocus = FocusNode();
      addTearDown(dialogFocus.dispose);
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Focus(
            focusNode: dialogFocus,
            child: TicketLayoutEditor(
              occasionId: 1,
              type: 'named',
              resources: resources(),
              service: FakeService(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final canvas = tester.state<TicketLayoutCanvasState>(
        find.byType(TicketLayoutCanvas),
      );
      final c = canvas.widget.controller;
      final element = c.document.elements.firstWhere(
        (e) => e.binding == 'ticketSymbol',
      );
      c.select(element.id);
      await tester.pumpAndSettle();
      final slider = find
          .descendant(
            of: find.byType(TicketLayoutProperties),
            matching: find.byType(Slider),
          )
          .first;
      await tester.ensureVisible(slider);
      final before = c.selection!.fontSize;
      // A dismissed template picker restores focus to the surrounding dialog.
      dialogFocus.requestFocus();
      await tester.pump();
      final gesture = await tester.startGesture(
        tester.getCenter(slider),
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveBy(const Offset(-60, 0));
      await gesture.up();
      await tester.pumpAndSettle();
      final changed = c.selection!.fontSize;
      expect(changed, isNot(before));
      expect(c.canUndo, isTrue);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(c.selection!.fontSize, before);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyY);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(c.selection!.fontSize, changed);
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'opening, live drag, resize, zoom and apply make zero PDF calls',
    (tester) async {
      final service = FakeService();
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showDialog(
                  context: context,
                  builder: (_) => Dialog.fullscreen(
                    child: TicketLayoutEditor(
                      occasionId: 1,
                      type: 'named',
                      resources: resources(),
                      service: service,
                    ),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(service.pdfCalls, 0);
      final state = tester.state<TicketLayoutCanvasState>(
        find.byType(TicketLayoutCanvas),
      );
      final c = state.widget.controller;
      Offset screen(Offset p) =>
          tester.getTopLeft(find.byType(InteractiveViewer)) +
          MatrixUtils.transformPoint(
            state.widget.transform.value,
            c.document.area.topLeft + p,
          );
      final original = c.document.elements
          .firstWhere((e) => e.binding == 'qr')
          .box;
      final gesture = await tester.startGesture(screen(original.center));
      await gesture.moveBy(const Offset(24, -12));
      await tester.pump();
      expect(
        c.selection!.box,
        isNot(original),
        reason: 'canvas updates before pointer up',
      );
      await gesture.up();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(c.selection!.box, original);
      c.redo();
      final qr = c.selection!.box;
      await tester.dragFrom(screen(qr.bottomRight), const Offset(24, 24));
      await tester.pump();
      expect(c.selection!.box.width, c.selection!.box.height);
      state.zoomAt(1.2);
      await tester.pump();
      expect(service.pdfCalls, 0);
      c.undo();
      c.undo();
      await tester.pump();
      final beforeTouch = c.document.toJson();
      final touch = await tester.startGesture(
        screen(c.selection!.box.center),
        pointer: 11,
        kind: PointerDeviceKind.touch,
      );
      await touch.moveBy(const Offset(5, 0));
      final second = await tester.startGesture(
        screen(c.selection!.box.center + const Offset(45, 0)),
        pointer: 12,
        kind: PointerDeviceKind.touch,
      );
      await tester.pump();
      expect(
        c.document.toJson(),
        beforeTouch,
        reason: 'second touch cancels the element drag before pinch',
      );
      await touch.up();
      await second.up();
      await tester.pump();
      await tester.tap(find.text('TicketLayout.apply'.tr()));
      await tester.pumpAndSettle();
      expect(find.byType(TicketLayoutEditor), findsNothing);
      expect(service.pdfCalls, 0);
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'PDF request starts only from its explicit button and failure keeps draft',
    (tester) async {
      final service = FakeService();
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'named',
            resources: resources(),
            service: service,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(service.pdfCalls, 0);
      await tester.tap(find.byTooltip('TicketLayout.pdf'.tr()));
      await tester.pumpAndSettle();
      expect(service.pdfCalls, 1);
      expect(find.byType(TicketLayoutCanvas), findsOneWidget);
    },
  );
  test('conflict refresh preserves draft for an explicit restoration', () {
    final f = TicketFeature.fromJson({
      'code': 'ticket',
      'is_enabled': true,
      'layout': {
        'schemaVersion': 3,
        'templates': {'named': document().toJson()},
      },
    });
    f.layout!['templates']['named']['elements'][0]['style']['color'] = '17365D';
    final local = copyTicketJson(f.layout!);
    final saved = {
      'schemaVersion': 3,
      'templates': {'named': document().toJson()},
    };
    f.loadSavedLayout(saved);
    expect(f.layoutChange, isNull);
    expect(f.conflictDraft, local);
    f.restoreConflictDraft();
    expect(f.layoutChange!['expected'], saved);
    expect(f.layoutChange!['next'], local);
  });
  test('gesture cancellation restores geometry without an undo entry', () {
    final c = TicketLayoutController(document())..select('qr');
    final initial = c.selection!.box;
    c.beginGesture();
    c.move(const Offset(4, 2), snap: false);
    c.cancelGesture();
    expect(c.selection!.box, initial);
    expect(c.canUndo, isFalse);
    c.dispose();
  });
  testWidgetsWithEnvironment(
    () => _environment,
    'a PDF response for an edited draft is discarded',
    (tester) async {
      final service = FakeService()..pending = Completer();
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'named',
            resources: resources(),
            service: service,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('TicketLayout.pdf'.tr()));
      await tester.pump();
      final c = tester
          .widget<TicketLayoutCanvas>(find.byType(TicketLayoutCanvas))
          .controller;
      c.select('qr');
      c.change(c.selection!.copyWith(color: '17365D'));
      service.pending!.complete((bytes: Uint8List(0), warnings: <String>[]));
      await tester.pumpAndSettle();
      expect(service.pdfCalls, 1);
      expect(tester.takeException(), isNull);
      expect(c.selection!.color, '17365D');
    },
  );
  test('snapping can be disabled and slow drags escape magnets', () {
    final c = TicketLayoutController(document())..select('qr');
    c.beginGesture();
    c.move(const Offset(12.9, 0), gridStep: 10);
    expect(c.selection!.box.left, 60);
    expect(c.guideX, 60);
    for (var i = 0; i < 15; i++) {
      c.move(const Offset(1, 0), gridStep: 10);
    }
    expect(c.selection!.box.left, greaterThan(70));
    c.endGesture();
    expect(c.guideX, isNull);
    c.undo();
    c.beginGesture();
    c.move(const Offset(12.9, 0), snap: false, gridStep: 10);
    expect(c.selection!.box.left, closeTo(62.9, 1 / 1024));
    expect(c.guideX, isNull);
    c.endGesture();
    c.dispose();
  });
  testWidgetsWithEnvironment(
    () => _environment,
    'the ticket remains on screen at extreme pan positions and zoom levels',
    (tester) async {
      final c = TicketLayoutController(document()),
          transform = TransformationController();
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: SizedBox(
            width: 500,
            height: 450,
            child: TicketLayoutCanvas(
              controller: c,
              resources: resources(),
              data: resources().scenarios['normal']!,
              transform: transform,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final state = tester.state<TicketLayoutCanvasState>(
        find.byType(TicketLayoutCanvas),
      );
      for (final scale in [.5, 4.0]) {
        for (final offset in [-10000.0, 10000.0]) {
          final matrix = Matrix4.identity()
            ..translateByDouble(offset, offset, 0, 1)
            ..scaleByDouble(scale, scale, 1, 1);
          transform.value = matrix;
          final b = MatrixUtils.transformRect(transform.value, c.document.area);
          final viewport = Offset.zero & state.viewportSize;
          expect(b.overlaps(viewport), isTrue);
          if (b.width < viewport.width - 32) {
            expect(
              b.left,
              greaterThanOrEqualTo(15.99),
              reason:
                  'scale=$scale matrix=${transform.value} area=${c.document.area}',
            );
            expect(b.right, lessThanOrEqualTo(viewport.right - 15.99));
          }
        }
      }
      await _environment.pumpWidget(tester, const SizedBox());
      c.dispose();
      transform.dispose();
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'style selection and grid controls change the local draft without PDF',
    (tester) async {
      final service = FakeService();
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'named',
            resources: resources(),
            service: service,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('TicketLayout.viewOptions'.tr()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('TicketLayout.grid'.tr()));
      await tester.pump();
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('TicketLayout.viewOptions'.tr()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('TicketLayout.snap'.tr()));
      await tester.pump();
      final view = tester.widget<TicketLayoutCanvas>(
        find.byType(TicketLayoutCanvas),
      );
      expect(view.grid, isTrue);
      expect(view.snap, isFalse);
      await tester.tap(find.text('TicketLayout.styles'.tr()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('TicketLayout.style_compact'.tr()));
      await tester.pumpAndSettle();
      expect(view.controller.document.toJson(), fixture['presets']['compact']);
      expect(view.controller.canUndo, isTrue);
      view.controller.undo();
      expect(view.controller.document.toJson(), fixture['template']);
      expect(service.pdfCalls, 0);
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'double click restores the template font size as one undoable change',
    (tester) async {
      final c = TicketLayoutController(document())..select('occasionTitle');
      final initial = c.selection!.fontSize;
      c.change(c.selection!.copyWith(fontSize: 20));
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: TicketLayoutProperties(controller: c, defaults: document()),
          ),
        ),
      );
      final slider = find.byType(Slider).first;
      final point = tester.getCenter(slider);
      await tester.tapAt(point);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tapAt(point);
      await tester.pumpAndSettle();
      expect(c.selection!.fontSize, initial);
      c.undo();
      expect(c.selection!.fontSize, 20);
      await _environment.pumpWidget(tester, const SizedBox());
      c.dispose();
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'phone editor keeps canvas usable and opens selected properties',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'named',
            resources: resources(),
            service: FakeService(),
            showTemplatePicker: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('TicketLayout.style_classic'.tr()));
      await tester.pumpAndSettle();
      expect(
        tester.getSize(find.byType(TicketLayoutCanvas)).height,
        greaterThan(400),
      );
      await tester.tap(find.text('TicketLayout.elements'.tr()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('TicketLayout.occasionTitle'.tr()));
      await tester.pumpAndSettle();
      expect(find.byType(TicketLayoutProperties).hitTestable(), findsOneWidget);
      expect(
        find.text('TicketLayout.color'.tr()).hitTestable(),
        findsOneWidget,
      );
      await tester.tap(find.text('TicketLayout.color'.tr()));
      await tester.pumpAndSettle();
      expect(find.byType(ColorPicker), findsOneWidget);
      expect(tester.takeException(), isNull);
      await _environment.pumpWidget(tester, const SizedBox());
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'text alignment controls update selected text and support undo',
    (tester) async {
      final c = TicketLayoutController(document())..select('ticketSymbol');
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: SingleChildScrollView(
              child: TicketLayoutProperties(controller: c),
            ),
          ),
        ),
      );
      for (final align in ['left', 'right', 'center']) {
        await tester.tap(find.byTooltip('TicketLayout.$align'.tr()));
        await tester.pump();
        expect(c.selection!.align, align);
      }
      c.undo();
      expect(c.selection!.align, 'right');
      await _environment.pumpWidget(tester, const SizedBox());
      c.dispose();
    },
  );
  test(
    'imported appearance round trips and compact rows retain editable geometry',
    () {
      final source = jsonDecode(
        File('test/fixtures/ticket_layout/imported.json').readAsStringSync(),
      ) as Map;
      final t = TicketTemplate.fromJson(source);
      expect(t.validate('wide'), isEmpty);
      expect(t.toJson()['qrAppearance'], source['qrAppearance']);
      expect(t.toJson()['flow'], source['flow']);
      expect(TicketTemplate.fromJson(t.toJson()).validate('wide'), isEmpty);
      expect(t.fontId, legacyTicketFontIds['robotoSlab']);
      final data = <String, String?>{
        'food': 'Večeře',
        'price': 'Cena',
        'spotGroup': 'Stůl',
      };
      final visible = t.positionedElements(data);
      final food = visible.firstWhere((e) => e.binding == 'productType');
      final price = visible.firstWhere((e) => e.binding == 'price');
      expect(
        price.box.top - food.box.top,
        closeTo(t.appearance['flowStep'] as double, .001),
      );
      final c = TicketLayoutController(t)..select('price');
      c.move(const Offset(0, 5), snap: false);
      expect(
        c.document
            .positionedElements(data)
            .firstWhere((e) => e.binding == 'price')
            .box
            .top,
        closeTo(price.box.top + 5, .001),
      );
      c.replace(c.document.withFont('roboto'));
      expect(c.document.fontId, legacyTicketFontIds['roboto']);
      c.undo();
      expect(c.document.fontId, legacyTicketFontIds['robotoSlab']);
      final resized = t.resizeArea(Size(t.area.width * .9, t.area.height * .9));
      expect(
        resized.appearance['flowStep'],
        closeTo((t.appearance['flowStep'] as num) * .9, .001),
      );
      c.dispose();
    },
  );

  testWidgetsWithEnvironment(
    () => _environment,
    'sidebar eyes toggle visibility without changing selection and support undo',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'named',
            resources: resources(),
            service: FakeService(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final c = tester
          .widget<TicketLayoutCanvas>(find.byType(TicketLayoutCanvas))
          .controller;
      c.select('logo');
      await tester.pump();
      final titleRow = find.widgetWithText(
        ListTile,
        'TicketLayout.occasionTitle'.tr(),
      );
      final eye = find.descendant(
        of: titleRow,
        matching: find.byType(IconButton),
      );
      bool titleVisible() => c.document.elements
          .singleWhere((e) => e.id == 'occasionTitle')
          .visible;
      await tester.tap(eye);
      await tester.pump();
      expect(titleVisible(), isFalse);
      expect(c.selectedIds, {'logo'});
      expect(
        find.descendant(
          of: titleRow,
          matching: find.byIcon(Icons.visibility_off),
        ),
        findsOneWidget,
      );
      c.undo();
      await tester.pump();
      expect(titleVisible(), isTrue);
      await tester.tap(eye);
      await tester.pump();
      await tester.tap(eye);
      await tester.pump();
      expect(titleVisible(), isTrue);
      await tester.tap(
        find.descendant(of: titleRow, matching: find.byType(Text)),
      );
      await tester.pump();
      expect(c.selectedIds, {'occasionTitle'});
      for (final binding in ['qr', 'ticketSymbol']) {
        final row = find.widgetWithText(ListTile, 'TicketLayout.$binding'.tr());
        expect(
          find.descendant(of: row, matching: find.byType(IconButton)),
          findsNothing,
        );
        expect(
          find.descendant(
            of: row,
            matching: find.byTooltip('TicketLayout.alwaysVisible'.tr()),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: row,
            matching: find.byIcon(Icons.visibility_outlined),
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(of: row, matching: find.byIcon(Icons.lock)),
          findsOneWidget,
        );
      }
    },
  );

  testWidgetsWithEnvironment(
    () => _environment,
    'editor history shortcuts work from properties and preserve text field history',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'named',
            resources: resources(),
            service: FakeService(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final c = tester
          .widget<TicketLayoutCanvas>(find.byType(TicketLayoutCanvas))
          .controller;
      c.select('occasionTitle');
      await tester.pump();
      final original = c.selection!.bold;
      await tester.tap(find.byIcon(Icons.format_bold));
      await tester.pump();
      Focus.of(tester.element(find.byIcon(Icons.format_bold))).requestFocus();
      await tester.pump();
      Future<void> shortcut(
        LogicalKeyboardKey modifier,
        LogicalKeyboardKey key, {
        bool shift = false,
      }) async {
        await tester.sendKeyDownEvent(modifier);
        if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(key);
        if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(modifier);
        await tester.pump();
      }

      expect(c.selection!.bold, !original);
      await shortcut(LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyZ);
      expect(c.selection!.bold, original);
      await shortcut(LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyY);
      expect(c.selection!.bold, !original);
      await shortcut(LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyZ);
      expect(c.selection!.bold, original);
      await shortcut(
        LogicalKeyboardKey.metaLeft,
        LogicalKeyboardKey.keyZ,
        shift: true,
      );
      expect(c.selection!.bold, !original);
      await tester.tap(find.text('TicketLayout.color'.tr()));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(TextField));
      await tester.enterText(find.byType(TextField), '123456');
      await shortcut(LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyZ);
      expect(c.selection!.bold, !original);
      await tester.tap(find.text('TicketLayout.cancel'.tr()));
      await tester.pumpAndSettle();
      await shortcut(LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyZ);
      expect(c.selection!.bold, original);
      await _environment.pumpWidget(tester, const SizedBox());
    },
  );

  testWidgetsWithEnvironment(
    () => _environment,
    'QR foreground and background edit atomically on mobile with contrast and undo',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final c = TicketLayoutController(document())..select('qr');
      final initial = c.document.toJson();
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: SingleChildScrollView(
              child: TicketLayoutProperties(controller: c),
            ),
          ),
        ),
      );
      await tester.tap(find.text('TicketLayout.qrColors'.tr()));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byType(TextField));
      await tester.enterText(find.byType(TextField), 'FFFFFF');
      await tester.pump();
      final apply = find.widgetWithText(
        FilledButton,
        'TicketLayout.apply'.tr(),
      );
      expect(tester.widget<FilledButton>(apply).onPressed, isNull);
      final background = find.text('TicketLayout.qrBackground'.tr());
      await tester.ensureVisible(background);
      await tester.tap(background);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byType(TextField));
      await tester.enterText(find.byType(TextField), '17365D');
      await tester.pump();
      expect(tester.widget<FilledButton>(apply).onPressed, isNotNull);
      expect(c.selection!.color, 'FFFFFF');
      expect(c.document.qrAppearance['background'], '17365D');
      expect(c.canUndo, isFalse);
      await tester.tap(apply);
      await tester.pumpAndSettle();
      expect(c.selection!.color, 'FFFFFF');
      expect(c.document.qrAppearance['background'], '17365D');
      expect(c.document.qrAppearance['opacity'], 1);
      expect(c.document.validate('named'), isEmpty);
      expect(
        TicketTemplate.fromJson(c.document.toJson()).qrAppearance['background'],
        '17365D',
      );
      c.undo();
      await tester.pumpAndSettle();
      expect(c.document.toJson(), initial);
      await tester.tap(find.text('TicketLayout.qrColors'.tr()));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('TicketLayout.swapColors'.tr()));
      await tester.pump();
      await tester.tap(find.text('TicketLayout.cancel'.tr()));
      await tester.pumpAndSettle();
      expect(c.document.toJson(), initial);
      expect(tester.takeException(), isNull);
      await _environment.pumpWidget(tester, const SizedBox());
      c.dispose();
    },
  );
  test(
    'optional fields add, restore, select and undo without duplicate bindings',
    () {
      final base = document()
          .withPaper(true)
          .resizeCanvasArea(const Size(200, 600));
      final c = TicketLayoutController(base);
      for (final binding in [
        'occasionStartTime',
        'occasionPlace',
        'note',
        'price',
      ]) {
        final before = c.document;
        expect(c.addOptionalField(binding), isTrue);
        final added = c.selection!;
        expect(added.binding, binding);
        expect(
          c.document.elements
              .where((e) => e.visible && e.id != added.id)
              .any((e) => e.box.overlaps(added.box)),
          isFalse,
        );
        expect(c.document.validate('named'), isEmpty);
        expect(c.addOptionalField(binding), isTrue);
        expect(
          c.document.elements.where((e) => e.binding == binding),
          hasLength(1),
        );
        c.undo();
        expect(c.document, same(before));
        c.redo();
        c.select(added.id);
        final hidden = c.selection!.copyWith(visible: false, color: '123456');
        c.change(hidden);
        final hiddenDocument = c.document;
        expect(c.addOptionalField(binding), isTrue);
        expect(c.selection!.visible, isTrue);
        expect(c.selection!.color, '123456');
        c.undo();
        expect(c.document, same(hiddenDocument));
      }
      expect(c.addOptionalField('qr'), isFalse);
      expect(c.addOptionalField('unknown'), isFalse);
      c.dispose();
    },
  );

  testWidgetsWithEnvironment(
    () => _environment,
    'add element offers event fields and inserts directly without PDF requests',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final r = resources(
        template: document()
            .withPaper(true)
            .resizeCanvasArea(const Size(200, 600)),
      );
      r.scenarios['normal']!['occasionStartTime'] = '19:00';
      r.scenarios['normal']!['occasionPlace'] = 'Kulturní dům';
      final service = FakeService();
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'wide',
            resources: r,
            service: service,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final dynamic state = tester.state(find.byType(TicketLayoutEditor));
      await tester.tap(find.text('TicketLayout.addElement'.tr()).first);
      await tester.pumpAndSettle();
      expect(find.text('TicketLayout.occasionPlace'.tr()), findsOneWidget);
      await tester.tap(find.text('TicketLayout.occasionStartTime'.tr()));
      await tester.pumpAndSettle();
      expect(state.controller.selection.binding, 'occasionStartTime');
      expect(find.byType(AppAlertDialog), findsNothing);
      expect(service.pdfCalls, 0);
      expect(tester.takeException(), isNull);
      await _environment.pumpWidget(tester, const SizedBox());
    },
  );

  testWidgetsWithEnvironment(
    () => _environment,
    'inline text and properties stay synchronized and optional deletion is undoable',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final r = resources(
        template: document()
            .withPaper(true)
            .resizeCanvasArea(const Size(200, 600)),
      );
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'wide',
            resources: r,
            service: FakeService(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final dynamic state = tester.state(find.byType(TicketLayoutEditor));
      final TicketLayoutController c = state.controller;
      c.addTextField('Váš text');
      await tester.pumpAndSettle();
      final id = c.selected!;
      final side = find.byKey(const ValueKey('ticket-free-text'));
      await tester.ensureVisible(side);
      await tester.enterText(side, 'Text z panelu');
      await tester.pumpAndSettle();
      TicketLayoutCanvas view() =>
          tester.widget<TicketLayoutCanvas>(find.byType(TicketLayoutCanvas));
      expect(view().data[id], 'Text z panelu');
      Offset screen(Offset point) =>
          tester.getTopLeft(find.byType(InteractiveViewer)) +
          MatrixUtils.transformPoint(
            view().transform.value,
            c.document.area.topLeft + point,
          );
      final point = screen(c.selection!.box.center);
      final firstTap = await tester.startGesture(point);
      await firstTap.up(timeStamp: const Duration(milliseconds: 120));
      await tester.pump(const Duration(milliseconds: 80));
      final secondTap = await tester.startGesture(point);
      await secondTap.up(timeStamp: const Duration(milliseconds: 220));
      await tester.pumpAndSettle();
      final inline = find.byKey(const ValueKey('ticket-inline-text'));
      expect(inline, findsOneWidget);
      await tester.enterText(inline, 'Text přímo na vstupence');
      await tester.pumpAndSettle();
      expect(view().data[id], 'Text přímo na vstupence');
      expect(
        tester.widget<TextField>(side).controller!.text,
        'Text přímo na vstupence',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pump();
      expect(c.document.elements.any((e) => e.id == id), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(inline, findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pumpAndSettle();
      expect(c.document.elements.any((e) => e.id == id), isFalse);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(c.document.elements.any((e) => e.id == id), isTrue);
      c.select('qr');
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      expect(c.document.elements.any((e) => e.binding == 'qr'), isTrue);
      expect(tester.takeException(), isNull);
      await _environment.pumpWidget(tester, const SizedBox());
    },
  );

  test(
    'free text repeats, inherits body style and survives roundtrip and undo',
    () {
      final base = document()
          .withPaper(true)
          .resizeCanvasArea(const Size(200, 600));
      final styled = base.withElements(
        base.elements
            .map(
              (e) =>
                  [
                    'qr',
                    'logo',
                    'ticketSymbol',
                    'occasionTitle',
                    'footer',
                  ].contains(e.binding)
                  ? e
                  : e.copyWith(
                      fontSize: 15,
                      color: '123456',
                      bold: true,
                      italic: true,
                      underline: true,
                      align: 'right',
                    ),
            )
            .toList(),
      );
      final c = TicketLayoutController(styled);
      expect(c.addTextField('První text'), isTrue);
      final first = c.selection!;
      expect(
        [
          first.fontSize,
          first.color,
          first.bold,
          first.italic,
          first.underline,
          first.align,
        ],
        [15, '123456', true, true, true, 'right'],
      );
      expect(c.addTextField('Druhý text'), isTrue);
      expect(c.selection!.id, isNot(first.id));
      final restored = TicketTemplate.fromJson(c.document.toJson());
      expect(restored.validate('wide'), isEmpty);
      final r = resources();
      expect(r.previewData(restored, 'normal')[first.id], 'První text');
      c.undo();
      expect(c.document.elements.where((e) => e.binding == 'text').length, 1);
      c.undo();
      expect(c.document, same(styled));
      c.dispose();
      r.dispose();
    },
  );

  for (final width in [1400.0, 600.0])
    testWidgetsWithEnvironment(
      () => _environment,
      'free text typing and insertion share global undo while focused at $width',
      (tester) async {
        tester.view.physicalSize = Size(width, 1000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final r = resources(
          template: document()
              .withPaper(true)
              .resizeCanvasArea(const Size(200, 600)),
        );
        await _environment.pumpWidget(
          tester,
          MaterialApp(
            builder: DependencyMaterialBridge.builder,
            home: TicketLayoutEditor(
              occasionId: 1,
              type: 'wide',
              resources: r,
              service: FakeService(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final dynamic state = tester.state(find.byType(TicketLayoutEditor));
        if (width < 900) {
          unawaited(state.showMobilePanel(0));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text('TicketLayout.addElement'.tr()).first);
        await tester.pumpAndSettle();
        expect(
          find.descendant(
            of: find.byType(AppAlertDialog),
            matching: find.text('TicketLayout.occasionTitle'.tr()),
          ),
          findsNothing,
        );
        expect(
          find.widgetWithText(ListTile, 'TicketLayout.occasionPlace'.tr()),
          findsNothing,
        );
        await tester.tap(
          find.widgetWithText(ListTile, 'TicketLayout.text'.tr()).last,
        );
        await tester.pumpAndSettle();
        final input = find.byKey(const ValueKey('ticket-free-text'));
        await tester.ensureVisible(input);
        await tester.enterText(input, 'Vlastní poznámka');
        await tester.pumpAndSettle();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(
          state.controller.selection.text,
          'TicketLayout.textDefault'.tr(),
        );
        expect(
          tester.widget<TextField>(input).controller!.text,
          'TicketLayout.textDefault'.tr(),
        );
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(
          state.controller.document.elements.any((e) => e.binding == 'text'),
          isFalse,
        );
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyY);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(
          state.controller.document.elements.any((e) => e.binding == 'text'),
          isTrue,
        );
        await _environment.pumpWidget(tester, const SizedBox());
      },
    );

  test('product fields use IDs, safe placement, whole-element undo and custom labels', () {
    final original = document()
        .resizeCanvasArea(const Size(200, 600))
        .withElements(
          document().elements.where((e) => e.binding != 'productType').toList(),
        );
    final c = TicketLayoutController(original);
    expect(c.addProductField(124, 'Odvoz:'), isTrue);
    final first = c.selection!;
    expect(first.label, 'Odvoz');
    expect(
      original.elements
          .where((e) => e.visible)
          .any((e) => e.box.overlaps(first.box)),
      isFalse,
    );
    expect(c.addProductField(125, 'VIP menu'), isTrue);
    final vip = c.selection!;
    c.beginGesture();
    c.change(vip.copyWith(label: 'V'));
    c.change(vip.copyWith(label: 'Vlastní'));
    c.endGesture();
    c.undo();
    expect(c.selection!.label, 'VIP menu');
    c.redo();
    expect(c.selection!.label, 'Vlastní');
    c.changeProductType(c.selection!, 126, 'Nové menu', 'VIP menu');
    expect(c.selection!.label, 'Vlastní');
    c.removeProductField(c.selection!);
    expect(c.selected, isNull);
    c.undo();
    expect(c.document.elements.any((e) => e.id == vip.id), isTrue);
    c.select(first.id);
    c.changeProductType(c.selection!, 127, 'Nová skupina', 'Odvoz');
    expect(c.selection!.label, 'Nová skupina');
    final before = c.document;
    c.change(c.selection!.copyWith(locked: true));
    final locked = c.selection!;
    c.removeProductField(locked);
    expect(c.document.elements.any((e) => e.id == locked.id), isTrue);
    final filled = before.withElements([
      ...before.elements,
      TicketElement(
        id: 'blocker',
        binding: 'logo',
        box: Offset.zero & before.area.size,
      ),
    ]);
    final blocked = TicketLayoutController(filled);
    expect(blocked.addProductField(1000, 'No room'), isFalse);
    expect(blocked.document, same(filled));
    blocked.dispose();
    c.dispose();
  });
  test('catalog projection repaints by element ID and preserves hidden/missing states', () {
    final r = resources(
      template: document().resizeCanvasArea(const Size(200, 600)),
    );
    final base = document()
        .resizeCanvasArea(const Size(200, 600))
        .withElements(
          document().elements.where((e) => e.binding != 'productType').toList(),
        );
    final c = TicketLayoutController(base);
    c.addProductField(123, 'VIP menu');
    final id = c.selection!.id;
    expect(r.previewData(c.document, 'normal')[id], 'VIP menu: Řízek');
    c.change(c.selection!.copyWith(label: ''));
    expect(r.previewData(c.document, 'normal')[id], 'Řízek');
    expect(r.previewData(c.document, 'missing')[id], isNull);
    r.catalog = [const TicketProductType(123, 'Hidden', false, null)];
    expect(r.previewData(c.document, 'normal')[id], isNull);
    c.dispose();
    r.dispose();
  });
  testWidgetsWithEnvironment(
    () => _environment,
    'picker confirm/cancel, duplicate selection and local label edits make no requests',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final r = resources(
        template: document().resizeCanvasArea(const Size(200, 600)),
      );
      r.catalog = [
        ...r.catalog,
        const TicketProductType(124, 'Odvoz', true, {
          'id': 23,
          'value': 'Autobus',
          'price': 50,
          'currency_code': 'CZK',
        }),
      ];
      final service = FakeService();
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'wide',
            resources: r,
            service: service,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final dynamic state = tester.state(find.byType(TicketLayoutEditor));
      final original = state.controller.document;
      await tester.tap(find.text('TicketLayout.addElement'.tr()).first);
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.widgetWithText(ListTile, 'TicketLayout.productGroup'.tr()).last,
      );
      await tester.tap(
        find.widgetWithText(ListTile, 'TicketLayout.productGroup'.tr()).last,
      );
      await tester.pumpAndSettle();

      expect(find.text('TicketLayout.retryCatalog'.tr()), findsNothing);
      await tester.tap(find.text('Odvoz').last);
      await tester.pumpAndSettle();
      expect(state.controller.document, same(original));
      await tester.tap(
        find.widgetWithText(TextButton, 'TicketLayout.cancel'.tr()).last,
      );
      await tester.pumpAndSettle();
      expect(state.controller.document, same(original));
      await tester.tap(find.text('TicketLayout.addElement'.tr()).first);
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.widgetWithText(ListTile, 'TicketLayout.productGroup'.tr()).last,
      );
      await tester.tap(
        find.widgetWithText(ListTile, 'TicketLayout.productGroup'.tr()).last,
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Odvoz').last);
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(FilledButton, 'TicketLayout.addProduct'.tr()).last,
      );
      await tester.pumpAndSettle();
      expect(state.controller.selection.productTypeId, 124);
      final label = find.byType(TicketProductLabelInput);
      await tester.ensureVisible(label);
      await tester.enterText(
        find.descendant(of: label, matching: find.byType(TextField)),
        'Můj odvoz',
      );
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(state.controller.selection.label, 'Můj odvoz');
      state.controller.undo();
      await tester.pumpAndSettle();
      expect(state.controller.selection.label, 'Odvoz');
      expect(service.pdfCalls, 0);
      await _environment.pumpWidget(tester, const SizedBox());
    },
  );
  test(
    'hidden form references remain eligible and unused catalog types stay out',
    () {
      expect(
        const TicketProductType(
          1,
          'Hidden',
          false,
          null,
          referenced: true,
        ).eligible,
        isTrue,
      );
      expect(
        const TicketProductType(2, 'Unused', true, {
          'value': 'visible',
        }, referenced: false).eligible,
        isFalse,
      );
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'source draft disables product selection while retaining local label editing',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final r = resources(
        template: document().resizeCanvasArea(const Size(200, 600)),
      );
      final c = TicketLayoutController(r.template)
        ..addProductField(123, 'VIP menu');
      final source = TicketLayoutResources(
        template: c.document,
        preset: r.preset,
        scenarios: r.scenarios,
        metrics: r.metrics,
        fonts: r.fonts,
        catalog: r.catalog,
        qrSize: r.qrSize,
        qrModules: r.qrModules,
      );
      final service = FakeService();
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'wide',
            resources: source,
            service: service,
            productEditing: false,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('TicketLayout.addElement'.tr()).first);
      await tester.pumpAndSettle();
      expect(
        find.widgetWithText(ListTile, 'TicketLayout.productGroup'.tr()),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byType(AppAlertDialog),
          matching: find.text('TicketLayout.text'.tr()),
        ),
        findsOneWidget,
      );
      expect(service.pdfCalls, 0);
      await _environment.pumpWidget(tester, const SizedBox());
      c.dispose();
      r.dispose();
    },
  );
  testWidgetsWithEnvironment(
    () => _environment,
    'mobile picker supports 320 pixels, 200 percent text and Escape from filter',
    (tester) async {
      tester.view.physicalSize = const Size(320, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final r = resources(
        template: document().resizeCanvasArea(const Size(200, 600)),
      );
      r.catalog = [
        ...r.catalog,
        const TicketProductType(
          124,
          'Velmi dlouhá skupina produktů pro mobilní panel',
          true,
          {'id': 23, 'value': 'Autobus', 'price': 50, 'currency_code': 'CZK'},
        ),
      ];
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.wrapBuilder(
            (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: TextScaler.linear(2)),
              child: child!,
            ),
          ),
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'wide',
            resources: r,
            service: FakeService(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final dynamic state = tester.state(find.byType(TicketLayoutEditor));
      unawaited(state.showMobilePanel(0));
      await tester.pumpAndSettle();
      final add = find.text('TicketLayout.addElement'.tr()).first;
      await tester.ensureVisible(add);
      await tester.tap(add);
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.widgetWithText(ListTile, 'TicketLayout.productGroup'.tr()).last,
      );
      await tester.tap(
        find.widgetWithText(ListTile, 'TicketLayout.productGroup'.tr()).last,
      );
      await tester.pumpAndSettle();
      final filter = find.byWidgetPredicate(
        (w) =>
            w is TextField &&
            w.decoration?.labelText == 'TicketLayout.searchProducts'.tr(),
      );
      await tester.enterText(filter, 'Velmi');
      await tester.pumpAndSettle();
      expect(
        find.text('Velmi dlouhá skupina produktů pro mobilní panel'),
        findsOneWidget,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(filter, findsNothing);
      expect(
        state.controller.document.elements.any((e) => e.productTypeId == 124),
        isFalse,
      );
      expect(tester.takeException(), isNull);
      await _environment.pumpWidget(tester, const SizedBox());
    },
  );
  test('shared product formatter fixtures match the local projection', () {
    final cases = jsonDecode(
      File('test/fixtures/ticket_layout/product-format.json')
          .readAsStringSync(),
    ) as List;
    final base = document().resizeCanvasArea(const Size(200, 600));
    final c = TicketLayoutController(base)..addProductField(123, 'VIP menu');
    final r = resources();
    for (final item in cases) {
      c.change(c.selection!.copyWith(label: item['label'] as String));
      r.catalog = [
        TicketProductType(
          123,
          'VIP menu',
          true,
          item['value'] == null
              ? null
              : {
                  'id': 22,
                  'value': item['value'],
                  'price': 0,
                  'currency_code': 'CZK',
                },
        ),
      ];
      expect(r.previewData(c.document, 'normal')[c.selected], item['expected']);
    }
    c.dispose();
    r.dispose();
  });
  testWidgetsWithEnvironment(
    () => _environment,
    'catalog retry remains distinct from empty and can finish after picker cancel',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final r = resources()
        ..catalogError = true
        ..catalog = [];
      final pending = Completer<Map<String, dynamic>>();
      final calls = <Map<String, dynamic>>[];
      final service = TicketLayoutService(
        transport: (body) {
          calls.add(body);
          return pending.future;
        },
      );
      await _environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: TicketLayoutEditor(
            occasionId: 1,
            type: 'wide',
            resources: r,
            service: service,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final dynamic state = tester.state(find.byType(TicketLayoutEditor));
      final original = state.controller.document;
      unawaited(state.pickProduct());
      await tester.pumpAndSettle();

      expect(find.text('TicketLayout.catalogError'.tr()), findsOneWidget);
      expect(find.text('TicketLayout.emptyProducts'.tr()), findsNothing);
      await tester.tap(find.text('TicketLayout.retryCatalog'.tr()));
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      await tester.tap(
        find.widgetWithText(TextButton, 'TicketLayout.cancel'.tr()).last,
      );
      await tester.pumpAndSettle();
      pending.complete({'catalog': []});
      await tester.pump();
      expect(calls.map((c) => c['mode']), ['catalog']);
      expect(state.controller.document, same(original));
      expect(tester.takeException(), isNull);
      await _environment.pumpWidget(tester, const SizedBox());
    },
  );
  test('layout byte budget includes storage separator spaces without altering labels', () {
    final layout = <String, dynamic>{
      'schemaVersion': 3,
      'templates': {
        'wide': {'label': 'A, B: C'},
      },
    };
    expect(
      ticketLayoutByteSize(layout),
      utf8
          .encode(
            '{"schemaVersion": 3, "templates": {"wide": {"label": "A, B: C"}}}',
          )
          .length,
    );
  });
  test(
    'shared currency symbols keep canvas and PDF price formatting identical',
    () {
      final cases = jsonDecode(
        File('test/fixtures/ticket_layout/product-price-format.json')
            .readAsStringSync(),
      ) as List;
      final raw = jsonDecode(
        File('test/fixtures/ticket_layout/layouts.json').readAsStringSync(),
      ) as Map;
      final template = TicketTemplate.fromJson(
        raw['valid'][0]['templates']['wide'],
      );
      final r = resources();
      for (final item in cases) {
        r.catalog = [
          TicketProductType(123, 'VIP menu', true, {
            'id': 22,
            'value': 'Řízek',
            'price': item['amount'],
            'currency_code': item['currency'],
            'currency_symbol': item['symbol'],
          }),
        ];
        expect(r.previewData(template, 'normal')['price'], item['expected']);
      }
      r.catalog = [
        const TicketProductType(123, 'VIP menu', true, {
          'id': 22,
          'value': 'Řízek',
          'price': null,
          'currency_code': 'CZK',
          'currency_symbol': 'Kč',
        }),
      ];
      expect(r.previewData(template, 'normal')['price'], isNull);
      expect(r.previewData(template, 'normal')['food'], 'Večeře: Řízek');
      r.dispose();
    },
  );
}
