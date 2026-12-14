import 'package:fstapp/components/users/user_strings.dart';
import 'package:material_ui/material_ui.dart';

class PasskeyLoginActions extends StatelessWidget {
  const PasskeyLoginActions({super.key, required this.onSignIn});

  final VoidCallback? onSignIn;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return SizedBox(
      width: double.infinity,
      child: FilledButton(
        onPressed: onSignIn,
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, 50),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          backgroundColor: colors.primaryContainer,
          foregroundColor: colors.onPrimaryContainer,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(6),
          ),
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
      ),
    );
  }
}
