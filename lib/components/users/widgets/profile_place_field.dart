import 'package:material_ui/material_ui.dart';
import 'package:festapp_core/map.dart';
import 'package:fstapp/components/users/widgets/profile_field.dart';

/// Read-only profile value that becomes a place link when a map place exists.
class ProfilePlaceField extends StatelessWidget {
  final String label;
  final String value;
  final PlaceModel? place;
  final IconData icon;
  final ValueChanged<int> onOpenPlace;

  const ProfilePlaceField({
    required this.label,
    required this.value,
    required this.place,
    required this.icon,
    required this.onOpenPlace,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final placeId = place?.id;
    return ProfileField(
      label: label,
      value: value,
      trailing: placeId == null
          ? null
          : Icon(icon, size: 20, color: Theme.of(context).colorScheme.primary),
      onTap: placeId == null ? null : () => onOpenPlace(placeId),
    );
  }
}
