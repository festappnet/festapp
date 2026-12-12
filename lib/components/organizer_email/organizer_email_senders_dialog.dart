import 'package:easy_localization/easy_localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../widgets/app_dialog.dart';

String organizerSenderText(String key) => 'OrganizerEmailSender.$key'.tr();

Future<void> showOrganizerEmailSenders(BuildContext context, int unitId) =>
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => OrganizerEmailSendersDialog(unitId: unitId),
    );

class OrganizerEmailSendersDialog extends StatefulWidget {
  const OrganizerEmailSendersDialog({required this.unitId, super.key});
  final int unitId;

  @override
  State<OrganizerEmailSendersDialog> createState() =>
      _OrganizerEmailSendersDialogState();
}

class _OrganizerEmailSendersDialogState
    extends State<OrganizerEmailSendersDialog> {
  final _address = TextEditingController();
  Map<String, dynamic>? _data;
  String? _error;
  final _verificationStatus = <String, String>{};
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _run('list');
  }

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  Future<void> _run(
    String action, [
    Map<String, dynamic> input = const {},
  ]) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (action == 'verify') {
        final senderId = input['senderId'] as String;
        final check = await Supabase.instance.client.functions.invoke(
          'organizer-email-sender',
          body: {'unitId': widget.unitId, 'senderId': senderId},
        );
        final status = (check.data as Map)['status'] as String?;
        final key = switch (status) {
          'txt_pending' => 'txtPending',
          'dkim_pending' => 'dkimPending',
          'domain_in_use' => 'domainInUse',
          'verified' => 'verified',
          _ => 'error',
        };
        if (!mounted) return;
        setState(() => _verificationStatus[senderId] = key);
      }
      final result = await Supabase.instance.client.rpc<Map<String, dynamic>>(
        'manage_organizer_email_senders',
        params: {
          'p_unit': widget.unitId,
          'p_action': action == 'verify' ? 'list' : action,
          'p_input': input,
        },
      );
      if (!mounted) return;
      setState(() {
        _data = result;
        if (action == 'request') _address.clear();
      });
    } on PostgrestException catch (error) {
      final key = switch (error.message) {
        'organizer_email_verification_required' => 'verificationRequired',
        'organizer_email_invalid_sender' => 'invalidAddress',
        'organizer_email_sender_limit' => 'addressLimit',
        _ => 'error',
      };
      if (mounted) setState(() => _error = organizerSenderText(key));
    } catch (_) {
      if (mounted) setState(() => _error = organizerSenderText('error'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final senders = (_data?['senders'] as List? ?? []).cast<Map>();
    final canConfigure = _data?['verified'] == true && !_busy;
    final orderSender = _data?['orderSenderId'] as String?;
    final verifiedSenders = senders.where(
      (sender) => sender['verified'] == true,
    );
    return AppAlertDialog(
      title: Text(organizerSenderText('title')),
      onClose: () => Navigator.pop(context),
      dismissible: !_busy,
      content: SizedBox(
        width: 580,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_busy) const LinearProgressIndicator(),
              if (_error != null)
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              if (_data != null && _data!['verified'] != true)
                Text(organizerSenderText('verificationRequired')),
              const SizedBox(height: 12),
              TextField(
                controller: _address,
                enabled: canConfigure,
                keyboardType: TextInputType.emailAddress,
                decoration: InputDecoration(
                  labelText: organizerSenderText('address'),
                ),
              ),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton(
                  onPressed: canConfigure
                      ? () => _run('request', {'address': _address.text.trim()})
                      : null,
                  child: Text(organizerSenderText('add')),
                ),
              ),
              if (_data != null)
                InputDecorator(
                  decoration: InputDecoration(
                    labelText: organizerSenderText('orderDefault'),
                  ),
                  child: DropdownButton<String>(
                    isExpanded: true,
                    value:
                        verifiedSenders.any(
                          (sender) => sender['id'] == orderSender,
                        )
                        ? orderSender
                        : null,
                    hint: Text(organizerSenderText('platform')),
                    onChanged: _busy
                        ? null
                        : (value) {
                            if (value == null || canConfigure) {
                              _run('order_default', {'senderId': value});
                            }
                          },
                    items: [
                      DropdownMenuItem(
                        value: null,
                        child: Text(organizerSenderText('platform')),
                      ),
                      for (final sender in verifiedSenders)
                        DropdownMenuItem(
                          value: sender['id'] as String,
                          enabled: canConfigure,
                          child: Text(sender['address'] as String),
                        ),
                    ],
                  ),
                ),
              for (final sender in senders) ...[
                const Divider(),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(sender['address'] as String),
                  subtitle: sender['verified'] == true
                      ? Text(organizerSenderText('verified'))
                      : SelectableText(
                          [
                            organizerSenderText(
                              _verificationStatus[sender['id']] ??
                                  ((sender['dkimRecords'] as List? ?? [])
                                          .isEmpty
                                      ? 'txtPending'
                                      : 'dkimPending'),
                            ),
                            "TXT ${sender['dnsName']}\n${sender['dnsValue']}",
                            for (final record
                                in (sender['dkimRecords'] as List? ?? []))
                              "CNAME ${record['name']}\n${record['value']}",
                          ].join('\n'),
                        ),
                  trailing: IconButton(
                    tooltip: organizerSenderText('remove'),
                    icon: const Icon(Icons.delete_outline),
                    onPressed: _busy
                        ? null
                        : () => _run('disable', {'senderId': sender['id']}),
                  ),
                ),
                if (sender['verified'] != true)
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton(
                      onPressed: canConfigure
                          ? () => _run('verify', {'senderId': sender['id']})
                          : null,
                      child: Text(organizerSenderText('verifyDns')),
                    ),
                  ),
                if (sender['verified'] == true)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(organizerSenderText('newsletter')),
                    value: sender['allowNewsletter'] == true,
                    onChanged:
                        _busy ||
                            (!canConfigure && sender['allowNewsletter'] != true)
                        ? null
                        : (enabled) => _run('newsletter', {
                            'senderId': sender['id'],
                            'enabled': enabled,
                          }),
                  ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => _run('list'),
          child: Text(organizerSenderText('refresh')),
        ),
      ],
    );
  }
}
