import 'activity_catalog_panel.dart';
import 'activity_projection.dart';
// places_panel.dart
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/activities/activity_model.dart';
import 'package:fstapp/theme_config.dart';
import 'activities_component_strings.dart';
import 'activity_timeline_controller.dart';

class PlacesPanel extends StatelessWidget {
  final ActivityTimelineController controller;

  const PlacesPanel({
    super.key,
    required this.controller,
  });

  @override
  Widget build(BuildContext context) {
    final filtered = filterActivityCatalog(
        controller.allPlaces, controller.placeFilter, (place) => place.title);
    final chipBgColor =
        controller.isDark ? Colors.blueGrey.shade700 : Colors.blueGrey.shade100;
    final chipTextColor = ThemeConfig.textColorForBackground(chipBgColor);

    return ActivityCatalogPanel(
      hint: ActivitiesComponentStrings.hintSearchPlaces,
      isDark: controller.isDark,
      onSearch: controller.onPlaceFilterChanged,
      child: SingleChildScrollView(
        child: Wrap(
          spacing: 3,
          runSpacing: 3,
          children: filtered.map((p) {
            return Draggable<ActivityPlaceModel>(
              data: p,
              onDragStarted: controller.hideAssignmentDetailOverlay,
              feedback: Material(
                elevation: 3.0,
                color: Colors.transparent,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                      horizontal: 10, vertical: 5),
                  decoration: BoxDecoration(
                    color: chipBgColor,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Text(
                    p.title ?? ActivitiesComponentStrings.textUnnamedPlace,
                    style: TextStyle(fontSize: 12, color: chipTextColor),
                  ),
                ),
              ),
              child: Chip(
                backgroundColor: chipBgColor,
                surfaceTintColor: Colors.transparent,
                label: Text(
                    p.title ?? ActivitiesComponentStrings.textUnnamedPlace,
                    style: TextStyle(fontSize: 11, color: chipTextColor)),
                padding: EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            );
          }).toList(),
        ),
      ),
    );
  }
}
