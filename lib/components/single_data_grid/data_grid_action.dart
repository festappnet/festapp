import 'dart:async';
import 'package:material_ui/material_ui.dart';
import 'package:trina_grid/trina_grid.dart';
import 'package:fstapp/components/single_data_grid/single_data_grid_controller.dart';

class DataGridAction {
  String? name;
  final IconData? icon;
  FutureOr<void> Function(SingleDataGridController,
      [Future<void> Function()? originalAction])? action;
  bool Function()? isEnabled;
  final bool requiresSelection;
  final bool afterRowCount;
  DataGridAction(
      {this.action,
      this.name,
      this.icon,
      this.isEnabled,
      this.requiresSelection = false,
      this.afterRowCount = false});
}

class DataGridActionsController {
  bool Function()? isAddActionPossible;
  bool Function(TrinaRow)? canDeleteRow;
  bool Function()? areAllActionsEnabled;
  DataGridAction? saveAction;
  DataGridActionsController(
      {this.saveAction,
      this.areAllActionsEnabled,
      this.isAddActionPossible,
      this.canDeleteRow});
}
