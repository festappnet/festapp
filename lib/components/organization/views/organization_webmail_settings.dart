import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/components/organization/db_organizations.dart';
import 'package:fstapp/components/organization/organization_webmail_copy.g.dart';
import 'package:fstapp/services/webmail_browser.dart';
import 'package:fstapp/services/webmail_color_mode.dart';
import 'package:material_ui/material_ui.dart';

class OrganizationWebmailSettings extends StatefulWidget {
  final int organizationId;

  const OrganizationWebmailSettings({super.key, required this.organizationId});

  @override
  State<OrganizationWebmailSettings> createState() =>
      _OrganizationWebmailSettingsState();
}

class _OrganizationWebmailSettingsState
    extends State<OrganizationWebmailSettings> {
  Map<String, dynamic>? _settings;
  bool? get _enabled => _settings?['enabled'] as bool?;
  final _budget = TextEditingController();
  bool _invalid = false;

  @override
  void dispose() {
    _budget.dispose();
    super.dispose();
  }

  bool _busy = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({
    bool? enabled,
    bool? spamEnabled,
    int? budgetCents,
  }) async {
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      if (enabled != null || spamEnabled != null || budgetCents != null) {
        await DbOrganizations.setWebmailSettings(
          widget.organizationId,
          enabled: enabled,
          spamEnabled: spamEnabled,
          budgetCents: budgetCents,
        );
      }
      final data = await DbOrganizations.webmailSettings(widget.organizationId);
      if (mounted) {
        setState(() {
          _settings = data;
          _invalid = false;
          _budget.text = (data['budgetCents'] / 100).toStringAsFixed(2);
        });
      }
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _saveBudget() {
    final amount = _budget.text.trim().replaceAll(',', '.');
    final cents = RegExp(r'^\d{1,3}(\.\d{1,2})?$').hasMatch(amount)
        ? (double.parse(amount) * 100).round()
        : 0;
    if (cents < 1 || cents > 10000) {
      setState(() => _invalid = true);
      return;
    }
    _load(budgetCents: cents);
  }

  Widget _classification(Map<String, String> copy, Map<String, dynamic> data) {
    final spent = data['spentNanos'] as int;
    final reserved = data['reservedNanos'] as int;
    final cap = data['budgetCents'] as int;
    final ratio = (spent + reserved) / (cap * 10000000);
    final locale = context.locale.languageCode;
    final failure = copy["error_${data['lastFailure']}"];
    final failedAt = DateTime.tryParse(data['lastFailureAt'] as String? ?? '')
        ?.toLocal();
    final pending = data['attempts'] - data['completed'] - data['failures'];
    String usd(int nanos) => NumberFormat.currency(
      locale: locale,
      name: 'USD',
      symbol: 'USD',
      decimalDigits: 6,
    ).format(nanos / 1000000000);
    return Column(
      children: [
        SwitchListTile(
          title: Text(copy['spamEnabled']!),
          subtitle: Text(copy['spamPrivacy']!),
          value: data['spamEnabled'] == true,
          onChanged: _busy || _enabled != true
              ? null
              : (value) => _load(spamEnabled: value),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: _budget,
                enabled: !_busy,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(
                  labelText: copy['budget'],
                  helperText: copy['budgetHint'],
                  helperMaxLines: 3,
                  errorText: _invalid ? copy['budgetHint'] : null,
                  errorMaxLines: 3,
                ),
                onSubmitted: (_) => _saveBudget(),
              ),
              TextButton(
                onPressed: _busy ? null : _saveBudget,
                child: Text(copy['saveBudget']!),
              ),
              LinearProgressIndicator(value: ratio.clamp(0.0, 1.0)),
              if (data['exhausted'] == true || ratio > 0.8)
                Text(
                  copy[data['exhausted'] == true
                      ? 'exhausted'
                      : 'limitWarning']!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
        ListTile(
          title: Text(
            "${copy['estimated']} ${usd(spent)} / ${usd(cap * 10000000)}",
          ),
          subtitle: Text(
            "${copy['reserved']} ${usd(reserved)}\n"
            "${copy['classified']} ${data['completed']} • ${copy['spam']} ${data['spam']}\n"
            "${copy['failures']} ${data['failures']} • ${copy['pending']} $pending\n"
            "${copy['skipped']} ${data['skipped']}\n"
            "${copy['tokens']} ${data['inputTokens']} / ${data['outputTokens'] ?? '-'}"
            "${data['avgLatencyMs'] == null ? '' : '\n${copy['latency']} ${data['avgLatencyMs']} ms'}"
            "${failure == null || failedAt == null ? '' : '\n${copy['lastFailure']} (${DateFormat.yMd(locale).add_Hm().format(failedAt)}) - $failure'}",
          ),
          trailing: IconButton(
            tooltip: copy['refreshUsage'],
            onPressed: _busy ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final copy =
        organizationWebmailCopy[context.locale.languageCode] ??
        organizationWebmailCopy['cs']!;
    return ExpansionTile(
      title: Text(copy['title']!),
      leading: const Icon(Icons.mail_outline),
      children: [
        if (_busy) const LinearProgressIndicator(),
        if (_failed)
          ListTile(
            title: Text(copy['error']!),
            trailing: IconButton(
              onPressed: _busy ? null : _load,
              icon: const Icon(Icons.refresh),
            ),
          ),
        SwitchListTile(
          title: Text(copy['enabled']!),
          value: _enabled ?? false,
          onChanged: _enabled == null || _busy
              ? null
              : (value) => _load(enabled: value),
        ),
        if (_settings case final data?) _classification(copy, data),
        ListTile(
          title: Text(copy['userAccess']!),
          trailing: const Icon(Icons.open_in_new),
          enabled: _enabled == true && !_busy,
          onTap: _enabled != true || _busy
              ? null
              : () => openWebmail(
                  widget.organizationId,
                  admin: true,
                  colorMode: webmailColorMode(context),
                ),
        ),
      ],
    );
  }
}
