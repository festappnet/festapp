import 'dart:convert';
import 'dart:typed_data';

import '../html/html_embedded_block.dart';

import 'package:material_ui/material_ui.dart';
import 'package:festapp_core/email_templates.dart';
import 'package:festapp_core/formatting.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:flutter_widget_from_html/flutter_widget_from_html.dart';
import 'package:html/parser.dart' as parser;

import 'email_templates_strings.dart';
import '../images/image_url_helper.dart';
import '../images/recovering_image.dart';

/// Typography of the canonical email wrapper, independent of the app font.
const emailContentTextStyle = TextStyle(
  inherit: false,
  fontFamily: 'sans-serif',
  fontSize: 16,
);

/// Resolve only PNG content packaged with the preview. No network lookup.
Map<String, Uint8List> emailPreviewInlinePngs(List<dynamic> images) {
  const pngSignature = [137, 80, 78, 71, 13, 10, 26, 10];
  final result = <String, Uint8List>{};
  for (final image in images.whereType<Map>()) {
    final cid = image['contentId'];
    final content = image['content'];
    if (cid is! String || content is! String || content.length > 1000000) {
      continue;
    }
    try {
      final bytes = base64Decode(content);
      if (bytes.length >= pngSignature.length &&
          pngSignature.indexed.every((entry) => bytes[entry.$1] == entry.$2)) {
        result['cid:$cid'] = bytes;
      }
    } on FormatException {
      continue;
    }
  }
  return result;
}

/// Email fragments own their edge margins. The default factory trims these for
/// app text; doing so joins independently rendered email components together.
class _EmailWidgetFactory extends WidgetFactory {
  @override
  Widget buildBodyWidget(BuildContext context, Widget child) => child;
}

/// Inert email content with the app theme or original message colors.
/// Only explicitly approved remote images are loaded.
/// Removing action attributes also removes tap semantics and keyboard targets.
class EmailPreviewHtml extends StatelessWidget {
  const EmailPreviewHtml({
    required this.html,
    this.imageBytesResolver,
    this.paymentQrSample,
    this.embeddedBlock,
    this.allowedRemoteImageSources = const {},
    this.preserveMessageColors = false,
    super.key,
  });
  final String html;
  final bool preserveMessageColors;
  final HtmlEmbeddedBlock? embeddedBlock;
  final Set<String> allowedRemoteImageSources;
  final Uint8List? Function(String)? imageBytesResolver;
  final Map<String, Object>? paymentQrSample;
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    String css(Color color) =>
        '#${color.toARGB32().toRadixString(16).substring(2)}';
    final document = parser.parse(html);
    final darkOverrides =
        preserveMessageColors &&
        Theme.of(context).brightness == Brightness.dark;
    final darkColorDeclaration = RegExp(
      r'^(color|background-color|border(?:-top|-right|-bottom|-left)?-color):#[0-9a-f]{6}$',
      caseSensitive: false,
    );
    Iterable<String> darkStyles(String? value) => (value ?? '')
        .split(';')
        .map((declaration) => declaration.trim())
        .where(darkColorDeclaration.hasMatch);
    final canvasStyles = darkOverrides
        ? darkStyles(document.body?.attributes['data-festapp-dark-style'])
        : const <String>[];
    Color canvasColor(String property, Color fallback) {
      for (final declaration in canvasStyles) {
        if (declaration.startsWith('$property:#')) {
          return Color(
            0xff000000 |
                int.parse(
                  declaration.substring(property.length + 2),
                  radix: 16,
                ),
          );
        }
      }
      return fallback;
    }

    final background = preserveMessageColors
        ? canvasColor('background-color', Colors.white)
        : colors.surface;
    final foreground = preserveMessageColors
        ? canvasColor('color', const Color(0xff202124))
        : colors.onSurface;
    final defaultLink = preserveMessageColors
        ? const Color(0xff1a4c86)
        : colors.primary;
    final plainColor = RegExp(
      r'^(?:#[0-9a-f]{3,8}|[a-z]+|rgba?\([0-9.,% /]+\))$',
      caseSensitive: false,
    );
    for (final element in document.querySelectorAll('*')) {
      final styles = (element.attributes['style'] ?? '').split(';');
      final isButton =
          element.localName == 'a' &&
          styles.any((s) => s.trimLeft().startsWith('background'));
      final legacyBackground = element.attributes['bgcolor']?.trim();
      final legacyColor = element.attributes['color']?.trim();
      final displayStyles = <String>[
        if (preserveMessageColors &&
            legacyBackground != null &&
            plainColor.hasMatch(legacyBackground))
          'background-color: $legacyBackground',
        if (preserveMessageColors &&
            legacyColor != null &&
            plainColor.hasMatch(legacyColor))
          'color: $legacyColor',
      ];
      for (final declaration in styles) {
        final colon = declaration.indexOf(':');
        if (colon < 0) continue;
        final property = declaration.substring(0, colon).trim().toLowerCase();
        final value = declaration.substring(colon + 1).trim();
        if (preserveMessageColors) {
          if (property == 'background' || property == 'background-color') {
            if (plainColor.hasMatch(value)) {
              displayStyles.add('background-color: $value');
            }
          } else if (property == 'font-family' &&
              value.startsWith('Georgia,')) {
            // Flutter web only resolves the fonts registered by the app.
            displayStyles.add('font-family: EmailPreviewSerif, $value');
          } else if (property != 'background-image' &&
              !value.toLowerCase().contains('url(')) {
            displayStyles.add(declaration);
          }
          continue;
        }
        if (property == 'color') {
          displayStyles.add(
            'color: ${css(isButton ? colors.onPrimary : colors.onSurface)}',
          );
        } else if (property == 'background' || property == 'background-color') {
          displayStyles.add(
            'background-color: ${css(isButton ? colors.primary : colors.surfaceContainerLow)}',
          );
        } else if (property == 'border-color') {
          displayStyles.add('border-color: ${css(colors.outlineVariant)}');
        } else if (property.startsWith('border') && value.contains('solid')) {
          displayStyles.add(
            '$property: ${value.replaceAll(RegExp(r'#[0-9a-fA-F]{3,8}|rgb[a]?\([^)]*\)'), css(colors.outlineVariant))}',
          );
        } else {
          displayStyles.add(declaration);
        }
      }
      if (isButton && !preserveMessageColors) {
        displayStyles.add('color: ${css(colors.onPrimary)}');
      }
      final darkStyle = element.attributes.remove('data-festapp-dark-style');
      if (darkOverrides) displayStyles.addAll(darkStyles(darkStyle));
      element.attributes['style'] = displayStyles.join(';');
      element.attributes.remove('bgcolor');
      element.attributes.remove('color');
      for (final attribute in element.attributes.keys.toList()) {
        if (attribute.toString().startsWith('on') ||
            const {
              'href',
              'action',
              'formaction',
              'tabindex',
              'srcset',
            }.contains(attribute)) {
          element.attributes.remove(attribute);
        }
      }
    }
    for (final element in document.querySelectorAll(
      'script,style,iframe,video,audio,form,object,embed,link',
    )) {
      element.remove();
    }
    return ColoredBox(
      color: background,
      child: DefaultTextStyle(
        style: emailContentTextStyle.copyWith(color: foreground),
        child: ExcludeFocus(
          child: HtmlWidget(
            document.outerHtml,
            factoryBuilder: _EmailWidgetFactory.new,
            textStyle: emailContentTextStyle.copyWith(color: foreground),
            onTapUrl: (_) async => true,
            customStylesBuilder: (element) =>
                element.localName == 'a' &&
                    (element.attributes['style'] ?? '').isEmpty
                ? {'color': css(defaultLink), 'text-decoration': 'underline'}
                : null,
            customWidgetBuilder: (element) {
              final gradient =
                  element.attributes['data-festapp-action-gradient'];
              if (preserveMessageColors &&
                  !darkOverrides &&
                  gradient != null &&
                  RegExp(r'^#[a-fA-F0-9]{6},#[a-fA-F0-9]{6},#[a-fA-F0-9]{6}$')
                      .hasMatch(gradient)) {
                final swatches = gradient
                    .split(',')
                    .map(
                      (hex) =>
                          Color(int.parse('ff${hex.substring(1)}', radix: 16)),
                    )
                    .toList();
                final radius = RegExp(
                  r'(?:^|;)border-radius:(\d{1,2})px(?:;|$)',
                ).firstMatch(element.attributes['style'] ?? '')?.group(1);
                return Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 26,
                    vertical: 15,
                  ),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(
                      radius == null ? 13 : double.parse(radius),
                    ),
                    gradient: LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: swatches.take(2).toList(),
                      stops: const [.12, 1],
                    ),
                  ),
                  child: Text(
                    element.text,
                    style: TextStyle(
                      color: swatches.last,
                      height: 1.45,
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                );
              }
              final block = embeddedBlock;
              if (block != null &&
                  element.classes.contains('html-editor-block') &&
                  element.classes.contains(block.cssClass))
                return block.builder(context);
              // The HTML renderer drops empty blocks before its sizing pass.
              // Production email renderers deliberately use these as spacers.
              if (element.localName == 'div' &&
                  element.children.isEmpty &&
                  element.text.trim().isEmpty) {
                final match = RegExp(
                  r'(?:^|;)\s*height\s*:\s*([0-9]+(?:\.[0-9]+)?)px(?:\s*;|\s*$)',
                ).firstMatch(element.attributes['style'] ?? '');
                if (match != null)
                  return SizedBox(height: double.parse(match.group(1)!));
              }
              if (element.localName != 'img') return null;
              final source = element.attributes['src'] ?? '';
              final fallback = Semantics(
                label: element.attributes['alt'] ?? '',
                child: const SizedBox(
                  height: 48,
                  child: Center(
                    child: Icon(Icons.image_outlined, color: Colors.grey),
                  ),
                ),
              );
              // Custom image widgets render the inline radius themselves.
              final radiusMatch = RegExp(
                r'(?:^|;)\s*border-radius\s*:\s*([0-9]+(?:\.[0-9]+)?)px\s*(?:;|$)',
              ).firstMatch(element.attributes['style'] ?? '');
              final radius = double.tryParse(radiusMatch?.group(1) ?? '') ?? 0;
              final hasRoundedCorners = radius.isFinite && radius > 0;
              final borderRadius = BorderRadius.circular(
                hasRoundedCorners ? radius : 0,
              );
              final bytes = imageBytesResolver?.call(source);
              if (bytes != null) {
                final image = Image.memory(
                  bytes,
                  width: source == emailPreviewPaymentQrSource ? 280 : null,
                  fit: BoxFit.contain,
                  semanticLabel: element.attributes['alt'],
                );
                final artwork = hasRoundedCorners
                    ? ClipRRect(borderRadius: borderRadius, child: image)
                    : image;
                return source == emailPreviewPaymentQrSource
                    ? FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: artwork,
                      )
                    : artwork;
              }
              final sample = paymentQrSample;
              if (source == emailPreviewPaymentQrSource && sample != null) {
                return _SamplePaymentQr(sample, borderRadius: borderRadius);
              }
              if (source.isNotEmpty &&
                  allowedRemoteImageSources.contains(source)) {
                return Semantics(
                  label: element.attributes['alt'] ?? '',
                  image: true,
                  child: RecoveringImage(
                    image: NetworkImage(
                      ImageUrlHelper.transformImageUrl(
                        source,
                        width: ImageUrlHelper.mediumWidth,
                      ),
                    ),
                    width: double.infinity,
                    fit: BoxFit.contain,
                  ),
                );
              }
              return fallback;
            },
          ),
        ),
      ),
    );
  }
}

/// Keep the sample visible when the preview renderer cannot supply its artwork.
class _SamplePaymentQr extends StatelessWidget {
  const _SamplePaymentQr(this.sample, {required this.borderRadius});

  final Map<String, Object> sample;
  final BorderRadius borderRadius;

  @override
  Widget build(BuildContext context) {
    final currency = sample['currency'] as String;
    final czech = sample['locale'] == 'cs';
    final sampleAmount = sample['amount'] as num;
    final amount = formatDisplayCurrency(
      sampleAmount,
      name: currency,
      simple: true,
      locale: czech ? 'cs_CZ' : 'en_GB',
      decimalDigits: sampleAmount == sampleAmount.round() ? 0 : 2,
    );
    final referenceLabel = currency == 'EUR'
        ? 'Reference'
        : (czech ? 'VS' : 'Variable symbol');
    final reference = sample['reference'] as String;
    final title = sample['title'] as String;
    final account =
        sample[currency == 'EUR' ? 'iban' : 'accountNumber'] as String;
    final details = [
      amount,
      if (reference.isNotEmpty) '$referenceLabel $reference',
    ];
    const captionStyle = TextStyle(color: Color(0xff171f2c));

    return Align(
      alignment: Alignment.center,
      child: Container(
        width: 280,
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 16),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: borderRadius,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // An inert sample, matching the server's preview payload.
            FittedBox(
              fit: BoxFit.scaleDown,
              child: QrImageView(
                data: 'festapp-preview:payment',
                size: 224,
                errorCorrectionLevel: QrErrorCorrectLevel.M,
                semanticsLabel: EmailTemplatesStrings.sampleData,
              ),
            ),
            if (title.isNotEmpty)
              Text(
                title,
                textAlign: TextAlign.center,
                style: captionStyle.copyWith(fontWeight: FontWeight.bold),
              ),
            if (account.isNotEmpty)
              Text(account, textAlign: TextAlign.center, style: captionStyle),
            const SizedBox(height: 6),
            Text(
              details.join('  ·  '),
              textAlign: TextAlign.center,
              style: captionStyle,
            ),
          ],
        ),
      ),
    );
  }
}

/// A received-message surface with phone-width content, shared with the editor's
/// inert HTML renderer. The sender comes from authoritative delivery metadata;
/// the recipient is a synthetic preview identity.
class EmailReceivedMessage extends StatelessWidget {
  const EmailReceivedMessage({
    required this.subject,
    required this.html,
    this.imageBytesResolver,
    this.paymentQrSample,
    this.embeddedBlock,
    this.senderAddress,
    this.recipientLabel,
    this.allowedRemoteImageSources = const {},
    this.preserveMessageColors = false,
    this.maxWidth = 400,
    super.key,
  });
  final String subject;
  final double maxWidth;
  final bool preserveMessageColors;
  final String? senderAddress;
  final String? recipientLabel;
  final String html;
  final HtmlEmbeddedBlock? embeddedBlock;
  final Set<String> allowedRemoteImageSources;
  final Uint8List? Function(String)? imageBytesResolver;
  final Map<String, Object>? paymentQrSample;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Align(
      alignment: Alignment.topCenter,
      child: Container(
        constraints: BoxConstraints(maxWidth: maxWidth),
        decoration: BoxDecoration(
          color: colors.surface,
          border: Border.all(color: colors.outlineVariant),
          borderRadius: BorderRadius.circular(16),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        Icons.inbox_outlined,
                        size: 18,
                        color: colors.onSurfaceVariant,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          EmailTemplatesStrings.previewReceivedMessage,
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Tooltip(
                    message: subject,
                    excludeFromSemantics: true,
                    child: Text(
                      subject,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleLarge,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    '${EmailTemplatesStrings.previewFrom}: ${senderAddress ?? EmailTemplatesStrings.previewSenderUnavailable}',
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${EmailTemplatesStrings.previewTo}: ${recipientLabel ?? 'Jana Nováková <jana.novakova@example.com>'}',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: colors.outlineVariant),
            EmailPreviewHtml(
              html: html,
              preserveMessageColors: preserveMessageColors,
              embeddedBlock: embeddedBlock,
              imageBytesResolver: imageBytesResolver,
              paymentQrSample: paymentQrSample,
              allowedRemoteImageSources: allowedRemoteImageSources,
            ),
          ],
        ),
      ),
    );
  }
}
