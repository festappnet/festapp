import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app_config.dart';
import '../../data_services/rights_service.dart';
import '../../services/webmail_browser.dart';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../occasion/db_occasions.dart';
import 'newsletter_dialog.dart';

final class NewsletterCampaignOccasion {
  const NewsletterCampaignOccasion(this.id, this.title, this.startTime);

  final int id;
  final String? title;
  final DateTime? startTime;

  static Future<List<NewsletterCampaignOccasion>> available({
    int? unitId,
    int? occasionId,
  }) async {
    final rows = await Supabase.instance.client.rpc<List<dynamic>>(
      'get_newsletter_campaign_occasions',
      params: {'p_unit': unitId, 'p_occasion': occasionId},
    );
    return [
      for (final row in rows)
        NewsletterCampaignOccasion(
          row['id'] as int,
          row['title'] as String?,
          DateTime.tryParse(row['start_time'] as String? ?? '')?.toLocal(),
        ),
    ];
  }
}

Future<void> showNewsletterCampaigns(
  BuildContext context, {
  required int occasionId,
  int? unitId,
  int? initialFormId,
  String? openFormsLabel,
  Future<void> Function()? openForms,
}) async {
  final owner =
      unitId ??
      (RightsService.currentOccasionId() == occasionId
          ? RightsService.currentUnit()?.id
          : null) ??
      (await DbOccasions.getOccasion(occasionId)).unit;
  if (owner == null || !context.mounted) return;
  await showUnitNewsletterCampaigns(
    context,
    unitId: owner,
    initialFormId: initialFormId,
    openFormsLabel: openFormsLabel,
    openForms: openForms,
  );
}

Future<void> showUnitNewsletterCampaigns(
  BuildContext context, {
  required int unitId,
  String? unitTitle,
  int? initialFormId,
  String? openFormsLabel,
  Future<void> Function()? openForms,
}) async {
  if (AppConfig.webmailEnabled) {
    final organization = AppConfig.backendActivationCanonicalOrganizationId;
    var opened = false;
    if (AppConfig.webmailOrigin.isNotEmpty) {
      if (kIsWeb) {
        opened = openWebmail(
          organization,
          newsletterUnit: unitId,
          newsletterForm: initialFormId,
        );
      } else {
        final url = Uri.parse(AppConfig.webmailOrigin).replace(
          path: '/',
          queryParameters: {
            'view': 'newsletters',
            'organization': '$organization',
            'unit': '$unitId',
            if (initialFormId != null) 'form': '$initialFormId',
          },
        );
        try {
          opened = await launchUrl(url, mode: LaunchMode.externalApplication);
        } on Exception {
          opened = false;
        }
      }
    }
    if (!opened && context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(newsletterText('mailOpenFailed'))));
    }
    return;
  }
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => NewsletterDialog(
      unitId: unitId,
      initialFormId: initialFormId,
      openFormsLabel: openFormsLabel,
      occasionTitle: unitTitle,
      openForms: openForms,
    ),
  );
}
