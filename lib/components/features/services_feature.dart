import 'feature.dart';
import 'feature_constants.dart';

/// Feature backing the "Pobyt (kapacitní skupiny)" / Inventory module.
///
/// Stay mode manages accommodation and food in a participant table. Capacity
/// groups mode uses inventory for all pool types.
class ServicesFeature extends Feature {
  String mode;
  bool allowAccommodation;
  bool allowFood;
  bool roomRulesEnabled;

  ServicesFeature({
    required super.code,
    super.isEnabled,
    super.title,
    super.description,
    String? mode,
    bool? allowAccommodation,
    bool? allowFood,
    this.roomRulesEnabled = false,
  })  : mode = mode ?? FeatureConstants.servicesModeStay,
        allowAccommodation = allowAccommodation ?? true,
        allowFood = allowFood ?? true;

  bool get isCapacityGroupsMode =>
      mode == FeatureConstants.servicesModeCapacityGroups;
  bool get isStayMode => !isCapacityGroupsMode;

  /// Enables the accommodation column and editor in the stay table.
  bool get allowsAccommodation => isStayMode && allowAccommodation;

  /// Enables the food column and editor in the stay table.
  bool get allowsFood => isStayMode && allowFood;

  /// Enables inventory management for accommodation, food and other pools.
  bool get allowsCapacityGroups => isCapacityGroupsMode;

  bool get supportsRoomRules => allowsCapacityGroups || allowsAccommodation;

  factory ServicesFeature.fromJson(Map<String, dynamic> json) {
    return ServicesFeature(
      code: json[FeatureConstants.metaCode],
      isEnabled: json[FeatureConstants.metaIsEnabled] ?? false,
      mode: json[FeatureConstants.servicesMode],
      allowAccommodation: json[FeatureConstants.servicesAllowAccommodation],
      allowFood: json[FeatureConstants.servicesAllowFood],
      roomRulesEnabled: json[FeatureConstants.servicesRoomRulesEnabled] == true,
    );
  }

  @override
  Map<String, dynamic> toJson() {
    final data = <String, dynamic>{
      FeatureConstants.metaCode: code,
      FeatureConstants.metaIsEnabled: isEnabled,
      FeatureConstants.servicesMode: mode,
    };
    if (isStayMode) {
      data[FeatureConstants.servicesAllowAccommodation] = allowAccommodation;
      data[FeatureConstants.servicesAllowFood] = allowFood;
    }
    if (supportsRoomRules) {
      data[FeatureConstants.servicesRoomRulesEnabled] = roomRulesEnabled;
    }
    return data;
  }
}
