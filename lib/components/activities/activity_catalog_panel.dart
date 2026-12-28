import 'package:material_ui/material_ui.dart';

class ActivityCatalogPanel extends StatelessWidget {
  const ActivityCatalogPanel({
    super.key,
    required this.hint,
    required this.isDark,
    required this.onSearch,
    required this.child,
  });

  final String hint;
  final bool isDark;
  final ValueChanged<String> onSearch;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final hintColor = isDark ? Colors.white54 : Colors.black54;
    return Container(
      padding: const EdgeInsets.all(2),
      color: isDark ? Colors.grey[850] : Colors.grey[100],
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 2),
            child: TextField(
              style: TextStyle(
                fontSize: 12,
                color: isDark ? Colors.white : Colors.black87,
              ),
              decoration: InputDecoration(
                hintText: hint,
                hintStyle: TextStyle(color: hintColor, fontSize: 12),
                isDense: true,
                alignLabelWithHint: true,
                prefixIcon: Padding(
                  padding: const EdgeInsets.only(left: 8, right: 4),
                  child: Icon(Icons.search, size: 14, color: hintColor),
                ),
                prefixIconConstraints:
                    const BoxConstraints(minWidth: 24, minHeight: 24),
                contentPadding: const EdgeInsets.symmetric(vertical: 6),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: BorderSide.none,
                ),
                filled: true,
                fillColor: Colors.transparent,
              ),
              onChanged: onSearch,
            ),
          ),
          Expanded(child: child),
        ],
      ),
    );
  }
}
