import 'package:easy_localization/easy_localization.dart';
import 'package:festapp_core/email_templates.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/_shared/appearance_palettes.dart';

import 'email_preview_html.dart';
import 'email_templates_strings.dart';

String emailCompositionText(String key) => 'EmailComposition.$key'.tr();

String? emailCompositionEventTime(BuildContext context, Object? localTime) {
  if (localTime is! String) return null;
  final time = DateTime.tryParse(localTime);
  return time == null
      ? null
      : DateFormat.yMMMd(Localizations.localeOf(context).toString())
            .add_jm()
            .format(time);
}

List<EmailCompositionKind> emailCompositionKinds(Object? data) => [
  for (final item in data is List ? data : const [])
    if (EmailCompositionKind.fromJson(item) case final kind?) kind,
];

class EmailCompositionPicker extends StatelessWidget {
  const EmailCompositionPicker({
    super.key,
    required this.kinds,
    required this.value,
    required this.enabled,
    required this.onChanged,
  });

  final List<EmailCompositionKind> kinds;
  final EmailCompositionKind? value;
  final bool enabled;
  final ValueChanged<EmailCompositionKind?> onChanged;

  @override
  Widget build(BuildContext context) {
    final visibleKinds = {...kinds, if (value case final kind?) kind};
    return InputDecorator(
      decoration: InputDecoration(
        labelText: emailCompositionText('template'),
        border: const OutlineInputBorder(),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<EmailCompositionKind?>(
          isDense: true,
          isExpanded: true,
          value: value,
          hint: Text(emailCompositionText('blank')),
          items: [
            DropdownMenuItem(
              value: null,
              child: Text(emailCompositionText('blank')),
            ),
            for (final kind in visibleKinds)
              DropdownMenuItem(
                value: kind,
                enabled: kinds.contains(kind),
                child: Text(emailCompositionText(kind.name)),
              ),
          ],
          onChanged: enabled ? onChanged : null,
        ),
      ),
    );
  }
}

class EmailCompositionFields extends StatelessWidget {
  const EmailCompositionFields({
    super.key,
    required this.value,
    required this.enabled,
    required this.onChanged,
    this.showPalette = true,
  });

  final EmailComposition value;
  final bool enabled;
  final ValueChanged<EmailComposition> onChanged;
  final bool showPalette;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (showPalette)
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: EmailPalettePicker(
            colors: value.palette,
            enabled: enabled,
            onChanged: (colors) => onChanged(value.withPalette(colors)),
          ),
        ),
      for (final field in EmailCompositionField.values)
        Padding(
          padding: const EdgeInsets.only(top: 12),
          child: TextFormField(
            key: ValueKey(field),
            initialValue: value.value(field),
            enabled: enabled,
            maxLength: field.maxLength,
            inputFormatters: [FilteringTextInputFormatter.singleLineFormatter],
            maxLines: field == EmailCompositionField.note ? 3 : 1,
            decoration: InputDecoration(
              labelText: emailCompositionText(field.name),
              hintText: value.requires(field)
                  ? null
                  : emailCompositionText('optional'),
              border: const OutlineInputBorder(),
            ),
            onChanged: (text) => onChanged(value.edit(field, text)),
          ),
        ),
    ],
  );
}

class EmailPalettePicker extends StatelessWidget {
  const EmailPalettePicker({
    super.key,
    required this.colors,
    required this.enabled,
    required this.onChanged,
  });

  final EmailCompositionPalette? colors;
  final bool enabled;
  final ValueChanged<EmailCompositionPalette?> onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = this.colors;
    int? argb(String? hex) =>
        hex == null ? null : int.tryParse('FF${hex.substring(1)}', radix: 16);
    final matched = AppearancePalettes.match(
      argb(colors?.primary),
      argb(colors?.secondary),
      true,
    );
    final custom = colors != null && matched == null;
    final options = [null, ...AppearancePalettes.all];
    final selectedIndex = custom ? options.length : options.indexOf(matched);
    final theme = Theme.of(context);

    String labelAt(int index) => custom && index == options.length
        ? emailCompositionText('paletteCustom')
        : options[index]?.label ?? emailCompositionText('paletteDefault');

    Widget swatchAt(int index, double height) {
      final isCustom = custom && index == options.length;
      final palette = isCustom ? null : options[index];
      final primary = Color(
        palette?.primary ?? (isCustom ? argb(colors!.primary)! : 0xff25334f),
      );
      final secondary = Color(
        palette?.secondary ??
            (isCustom ? argb(colors!.secondary)! : 0xfff3ebda),
      );
      final dark = theme.brightness == Brightness.dark;
      final surface = dark ? const Color(0xff212121) : Colors.white;
      final tint = Color.alphaBlend(
        secondary.withValues(alpha: dark ? .05 : .12),
        surface,
      );
      return Container(
        height: height,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          border: Border.all(color: theme.colorScheme.outlineVariant),
          borderRadius: BorderRadius.circular(5),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(flex: 2, child: ColoredBox(color: primary)),
            Expanded(child: ColoredBox(color: secondary)),
            Expanded(child: ColoredBox(color: tint)),
          ],
        ),
      );
    }

    Widget option(int index, VoidCallback collapse) {
      final isCustom = custom && index == options.length;
      final palette = isCustom ? null : options[index];
      final selected = index == selectedIndex;
      return Semantics(
        selected: selected,
        child: OutlinedButton(
          key: ValueKey(
            'email-palette-${isCustom ? 'custom' : palette?.id ?? 'default'}',
          ),
          onPressed: !enabled || isCustom
              ? null
              : () {
                  collapse();
                  onChanged(
                    palette == null
                        ? null
                        : (
                            primary: '#${palette.primaryHex}',
                            secondary: '#${palette.secondaryHex}',
                          ),
                  );
                },
          style: OutlinedButton.styleFrom(
            padding: const EdgeInsets.all(7),
            backgroundColor: selected
                ? theme.colorScheme.primaryContainer
                : null,
            foregroundColor: selected
                ? theme.colorScheme.onPrimaryContainer
                : null,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              swatchAt(index, 28),
              const SizedBox(height: 5),
              Flexible(
                child: Text(
                  labelAt(index),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return _EmailOptionRail(
      key: const ValueKey('email-palette-options'),
      title: emailCompositionText('palette'),
      selectedLabel: labelAt(selectedIndex),
      leading: SizedBox(width: 42, child: swatchAt(selectedIndex, 16)),
      previousTooltip: emailCompositionText('previousPalette'),
      nextTooltip: emailCompositionText('nextPalette'),
      selectedIndex: selectedIndex,
      itemCount: options.length + (custom ? 1 : 0),
      width: 116,
      height: 64 + 2 * MediaQuery.textScalerOf(context).scale(14),
      item: option,
    );
  }
}

enum _PreviewMode { phone, desktop, text }

class EmailCompositionCards extends StatelessWidget {
  const EmailCompositionCards({
    super.key,
    required this.kinds,
    required this.selected,
    required this.previews,
    required this.enabled,
    required this.onSelected,
    this.imageSources = const {},
  });

  final List<EmailCompositionKind> kinds;
  final NewsletterTemplatePreset? selected;
  final Map<String, String> previews;
  final bool enabled;
  final ValueChanged<NewsletterTemplatePreset?> onSelected;
  final Set<String> imageSources;

  @override
  Widget build(BuildContext context) {
    final options = [
      null,
      for (final preset in NewsletterTemplatePreset.values)
        if (kinds.contains(preset.kind) || selected == preset) preset,
    ];
    final theme = Theme.of(context);

    Widget card(NewsletterTemplatePreset? option, VoidCallback collapse) {
      final name = option?.name ?? 'blank';
      final active = option == selected;
      final html = previews[name];
      return SizedBox(
        width: 154,
        child: Semantics(
          selected: active,
          child: OutlinedButton(
            key: ValueKey('email-template-$name'),
            onPressed:
                enabled && (option == null || kinds.contains(option.kind))
                ? () {
                    collapse();
                    onSelected(option);
                  }
                : null,
            style: OutlinedButton.styleFrom(
              backgroundColor: active
                  ? theme.colorScheme.primaryContainer
                  : null,
              foregroundColor: active
                  ? theme.colorScheme.onPrimaryContainer
                  : null,
              padding: const EdgeInsets.all(8),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (html != null) ...[
                  Flexible(
                    child: ExcludeSemantics(
                      child: IgnorePointer(
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: SizedBox(
                            width: double.infinity,
                            height: 116,
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              alignment: Alignment.topCenter,
                              child: SizedBox(
                                width: 460,
                                child: EmailPreviewHtml(
                                  html: html,
                                  preserveMessageColors: true,
                                  allowedRemoteImageSources: imageSources,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                ],
                Text(
                  emailCompositionText(name),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
        ),
      );
    }

    final strings = MaterialLocalizations.of(context);
    return _EmailOptionRail(
      key: const ValueKey('email-template-options'),
      title: emailCompositionText('template'),
      selectedLabel: emailCompositionText(selected?.name ?? 'blank'),
      leading: const Icon(Icons.description_outlined),
      previousTooltip: strings.previousPageTooltip,
      nextTooltip: strings.nextPageTooltip,
      selectedIndex: options.indexOf(selected),
      itemCount: options.length,
      width: 154,
      height: 150 + 2 * MediaQuery.textScalerOf(context).scale(14),
      item: (index, collapse) => card(options[index], collapse),
    );
  }
}

class _EmailOptionRail extends StatefulWidget {
  const _EmailOptionRail({
    super.key,
    required this.title,
    required this.selectedLabel,
    required this.leading,
    required this.previousTooltip,
    required this.nextTooltip,
    required this.selectedIndex,
    required this.itemCount,
    required this.width,
    required this.height,
    required this.item,
  });

  final String title;
  final String selectedLabel;
  final Widget leading;
  final String previousTooltip;
  final String nextTooltip;
  final int selectedIndex;
  final int itemCount;
  final double width;
  final double height;
  final Widget Function(int, VoidCallback collapse) item;

  @override
  State<_EmailOptionRail> createState() => _EmailOptionRailState();
}

class _EmailOptionRailState extends State<_EmailOptionRail> {
  final _scroll = ScrollController();
  final _expansion = ExpansibleController();
  static const _gap = 8.0;

  @override
  void didUpdateWidget(covariant _EmailOptionRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectedIndex != oldWidget.selectedIndex)
      _keepSelectionVisible();
  }

  void _keepSelectionVisible() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || widget.selectedIndex < 0) return;
      final position = _scroll.position;
      final start = widget.selectedIndex * (widget.width + _gap);
      final end = start + widget.width;
      if (start < position.pixels ||
          end > position.pixels + position.viewportDimension) {
        final offset =
            (start < position.pixels ? start : end - position.viewportDimension)
                .clamp(position.minScrollExtent, position.maxScrollExtent);
        _scroll.jumpTo(offset.toDouble());
      }
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    _expansion.dispose();
    super.dispose();
  }

  void _advance(int direction) {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    final offset =
        (position.pixels + direction * position.viewportDimension * .75).clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        );
    if (MediaQuery.disableAnimationsOf(context)) {
      _scroll.jumpTo(offset.toDouble());
    } else {
      _scroll.animateTo(
        offset.toDouble(),
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    const shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.all(Radius.circular(12)),
    );
    return ExpansionTile(
      controller: _expansion,
      leading: widget.leading,
      title: Text(widget.title, style: theme.textTheme.labelMedium),
      subtitle: Text(
        widget.selectedLabel,
        style: theme.textTheme.titleSmall,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      shape: shape,
      collapsedShape: shape,
      backgroundColor: theme.colorScheme.surfaceContainerLow,
      collapsedBackgroundColor: theme.colorScheme.surfaceContainerLow,
      tilePadding: const EdgeInsets.symmetric(horizontal: 12),
      childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      onExpansionChanged: (expanded) {
        if (expanded) _keepSelectionVisible();
      },
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            IconButton(
              tooltip: widget.previousTooltip,
              icon: const Icon(Icons.chevron_left),
              onPressed: () => _advance(-1),
            ),
            IconButton(
              tooltip: widget.nextTooltip,
              icon: const Icon(Icons.chevron_right),
              onPressed: () => _advance(1),
            ),
          ],
        ),
        SizedBox(
          height: widget.height,
          child: Scrollbar(
            controller: _scroll,
            thumbVisibility: true,
            child: ListView.separated(
              controller: _scroll,
              padding: const EdgeInsets.only(bottom: 12),
              scrollDirection: Axis.horizontal,
              itemCount: widget.itemCount,
              itemBuilder: (_, index) => SizedBox(
                width: widget.width,
                child: widget.item(index, _expansion.collapse),
              ),
              separatorBuilder: (_, _) => const SizedBox(width: _gap),
            ),
          ),
        ),
      ],
    );
  }
}

class EmailCompositionPreview extends StatelessWidget {
  const EmailCompositionPreview({
    super.key,
    required this.message,
    this.recipientLabel,
    this.imageSources = const {},
  });

  final Map message;
  final String? recipientLabel;
  final Set<String> imageSources;

  @override
  Widget build(BuildContext context) {
    final subject = message['subject'] as String;
    final from = message['from'] as String?;
    final replyTo = message['replyTo'] as String?;
    final text = message['text'] as String?;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Tooltip(
          message: subject,
          excludeFromSemantics: true,
          child: Text(
            subject,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.titleMedium,
          ),
        ),
        if (from != null) Text('${EmailTemplatesStrings.previewFrom} $from'),
        if (replyTo != null)
          Text('${emailCompositionText('replyTo')} $replyTo'),
        if (recipientLabel case final recipient?)
          Text('${EmailTemplatesStrings.previewTo} $recipient'),
        const SizedBox(height: 8),
        EmailPreviewVariants(
          text: text,
          html: EmailPreviewHtml(
            html: message['html'] as String,
            preserveMessageColors: true,
            allowedRemoteImageSources: imageSources,
          ),
        ),
      ],
    );
  }
}

class EmailPreviewVariants extends StatefulWidget {
  const EmailPreviewVariants({super.key, required this.html, this.text});

  final Widget html;
  final String? text;

  @override
  State<EmailPreviewVariants> createState() => _EmailPreviewVariantsState();
}

class _EmailPreviewVariantsState extends State<EmailPreviewVariants> {
  var _mode = _PreviewMode.phone;

  @override
  Widget build(BuildContext context) {
    final text = widget.text;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          children: [
            for (final mode in _PreviewMode.values)
              if (mode != _PreviewMode.text || text != null)
                ChoiceChip(
                  label: Text(emailCompositionText(mode.name)),
                  selected: mode == _mode,
                  onSelected: (_) => setState(() => _mode = mode),
                ),
          ],
        ),
        const SizedBox(height: 8),
        if (_mode == _PreviewMode.text && text != null)
          SelectionArea(child: Text(text))
        else
          Align(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: _mode == _PreviewMode.desktop ? 680 : 390,
              ),
              child: widget.html,
            ),
          ),
      ],
    );
  }
}
