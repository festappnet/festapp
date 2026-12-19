import 'package:fstapp/services/locale_date_time.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../email_delivery/email_delivery_strings.dart';
import '../../email_templates/db_email_templates.dart';
import '../../email_templates/email_composition_editor.dart';
import '../buyer_email_strings.dart';

class BuyerEmailHistoryDetail extends StatefulWidget {
  const BuyerEmailHistoryDetail({
    super.key,
    required this.createdAt,
    required this.allowed,
    required this.load,
    required this.refreshRights,
  });

  final String createdAt;
  final bool Function() allowed;
  final Future<Map<String, dynamic>> Function() load;
  final Future<void> Function() refreshRights;

  @override
  State<BuyerEmailHistoryDetail> createState() =>
      _BuyerEmailHistoryDetailState();
}

class _BuyerEmailHistoryDetailState extends State<BuyerEmailHistoryDetail> {
  Map<String, dynamic>? _detail;
  String? _error;
  final _search = TextEditingController();
  bool _loading = false;
  bool _denied = false;

  bool get _allowed => !_denied && widget.allowed();

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_loading || !_allowed) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final detail = await widget.load();
      if (mounted && _allowed) setState(() => _detail = detail);
    } on FunctionException catch (error) {
      if (!mounted) return;
      final denied = error.status == 401 || error.status == 403;
      setState(() {
        _denied = denied;
        if (denied || error.status == 404) _detail = null;
        _error = BuyerEmailStrings.error;
      });
      if (denied) await widget.refreshRights();
    } catch (_) {
      if (mounted) setState(() => _error = BuyerEmailStrings.error);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final locale = Localizations.localeOf(context).toLanguageTag();
    final detail = _allowed ? _detail : null;
    final message = detail?['message'] as Map?;
    final bannerUrl = message?['bannerUrl'] as String?;
    final recipients = (detail?['recipients'] as List?)?.cast<Map>() ?? [];
    final query = _search.text.trim().toLowerCase();
    final matching = recipients
        .where(
          (recipient) =>
              (recipient['address'] as String).toLowerCase().contains(query),
        )
        .toList();
    return AppAlertDialog(
      title: Text(BuyerEmailStrings.historyDetail),
      content: SizedBox(
        width: 580,
        height: 560,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_loading) const LinearProgressIndicator(),
            if (!_allowed)
              Text(BuyerEmailStrings.denied)
            else if (_error case final error?)
              Text(error),
            if (detail != null)
              Expanded(
                child: ListView.builder(
                  itemCount: 1 + matching.length,
                  itemBuilder: (context, index) {
                    if (index > 0) {
                      final recipient = matching[index - 1];
                      final state = EmailDeliveryStrings.state(
                        recipient['state'] as String,
                      );
                      final at = LocaleDateTime.instant(
                        recipient['stateAt'],
                        locale,
                      );
                      return ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: SelectableText(recipient['address'] as String),
                        subtitle: Text(at.isEmpty ? state : '$state · $at'),
                      );
                    }
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(LocaleDateTime.instant(widget.createdAt, locale)),
                        const SizedBox(height: 12),
                        Text(
                          BuyerEmailStrings.sentMessage,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        if (message == null)
                          Text(BuyerEmailStrings.sentMessageUnavailable)
                        else
                          EmailCompositionPreview(
                            message: message,
                            imageSources: {
                              if (bannerUrl != null &&
                                  EmailAuthoringContext.isCanonicalBanner(
                                    bannerUrl,
                                  ))
                                bannerUrl,
                            },
                          ),
                        const Divider(),
                        Text(
                          BuyerEmailStrings.recipients(detail['total'] as int),
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        if (recipients.isEmpty)
                          Text(BuyerEmailStrings.historyRecipientsUnavailable)
                        else ...[
                          const SizedBox(height: 8),
                          TextField(
                            controller: _search,
                            decoration: InputDecoration(
                              prefixIcon: const Icon(Icons.search),
                              labelText: BuyerEmailStrings.findRecipient,
                            ),
                            onChanged: (_) => setState(() {}),
                          ),
                          if (matching.isEmpty)
                            Text(BuyerEmailStrings.noMatchingRecipients),
                        ],
                      ],
                    );
                  },
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton.icon(
          onPressed: _allowed && !_loading ? _refresh : null,
          icon: const Icon(Icons.refresh),
          label: Text(BuyerEmailStrings.refresh),
        ),
      ],
    );
  }
}
