import 'package:easy_localization/easy_localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../router_service.dart';
import '../../services/exception_handler.dart';
import '../../services/help_destination.dart';
import '../../widgets/app_dialog.dart';
import '../occasion/db_occasions.dart';
import '../_shared/admin_strings.dart';
import '../_shared/common_strings.dart';
import '../_shared/project_picker_widget.dart';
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
  String? occasionTitle,
  Future<void> Function()? openForms,
}) => showDialog<void>(
  context: context,
  barrierDismissible: false,
  builder: (_) => NewsletterDialog(
    occasionId: occasionId,
    unitId: unitId,
    occasionTitle: occasionTitle,
    openForms: openForms,
  ),
);

Future<void> showUnitNewsletterCampaigns(
  BuildContext context, {
  required int unitId,
  required List<NewsletterCampaignOccasion> occasions,
}) async {
  if (occasions.isEmpty) return;
  int? selectedId;
  final occasionId = occasions.length == 1
      ? occasions.single.id
      : await showDialog<int>(
          context: context,
          builder: (dialogContext) => AppAlertDialog(
            title: Text('HelpNavigation.chooseEvent'.tr()),
            content: SizedBox(
              width: 480,
              height: (MediaQuery.sizeOf(dialogContext).height * .6)
                  .clamp(0, 480)
                  .toDouble(),
              child: ProjectPicker<NewsletterCampaignOccasion>(
                items: occasions,
                itemIdBuilder: (event) => event.id,
                itemTitleBuilder: (event) =>
                    event.title?.trim().isNotEmpty == true
                    ? event.title!
                    : CommonStrings.event,
                itemDateBuilder: (event) => event.startTime,
                hintText: AdministrationStrings.findOccasionHint,
                createNewText: '',
                happeningNowText: CommonStrings.happeningNow,
                upcomingText: CommonStrings.upcomingEvents,
                pastText: CommonStrings.pastEvents,
                emptyText: CommonStrings.noEventsFound,
                onItemSelected: (event) => selectedId = event.id,
                onDismiss: () => Navigator.of(dialogContext).pop(selectedId),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: Text(CommonStrings.cancel),
              ),
            ],
          ),
        );
  if (occasionId == null || !context.mounted) return;
  final event = occasions.firstWhere((event) => event.id == occasionId);
  await showNewsletterCampaigns(
    context,
    occasionId: occasionId,
    unitId: unitId,
    occasionTitle: event.title?.trim(),
    openForms: () async {
      if (!context.mounted) return;
      await ExceptionHandler.guardVoid(
        context,
        futureFunction: () async {
          final occasion = await DbOccasions.getOccasion(occasionId);
          if (!context.mounted) return;
          final path = HelpDestination.path('forms', occasion.link);
          if (occasion.id != occasionId ||
              occasion.unit != unitId ||
              path == null) {
            throw StateError('Invalid newsletter event destination');
          }
          await RouterService.navigate(context, path);
        },
      );
    },
  );
}
