import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/inventory/db_spots.dart';
import 'package:fstapp/components/inventory/views/inventory_strings.dart';
import 'package:fstapp/components/forms/widgets_view/form_helper.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:material_ui/material_ui.dart';

class RoomSetupDialog extends StatefulWidget {
  final int poolId;
  final ValueChanged<String>? onOpenForm;

  const RoomSetupDialog({super.key, required this.poolId, this.onOpenForm});

  @override
  State<RoomSetupDialog> createState() => _RoomSetupDialogState();
}

class _RoomSetupDialogState extends State<RoomSetupDialog> {
  late Future<Map<String, dynamic>> _setup;
  int _cursor = 0;
  bool _saving = false;
  bool _failed = false;
  bool _changed = false;

  @override
  void initState() {
    super.initState();
    _setup = DbSpots.getRoomSetup(widget.poolId);
  }

  void _reload(int cursor) {
    setState(() {
      _cursor = cursor;
      _setup = DbSpots.getRoomSetup(widget.poolId, afterTicket: cursor);
    });
  }

  Future<void> _record(int ticket, String sex) async {
    setState(() {
      _saving = true;
      _failed = false;
    });
    try {
      await DbSpots.saveRoomTicketSex(widget.poolId, ticket, sex);
      if (!mounted) return;
      _changed = true;
      _reload(_cursor);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => AppAlertDialog(
        title: Text(InventoryStrings.roomSetup),
        onClose: () => Navigator.pop(context, _changed),
        dismissible: !_saving,
        scrollable: true,
        content: SizedBox(
          width: 540,
          child: FutureBuilder(
            future: _setup,
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const Center(child: CircularProgressIndicator());
              }
              if (snapshot.hasError) {
                return TextButton(
                  onPressed: () => _reload(_cursor),
                  child: Text(InventoryStrings.roomCheckFailed),
                );
              }

              final data = snapshot.requireData;
              final people = (data['people'] as List).cast<Map>();
              final forms = (data['forms'] as List).cast<Map>();
              final canEdit = RightsService.canUpdateOrders();
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(InventoryStrings.roomSetupForms),
                  for (final form in forms)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: form['link'] is String && widget.onOpenForm != null
                          ? TextButton(
                              onPressed: _saving ? null : () {
                                Navigator.pop(context, _changed);
                                widget.onOpenForm!(form['link'] as String);
                              },
                              child: Text(form['title']?.toString() ?? '#${form['id']}'),
                            )
                          : Text(form['title']?.toString() ?? '#${form['id']}'),
                    ),
                  if (forms.isEmpty) Text(InventoryStrings.roomSetupComplete),
                  const SizedBox(height: 16),
                  Text(InventoryStrings.roomSetupPeople),
                  Text(InventoryStrings.roomSetupPeopleHelp),
                  if (_failed)
                    Semantics(
                      liveRegion: true,
                      child: Text(InventoryStrings.roomSetupSaveFailed),
                    ),
                  for (final person in people)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        person['symbol']?.toString() ??
                            person['orderSymbol']?.toString() ??
                            '#${person['id']}',
                      ),
                      subtitle: Text(
                        (person['contexts'] as List)
                            .whereType<String>()
                            .join(', '),
                      ),
                      trailing: canEdit
                          ? PopupMenuButton<String>(
                              enabled: !_saving,
                              tooltip: InventoryStrings.roomSetupRecord,
                              onSelected: (sex) =>
                                  _record(person['id'] as int, sex),
                              itemBuilder: (_) => [
                                PopupMenuItem(
                                    value: 'male',
                                    child: Text(FormHelper.maleLabel())),
                                PopupMenuItem(
                                    value: 'female',
                                    child: Text(FormHelper.femaleLabel())),
                              ],
                            )
                          : null,
                    ),
                  if (people.isEmpty)
                    Text(InventoryStrings.roomSetupComplete),
                  if (people.length == 40)
                    TextButton(
                      onPressed: () => _reload(people.last['id'] as int),
                      child: Text(InventoryStrings.roomSetupMore),
                    ),
                  if (_cursor != 0)
                    TextButton(
                      onPressed: () => _reload(0),
                      child: Text(InventoryStrings.roomSetupFirst),
                    ),
                ],
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => Navigator.pop(context, _changed),
            child: Text(CommonStrings.close),
          ),
        ],
      );
}
