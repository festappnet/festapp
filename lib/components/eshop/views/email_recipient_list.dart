import 'package:material_ui/material_ui.dart';

import '../buyer_email_strings.dart';

typedef EmailRecipient = ({String id, String address});

class EmailRecipientList extends StatefulWidget {
  const EmailRecipientList({
    super.key,
    required this.recipients,
    required this.selected,
    required this.enabled,
    required this.onChanged,
    this.displayName,
  });

  final List<EmailRecipient> recipients;
  final bool Function(EmailRecipient) selected;
  final bool enabled;
  final void Function(Iterable<EmailRecipient>, bool) onChanged;
  final String? Function(EmailRecipient)? displayName;

  @override
  State<EmailRecipientList> createState() => _EmailRecipientListState();
}

class _EmailRecipientListState extends State<EmailRecipientList> {
  final _scroll = ScrollController();
  String _query = '';

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final recipients = widget.recipients
        .where(
          (recipient) =>
              recipient.address.toLowerCase().contains(_query) ||
              widget.displayName
                      ?.call(recipient)
                      ?.toLowerCase()
                      .contains(_query) ==
                  true,
        )
        .toList(growable: false);
    final itemExtent = widget.displayName == null ? 52.0 : 64.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          enabled: widget.enabled,
          onChanged: (value) => setState(() {
            _query = value.trim().toLowerCase();
            if (_scroll.hasClients) _scroll.jumpTo(0);
          }),
          decoration: InputDecoration(
            prefixIcon: const Icon(Icons.search),
            labelText: BuyerEmailStrings.findRecipient,
          ),
        ),
        Wrap(
          children: [
            TextButton(
              onPressed:
                  widget.enabled &&
                      widget.recipients.any((r) => !widget.selected(r))
                  ? () => widget.onChanged(widget.recipients, true)
                  : null,
              child: Text(BuyerEmailStrings.selectAllRecipients),
            ),
            TextButton(
              onPressed:
                  widget.enabled && widget.recipients.any(widget.selected)
                  ? () => widget.onChanged(widget.recipients, false)
                  : null,
              child: Text(BuyerEmailStrings.excludeAllRecipients),
            ),
          ],
        ),
        if (recipients.isEmpty)
          Text(BuyerEmailStrings.noMatchingRecipients)
        else
          SizedBox(
            height: (recipients.length * itemExtent).clamp(
              itemExtent,
              4 * itemExtent,
            ),
            child: Scrollbar(
              controller: _scroll,
              child: ListView.builder(
                controller: _scroll,
                padding: EdgeInsets.zero,
                itemExtent: itemExtent,
                itemCount: recipients.length,
                itemBuilder: (context, index) {
                  final recipient = recipients[index];
                  final name = widget.displayName?.call(recipient);
                  return CheckboxListTile(
                    dense: true,
                    controlAffinity: ListTileControlAffinity.leading,
                    title: Text(name ?? recipient.address),
                    subtitle: name == null ? null : Text(recipient.address),
                    value: widget.selected(recipient),
                    onChanged: widget.enabled
                        ? (value) =>
                              widget.onChanged([recipient], value == true)
                        : null,
                  );
                },
              ),
            ),
          ),
      ],
    );
  }
}
