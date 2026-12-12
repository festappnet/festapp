import 'package:material_ui/material_ui.dart';

import '../occasion/occasion_model.dart';
import '../unit/views/occasion_card.dart';

class OccasionCatalogPreview extends StatelessWidget {
  final OccasionModel occasion;

  const OccasionCatalogPreview({super.key, required this.occasion});

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final start = occasion.startTime;
    final end = occasion.endTime;
    final isPast = end?.isBefore(now) ?? false;
    return OccasionCard(
      occasion: occasion,
      isPast: isPast,
      isPresent: !isPast && start != null && !start.isAfter(now) && end != null,
      interactive: false,
    );
  }
}
