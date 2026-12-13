typedef EmailCompositionPalette = ({String primary, String secondary});

enum EmailCompositionKind {
  invitation,
  information,
  arrival;

  static EmailCompositionKind? fromJson(Object? value) {
    for (final kind in values) {
      if (kind.name == value) return kind;
    }
    return null;
  }
}

enum NewsletterTemplatePreset {
  invitation(EmailCompositionKind.invitation),
  registrationReminder(EmailCompositionKind.invitation),
  information(EmailCompositionKind.information),
  program(EmailCompositionKind.information),
  practical(EmailCompositionKind.information),
  thanks(EmailCompositionKind.information);

  const NewsletterTemplatePreset(this.kind);
  final EmailCompositionKind kind;

  static NewsletterTemplatePreset? fromJson(Object? value) {
    for (final preset in values) {
      if (preset.name == value) return preset;
    }
    return null;
  }
}

enum EmailCompositionField {
  heading(100),
  summary(140),
  when(100),
  where(160),
  note(300);

  const EmailCompositionField(this.maxLength);
  final int maxLength;
}

class EmailComposition {
  const EmailComposition(
    this.kind, {
    this.fields = const {},
    this.occasionId,
    this.palette,
    this.preset,
  });

  static EmailComposition? fromJson(Object? value) {
    if (value is! Map) return null;
    final kind = EmailCompositionKind.fromJson(value['kind']);
    if (kind == null) return null;
    return EmailComposition(
      kind,
      fields: {
        for (final field in EmailCompositionField.values)
          if (value[field.name] case final String text) field: text,
      },
      occasionId: value['occasionId'] as int?,
      palette: _readPalette(value['palette']),
      preset: NewsletterTemplatePreset.fromJson(value['preset']),
    );
  }

  final EmailCompositionKind kind;
  final Map<EmailCompositionField, String> fields;
  final int? occasionId;
  final EmailCompositionPalette? palette;
  final NewsletterTemplatePreset? preset;

  NewsletterTemplatePreset? get effectiveNewsletterPreset =>
      preset ?? NewsletterTemplatePreset.fromJson(kind.name);

  static EmailCompositionPalette? _readPalette(Object? value) {
    if (value is! Map) return null;
    final primary = value['primary'];
    final secondary = value['secondary'];
    final hex = RegExp(r'^#[0-9a-fA-F]{6}$');
    return primary is String &&
            secondary is String &&
            hex.hasMatch(primary) &&
            hex.hasMatch(secondary)
        ? (primary: primary.toUpperCase(), secondary: secondary.toUpperCase())
        : null;
  }

  String value(EmailCompositionField field) => fields[field] ?? '';

  bool requires(EmailCompositionField field) => switch (field) {
    EmailCompositionField.heading || EmailCompositionField.summary => true,
    EmailCompositionField.when ||
    EmailCompositionField.where => kind != EmailCompositionKind.information,
    EmailCompositionField.note => false,
  };

  bool get complete =>
      (kind == EmailCompositionKind.arrival || occasionId != null) &&
      EmailCompositionField.values.every(
        (field) => !requires(field) || value(field).trim().isNotEmpty,
      );

  EmailComposition edit(EmailCompositionField field, String text) =>
      EmailComposition(
        kind,
        fields: {...fields, field: text},
        occasionId: occasionId,
        palette: palette,
        preset: preset,
      );

  EmailComposition withPalette(EmailCompositionPalette? colors) =>
      EmailComposition(
        kind,
        fields: fields,
        occasionId: occasionId,
        palette: colors,
        preset: preset,
      );

  EmailComposition selectOccasion(int id, {String? when, String? where}) =>
      EmailComposition(
        kind,
        occasionId: id,
        palette: palette,
        preset: preset,
        fields: {
          ...fields,
          EmailCompositionField.when: when ?? '',
          EmailCompositionField.where: where ?? '',
        },
      );

  Map<String, Object> toJson() => {
    'kind': kind.name,
    if (occasionId case final id?) 'occasionId': id,
    if (preset case final value?) 'preset': value.name,
    if (palette case final colors?)
      'palette': {'primary': colors.primary, 'secondary': colors.secondary},
    for (final field in EmailCompositionField.values)
      if (value(field).trim().isNotEmpty) field.name: value(field).trim(),
  };
}
