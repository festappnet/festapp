import 'package:material_ui/material_ui.dart';

class ProfileField extends StatelessWidget {
  const ProfileField({
    required this.label,
    required this.value,
    this.trailing,
    this.onTap,
    super.key,
  });

  final String label;
  final String value;
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: theme.textTheme.labelLarge),
                const SizedBox(height: 4),
                if (onTap == null)
                  SelectableText(value, style: theme.textTheme.bodyLarge)
                else
                  Text(value, style: theme.textTheme.bodyLarge),
              ],
            ),
          ),
          if (trailing != null) ...[
            const SizedBox(width: 8),
            trailing!,
          ],
        ],
      ),
    );
    return onTap == null ? content : InkWell(onTap: onTap, child: content);
  }
}
