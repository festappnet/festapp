import 'package:festapp_core/forms.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';

import '../../support/fixtures/localization_log_fixture.dart';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fstapp/components/forms/db_forms.dart';
import 'package:fstapp/components/forms/models/form_editor_draft.dart';
import 'package:fstapp/components/forms/models/form_field_draft.dart';
import 'package:fstapp/components/forms/widgets_editor/form_fields_generator.dart';
import 'package:fstapp/components/forms/widgets_editor/selection_options_editor.dart';
import 'package:fstapp/components/forms/widgets_view/form_helper.dart';

void main() {
  // This suite intentionally uses untranslated key fallback (no catalog).
  setUp(() {
    final logs = LocalizationLogFixture.install(expectedMissingCatalog: true);
    addTearDown(logs.dispose);
  });
  for (final type in [
    FormMetadata.fieldTypeSelectOne,
    FormMetadata.fieldTypeSelectMany,
  ]) {
    testWidgets('$type option edits notify once and preserve defaults', (
      tester,
    ) async {
      final field = FormFieldDraft.fromJson({
        'type': type,
        'data': {
          'options': [
            {'value': 'First'},
            {'value': 'Second'},
          ],
        },
      });
      var editorChanges = 0;
      var formChanges = 0;
      await tester.pumpWidget(
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: Form(
              onChanged: () => formChanges++,
              child: SelectionOptionsEditor(
                field: field,
                occasionId: null,
                onChanged: () => editorChanges++,
              ),
            ),
          ),
        ),
      );
      final first = find.byKey(ObjectKey(field.options.first));
      final defaultControl = find.descendant(
        of: first,
        matching: type == FormMetadata.fieldTypeSelectOne
            ? find.byType(Radio<String>)
            : find.byType(Checkbox),
      );
      await tester.tap(defaultControl);
      await tester.pump();
      editorChanges = 0;
      await tester.enterText(
        find.descendant(of: first, matching: find.byType(TextField)),
        'Updated',
      );
      await tester.pump();
      expect(editorChanges, 1);
      expect(formChanges, 0);
      expect(
        DefaultValueHelper.read(field.definition.data),
        type == FormMetadata.fieldTypeSelectOne ? 'Updated' : ['Updated'],
      );

      await tester.tap(
        find.descendant(
          of: first,
          matching: find.widgetWithIcon(IconButton, Icons.delete),
        ),
      );
      await tester.pump();
      expect(field.options.single.title, 'Second');
      expect(DefaultValueHelper.read(field.definition.data), isNull);
      final delete = find.widgetWithIcon(IconButton, Icons.delete);
      expect(tester.widget<IconButton>(delete).onPressed, isNull);
    });
  }

  for (final type in ['ticket', 'text']) {
    testWidgets('hidden $type retains the correct editor visibility', (
      tester,
    ) async {
      final field = FormFieldDraft(
        id: 3470,
        type: type,
        title: 'Application block',
        data: {},
        isHidden: true,
        isRequired: true,
      );
      final bundle = FormEditBundle(
        form: FormEditorDraft(occasionId: 59, relatedFields: [field]),
        productTypes: [],
        products: [],
        availableBankAccounts: [],
      );
      await tester.pumpWidget(
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: SingleChildScrollView(
              child: FormFieldsGenerator(bundle: bundle, editingEnabled: false),
            ),
          ),
        ),
      );
      final title = find.byWidgetPredicate(
        (widget) =>
            widget is RichText &&
            widget.text.toPlainText() == 'Application block *',
      );
      expect(title, findsOneWidget);
      final span = tester.widget<RichText>(title).text as TextSpan;
      expect(
        span.style?.decoration,
        type == 'ticket' ? isNull : TextDecoration.lineThrough,
      );
      final opacity = tester.widget<Opacity>(
        find.ancestor(of: title, matching: find.byType(Opacity)).first,
      );
      expect(opacity.opacity, type == 'ticket' ? 1.0 : kHiddenOpacity);
      // Rendering must preserve the saved ticket-issuance setting.
      expect(field.definition.isHidden, isTrue);
      expect(tester.takeException(), isNull);
    });
  }
  for (final type in [
    'text',
    'email',
    'name',
    'surname',
    'phone',
    'city',
    'address',
    'nationality',
    'birth_year',
    'note',
  ]) {
    testWidgets(
      '$type answer preview cannot receive input but title remains editable',
      (tester) async {
        tester.view.physicalSize = const Size(1600, 1000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final field = FormFieldDraft(
          id: 204,
          type: type,
          title: type == 'address' ? '  ' : null,
          data: {},
          isRequired: false,
        );
        final form = FormEditorDraft(occasionId: 59, relatedFields: [field]);
        final bundle = FormEditBundle(
          form: form,
          productTypes: [],
          products: [],
          availableBankAccounts: [],
        );
        await tester.pumpWidget(
          MaterialApp(
            builder: DependencyMaterialBridge.builder,
            home: Scaffold(
              body: SingleChildScrollView(
                child: FormFieldsGenerator(bundle: bundle),
              ),
            ),
          ),
        );
        expect(tester.takeException(), isNull);
        // Only the field definition's title is editable, never a sample answer.
        final question = find.byType(TextFormField);
        final defaultTitle = find.descendant(
          of: question,
          matching: find.text(FormHelper.fieldTypeToLocale(type)),
        );
        final hintOpacity = find.ancestor(
          of: defaultTitle,
          matching: find.byType(AnimatedOpacity),
        ).first;
        expect(question, findsOneWidget);
        expect(tester.widget<AnimatedOpacity>(hintOpacity).opacity, 1);
        expect(field.definition.title, type == 'address' ? equals('  ') : isNull);
        await tester.tap(question);
        await tester.pumpAndSettle();
        expect(tester.widget<AnimatedOpacity>(hintOpacity).opacity, 1);
        await tester.enterText(question, 'Changed title');
        await tester.pumpAndSettle();
        expect(tester.widget<AnimatedOpacity>(hintOpacity).opacity, 0);
        expect(field.definition.title, 'Changed title');
        await tester.enterText(question, '');
        await tester.pumpAndSettle();
        expect(tester.widget<AnimatedOpacity>(hintOpacity).opacity, 1);
        expect(field.definition.title, isEmpty);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
}
