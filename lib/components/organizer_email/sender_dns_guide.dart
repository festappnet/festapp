import 'package:material_ui/material_ui.dart';

import '../../services/launch_url_service.dart';
import '../_shared/common_strings.dart';
import '../_shared/copy_button.dart';
import 'organizer_email_sender_strings.dart';

typedef _DnsRecord = ({String type, String name, String value});

List<_DnsRecord> _records(Map sender) => [
  (
    type: 'TXT',
    name: sender['dnsName'] as String,
    value: sender['dnsValue'] as String,
  ),
  for (final record in sender['dkimRecords'] as List? ?? const [])
    (
      type: 'CNAME',
      name: record['name'] as String,
      value: record['value'] as String,
    ),
];

String _domain(Map sender) => (sender['address'] as String).split('@').last;

String senderDnsInstructions(Map sender) {
  final records = _records(sender);
  return [
    organizerSenderText('dnsRequest', args: [_domain(sender)]),
    organizerSenderText(records.length == 1 ? 'dnsFirst' : 'dnsNext'),
    for (final record in records)
      '${CommonStrings.type}: ${record.type}\n'
          '${organizerSenderText('dnsName')}: ${record.name}\n'
          '${organizerSenderText('dnsValue')}: ${record.value}',
    organizerSenderText('dnsHint'),
  ].join('\n\n');
}

Uri senderDnsDraft(Map sender) {
  final subject = organizerSenderText('dnsSubject', args: [_domain(sender)]);
  final body = senderDnsInstructions(sender).replaceAll('\n', '\r\n');
  return Uri(
    scheme: 'mailto',
    query:
        'subject=${Uri.encodeComponent(subject)}&body=${Uri.encodeComponent(body)}',
  );
}

class SenderDnsGuide extends StatelessWidget {
  const SenderDnsGuide({
    super.key,
    required this.sender,
    this.openDraft = LaunchUrlService.openExternalUrl,
  });

  final Map sender;
  final Future<bool> Function(String) openDraft;

  Future<void> _email(BuildContext context) async {
    try {
      if (await openDraft(senderDnsDraft(sender).toString())) return;
    } catch (_) {
      // Some platforms throw when there is no registered mail client.
    }
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(organizerSenderText('dnsMailFailed'))),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final records = _records(sender);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            CopyButton(
              key: const ValueKey('dns-copy-all'),
              value: senderDnsInstructions(sender),
              primaryLabel: organizerSenderText('dnsCopyAll'),
            ),
            OutlinedButton.icon(
              key: const ValueKey('dns-email'),
              onPressed: () => _email(context),
              icon: const Icon(Icons.mail_outline, size: 18),
              label: Text(organizerSenderText('dnsEmail')),
            ),
          ],
        ),
        for (final (index, record) in records.indexed)
          Container(
            margin: const EdgeInsets.only(top: 8),
            padding: const EdgeInsetsDirectional.fromSTEB(12, 10, 4, 6),
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  index == 0 ? record.type : '${record.type} $index',
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: theme.colorScheme.primary,
                  ),
                ),
                _field(
                  context,
                  organizerSenderText('dnsName'),
                  record.name,
                  'name-$index',
                ),
                _field(
                  context,
                  organizerSenderText('dnsValue'),
                  record.value,
                  'value-$index',
                ),
              ],
            ),
          ),
        const SizedBox(height: 8),
        Text(organizerSenderText('dnsHint'), style: theme.textTheme.bodySmall),
      ],
    );
  }

  Widget _field(BuildContext context, String label, String value, String id) {
    final text = Theme.of(context).textTheme;
    return Row(
      children: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: text.labelSmall),
                SelectableText(
                  value,
                  style: text.bodyMedium?.copyWith(fontFamily: 'monospace'),
                ),
              ],
            ),
          ),
        ),
        Semantics(
          label: label,
          child: SizedBox.square(
            dimension: 48,
            child: CopyButton(key: ValueKey('dns-copy-$id'), value: value),
          ),
        ),
      ],
    );
  }
}
