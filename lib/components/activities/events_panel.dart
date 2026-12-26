import 'activity_catalog_panel.dart';
import 'activity_projection.dart';
// events_panel.dart
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/activities/activity_model.dart';
import 'package:intl/intl.dart';
import 'activities_component_strings.dart';
import 'activity_timeline_controller.dart';

class EventsPanel extends StatelessWidget {
  final ActivityTimelineController controller;

  const EventsPanel({
    super.key,
    required this.controller,
  });

  @override
  Widget build(BuildContext context) {
    final filtered = filterActivityCatalog(
        controller.allEvents, controller.eventFilter, (event) => event.title)
      ..sort((a, b) => a.startTime.compareTo(b.startTime));
    final chipBgColor =
        controller.isDark ? Colors.orange[800] : Colors.orange[100];
    final chipTextColor =
        controller.isDark ? Colors.white.withOpacity(0.9) : Colors.black87;

    return ActivityCatalogPanel(
      hint: ActivitiesComponentStrings.hintSearchEvents,
      isDark: controller.isDark,
      onSearch: controller.onEventFilterChanged,
      child: SingleChildScrollView(
        child: Wrap(
          spacing: 4,
          runSpacing: 4,
          children: filtered.map((e) {
            // Format the start time to show weekday and time, e.g., "Sat 14:30"
            final locale = Localizations.localeOf(context).toString();
            final formattedTime =
                DateFormat.E(locale).add_jm().format(e.startTime);

            return Draggable<ActivityEventModel>(
              data: e,
              onDragStarted: controller.hideAssignmentDetailOverlay,
              feedback: Material(
                elevation: 4.0,
                color: Colors.transparent,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 12, vertical: 6),
                  decoration: BoxDecoration(
                    color: chipBgColor?.withOpacity(0.9),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        e.title ??
                            ActivitiesComponentStrings.textUnnamedEvent,
                        style: TextStyle(
                            fontSize: 12,
                            color: chipTextColor,
                            fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        formattedTime,
                        style: TextStyle(
                            fontSize: 11,
                            color: chipTextColor.withOpacity(0.8)),
                      ),
                    ],
                  ),
                ),
              ),
              child: Chip(
                backgroundColor: chipBgColor,
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                label: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                        e.title ??
                            ActivitiesComponentStrings.textUnnamedEvent,
                        style: TextStyle(
                            fontSize: 11,
                            color: chipTextColor,
                            fontWeight: FontWeight.bold)),
                    Text(formattedTime,
                        style: TextStyle(
                            fontSize: 10,
                            color: chipTextColor.withOpacity(0.8))),
                  ],
                ),
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            );
          }).toList(),
        ),
      ),
    );
  }
}
