import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/services.dart';
import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/_shared/person_fields_strings.dart';
import 'package:fstapp/components/forms/models/holder_models/birth_date_field_holder.dart';
import 'package:fstapp/components/html/html_view.dart';
import 'package:fstapp/theme_config.dart';
import 'package:material_ui/material_ui.dart';

import 'form_field_builders.dart';
import 'form_helper.dart';

class BirthDateFieldBuilder extends StatefulWidget {
  final BirthDateFieldHolder fieldHolder;
  final DateTime? eventDate;
  final bool isCardDesign;

  const BirthDateFieldBuilder({
    super.key,
    required this.fieldHolder,
    this.eventDate,
    this.isCardDesign = false,
  });

  @override
  State<BirthDateFieldBuilder> createState() => _BirthDateFieldBuilderState();
}

class _BirthDateFieldBuilderState extends State<BirthDateFieldBuilder> {
  static final _iso = RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})$');
  static final _local = RegExp(
    r'^(\d{1,2})\s*([./-])\s*(\d{1,2})\s*\2\s*(\d{4})\.?$',
  );
  final _controller = TextEditingController();
  final _focus = FocusNode();
  late DateFormat _format;
  String? _locale;

  BirthDateFieldHolder get _definition => widget.fieldHolder;

  DateTime? get _initialDate =>
      _parse(_definition.defaultValue?.toString().split('T').first ?? '');

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final locale = context.locale.toString();
    if (_locale == locale) return;
    final date = _locale == null ? null : _parse(_controller.text);
    _format = DateFormat.yMd(locale);
    _setText(_locale == null ? _initialDate : date);
    _locale = locale;
  }

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  DateTime? _parse(String text) {
    final date = text.trim();
    final iso = _iso.firstMatch(date);
    final local = _local.firstMatch(date);
    if (iso == null && local == null) return null;
    final pattern = _format.pattern!;
    final monthFirst = pattern.indexOf('M') < pattern.indexOf('d');
    final year = int.parse(iso?.group(1) ?? local!.group(4)!);
    final month = int.parse(iso?.group(2) ?? local!.group(monthFirst ? 1 : 3)!);
    final day = int.parse(iso?.group(3) ?? local!.group(monthFirst ? 3 : 1)!);
    if (year == 0) return null;
    final parsed = DateTime(year, month, day);
    return parsed.year == year && parsed.month == month && parsed.day == day
        ? parsed
        : null;
  }

  void _setText(DateTime? date) {
    final text = date == null ? '' : _format.format(date);
    _controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
  }

  String? _ageMessage(DateTime? date) {
    if (date == null) return null;
    final event = widget.eventDate ?? DateTime.now();
    final minAge = _definition.minYear ?? 0;
    final maxAge = _definition.maxYear ?? 0;
    final tooOld =
        maxAge > 0 &&
        date.isBefore(DateTime(event.year - maxAge, event.month, event.day));
    final tooYoung =
        minAge > 0 &&
        date.isAfter(DateTime(event.year - minAge, event.month, event.day));
    if (!tooOld && !tooYoung) return null;
    final custom = _definition.message.trim();
    if (custom.isNotEmpty) {
      return custom
          .replaceFirst('{minAge}', '$minAge')
          .replaceFirst('{maxAge}', '$maxAge');
    }
    return _definition.isHard
        ? PersonFieldsStrings.ageRestriction(
            minAge: '$minAge',
            maxAge: '$maxAge',
          )
        : PersonFieldsStrings.ageOutsideRecommendedRange(
            minAge: '$minAge',
            maxAge: '$maxAge',
          );
  }

  String? _validate(DateTime? date) {
    if (_controller.text.trim().isEmpty) {
      return _definition.isRequired ? CommonStrings.fieldCannotBeEmpty : null;
    }
    if (date == null || date.isAfter(DateUtils.dateOnly(DateTime.now()))) {
      return CommonStrings.invalidFormat;
    }
    return _definition.isHard ? _ageMessage(date) : null;
  }

  Future<void> _pickDate(FormFieldState<DateTime> field) async {
    final today = DateUtils.dateOnly(DateTime.now());
    final current = field.value;
    _focus.unfocus();
    final picked = await showDatePicker(
      context: context,
      initialDate: current != null && !current.isAfter(today) ? current : today,
      firstDate: DateTime(1),
      lastDate: today,
      initialDatePickerMode: DatePickerMode.year,
    );
    if (!mounted || !field.mounted || picked == null) return;
    _setText(picked);
    field.didChange(picked);
    _revalidate(field);
  }

  void _revalidate(FormFieldState<DateTime> field) {
    if (field.hasError) {
      (field as FormBuilderFieldState<FormBuilderField<DateTime>, DateTime>)
          .validate(focusOnInvalid: false);
    }
  }

  @override
  Widget build(BuildContext context) => FormBuilderField<DateTime>(
    name: _definition.id.toString(),
    initialValue: _initialDate,
    focusNode: _focus,
    onReset: () => _setText(_initialDate),
    onChanged: (date) {
      if (date != _parse(_controller.text)) _setText(date);
    },
    validator: _validate,
    builder: (field) {
      final warning = _definition.isHard ? null : _ageMessage(field.value);
      final content = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _controller,
            focusNode: _focus,
            autofillHints: const [AutofillHints.birthday],
            autocorrect: false,
            enableSuggestions: false,
            onChanged: (text) {
              field.didChange(_parse(text));
              _revalidate(field);
            },
            decoration: InputDecoration(
              filled: true,
              fillColor: Colors.transparent,
              label: widget.isCardDesign
                  ? null
                  : FormFieldBuilders.buildTitleWidget(
                      _definition.title ?? PersonFieldsStrings.birthDate,
                      _definition.isRequired,
                      context,
                      focusNode: _focus,
                      controller: _controller,
                    ),
              helperText: _format.format(DateTime(1990, 8, 21)),
              errorText: field.errorText,
              suffixIcon: IconButton(
                icon: const Icon(Icons.calendar_today_outlined),
                tooltip: PersonFieldsStrings.birthDateCalendar,
                onPressed: () => _pickDate(field),
              ),
            ),
          ),
          if (warning != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: HtmlView(
                html: warning,
                color: ThemeConfig.warningColor(context),
                fontSize: 13 * FormHelper.fontSizeFactor,
                isSelectable: true,
              ),
            ),
        ],
      );
      return widget.isCardDesign
          ? FormHelper.buildCardWrapperDesign(
              context: context,
              fieldHolder: _definition,
              content: content,
              hasError: field.hasError,
            )
          : content;
    },
  );
}
