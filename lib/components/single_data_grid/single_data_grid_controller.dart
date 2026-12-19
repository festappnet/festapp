import 'package:fstapp/data_services/rights_service.dart';

import 'dart:async';

import 'package:fstapp/components/html/rich_html_editor_controller.dart';

import 'dart:convert';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:intl/intl.dart';
import 'package:trina_grid/trina_grid.dart';

import 'pluto_abstract.dart';
import 'data_grid_action.dart';

import 'package:file_saver/file_saver.dart';

enum DataGridFirstColumn {
  none,
  delete,
  deleteAndDuplicate,
  deleteAndCheck,
  check,
}

/// Options for CSV export.
class ExportOptions {
  final bool visible;
  final String fileName;

  ExportOptions({this.visible = true, required this.fileName});
}

class SingleDataGridController<T extends ITrinaRowModel> {
  HtmlSaveCoordinator? _htmlSave;
  HtmlSaveCoordinator get htmlSave => _htmlSave ??= HtmlSaveCoordinator();
  void disposeHtml() {
    _htmlSave?.dispose();
    _htmlSave = null;
  }

  Future<void> prepareHtmlRows() => htmlSave.prepareWhere(
    (identity) => {
      ...updatedRows,
      ...newRows,
    }.any((row) => row.key == identity.entity && !deletedRows.contains(row)),
  );
  final ValueNotifier<int> reloadGeneration = ValueNotifier(0);
  ValueNotifier<Key> refreshKeyNotifier = ValueNotifier(UniqueKey());

  bool _isGridLoaded = false;
  Completer<bool>? _pendingReady;
  bool get isGridLoaded => _isGridLoaded;
  set isGridLoaded(bool value) {
    _isGridLoaded = value;
    _pendingReady?.complete(value);
    _pendingReady = null;
  }

  /// Native grid readiness, including disposal; independent of render speed.
  Future<bool> get whenLoaded => _isGridLoaded
      ? Future.value(true)
      : (_pendingReady ??= Completer<bool>()).future;
  bool _autoRefreshing = false;
  final bool refreshOnTabActivation;
  late TrinaGridStateManager stateManager;
  bool get hasUnsavedChanges => hasPendingChanges || _isEditingCell;

  bool get _isEditingCell => isGridLoaded && stateManager.isEditing;

  bool get hasDraftEdits {
    if (hasPendingChanges) return true;
    if (!_isEditingCell) return false;
    final editor = stateManager.textEditingController;
    final cell = stateManager.currentCell;
    final column = stateManager.currentColumn;
    return editor != null &&
        cell != null &&
        column != null &&
        editor.text != column.formattedValueForDisplayInEditing(cell.value);
  }

  // A popup can still be active without an exposed text buffer.
  bool get _blocksRefresh =>
      hasDraftEdits ||
      (_isEditingCell && stateManager.textEditingController == null);

  /// Fetch first, then recheck drafts: edits can start while awaiting the server.
  Future<bool> reloadIfClean({bool Function()? canApply}) async {
    if (_autoRefreshing || !isGridLoaded || _blocksRefresh) return false;
    _autoRefreshing = true;
    try {
      final data = await loadData();
      if (!context.mounted ||
          !isGridLoaded ||
          _blocksRefresh ||
          (canApply != null && !canApply())) {
        return false;
      }
      final horizontal = stateManager.scroll.horizontalOffset;
      final vertical = stateManager.scroll.verticalOffset;
      final sorted = stateManager.columns
          .where((c) => !c.sort.isNone)
          .firstOrNull;
      final checkedIds = visibleCheckedRows
          .map((row) => fromPlutoJson(row.toJson()).id)
          .whereType<Object>()
          .toSet();
      final selectedIds = stateManager.currentSelectingRows
          .map((row) => fromPlutoJson(row.toJson()).id)
          .whereType<Object>()
          .toSet();
      rows = data.map((item) {
        final row = item.toTrinaRow(context);
        row.cells[firstColumnTypeId] = TrinaCell(value: 'delete');
        row.setChecked(checkedIds.contains(item.id));
        return row;
      }).toList();
      applyDataToGrid();
      if (sorted != null) {
        if (sorted.sort.isAscending) {
          stateManager.sortAscending(sorted);
        } else {
          stateManager.sortDescending(sorted);
        }
      }
      if (stateManager.selectingMode.isRow) {
        stateManager.clearCurrentSelecting(notify: false);
        final visible = stateManager.refRows.filterOrOriginalList;
        for (var i = 0; i < visible.length; i++) {
          if (selectedIds.contains(fromPlutoJson(visible[i].toJson()).id)) {
            stateManager.toggleSelectingRow(i, notify: false);
          }
        }
        stateManager.notifyListeners();
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!context.mounted || !isGridLoaded) return;
        stateManager.scroll.horizontal?.jumpTo(
          horizontal.clamp(0, stateManager.scroll.maxScrollHorizontal),
        );
        stateManager.scroll.vertical?.jumpTo(
          vertical.clamp(0, stateManager.scroll.maxScrollVertical),
        );
      });
      return true;
    } finally {
      _autoRefreshing = false;
    }
  }

  Set<TrinaRow> updatedRows = {};
  Set<TrinaRow> deletedRows = {};
  Set<TrinaRow> newRows = {};
  bool get hasPendingChanges =>
      updatedRows.isNotEmpty ||
      deletedRows.isNotEmpty ||
      newRows.isNotEmpty ||
      (_htmlSave?.hasDraft ?? false);
  List<TrinaRow> rows = [];
  List<TrinaColumn> columns = [];
  final Future<List<T>> Function() loadData;

  /// Opt-in activation from a double click on a non-editable data cell.
  final void Function(T)? onRowActivate;
  final ValueNotifier<Object?> activeDetailRowId = ValueNotifier<Object?>(null);
  bool isDetailRow(TrinaRow row) =>
      activeDetailRowId.value != null &&
      // Grid projections may name their ID differently from the SQL column.
      fromPlutoJson(row.toJson()).id == activeDetailRowId.value;
  StreamSubscription<TrinaGridEvent>? _activationSubscription;
  void attachRowActivation() {
    _activationSubscription?.cancel();
    if (onRowActivate == null) return;
    _activationSubscription = stateManager.eventManager?.listener((event) {
      if (event is! TrinaGridCellGestureEvent ||
          event.gestureType != TrinaGridGestureType.onDoubleTap ||
          event.column.field == firstColumnTypeId ||
          !event.column.readOnly ||
          stateManager.keyPressed.ctrl ||
          stateManager.keyPressed.shift ||
          stateManager.isSelecting)
        return;
      final rows = stateManager.refRows.filterOrOriginalList;
      if (event.rowIdx >= 0 && event.rowIdx < rows.length)
        onRowActivate!(fromPlutoJson(rows[event.rowIdx].toJson()));
    });
  }

  void detachRowActivation() {
    _activationSubscription?.cancel();
    _activationSubscription = null;
  }

  final DataGridFirstColumn firstColumnType;
  final String idColumn;
  final T Function(Map<String, dynamic>) fromPlutoJson;
  final T Function()? getNewObject;
  final T Function(T)? copyObject;
  final BuildContext context;

  /// Confirms a deletion batch and returns its executor; null cancels the save.
  final Future<Future<void> Function(T)?> Function(BuildContext, List<T>)?
  prepareDeletion;
  final DataGridActionsController? actionsExtended;
  final List<DataGridAction>? headerChildren;
  final ExportOptions? exportOptions;
  final bool Function(TrinaRow)? additionalRowPredicate;
  final Widget Function(BuildContext, SingleDataGridController<T>)?
  headerFilterBuilder;
  bool additionalFilterEnabled;
  int additionalFilterCount = 0;
  StreamSubscription<TrinaGridEvent>? _filterSubscription;
  bool _applyingFilter = false;

  Iterable<TrinaRow> get visibleCheckedRows => stateManager
      .refRows
      .filterOrOriginalList
      .where((row) => row.checked == true);

  void attachRowFilter() {
    detachRowFilter();
    if (additionalRowPredicate == null) return;
    stateManager.setFilterOnlyEvent(true);
    _filterSubscription = stateManager.eventManager!.listener((event) {
      if (event is TrinaGridSetColumnFilterEvent) {
        stateManager.setFilterRows(event.filterRows);
        applyRowFilter();
      }
    });
  }

  void detachRowFilter() {
    _filterSubscription?.cancel();
    _filterSubscription = null;
  }

  void toggleAdditionalFilter(bool enabled) {
    additionalFilterEnabled = enabled;
    applyRowFilter(recount: false);
  }

  // Call only for data/native-filter changes, never hover/selection notifications.
  void applyRowFilter({bool recount = true}) {
    final predicate = additionalRowPredicate;
    if (predicate == null || !isGridLoaded || _applyingFilter) return;
    _applyingFilter = true;
    try {
      final native = FilterHelper.convertRowsToFilter(
        stateManager.filterRows,
        stateManager.refColumns.where((c) => c.enableFilterMenuItem).toList(),
      );
      if (recount) {
        additionalFilterCount = stateManager.refRows.originalList
            .where((row) => (native?.call(row) ?? true) && predicate(row))
            .length;
      }
      stateManager.refRows.setFilter(
        (row) =>
            (native?.call(row) ?? true) &&
            (!additionalFilterEnabled || predicate(row)),
      );
      final visible = stateManager.refRows.filterOrOriginalList.toSet();
      for (final row in stateManager.refRows.originalList) {
        if (row.checked == true && !visible.contains(row)) {
          row.setChecked(false);
        }
      }
      stateManager.notifyListeners();
    } finally {
      _applyingFilter = false;
    }
  }

  /// Localized plain-text explanations, keyed by column field.
  final Map<String, String> columnHelp;

  bool get isDemoReadOnly => RightsService.isDemoReadOnly;
  String firstColumnTypeId = "delete0";

  SingleDataGridController({
    required this.context,
    required this.loadData,
    required this.fromPlutoJson,
    required this.firstColumnType,
    required this.idColumn,
    required this.columns,
    this.refreshOnTabActivation = true,
    this.onRowActivate,
    this.headerChildren,
    this.actionsExtended,
    this.prepareDeletion,
    this.getNewObject,
    this.copyObject,
    this.exportOptions,
    this.additionalRowPredicate,
    this.additionalFilterEnabled = false,
    this.headerFilterBuilder,
    Map<String, String> columnHelp = const {},
  }) : columnHelp = Map.unmodifiable(columnHelp);

  String getCsvSeparator(Locale locale) {
    final format = NumberFormat.decimalPattern(locale.toString());
    return (format.symbols.DECIMAL_SEP == ',') ? ';' : ',';
  }

  Future<void> downloadCsv(BuildContext context) async {
    final locale = Localizations.localeOf(context);
    final separator = getCsvSeparator(locale);

    final csvExport = TrinaGridExportCsv();
    final String csvData = await csvExport.export(
      stateManager: stateManager,
      includeHeaders: true,
      ignoreFixedRows: false,
      separator: separator,
    );

    // Add BOM (Byte Order Mark) to ensure proper UTF-8 recognition
    final List<int> dataBytes = [0xEF, 0xBB, 0xBF, ...utf8.encode(csvData)];

    // Save CSV file using FileSaver with correct encoding
    await FileSaver.instance.saveFile(
      name: exportOptions?.fileName ?? 'grid-export',
      bytes: Uint8List.fromList(dataBytes),
      fileExtension: 'csv',
      mimeType: MimeType.csv,
    );
  }

  /// Loads data and stores it in [rows] without modifying the grid.
  Future<void> loadDataOnly() async {
    var defaultRow = {firstColumnTypeId: TrinaCell(value: "delete")};
    final dataList = await loadData();
    var rowList = dataList.map((i) => i.toTrinaRow(context)).toList();
    for (var element in rowList) {
      element.cells.addAll(defaultRow);
    }
    rows = rowList;
    // Clear tracking sets.
    deletedRows.clear();
    newRows.clear();
    updatedRows.clear();
  }

  /// Applies [rows] to the grid and inserts the first column if needed.
  void applyDataToGrid() async {
    if (isDemoReadOnly) {
      for (final column in columns) {
        column.readOnly = true;
      }
    }
    final sorted = additionalRowPredicate == null
        ? null
        : stateManager.columns.where((c) => !c.sort.isNone).firstOrNull;
    htmlSave.clearBindings();
    stateManager.removeAllRows();
    stateManager.appendRows(rows);
    if (sorted != null) {
      if (sorted.sort.isAscending) {
        stateManager.sortAscending(sorted);
      } else {
        stateManager.sortDescending(sorted);
      }
    }

    if (additionalRowPredicate != null) {
      applyRowFilter();
    } else if (stateManager.hasFilter) {
      stateManager.setFilterWithFilterRows(stateManager.filterRows);
    }

    if (stateManager.columns.isNotEmpty &&
        stateManager.columns.first.field != firstColumnTypeId &&
        firstColumnType != DataGridFirstColumn.none) {
      var firstColumn = TrinaColumn(
        title: "",
        field: firstColumnTypeId,
        type: TrinaColumnType.text(),
        readOnly: true,
        enableFilterMenuItem: false,
        enableSorting: false,
        enableDropToResize: false,
        enableColumnDrag: false,
        enableContextMenu: false,
        enableRowChecked:
            firstColumnType == DataGridFirstColumn.deleteAndCheck ||
            firstColumnType == DataGridFirstColumn.check,
        cellPadding: EdgeInsets.zero,
        width:
            (firstColumnType == DataGridFirstColumn.delete ||
                firstColumnType == DataGridFirstColumn.check)
            ? 50
            : 100,
        renderer: (rendererContext) {
          if (isDemoReadOnly) return const SizedBox.shrink();
          List<Widget> rowChildren = [];
          if (firstColumnType != DataGridFirstColumn.check) {
            rowChildren.add(
              IconButton(
                onPressed:
                    (actionsExtended?.canDeleteRow?.call(rendererContext.row) ??
                        true)
                    ? () async {
                        var row = rendererContext.row;
                        if (deletedRows.contains(row)) {
                          deletedRows.remove(row);
                        } else if (newRows.contains(row)) {
                          newRows.remove(row);
                          rendererContext.stateManager.removeRows([row]);
                        } else {
                          deletedRows.add(row);
                        }
                        row.setState(TrinaRowState.updated);
                        applyRowFilter();
                        rendererContext.stateManager.notifyListeners();
                      }
                    : null,
                icon: const Icon(Icons.delete_forever),
              ),
            );
          }
          if (firstColumnType == DataGridFirstColumn.deleteAndDuplicate) {
            rowChildren.add(
              IconButton(
                onPressed: () async {
                  var originRow = rendererContext.row;
                  var newRow = rendererContext.stateManager.getNewRows()[0];
                  if (copyObject != null) {
                    newRow = copyObject!(fromPlutoJson(originRow.toJson()))
                        .toTrinaRow(context);
                    var defaultRow = {
                      firstColumnTypeId: TrinaCell(value: "delete"),
                    };
                    newRow.cells.addAll(defaultRow);
                  } else {
                    var readOnlyColumns = rendererContext.stateManager.columns
                        .where((element) => element.readOnly)
                        .map((e) => e.field)
                        .toList();
                    for (var c in originRow.cells.entries) {
                      if (readOnlyColumns.contains(c.key)) continue;
                      newRow.cells[c.key]?.value =
                          originRow.cells[c.key]?.value;
                    }
                  }

                  var currentIndex = rendererContext.stateManager.rows.indexOf(
                    originRow,
                  );
                  rendererContext.stateManager.insertRows(currentIndex + 1, [
                    newRow,
                  ]);
                  newRows.add(newRow);
                  applyRowFilter();
                  rendererContext.stateManager.notifyListeners();
                },
                icon: const Icon(Icons.add),
              ),
            );
          }
          return IconButtonTheme(
            data: IconButtonThemeData(
              style: IconButton.styleFrom(
                foregroundColor:
                    rendererContext.stateManager.style.cellTextStyle.color,
                minimumSize: const Size.square(32),
                maximumSize: const Size.square(32),
                padding: EdgeInsets.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: rowChildren,
            ),
          );
        },
      );
      stateManager.insertColumns(0, [firstColumn]);
    }
  }

  /// Reloads the data from the source and applies it to the grid.
  Future<void> reloadData() async {
    await loadDataOnly();
    applyDataToGrid();
    reloadGeneration.value++;
  }

  /// Force-reloads the entire datagrid by updating the key and reloading data.
  Future<void> forceReload() async {
    await loadDataOnly();
    refreshKeyNotifier.value = UniqueKey();
    reloadGeneration.value++;
  }
}
