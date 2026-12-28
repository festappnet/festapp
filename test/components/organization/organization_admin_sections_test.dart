import 'package:auto_route/auto_route.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/components/_shared/admin_strings.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/organization/views/organization_edit_page.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets(
    'directory links restore the selected account and switching preserves settings',
    (tester) async {
      final router = RootStackRouter.build(
        routes: [
          AutoRoute(
            path: '/organizationEdit/:id',
            page: PageInfo(
              'OrganizationSettings',
              builder: (_) => Scaffold(
                body: OrganizationAdminSections(
                  settings: TextFormField(initialValue: 'Saved platform name'),
                  directoryBuilder: (selectedId, onSelectionChanged) => Center(
                    child: TextButton(
                      onPressed: () => onSelectionChanged('another-account'),
                      child: Text(selectedId ?? 'Directory'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      );
      await tester.pumpWidget(
        MaterialApp.router(
          routerConfig: router.config(
            deepLinkBuilder: (_) => DeepLink.path(
              '/organizationEdit/3?tab=administrators&administrator=linked-account',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('linked-account'), findsOneWidget);
      expect(find.byType(TextFormField, skipOffstage: false), findsNothing);

      await tester.tap(find.text('linked-account'));
      await tester.pumpAndSettle();
      expect(
        router.urlState.uri.queryParameters['administrator'],
        'another-account',
      );
      expect(find.text('another-account'), findsOneWidget);

      await tester.tap(find.text(CommonStrings.settings));
      await tester.pumpAndSettle();
      expect(router.urlState.uri.queryParameters, isEmpty);
      await tester.enterText(find.byType(TextFormField), 'Draft platform name');

      await tester.tap(find.text(AdministrationStrings.platformAdministrators));
      await tester.pumpAndSettle();
      expect(router.urlState.uri.queryParameters, {'tab': 'administrators'});
      expect(find.text('Directory'), findsOneWidget);
      expect(find.byType(TextFormField), findsNothing);

      await tester.tap(find.text(CommonStrings.settings));
      await tester.pumpAndSettle();
      expect(find.text('Draft platform name'), findsOneWidget);
    },
  );
}
