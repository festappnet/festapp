import 'package:fstapp/components/users/user_strings.dart';
import 'package:material_ui/material_ui.dart';

class PasskeyLoginActions extends StatelessWidget {
  const PasskeyLoginActions({
    super.key,
    required this.hasLast,
    required this.preferLast,
    required this.onSignIn,
  });

  final bool hasLast;
  final bool preferLast;
  final ValueChanged<bool>? onSignIn;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final signIn = onSignIn;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FilledButton(
          onPressed: signIn == null ? null : () => signIn(preferLast),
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
                child: Text(
                  preferLast
                      ? UserStrings.passkeyLast
                      : UserStrings.passkeySignIn,
                  textAlign: TextAlign.center,
                ),
              ),
            ],
          ),
        ),
        if (hasLast)
          Center(
            child: TextButton(
              onPressed: signIn == null ? null : () => signIn(!preferLast),
              child: Text(
                preferLast ? UserStrings.passkeyOther : UserStrings.passkeyLast,
                textAlign: TextAlign.center,
              ),
            ),
          ),
      ],
    );
  }
}
