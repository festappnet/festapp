import 'package:adaptive_theme/adaptive_theme.dart';
import 'package:flutter/widgets.dart';

String webmailColorMode(BuildContext context) =>
    switch (AdaptiveTheme.maybeOf(context)?.mode) {
      AdaptiveThemeMode.light => 'light',
      AdaptiveThemeMode.dark => 'dark',
      AdaptiveThemeMode.system || null => 'auto',
    };
