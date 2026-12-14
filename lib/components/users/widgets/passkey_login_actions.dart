import 'package:fstapp/components/users/user_strings.dart';
import 'package:material_ui/material_ui.dart';

class PasskeyLoginActions extends StatelessWidget {
  const PasskeyLoginActions({super.key, required this.onSignIn, this.feedback});

  final VoidCallback? onSignIn;
  final String? feedback;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final action = FilledButton(
      onPressed: onSignIn,
      style: FilledButton.styleFrom(
        minimumSize: const Size(0, 50),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        backgroundColor: colors.primaryContainer,
        foregroundColor: colors.onPrimaryContainer,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.key_rounded, size: 22),
          const SizedBox(width: 12),
          Flexible(
            child: Text(UserStrings.passkeySignIn, textAlign: TextAlign.center),
          ),
        ],
      ),
    );
    final message = feedback;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        action,
        if (message != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Semantics(
              liveRegion: true,
              child: Text(message, style: TextStyle(color: colors.error)),
            ),
          ),
      ],
    );
  }
}
