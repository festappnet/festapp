import 'package:cached_network_image/cached_network_image.dart';
import 'package:cached_network_image_platform_interface/cached_network_image_platform_interface.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/app_config.dart';
import 'package:fstapp/components/features/feature_constants.dart';
import 'package:fstapp/components/features/feature_service.dart';
import 'package:fstapp/components/features/form_feature.dart';
import 'package:fstapp/components/html/html_helper.dart';
import 'package:fstapp/components/images/image_url_helper.dart';
import 'package:fstapp/components/occasion/occasion_detail_dialog.dart';
import 'package:fstapp/components/occasion/occasion_model.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:fstapp/database_tables/tb.dart';
import 'package:fstapp/router_service.dart';
import 'package:fstapp/services/time_helper.dart';
import 'package:fstapp/theme_config.dart';

/// Card presentation used by the Flutter catalogue and its settings preview.
class OccasionCard extends StatelessWidget {
  static const double kCardWidth = 16.0;
  static const double kCardHeight = 9.0;
  static final _currencySpace = RegExp(
    r'(\p{Nd})[ \t]+(?=(?:Kč|CZK|EUR|\p{Sc})(?!\p{L}))',
    unicode: true,
  );

  final OccasionModel occasion;
  final bool isPast;
  final bool isPresent;
  final bool interactive;

  const OccasionCard({
    super.key,
    required this.occasion,
    this.isPast = false,
    this.isPresent = false,
    this.interactive = true,
  });

  Future<void> _open(BuildContext context, bool hasForm) async {
    if (hasForm) {
      if (HtmlHelper.isHtmlEmptyOrNull(occasion.description)) {
        await OccasionDetailDialog.handleReserveAction(context, occasion);
      } else {
        await showDialog<void>(
          context: context,
          builder: (_) => OccasionDetailDialog(occasion: occasion),
        );
      }
      return;
    }
    if (RightsService.canEditOccasion()) {
      await RouterService.navigateToOccasionByLink(context, occasion.link!);
    } else {
      try {
        await RightsService.updateAppData(link: occasion.link, force: true);
      } catch (_) {
        // Keep the existing fallback to the current occasion.
      }
      if (context.mounted) await RouterService.navigateOccasion(context, '');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final accent = theme.primaryColor;
    final image = occasion.data?[Tb.occasions.data_image] as String?;
    final start = occasion.startTime;
    final end = occasion.endTime;
    final form = FeatureService.getFeatureDetails(
      FeatureConstants.form,
      features: occasion.features,
    );
    final hasForm = form is FormFeature && form.isEnabled;
    final price = hasForm ? form.formExternalPrice?.trim() ?? '' : '';
    final canOpen =
        hasForm ||
        (AppConfig.isAllUnit && (occasion.link?.isNotEmpty ?? false));
    final title = Text(
      occasion.title ?? '',
      style: TextStyle(
        color: theme.colorScheme.onSurface,
        fontSize: 18,
        fontWeight: FontWeight.w600,
        height: 1.3,
      ),
    );
    final footer = Row(
      children: [
        Expanded(
          child: price.isEmpty
              ? title
              : Text(
                  price.replaceAllMapped(
                    _currencySpace,
                    (match) => '${match[1]}\u00a0',
                  ),
                  style: TextStyle(
                    color: accent,
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    height: 1.35,
                  ),
                ),
        ),
        if (canOpen) ...[
          const SizedBox(width: 12),
          ExcludeSemantics(
            child: Icon(Icons.arrow_forward, size: 20, color: accent),
          ),
        ],
      ],
    );
    const radius = BorderRadius.all(Radius.circular(15));
    return Material(
      borderRadius: radius,
      clipBehavior: Clip.antiAlias,
      color: dark ? const Color(0xff303237) : theme.colorScheme.surface,
      elevation: 2,
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: radius,
          border: isPresent
              ? Border.all(color: ThemeConfig.seed2, width: 3)
              : null,
        ),
        child: Stack(
          children: [
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                AspectRatio(
                  aspectRatio: kCardWidth / kCardHeight,
                  child: ColoredBox(
                    color: dark
                        ? const Color(0xff232529)
                        : const Color(0xfff8fafc),
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (image != null && image.isNotEmpty)
                          CachedNetworkImage(
                            imageUrl: ImageUrlHelper.transformImageUrl(
                              image,
                              width: ImageUrlHelper.mediumWidth,
                            ),
                            imageRenderMethodForWeb:
                                ImageRenderMethodForWeb.HttpGet,
                            fit: BoxFit.cover,
                          ),
                        if (isPast) const ColoredBox(color: Color(0x80000000)),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (start != null && end != null) ...[
                        Text(
                          TimeHelper.getMinimalisticDateRange(
                            context,
                            start,
                            end,
                          ),
                          style: TextStyle(color: accent, fontSize: 14),
                        ),
                        const SizedBox(height: 4),
                      ],
                      if (price.isNotEmpty) ...[
                        title,
                        const SizedBox(height: 10),
                      ],
                      footer,
                    ],
                  ),
                ),
              ],
            ),
            if (interactive && canOpen)
              Positioned.fill(
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(onTap: () => _open(context, hasForm)),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
