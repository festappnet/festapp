import 'package:festapp_core/forms.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fstapp/components/_shared/person_fields_strings.dart';

class InternalFormFields {
  static TextFormField email(
    TextEditingController controller, {
    bool enabled = true,
    ValueChanged<String>? onChanged,
  }) {
    return TextFormField(
      autofillHints: const [AutofillHints.email],
      keyboardType: TextInputType.emailAddress,
      controller: controller,
      enabled: enabled,
      onChanged: onChanged,
      decoration: InputDecoration(
        border: const OutlineInputBorder(),
        labelText: PersonFieldsStrings.email,
      ),
      validator: (String? value) {
        if (!EmailAddress.isValid(value)) {
          return PersonFieldsStrings.emailInvalid;
        }
        return null;
      },
    );
  }
}
