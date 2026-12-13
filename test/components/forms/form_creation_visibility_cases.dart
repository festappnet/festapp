import 'dart:convert';
import 'dart:io';

import 'package:auto_route/auto_route.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:festapp_core/time.dart' as tz;
import 'package:fstapp/app_router.gr.dart';
import 'package:fstapp/components/forms/form_strings.dart';
import 'package:fstapp/components/forms/models/form_bundle.dart';
import 'package:fstapp/components/forms/models/form_editor_draft.dart';
import 'package:fstapp/components/forms/views/form_tab.dart';
import 'package:fstapp/components/forms/views/forms_tab.dart';
import 'package:fstapp/components/occasion/occasion_link_model.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';

import '../../support/fixtures/rights_context_fixture.dart';
import '../../support/fixtures/widget_environment_fixture.dart';

class _VisibilityRouter extends RootStackRouter {
  _VisibilityRouter(this.detail, {this.content});
  final bool detail;
  final WidgetBuilder? content;
  int catalogueReads = 0;

  Future<List<FormBundle>> loadForms(String _) async {
    catalogueReads++;
    return List.unmodifiable(forms);
  }
  static final forms = [
    FormEditorDraft(id: 1, link: 'selected', title: 'Selected').toBundle(),
    FormEditorDraft(id: 2, link: 'second', title: 'Second').toBundle(),
  ];
  @override
  List<AutoRoute> get routes => [
    AutoRoute(
      path: detail
          ? '/:{occasionLink}/forms/:formLink'
          : '/:{occasionLink}/forms',
      page: PageInfo(
        detail ? FormDetailRoute.name : FormsListRoute.name,
        builder: (_) => detail
            ? FormDetailPage(
                formLink: 'selected',
                loadForms: loadForms,
              )
            : FormsListView(loadForms: loadForms),
      ),
      children: detail
          ? [
              AutoRoute(
                path: '',
                initial: true,
                page: PageInfo(
                  'VisibilityContentRoute',
                  builder: (_) => content == null
                      ? const Text('Readable form')
                      : Builder(builder: content!),
                ),
              ),
            ]
          : null,
    ),
  ];
}

void main() {
  WidgetEnvironmentFixture.register();
  setUpAll(tz.OccasionTimeContext.initializeTimeZones);
  final environment = WidgetEnvironmentFixture(
    locale: const Locale('en'),
    translations: jsonDecode(
      File('assets/translations/en.json').readAsStringSync(),
    ),
  );
  for (final detail in [false, true]) {
    for (final canCreate in [false, true]) {
      testWidgetsWithEnvironment(
        () => environment,
        '${detail ? 'detail' : 'list'} creates forms only with the server capability $canCreate',
        (tester) async {
          final state = RightsContextFixture(
            context: OccasionLinkModel(
              capabilities: {
                'forms.catalog.read': true,
                'forms.create': canCreate,
              },
            ),
          );
          addTearDown(state.dispose);
          RightsService.currentLink = 'occasion-a';
          final router = _VisibilityRouter(detail);
          await environment.pumpWidget(
            tester,
            MaterialApp.router(
              builder: DependencyMaterialBridge.builder,
              routerConfig: router.config(
                deepLinkBuilder: (_) => DeepLink.path(
                  '/occasion-a/forms${detail ? '/selected' : ''}',
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          if (detail) {
            await tester.tap(find.byType(PopupMenuButton<Object>));
            await tester.pumpAndSettle();
          }
          expect(
            find.text(FormStrings.createNewForm),
            canCreate ? findsOneWidget : findsNothing,
          );
          if (!detail)
            expect(
              find.byType(PopupMenuButton<String>),
              canCreate ? findsNWidgets(2) : findsNothing,
            );
          if (detail) {
            await tester.tapAt(const Offset(1, 1));
            await tester.pumpAndSettle();
            expect(find.text('Readable form'), findsOneWidget);
          }
        },
      );
    }
  }
}

void registerFormSaveNavigationCase() {
  WidgetEnvironmentFixture.register();
  setUpAll(tz.OccasionTimeContext.initializeTimeZones);
  final environment = WidgetEnvironmentFixture(
    locale: const Locale('en'),
    translations: jsonDecode(
      File('assets/translations/en.json').readAsStringSync(),
    ),
  );
  testWidgetsWithEnvironment(
    () => environment,
    'committed title updates the open form breadcrumb without reloading',
    (tester) async {
      final state = RightsContextFixture(
        context: OccasionLinkModel(capabilities: {'forms.catalog.read': true}),
      );
      addTearDown(state.dispose);
      RightsService.currentLink = 'occasion-a';
      final router = _VisibilityRouter(
        true,
        content: (context) => FilledButton(
          onPressed: () => FormRouteScope.of(context).onSaved(
            _VisibilityRouter.forms.first.definition.copyWith(title: 'Renamed'),
          ),
          child: const Text('Acknowledge save'),
        ),
      );
      await environment.pumpWidget(
        tester,
        MaterialApp.router(
          builder: DependencyMaterialBridge.builder,
          routerConfig: router.config(
            deepLinkBuilder: (_) => DeepLink.path('/occasion-a/forms/selected'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final button = find.widgetWithText(FilledButton, 'Acknowledge save');
      final originalContent = tester.element(button);
      expect(find.text('Selected'), findsOneWidget);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.text('Renamed'), findsOneWidget);
      expect(find.text('Selected'), findsNothing);
      expect(tester.element(button), same(originalContent));
      expect(router.catalogueReads, 1);
      expect(router.urlState.uri.path, '/occasion-a/forms/selected');
    },
  );
}
