import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../widgets/app_dialog.dart';
import 'organizer_email_sender_strings.dart';
import 'sender_dns_guide.dart';

export 'organizer_email_sender_strings.dart';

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

  Widget _senderCard(Map sender, bool canConfigure) {
    final verified = sender['verified'] == true;
    final id = sender['id'] as String;
    final records = sender['dkimRecords'] as List? ?? [];
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(sender['address'] as String),
              subtitle: Text(
                organizerSenderText(
                  verified
                      ? 'verified'
                      : _verificationStatus[id] ??
                            (records.isEmpty ? 'txtPending' : 'dkimPending'),
                ),
              ),
              trailing: IconButton(
                tooltip: organizerSenderText('remove'),
                icon: const Icon(Icons.delete_outline),
                onPressed: _busy
                    ? null
                    : () => _run('disable', {'senderId': id}),
              ),
            ),
            if (verified) ...[
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(organizerSenderText('newsletter')),
                value: sender['allowNewsletter'] == true,
                onChanged:
                    _busy ||
                        (!canConfigure && sender['allowNewsletter'] != true)
                    ? null
                    : (enabled) => _run('newsletter', {
                        'senderId': id,
                        'enabled': enabled,
                      }),
              ),
              if (records.isNotEmpty &&
                  sender['dnsName'] is String &&
                  sender['dnsValue'] is String)
                ExpansionTile(
                  key: ValueKey('sender-dns-$id'),
                  tilePadding: EdgeInsets.zero,
                  title: Text(organizerSenderText('dnsRecords')),
                  children: [
                    SenderDnsGuide(sender: sender),
                    const SizedBox(height: 8),
                  ],
                ),
            ] else ...[
              SenderDnsGuide(sender: sender),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton(
                  onPressed: canConfigure
                      ? () => _run('verify', {'senderId': id})
                      : null,
                  child: Text(organizerSenderText('verifyDns')),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final senders = (_data?['senders'] as List? ?? []).cast<Map>();
    final canConfigure = _data?['verified'] == true && !_busy;
    final orderSender = _data?['orderSenderId'] as String?;
    final verifiedSenders = senders.where(
      (sender) => sender['verified'] == true,
    );
    final colors = Theme.of(context).colorScheme;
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
              if (_error case final error?)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(error, style: TextStyle(color: colors.error)),
                ),
              if (_data != null) ...[
                if (_data!['verified'] != true)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(organizerSenderText('verificationRequired')),
                  ),
                Text(
                  organizerSenderText('orderDefault'),
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                const SizedBox(height: 8),
                InputDecorator(
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      isExpanded: true,
                      isDense: true,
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
                            child: Text(
                              sender['address'] as String,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                Text(
                  organizerSenderText('customSenders'),
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 8),
                if (senders.isEmpty)
                  Text(organizerSenderText('noCustomSenders')),
                for (final sender in senders) _senderCard(sender, canConfigure),
                if (_data!['verified'] == true) ...[
                  const SizedBox(height: 16),
                  TextField(
                    controller: _address,
                    enabled: canConfigure,
                    onChanged: (_) => setState(() {}),
                    keyboardType: TextInputType.emailAddress,
                    decoration: InputDecoration(
                      border: const OutlineInputBorder(),
                      labelText: organizerSenderText('address'),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: OutlinedButton.icon(
                      onPressed: canConfigure && _address.text.trim().isNotEmpty
                          ? () => _run('request', {
                              'address': _address.text.trim(),
                            })
                          : null,
                      icon: const Icon(Icons.add),
                      label: Text(organizerSenderText('add')),
                    ),
                  ),
                ],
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
