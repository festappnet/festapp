import 'package:fstapp/widgets/dependency_material_bridge.dart';
import '../../support/fixtures/localization_log_fixture.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/single_data_grid/data_grid_strings.dart';
import 'package:fstapp/components/single_data_grid/data_grid_action.dart';
import 'package:fstapp/components/single_data_grid/pluto_abstract.dart';
import 'package:fstapp/components/single_data_grid/single_data_grid_controller.dart';
import 'package:fstapp/components/single_data_grid/single_table_data_grid.dart';
import 'package:trina_grid/trina_grid.dart';

class RowModel implements ITrinaRowModel {
  @override
  final int id;
  RowModel(this.id);
  @override
  TrinaRow toTrinaRow(BuildContext context) => TrinaRow(cells: {
        'id': TrinaCell(value: id),
        'value': TrinaCell(value: 'Original'),
      });
  @override
  Future<void> deleteMethod(BuildContext context) async {}
  @override
  Future<void> updateMethod(BuildContext context) async {}
  @override
  String toBasicString() => '$id';
}

void main() {
  // This suite intentionally uses untranslated key fallback (no catalog).
  setUp(() {
    final logs = LocalizationLogFixture.install(expectedMissingCatalog: true);
    addTearDown(logs.dispose);
  });
  testWidgets(
      'save and discard follow grid edits, additions, deletions and HTML drafts',
      (tester) async {
    late SingleDataGridController<RowModel> controller;
    var canBulkEdit = true;
    await tester.pumpWidget(
        MaterialApp(builder: DependencyMaterialBridge.builder, home: Scaffold(body: Builder(builder: (context) {
      controller = SingleDataGridController<RowModel>(
        context: context,
        loadData: () async => [RowModel(1)],
        fromPlutoJson: (json) => RowModel(json['id'] as int),
        getNewObject: () => RowModel(-1),
        idColumn: 'id',
        firstColumnType: DataGridFirstColumn.deleteAndCheck,
        headerChildren: [
          DataGridAction(
              name: 'Selected rows',
              requiresSelection: true,
              isEnabled: () => canBulkEdit,
              action: (_, [original]) {}),
          DataGridAction(name: 'Whole grid', action: (_, [original]) {}),
        ],
        columns: [
          TrinaColumn(title: 'ID', field: 'id', type: TrinaColumnType.number()),
          TrinaColumn(
              title: 'Value', field: 'value', type: TrinaColumnType.text())
        ],
      );
      return SingleTableDataGrid(controller);
    }))));
    await tester.pumpAndSettle();
    void enabled(bool expected) {
      for (final text in [
        CommonStrings.saveChanges,
        DataGridStrings.discardChanges
      ]) {
        final button = tester
            .widget<ElevatedButton>(find.widgetWithText(ElevatedButton, text));
        expect(button.onPressed != null, expected, reason: text);
      }
    }

    enabled(false);
    expect(
      tester.getCenter(find.byIcon(Icons.delete_forever)).dy,
      closeTo(tester.getCenter(find.text('Original')).dy, 1),
      reason: 'The delete icon stays vertically centered in the compact row',
    );
    bool actionEnabled(String text) =>
        tester
            .widget<ElevatedButton>(find.widgetWithText(ElevatedButton, text))
            .onPressed !=
        null;
    expect(actionEnabled('Selected rows'), isFalse);
    expect(actionEnabled('Whole grid'), isTrue);
    final checkedCount =
        find.textContaining('${DataGridStrings.checkedRows}:');
    expect(checkedCount, findsNothing);
    final selected = controller.stateManager.rows.single;
    controller.stateManager.setRowChecked(selected, true);
    await tester.pumpAndSettle();
    expect(actionEnabled('Selected rows'), isTrue);
    expect(find.textContaining('${DataGridStrings.checkedRows}: 1'),
        findsOneWidget);
    enabled(false); // Selection is not a data edit.
    canBulkEdit = false;
    controller.stateManager.notifyListeners();
    await tester.pumpAndSettle();
    expect(actionEnabled('Selected rows'), isFalse);
    canBulkEdit = true;
    controller.stateManager.setRowChecked(selected, false);
    await tester.pumpAndSettle();
    expect(actionEnabled('Selected rows'), isFalse);
    await tester.tap(find.byIcon(Icons.delete_forever));
    await tester.pumpAndSettle();
    enabled(true);
    await tester
        .tap(find.widgetWithText(ElevatedButton, CommonStrings.saveChanges));
    await tester.pumpAndSettle();
    expect(find.text(CommonStrings.confirmRemoval), findsOneWidget);
    expect(find.text('${DataGridStrings.items}: 1'), findsOneWidget);
    expect(find.widgetWithText(SelectableText, '1'), findsOneWidget);
    expect(find.widgetWithText(ElevatedButton, CommonStrings.delete),
        findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, CommonStrings.storno));
    await tester.pumpAndSettle();
    expect(controller.deletedRows, hasLength(1));
    await tester.tap(find.byIcon(Icons.delete_forever));
    await tester.pumpAndSettle();
    enabled(false);
    final row = controller.stateManager.rows.single;
    controller.stateManager.changeCellValue(row.cells['value']!, 'Changed');
    await tester.pumpAndSettle();
    enabled(true);
    await controller.reloadData();
    await tester.pumpAndSettle();
    enabled(false);
    await tester.tap(find.widgetWithText(ElevatedButton, CommonStrings.add));
    await tester.pumpAndSettle();
    enabled(true);
    await controller.reloadData();
    await tester.pumpAndSettle();
    enabled(false);
    var dirty = true;
    controller.htmlSave.registerActive('draft', () {}, isDirty: () => dirty);
    await tester.pumpAndSettle();
    enabled(true);
    dirty = false;
    controller.htmlSave.draftChanged();
    await tester.pumpAndSettle();
    enabled(false);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });
}
