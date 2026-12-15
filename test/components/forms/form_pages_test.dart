import 'dart:convert';
import 'dart:io';

import 'package:auto_route/auto_route.dart';
import 'package:festapp_core/forms.dart';
import 'package:festapp_core/eshop.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_form_builder/flutter_form_builder.dart';
import 'package:fstapp/components/forms/form_session.dart';
import 'package:fstapp/components/forms/models/form_bundle.dart';
import 'package:fstapp/components/forms/models/holder_models/field_holder.dart';
import 'package:fstapp/components/forms/models/holder_models/form_holder.dart';
import 'package:fstapp/components/forms/widgets_editor/contribution_settings_editor.dart';
import 'package:fstapp/components/forms/widgets_view/contribution_field.dart';
import 'package:fstapp/components/forms/models/form_editor_draft.dart';
import 'package:fstapp/components/forms/models/form_field_draft.dart';
import 'package:fstapp/components/forms/views/form_editor_outline.dart';
import 'package:fstapp/components/forms/views/form_page.dart';
import 'package:fstapp/components/forms/widgets_editor/form_fields_navigation_controller.dart';
import 'package:fstapp/components/forms/widgets_editor/product_buyer_fields_editor.dart';
import 'package:fstapp/components/forms/widgets_editor/product_type_editor.dart';
import 'package:fstapp/components/forms/widgets_editor/ticket_product_editor_row.dart';
import 'package:fstapp/components/forms/views/order_preview_screen.dart';
import 'package:fstapp/components/forms/waitlist_commands.dart';
import 'package:fstapp/components/forms/waitlist_strings.dart';
import 'package:fstapp/widgets/app_dialog.dart';
import 'package:fstapp/widgets/dependency_material_bridge.dart';
import 'package:http/http.dart' as http;
import 'package:intl/intl.dart';
import 'package:fstapp/components/_shared/editor_action_bar.dart';
import 'package:fstapp/components/forms/db_forms.dart';
import 'package:fstapp/components/forms/views/form_editor_content.dart';
import 'package:fstapp/components/occasion/occasion_link_model.dart';
import 'package:fstapp/data_services/authorization_capabilities.dart';
import 'package:fstapp/data_services/rights_service.dart';
import 'package:timezone/data/latest_all.dart' as timezones;
import 'package:material_ui/material_ui.dart';

import '../../support/fixtures/root_supabase_fixture.dart';
import '../../support/fixtures/widget_environment_fixture.dart';

class _FormsRouter extends RootStackRouter {
  @override
  List<AutoRoute> get routes => [
    AutoRoute(
      path: '/',
      page: PageInfo(
        'FormFixture',
        builder: (_) => FormPage(formLink: 'navsteva'),
      ),
    ),
  ];
}

void main() {
  WidgetEnvironmentFixture.register();

  testWidgets('contribution settings drive the restricted native checkout', (tester) async {
    final catalog = jsonDecode(
      File('assets/translations/cs.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final env = WidgetEnvironmentFixture(
      locale: const Locale('cs'),
      translations: catalog,
    );
    tester.view.physicalSize = const Size(320, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final key = GlobalKey<FormBuilderState>();
    final controller = FormHolderController(globalKey: key);
    var settings = ContributionSettings.defaults;
    await env.pumpWidget(
      tester,
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, update) => Column(
              children: [
                ContributionSettingsButton(
                  field: FormFieldDefinition(title: 'Příspěvek na vodu'),
                  settings: settings,
                  onChanged: (value) => update(() => settings = value),
                ),
                FormBuilder(
                  key: key,
                  child: ContributionField(
                    controller: controller,
                    field: FormHolder.createFieldHolder(FormFieldDefinition(
                      id: 8,
                      type: FormMetadata.fieldTypeContribution,
                      isRequired: !settings.allowCustom,
                      data: settings.applyTo(null),
                    )),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final manualAmount = find.descendant(of: find.byType(ContributionField), matching: find.byType(TextField));
    expect(manualAmount, findsOneWidget);
    expect(find.byType(Slider), findsNothing);
    controller.itemsSubtotal = 450;
    key.currentState!.fields['8']!.didChange('');
    await tester.pumpAndSettle();
    expect(manualAmount, findsNothing);
    tester.view.physicalSize = const Size(390, 900);
    await tester.pumpAndSettle();
    final formatter = NumberFormat.percentPattern();
    Finder preset(int level) => find.descendant(
      of: find.byType(OutlinedButton),
      matching: find.text(formatter.format(level / 100)),
    );
    final fivePercent = preset(5);
    final tenPercent = preset(10);
    final fifteenPercent = preset(15);
    final sliderBounds = tester.getRect(find.byType(Slider));
    final center = tester.getCenter(tenPercent).dx;
    expect(center, closeTo(sliderBounds.center.dx, 1));
    expect(tester.getTopLeft(tenPercent).dy, greaterThan(sliderBounds.bottom));
    expect(tester.widget<Slider>(find.byType(Slider)).max, 20);
    expect(tester.widget<Slider>(find.byType(Slider)).divisions, 20);
    expect(find.text(formatter.format(.20)), findsOneWidget);
    expect(find.text(formatter.format(.10)), findsNWidgets(2));
    expect(
      center - tester.getCenter(fivePercent).dx,
      closeTo(tester.getCenter(fifteenPercent).dx - center, 1),
    );
    tester.view.physicalSize = const Size(320, 900);
    await tester.pumpAndSettle();
    final slider = find.byType(Slider);
    final fullTrack = tester.getRect(slider).deflate(16);
    final drag = await tester.startGesture(fullTrack.centerLeft);
    await drag.moveTo(fullTrack.centerRight);
    await tester.pumpAndSettle();
    expect(key.currentState!.fields['8']!.value, '90');
    expect(manualAmount, findsNothing);
    await drag.up();
    await tester.pumpAndSettle();
    final amountField = tester.widget<TextField>(manualAmount);
    expect(amountField.focusNode!.hasFocus, isTrue);
    expect(amountField.controller!.text, '90');
    expect(amountField.controller!.selection, const TextSelection(baseOffset: 0, extentOffset: 2));
    await tester.enterText(manualAmount, '120');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(key.currentState!.fields['8']!.value, '120');
    expect(manualAmount, findsNothing);
    final edit = find.text(catalog['FormContribution']['custom']);
    await tester.tap(edit);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(manualAmount).focusNode!.hasFocus, isTrue);
    await tester.enterText(manualAmount, '43');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(manualAmount, findsNothing);
    expect(key.currentState!.fields['8']!.value, '43');
    await tester.tap(edit);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(manualAmount).controller!.text, '43');
    await tester.tap(find.text(catalog['FormContribution']['skip']));
    await tester.pumpAndSettle();
    expect(key.currentState!.fields['8']!.value, '');
    expect(manualAmount, findsNothing);
    final sliderFocus = find.descendant(of: slider, matching: find.byType(FocusableActionDetector));
    tester.widget<FocusableActionDetector>(sliderFocus).focusNode!.requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.end);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(manualAmount).controller!.text, '90');
    expect(tester.widget<TextField>(manualAmount).focusNode!.hasFocus, isTrue);
    await tester.tap(find.text(catalog['FormContribution']['skip']));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Nastavení příspěvku'));
    await tester.pumpAndSettle();
    final contributionCopy = catalog['FormContribution'];
    expect(find.text(contributionCopy['orderScope']), findsOneWidget);
    final defaultMode = tester.widget<ChoiceChip>(find.byType(ChoiceChip).first);
    expect(defaultMode.selected, isTrue);
    expect((defaultMode.label as Text).data, contributionCopy['both']);
    expect(find.text(contributionCopy['preview']), findsOneWidget);
    expect(find.text('Příspěvek na vodu'), findsOneWidget);
    final preview = find.byType(ContributionField).last;
    final previewSlider = find.descendant(of: preview, matching: find.byType(Slider));
    final inputs = find.byType(TextFormField);
    String input(int index) => tester.widget<TextFormField>(inputs.at(index)).controller!.text;
    await tester.enterText(inputs.at(1), '40');
    await tester.pumpAndSettle();
    expect(input(0), '10, 20, 30');
    await tester.enterText(inputs.at(1), '20');
    await tester.pumpAndSettle();
    expect(input(0), '5, 10, 15');
    await tester.enterText(inputs.first, '4, 4, 12');
    await tester.pumpAndSettle();
    expect(find.text(contributionCopy['duplicateLevels']), findsOneWidget);
    expect(tester.widget<Slider>(previewSlider).max, 20);
    await tester.enterText(inputs.first, '4, 8, 12');
    await tester.pumpAndSettle();
    await tester.enterText(inputs.at(1), '32');
    await tester.pumpAndSettle();
    expect(input(0), '4, 8, 12');
    await tester.enterText(inputs.at(1), '20');
    await tester.pumpAndSettle();
    final fixed = find.text('Pevné částky');
    await tester.ensureVisible(fixed);
    await tester.tap(fixed);
    await tester.pumpAndSettle();
    expect(input(0), '50, 100, 150');
    expect(input(1), '200');
    expect(input(2), '10');
    expect(tester.widget<Slider>(previewSlider).max, 200);
    final preselect = find.text(contributionCopy['preselect']);
    await tester.ensureVisible(preselect);
    await tester.tap(preselect);
    await tester.pumpAndSettle();
    expect(input(3), '100');
    expect(tester.widget<Slider>(previewSlider).value, 100);
    final previewPreset = find.descendant(of: preview, matching: find.byType(OutlinedButton)).first;
    await tester.ensureVisible(previewPreset);
    await tester.tap(previewPreset);
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(previewSlider).value, 50);
    final usePreview = find.text(contributionCopy['usePreview']);
    await tester.ensureVisible(usePreview);
    await tester.tap(usePreview);
    await tester.pumpAndSettle();
    expect(input(3), '50');
    tester.widget<Slider>(previewSlider).onChanged!(70);
    await tester.pumpAndSettle();
    await tester.tap(usePreview);
    await tester.pumpAndSettle();
    expect(input(3), '70');
    await tester.ensureVisible(preselect);
    await tester.tap(preselect);
    await tester.pumpAndSettle();
    expect(key.currentState!.fields['8']!.value, '');
    expect(settings.percent, isTrue);
    await tester.enterText(inputs.at(1), '250');
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(previewSlider).max, 250);
    final percent = find.text(contributionCopy['percentage']);
    await tester.ensureVisible(percent);
    await tester.tap(percent);
    await tester.pumpAndSettle();
    expect(input(0), '4, 8, 12');
    expect(input(1), '20');
    await tester.tap(fixed);
    await tester.pumpAndSettle();
    expect(input(1), '250');
    await tester.enterText(inputs.at(1), '200');
    await tester.ensureVisible(find.text('Posuvník'));
    await tester.tap(find.text('Posuvník'));
    await tester.pumpAndSettle();
    final allowCustom = find.text(catalog['FormContribution']['allowCustom']);
    await tester.ensureVisible(allowCustom);
    await tester.tap(allowCustom);
    await tester.enterText(find.byType(TextFormField).last, '3');
    await tester.tap(find.text(catalog['Common']['save']));
    await tester.pumpAndSettle();
    expect(find.textContaining('Maximum musí'), findsWidgets);
    expect(find.byType(ContributionField), findsNWidgets(2));
    await tester.enterText(find.byType(TextFormField).last, '5');
    await tester.tap(find.text(catalog['Common']['save']));
    await tester.pumpAndSettle();
    expect(manualAmount, findsNothing);
    expect(find.byType(ChoiceChip), findsNothing);
    expect(tester.widget<Slider>(find.byType(Slider)).divisions, 40);
    expect(key.currentState!.validate(focusOnInvalid: false), isFalse);
    await tester.pump();
    expect(find.text(catalog['FormContribution']['restricted']), findsOneWidget);
    tester.widget<Slider>(find.byType(Slider)).onChanged!(15);
    await tester.pumpAndSettle();
    expect(key.currentState!.fields['8']!.value, '15');
    expect(key.currentState!.validate(focusOnInvalid: false), isTrue);
    key.currentState!.fields['8']!.didChange('17');
    await tester.pumpAndSettle();
    expect(key.currentState!.validate(focusOnInvalid: false), isFalse);

    tester.view.physicalSize = const Size(1100, 900);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Nastavení příspěvku'));
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(find.text(contributionCopy['preview'])).dx,
      greaterThan(tester.getTopRight(find.text(contributionCopy['orderScope'])).dx),
    );
    expect(tester.widget<Slider>(previewSlider).divisions, 40);
    await tester.tap(find.text(catalog['FormContribution']['showSliderPoints']));
    await tester.pumpAndSettle();
    final notes = find.text(catalog['FormContribution']['impact']);
    await tester.ensureVisible(notes);
    await tester.tap(notes);
    await tester.pumpAndSettle();
    final firstNote = find.byKey(const ValueKey(50));
    await tester.ensureVisible(firstNote);
    const purpose = 'Pomůžete zajistit vodu pro dobrovolníky.';
    await tester.tap(previewPreset);
    await tester.pumpAndSettle();
    await tester.enterText(firstNote, purpose);
    await tester.pumpAndSettle();
    expect(find.descendant(of: preview, matching: find.text(purpose)), findsOneWidget);
    await tester.tap(find.text(catalog['Common']['save']));
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(320, 900);
    await tester.pumpAndSettle();
    final shortcuts = find.descendant(of: find.byType(ContributionField), matching: find.byType(OutlinedButton));
    expect(shortcuts, findsNWidgets(3));
    expect(find.text(purpose), findsNothing);
    await tester.tap(shortcuts.first);
    await tester.pumpAndSettle();
    expect(key.currentState!.fields['8']!.value, '50');
    expect(tester.widget<Slider>(find.byType(Slider)).value, 50);
    expect(find.text(purpose), findsOneWidget);
    final track = tester.getRect(find.byType(Slider)).deflate(16);
    Offset point(int level) => Offset(
      track.left + track.width * level / 200, track.center.dy,
    );
    await tester.tapAt(point(100));
    await tester.pumpAndSettle();
    expect(key.currentState!.fields['8']!.value, '100');
    expect(find.text(purpose), findsOneWidget);
    await tester.dragFrom(point(100), point(200) - point(100));
    await tester.pumpAndSettle();
    expect(key.currentState!.fields['8']!.value, '200');
    expect(find.text(purpose), findsOneWidget);
    expect(manualAmount, findsNothing);

    late FieldHolder defaultField;
    late GlobalKey<FormBuilderState> liveKey;
    late FormHolderController live;
    late FormSession session;
    Future<void> mountCheckout(ContributionSettings settings) async {
      defaultField = FormHolder.createFieldHolder(FormFieldDefinition(
        id: 9,
        type: FormMetadata.fieldTypeContribution,
        data: settings.applyTo(null),
      ));
      liveKey = GlobalKey<FormBuilderState>();
      live = FormHolderController(globalKey: liveKey);
      final product = FieldHolder(
        id: 10,
        fieldType: FormMetadata.fieldTypeProductType,
        isRequired: false,
      );
      session = FormSession(
        form: FormBundle(definition: FormDefinition()),
        formHolder: FormHolder(fields: [product, defaultField], isCardDesign: true)
          ..controller = live,
        formKey: liveKey,
      );
      addTearDown(session.dispose);
      live.updateTotalPrice = session.recalculateTotals;
      await env.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: FormBuilder(
              key: liveKey,
              child: Column(
                children: [
                  FormBuilderField<FormOptionProductModel>(
                    name: '10',
                    builder: (_) => const SizedBox.shrink(),
                  ),
                  ListenableBuilder(
                    listenable: session,
                    builder: (_, _) => ContributionField(field: defaultField, controller: live),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> price(double subtotal, [String currency = 'CZK']) async {
      liveKey.currentState!.fields['10']!.didChange(
        FormOptionProductModel('1', 'Vstupné', price: subtotal, currencyCode: currency),
      );
      session.recalculateTotals();
      await tester.pumpAndSettle();
    }
    await mountCheckout(ContributionSettings.fromData({
      'contribution': {...ContributionSettings.defaults.toJson(), 'defaultLevel': 10},
    }));
    expect(defaultField.getValue(liveKey), isNull);
    await price(450);
    expect(defaultField.getValue(liveKey), 45);
    expect(session.totalPrice, 495);
    await price(600);
    expect(defaultField.getValue(liveKey), 60);
    expect(session.totalPrice, 660);
    expect(live.contributionForRefresh(defaultField), isNull);
    await tester.tap(find.text(contributionCopy['skip']));
    await tester.pumpAndSettle();
    await price(800);
    expect(defaultField.getValue(liveKey), isNull);
    expect(session.totalPrice, 800);
    expect(live.contributionForRefresh(defaultField), '');
    tester.widget<Slider>(find.byType(Slider)).onChanged!(15);
    await tester.pumpAndSettle();
    expect(live.contributionForRefresh(defaultField), '120');
    await price(1000);
    expect(session.totalPrice, 1120);

    const currencies = ['CZK', 'EUR'];
    final profiles = ContributionSettings.fixedDefaultsForCurrencies(currencies);
    ContributionSettings preselected(String currency, int amount) =>
        ContributionSettings.fromData({
          'contribution': {
            ...profiles.forCurrency(currency).toJson(),
            'defaultLevel': amount,
          },
        });
    await mountCheckout(profiles
        .withCurrencyProfile('CZK', preselected('CZK', 50), currencies)
        .withCurrencyProfile('EUR', preselected('EUR', 5), currencies));
    await price(450);
    expect(defaultField.getValue(liveKey), 50);
    expect(tester.widget<Slider>(slider).max, 200);
    await price(18, 'EUR');
    expect(defaultField.getValue(liveKey), 5);
    expect(tester.widget<Slider>(slider).max, 20);
    expect(session.totalPrice, 23);
    await tester.tap(find.byType(OutlinedButton).last);
    await tester.pumpAndSettle();
    expect(defaultField.getValue(liveKey), 15);
    await price(450);
    expect(defaultField.getValue(liveKey), isNull);
    expect(session.totalPrice, 450);
  });


  testWidgets(
    'a notified reopening saves only after confirmation and closing saves directly',
    (tester) async {
      timezones.initializeTimeZones();
      tester.view.physicalSize = const Size(1600, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      RightsService.occasionLinkModelNotifier.value = OccasionLinkModel(
        capabilities: {AuthorizationCapabilities.formsWrite: true},
      );
      addTearDown(() => RightsService.occasionLinkModelNotifier.value = null);
      final form = FormEditorDraft(
        link: 'ples',
        isOpen: false,
        data: {
          'schedule': {'start_time': '2099-01-01T12:00:00Z'},
          'sale_opening_notifications': {'enabled': true, 'collection_paused': true},
        },
      );
      final savedOpenStates = <bool?>[];
      final environment = WidgetEnvironmentFixture(
        locale: const Locale('cs'),
        translations: (jsonDecode(
          File('assets/translations/cs.json').readAsStringSync(),
        ) as Map).cast<String, dynamic>(),
      );
      await environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: FormEditorContent(
            formLink: 'ples',
            saveForm: (draft) async {
              savedOpenStates.add(draft.definition.isOpen);
              return draft;
            },
            loadBundle: (_) async => FormEditBundle(
              form: form,
              productTypes: [],
              products: [],
              availableBankAccounts: [],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final availabilityToggle = find.byType(Switch).first;
      await tester.ensureVisible(availabilityToggle);
      await tester.tap(availabilityToggle);
      await tester.pumpAndSettle();
      expect(form.definition.isOpen, isTrue);
      await tester.tap(find.text('Uložit'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Potvrdit otevření formuláře?'), findsOneWidget);
      expect(savedOpenStates, isEmpty);
      expect(
        find.textContaining('systém začne odesílat e-maily'),
        findsOneWidget,
      );
      await tester.tap(find.text('Pokračovat v úpravách'));
      await tester.pumpAndSettle();
      expect(find.text('Potvrdit otevření formuláře?'), findsNothing);
      expect(savedOpenStates, isEmpty);
      expect(
        tester.widget<EditorActionBar>(find.byType(EditorActionBar)).hasChanges,
        isTrue,
      );
      await tester.tap(find.text('Uložit'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('Potvrdit a uložit'));
      await tester.pumpAndSettle();
      expect(savedOpenStates, [true]);
      expect(
        tester.widget<EditorActionBar>(find.byType(EditorActionBar)).hasChanges,
        isFalse,
      );

      await tester.ensureVisible(availabilityToggle);
      await tester.tap(availabilityToggle);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Uložit'));
      await tester.pumpAndSettle();
      expect(find.text('Potvrdit otevření formuláře?'), findsNothing);
      expect(savedOpenStates, [true, false]);

      form.relatedFields.add(FormFieldDraft(
        type: FormMetadata.fieldTypeProductType,
        productType: ProductTypeModel(
          id: 40,
          title: 'Vstupné',
          products: [
            ProductModel(id: 1, title: 'Dítě', price: 0, currencyCode: 'USD'),
            ProductModel(id: 2, title: 'Dospělý', price: 450, currencyCode: 'CZK'),
            ProductModel(id: 3, title: 'Dospělý', price: 18, currencyCode: 'EUR'),
          ],
        ),
      ));
      final addField = find.text('Přidat pole').first;
      await tester.ensureVisible(addField);
      await tester.tap(addField);
      await tester.pumpAndSettle();
      final contributionOption = find.text('Dobrovolný příspěvek').last;
      await tester.ensureVisible(contributionOption);
      await tester.tap(contributionOption);
      await tester.pumpAndSettle();
      final addedField = form.rootFields.singleWhere(
        (field) => field.definition.type == FormMetadata.fieldTypeContribution,
      );
      final contribution = ContributionSettings.fromData(addedField.definition.data);
      expect(contribution.basis, ContributionBasis.fixed);
      expect(contribution.presets, [50, 100, 150]);
      expect(contribution.defaultLevel, isNull);
      expect(ContributionSettings.fromData(null).basis, ContributionBasis.percent);
      expect(contribution.currencyProfiles.keys, ['CZK', 'EUR']);
      final editor = find.byType(ContributionSettingsEditor);
      Finder inline(Finder matching) => find.descendant(of: editor, matching: matching);
      expect(inline(find.text('Náhled pro kupujícího')), findsNothing);
      expect(inline(find.text('Dobrovolný příspěvek')), findsOneWidget);
      expect(inline(find.text('Použít výběr z náhledu jako výchozí')), findsNothing);
      final slider = inline(find.byType(Slider));
      expect(tester.widget<Slider>(slider).max, 200);
      final title = find.byWidgetPredicate(
        (widget) =>
            widget is TextField &&
            widget.decoration?.hintText == 'Dobrovolný příspěvek',
      );
      await tester.enterText(title, 'Podpořte kapelu');
      await tester.pumpAndSettle();
      final heading = inline(find.text('Podpořte kapelu'));
      expect(heading, findsOneWidget);
      expect(tester.getTopLeft(heading).dx, tester.getTopLeft(editor).dx);
      final beforePreview = jsonEncode(form.toEditedJson());
      Future<void> tap(Finder target) async {
        await tester.ensureVisible(target);
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      await tap(inline(find.byType(OutlinedButton)).first);
      expect(tester.widget<Slider>(slider).value, 50);
      await tap(inline(find.text('EUR')));
      expect(tester.widget<Slider>(slider).max, 20);
      expect(tester.widget<Slider>(slider).value, 0);
      await tap(inline(find.byType(OutlinedButton)).first);
      expect(tester.widget<Slider>(slider).value, 5);
      expect(jsonEncode(form.toEditedJson()), beforePreview);
      await tap(inline(find.byType(ContributionSettingsButton)));
      final dialog = find.byType(AppAlertDialog);
      final presets = find.descendant(of: dialog, matching: find.byType(TextFormField)).first;
      expect(tester.widget<TextFormField>(presets).controller!.text, '5, 10, 15');
      await tester.enterText(presets, '3, 6, 9');
      await tap(find.descendant(of: dialog, matching: find.text('Uložit')));
      final updated = ContributionSettings.fromData(addedField.definition.data);
      expect(updated.forCurrency('CZK').presets, [50, 100, 150]);
      expect(updated.forCurrency('EUR').presets, [3, 6, 9]);
      await tap(inline(find.byType(OutlinedButton)).first);
      expect(tester.widget<Slider>(slider).value, 3);
      tester.view.physicalSize = const Size(320, 900);
      await environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ContributionSettingsEditor(
                field: addedField.definition.copyWith(isRequired: true),
                settings: ContributionSettings.defaults,
                currencies: const ['CZK', 'EUR'],
                onChanged: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(inline(find.text('Podpořte kapelu *')), findsOneWidget);
      expect(inline(find.text('Bez příspěvku')), findsNothing);
      expect(inline(find.textContaining('Ukázková cena položek')), findsOneWidget);
      await tap(inline(find.text('EUR')));
      expect(tester.widget<Slider>(slider).max, 20);

      final shared = ContributionSettings.fixedDefaults('CZK');
      var draft = shared;
      Future<void> mountCurrencySetup(List<String> currencies) async {
        await environment.pumpWidget(
          tester,
          MaterialApp(
            builder: DependencyMaterialBridge.builder,
            home: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: StatefulBuilder(
                  builder: (context, update) => ContributionSettingsEditor(
                    field: addedField.definition,
                    settings: draft,
                    currencies: currencies,
                    onChanged: (value) => update(() => draft = value),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await mountCurrencySetup(['CZK', 'EUR']);
      expect(
        inline(find.text('Společné pevné částky pro všechny měny')),
        findsOneWidget,
      );
      await tap(inline(find.text('EUR')));
      final suggest = inline(find.text('Navrhnout samostatné částky pro EUR'));
      await tap(suggest);
      expect(tester.widget<TextFormField>(presets).controller!.text, '5, 10, 15');
      await tap(find.descendant(of: dialog, matching: find.text('Zrušit')));
      expect(draft, same(shared));
      expect(tester.widget<Slider>(slider).max, 200);

      await tap(suggest);
      await tap(find.descendant(of: dialog, matching: find.text('Uložit')));
      expect(inline(find.text('Vlastní nastavení pro EUR')), findsOneWidget);
      expect(tester.widget<Slider>(slider).max, 20);
      expect(draft.forCurrency('CZK').toJson(), shared.toJson());
      await mountCurrencySetup(['CZK', 'EUR', 'GBP']);
      await tap(inline(find.text('GBP')));
      expect(inline(find.text('Doporučené částky pro GBP')), findsOneWidget);
      expect(draft.currencyProfiles.containsKey('GBP'), isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'outline scrolls during a drag and drops at the current pointer',
    (tester) async {
      final pages = [
        for (var index = 0; index < 12; index++)
          FormPageDefinition(
            id: 'page-$index',
            order: index,
            title: 'Stránka ${index + 1}',
          ),
      ];
      final fields = <FormFieldNavigationItem>[
        for (var index = 0; index < pages.length; index++)
          FormFieldNavigationItem(
            field: FormFieldDraft.fromDefinition(
              FormFieldDefinition(id: index, type: 'text', pageId: pages[index].id),
            ),
            identity: index,
            title: 'Otázka ${index + 1}',
          ),
      ];
      ({FormFieldDraft field, String pageId, FormFieldDraft? before})? drop;
      final environment = WidgetEnvironmentFixture(
        locale: const Locale('cs'),
        translations: (jsonDecode(
          File('assets/translations/cs.json').readAsStringSync(),
        ) as Map).cast<String, dynamic>(),
      );
      await environment.pumpWidget(
        tester,
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 216,
                height: 300,
                child: FormEditorOutline(
                  fields: fields,
                  pages: pages,
                  selectedIdentity: null,
                  selectedSection: null,
                  onAvailability: () {},
                  onIntroduction: () {},
                  onField: (_) {},
                  onPlacePageField: (field, pageId, before) {
                    drop = (field: field, pageId: pageId, before: before);
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final source = find.byKey(const ValueKey<(String, Object)>(('drag-field', 0)));
      final viewport = tester.getRect(find.byType(ListView));
      final scroll = tester.state<ScrollableState>(find.byType(Scrollable));
      final gesture = await tester.startGesture(tester.getCenter(source));
      await gesture.moveBy(const Offset(0, 12));
      final pointer = Offset(viewport.center.dx, viewport.bottom - 12);
      await gesture.moveTo(pointer);

      FormFieldNavigationItem? target;
      FormFieldDraft? before;
      for (var frame = 0; frame < 160 && target == null; frame++) {
        await tester.pump(const Duration(milliseconds: 56));
        for (final item in fields.skip(3)) {
          final finder = find.byKey(ValueKey<Object>(item.identity));
          if (finder.evaluate().isNotEmpty &&
              tester.getRect(finder).contains(pointer)) {
            target = item;
            if (pointer.dy < tester.getRect(finder).center.dy) {
              before = item.field;
            }
            break;
          }
        }
      }
      expect(scroll.position.pixels, greaterThan(0));
      expect(target, isNotNull);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(drop?.field, same(fields.first.field));
      expect(drop?.pageId, target!.field.definition.pageId);
      expect(drop?.before, same(before));
      expect(tester.takeException(), isNull);
    },
  );


  testWidgets(
    'read-only product preview shows buyer questions without edit controls',
    (tester) async {
      final field = FormFieldDraft(
        type: 'product_type',
        productType: ProductTypeModel(
          title: 'Trička',
          products: [
            ProductModel(
              id: 10,
              title: 'Tričko',
              price: 300,
              currencyCode: 'CZK',
              maxPerParticipant: 6,
              allowsQuantity: true,
              buyerFields: [
                ProductBuyerField(
                  id: 'size',
                  type: ProductBuyerFieldType.select,
                  label: 'Velikost',
                  required: true,
                  options: const [
                    ProductBuyerChoice(id: 's', label: 'S'),
                    ProductBuyerChoice(id: 'm', label: 'M'),
                  ],
                ),
                ProductBuyerField(
                  id: 'note',
                  type: ProductBuyerFieldType.text,
                  label: 'Věnování',
                  required: false,
                ),
              ],
            ),
            ProductModel(
              id: 11,
              title: 'Vstupné',
              price: 250,
              currencyCode: 'CZK',
              maxPerParticipant: 6,
              allowsQuantity: false,
            ),
          ],
        ),
      );
      final environment = WidgetEnvironmentFixture(
        locale: const Locale('cs'),
        translations: (jsonDecode(
          File('assets/translations/cs.json').readAsStringSync(),
        ) as Map).cast<String, dynamic>(),
      );
      await environment.pumpWidget(
        tester,
        MaterialApp(
          builder: DependencyMaterialBridge.builder,
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 320,
                child: Builder(
                  builder: (context) =>
                      ProductTypeEditorWidgets.buildProductTypeReadOnly(
                        context,
                        field,
                      ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Velikost · Povinná odpověď', findRichText: true), findsOne);
      expect(find.text('S, M'), findsOne);
      expect(find.text('Maximum kusů na účastníka: 6'), findsOne);
      expect(find.text('Maximum kusů na účastníka: 1'), findsNothing);
      expect(find.text('Věnování', findRichText: true), findsOne);
      expect(find.text('Údaje k produktu'), findsNothing);
      expect(find.byType(TextField), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('product row shows only configured details and opens settings from its menu', (
    tester,
  ) async {
    final products = [
      ProductModel(title: 'Vstupné', allowsQuantity: false, maxPerParticipant: 6),
      ProductModel(title: 'Program'),
      ProductModel(title: 'Plakát', allowsQuantity: true, maxPerParticipant: 3),
      ProductModel(
        title: 'Tričko',
        allowsQuantity: true,
        maxPerParticipant: 1,
        buyerFields: [
          ProductBuyerField(
            id: 'size',
            type: ProductBuyerFieldType.text,
            label: 'Velikost',
            required: false,
          ),
        ],
      ),
    ];
    final environment = WidgetEnvironmentFixture(
      locale: const Locale('cs'),
      translations: (jsonDecode(
        File('assets/translations/cs.json').readAsStringSync(),
      ) as Map).cast<String, dynamic>(),
    );
    await environment.pumpWidget(
      tester,
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(
          body: ListView(
            children: [
              for (var index = 0; index < products.length; index++)
                TicketProductEditorRow(
                  readProduct: () => products[index],
                  replaceProduct: (product) => products[index] = product,
                  availableCurrencies: const ['CZK'],
                  onDelete: () {},
                ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Finder inRow(int index, Finder matching) => find.descendant(
      of: find.byType(TicketProductEditorRow).at(index),
      matching: matching,
    );
    final details = find.text('Údaje k produktu');
    for (final index in [0, 1]) {
      expect(inRow(index, details), findsNothing);
      expect(
        inRow(index, find.textContaining('Maximum kusů na účastníka')),
        findsNothing,
      );
    }
    expect(inRow(2, details), findsOneWidget);
    expect(inRow(2, find.text('Maximum kusů na účastníka: 3')), findsOneWidget);
    expect(inRow(3, details), findsOneWidget);
    expect(inRow(3, find.text('Velikost', findRichText: true)), findsOneWidget);
    expect(find.text('Maximum kusů na účastníka: 1'), findsNothing);

    await tester.tap(inRow(0, find.byIcon(Icons.more_vert)));
    await tester.pumpAndSettle();
    final menuItem = find.byType(PopupMenuItem<String>);
    expect(menuItem, findsOneWidget);
    expect(
      find.descendant(of: menuItem, matching: find.text('Nastavení produktu')),
      findsOneWidget,
    );
    await tester.tap(menuItem);
    await tester.pumpAndSettle();
    expect(find.text('Sklad celkem'), findsOneWidget);

    await tester.tap(find.widgetWithText(OutlinedButton, 'Údaje k produktu'));
    await tester.pumpAndSettle();
    expect(find.byType(ProductBuyerFieldsEditor), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('product editor opts in to quantity and retains existing question IDs', (tester) async {
    tester.view.physicalSize = const Size(360, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final product = ProductModel(
      title: 'Festivalové tričko',
      allowsQuantity: true,
      buyerFields: [
        ProductBuyerField(id: 'note', type: ProductBuyerFieldType.text,
          label: 'Vzkaz', required: false),
      ],
    );
    ProductModel? saved;
    final env = WidgetEnvironmentFixture(
      locale: const Locale('cs'),
      translations: (jsonDecode(
        File('assets/translations/cs.json').readAsStringSync(),
      ) as Map).cast<String, dynamic>(),
    );
    await env.pumpWidget(tester, MaterialApp(
      builder: DependencyMaterialBridge.builder,
      home: Scaffold(body: Builder(builder: (context) => TextButton(
        child: const Text('Upravit tričko'),
        onPressed: () async {
          saved = await ProductBuyerFieldsEditor.show(context, product);
        },
      ))),
    ));
    Future<void> tapText(String label) async {
      final target = find.text(label).first;
      await tester.ensureVisible(target);
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    await tapText('Upravit tričko');
    final limit = find.byType(DropdownButtonFormField<int>);
    expect(tester.state<FormFieldState<int>>(limit).value, 1);
    expect(find.text('1 kus'), findsOneWidget);
    expect(find.text('Limit na účastníka'), findsOneWidget);
    expect(find.text('Vzkaz'), findsOneWidget);
    expect(find.byType(TextFormField), findsNothing);
    await tester.tap(limit);
    await tester.pumpAndSettle();
    expect(find.text('2 kusy'), findsOneWidget);
    await tapText('5 kusů');
    expect(tester.state<FormFieldState<int>>(limit).value, 5);
    expect(find.text('5 kusů'), findsOneWidget);

    await tapText('Přidat otázku');
    await tapText('Výběr více možností');
    final fields = find.byType(TextFormField);
    expect(fields, findsNWidgets(2));
    await tester.tap(find.widgetWithText(ListTile, 'Název otázky'));
    await tester.pumpAndSettle();
    expect(fields, findsNothing);
    await tapText('Uložit');
    expect(saved, isNull);
    expect(fields, findsNWidgets(2));

    await tester.ensureVisible(fields.first);
    await tester.enterText(fields.first, 'Doplňky');
    await tester.ensureVisible(fields.last);
    await tester.enterText(fields.last, 'Visačka');
    await tapText('Uložit');

    expect(saved?.maxPerParticipant, 5);
    expect(saved?.buyerFields?.first.id, 'note');
    expect(saved?.buyerFields?.last.label, 'Doplňky');
    expect(saved?.buyerFields?.last.type, ProductBuyerFieldType.selectMany);
    expect(saved?.buyerFields?.last.options.single.label, 'Visačka');
    expect(product.maxPerParticipant, isNull);
  });

  test('page editing keeps original question and participant identities', () {
    final contact = FormFieldDraft(id: 1, type: 'email');
    final ticket = FormFieldDraft(id: 2, type: 'ticket');
    final person = FormFieldDraft(id: 3, type: 'name', isTicketField: true);
    final draft = FormEditorDraft(
      id: 2,
      relatedFields: [contact, ticket, person],
    );
    draft.acceptSaveBaseline();
    String title(int index) => 'Page ${index + 1}';

    draft.addPage(title);
    draft.addPage(title);
    final pages = draft.definition.pages;
    draft.moveField(ticket, pages.last.id);
    draft.reorderPage(pages.last.id, 1);
    expect(draft.validPages, isTrue);
    expect(draft.hasStructuralEdits, isTrue);
    final saved = draft.savePatch(replacePaymentSelection: false).request(0);
    expect(saved['client_capabilities'], ['form_pages_v1']);
    expect((saved['pages'] as List)[1]['id'], pages.last.id);
    final roundTrip = FormEditorDraft.fromJson(
      (jsonDecode(jsonEncode(draft.toJson())) as Map).cast<String, dynamic>(),
    );
    expect(roundTrip.relatedFields[1].definition.id, ticket.definition.id);
    expect(roundTrip.relatedFields[1].definition.pageId, pages.last.id);
    expect(roundTrip.relatedFields[2].definition.pageId, isNull);

    roundTrip.acceptSaveBaseline();
    roundTrip.removePage(pages[1].id, pages[0].id);
    roundTrip.removePage(pages.last.id, pages[0].id);
    expect(
      roundTrip.savePatch(replacePaymentSelection: false).request(0)['pages'],
      isEmpty,
    );
    expect(roundTrip.relatedFields.map((field) => field.definition.id), [
      1,
      2,
      3,
    ]);
    expect(
      roundTrip.relatedFields.every((field) => field.definition.pageId == null),
      isTrue,
    );
  });

  test('page placement preserves sibling positions and ticket children', () {
    final email = FormFieldDraft(id: 1, type: 'email', order: 0);
    final ticket = FormFieldDraft(id: 2, type: 'ticket', order: 1);
    final note = FormFieldDraft(id: 3, type: 'text', order: 2);
    final child = FormFieldDraft(
      id: 4,
      type: 'name',
      order: 9,
      isTicketField: true,
    );
    final childDefinition = child.definition;
    final draft = FormEditorDraft(
      id: 7,
      relatedFields: [email, ticket, child, note],
    );
    draft.addPage((i) => 'Page ${i + 1}');
    final first = draft.definition.pages.first.id;
    final last = draft.definition.pages.last.id;
    draft.acceptSaveBaseline();
    draft.placePageField(email, first, before: ticket);
    draft.placePageField(email, first, before: email);
    draft.placePageField(child, first);
    draft.placePageField(note, 'missing');
    draft.placePageField(note, last, before: email);
    expect(draft.hasStructuralEdits, isFalse);

    draft.placePageField(ticket, last);
    draft.placePageField(email, last, before: ticket);
    draft.placePageField(note, last, before: ticket);
    expect(draft.rootsInPageOrder, [email, note, ticket]);
    draft.placePageField(ticket, last, before: note);
    expect(draft.rootsInPageOrder, [email, ticket, note]);
    draft.placePageField(email, last);
    expect(draft.rootsInPageOrder, [ticket, note, email]);

    final added = FormFieldDraft(type: 'text');
    draft.relatedFields.add(added);
    expect(draft.validPages, isFalse);
    expect(draft.rootsInPageOrder.last, same(added));
    draft.placePageField(added, first);
    expect(draft.validPages, isTrue);
    expect(draft.rootFields, [added, ticket, note, email]);
    expect(child.definition, same(childDefinition));

    final request = draft.savePatch(replacePaymentSelection: false).request(0);
    final fields = request['form_fields'] as List;
    expect(fields.map((f) => f['order']), [0, 1, 2, 3, 9]);
    expect(fields.map((f) => f['page_id']), [first, last, last, last, null]);
    final decoded = FormEditorDraft.fromJson(
      (jsonDecode(jsonEncode(draft.toJson())) as Map).cast<String, dynamic>(),
    );
    expect(decoded.rootsInPageOrder.map((f) => f.definition.id), [
      null,
      2,
      3,
      1,
    ]);

    draft.reorderPage(last, 0);
    draft.removePage(last, first);
    expect(draft.definition.pages, isEmpty);
    expect(draft.rootFields, [ticket, note, email, added]);
    expect(draft.rootFields.every((f) => f.definition.pageId == null), isTrue);
    expect(child.definition, same(childDefinition));
  });

  test(
    'refreshed offer allows waiting substitutes and drops resolved people',
    () {
      final bundle = {
        'slots': [
          {'ticketId': 1, 'outcome': 'pending'},
          {'ticketId': 3, 'outcome': 'accepted'},
        ],
        'tickets': [
          {'id': 1, 'lifecycle': 'offered'},
          {'id': 2, 'lifecycle': 'waiting'},
          {'id': 3, 'lifecycle': 'admitted'},
          {'id': 4, 'lifecycle': 'offered'},
          {'id': 5, 'lifecycle': 'withdrawn'},
        ],
      };
      expect(selectableWaitlistOfferTickets(bundle), [1, 2]);
    },
  );

  testWidgets(
    'customer opens the existing summary after three one-question pages',
    (tester) async {
      final pages = [
        const FormPageDefinition(id: 'contact', order: 0, title: 'Kontakt'),
        const FormPageDefinition(id: 'visit', order: 1, title: 'Návštěva'),
        const FormPageDefinition(id: 'message', order: 2, title: 'Zpráva'),
      ];
      final fields = [
        FormFieldDefinition(
          id: 1,
          pageId: pages[0].id,
          title: 'E-mail',
          type: 'email',
          isRequired: true,
        ),
        FormFieldDefinition(
          id: 2,
          pageId: pages[1].id,
          title: 'Den návštěvy',
          type: 'text',
          isRequired: true,
        ),
        FormFieldDefinition(
          id: 3,
          pageId: pages[2].id,
          type: 'text',
          isRequired: true,
        ),
      ];
      final data = FormDefinition(
        isOpen: true,
        key: '31d37a40-8ae3-42e6-9271-ed48fe1762b9',
        demoSimulation: true,
        pages: pages,
        relatedFields: fields,
        registrationMode: 'regular',
      ).toJson()..['demo_simulation'] = true;
      final supabase = await tester.runAsync(
        () => RootSupabaseFixture.open((request) {
          if (request.url.path == '/functions/v1/waitlist-commands') {
            final commandId = jsonDecode(request.body)['commandId'];
            return http.Response(
              jsonEncode({
                'status': 'applied',
                'code': 200,
                'sync': {'replacements': []},
                'mutation': {
                  'commandId': commandId,
                  'receiptId': commandId,
                  'replayed': false,
                  'occurredAt': '2026-12-03T12:00:00Z',
                },
                'data': {
                  'order': {'order_symbol': '42'},
                },
              }),
              200,
              headers: {'content-type': 'application/json'},
              request: request,
            );
          }
          expect(request.url.path, '/rest/v1/rpc/get_form_by_link');
          expect(
            jsonDecode(request.body)['input_data']['client_capabilities'],
            contains('form_pages_v1'),
          );
          return http.Response(
            jsonEncode({'code': 200, 'data': data}),
            200,
            headers: {'content-type': 'application/json'},
            request: request,
          );
        }),
      );
      addTearDown(() => supabase!.dispose());
      final env = WidgetEnvironmentFixture(
        locale: const Locale('cs'),
        translations: (jsonDecode(
          File('assets/translations/cs.json').readAsStringSync(),
        ) as Map).cast<String, dynamic>(),
      );
      final router = _FormsRouter();
      await env.pumpWidget(
        tester,
        MaterialApp.router(
          routerConfig: router.config(),
          builder: DependencyMaterialBridge.builder,
        ),
      );
      await tester.pumpAndSettle();
      final next = find.text('Další');
      final back = find.text('Zpět');
      final answer = find.byType(TextField);
      expect(find.text('Stránka 1 z 3'), findsOneWidget);
      expect(answer, findsOneWidget);
      await tester.ensureVisible(next);
      await tester.tap(next);
      await tester.pumpAndSettle();
      expect(find.text('Stránka 1 z 3'), findsOneWidget);
      await tester.enterText(answer, 'jana@example.com');
      await tester.testTextInput.receiveAction(TextInputAction.next);
      await tester.pumpAndSettle();
      expect(find.text('Stránka 2 z 3'), findsOneWidget);
      await tester.enterText(answer, 'Sobota');
      await tester.tap(next);
      await tester.pumpAndSettle();
      expect(find.text('Stránka 3 z 3'), findsOneWidget);
      await tester.tap(back);
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(answer).controller!.text, 'Sobota');
      await tester.tap(back);
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(answer).controller!.text,
        'jana@example.com',
      );
      await tester.tap(next);
      await tester.pumpAndSettle();
      await tester.tap(next);
      await tester.pumpAndSettle();
      await tester.enterText(answer, 'Prosím o bezbariérový vstup.');
      final finish = find.text('Přejít k souhrnu');
      await tester.ensureVisible(finish);
      await tester.tap(finish);
      await tester.pumpAndSettle();
      final summary = find.byType(OrderPreviewScreen);
      expect(summary, findsOneWidget);
      final answers = tester
          .widgetList<SelectableText>(
            find.descendant(of: summary, matching: find.byType(SelectableText)),
          )
          .map((widget) => widget.textSpan?.toPlainText())
          .whereType<String>();
      for (final answer in [
        'Sobota',
        'jana@example.com',
        'Prosím o bezbariérový vstup.',
      ]) {
        expect(answers.any((row) => row.endsWith(answer)), isTrue);
      }
      final backToAnswers = find.text('Zpět k odpovědím');
      await tester.ensureVisible(backToAnswers);
      await tester.tap(backToAnswers);
      await tester.pumpAndSettle();
      expect(find.text('Stránka 3 z 3'), findsOneWidget);
      expect(
        tester.widget<TextField>(answer).controller!.text,
        'Prosím o bezbariérový vstup.',
      );
      expect(supabase!.requests, hasLength(1));

      // Open the same saved definition in waitlist mode through the real route.
      await env.pumpWidget(tester, const SizedBox.shrink());
      data['demo_simulation'] = false;
      data['registrationMode'] = 'waitlist';
      data['form_revision'] = 'waitlist-revision';
      await env.pumpWidget(
        tester,
        MaterialApp.router(
          routerConfig: _FormsRouter().config(),
          builder: DependencyMaterialBridge.builder,
        ),
      );
      await tester.pumpAndSettle();
      for (final (index, value) in [
        'jana@example.com',
        'Sobota',
        'Děkuji',
      ].indexed) {
        await tester.ensureVisible(answer);
        await tester.enterText(answer, value);
        final submit = index == 2 ? finish : next;
        await tester.ensureVisible(submit);
        await tester.tap(submit);
        await tester.pumpAndSettle();
      }
      final waitlistReview = tester.widget<OrderPreviewScreen>(summary);
      expect(waitlistReview.joinsWaitlist, isTrue);
      expect(
        find.descendant(
          of: summary,
          matching: find.text(WaitlistStrings.register),
        ),
        findsOneWidget,
      );
      expect(
        supabase.requests,
        hasLength(2),
        reason: 'Opening the summary never joins the waitlist',
      );
      final register = find.descendant(
        of: summary,
        matching: find.text(WaitlistStrings.register),
      );
      await tester.ensureVisible(register);
      await tester.pumpAndSettle();
      await tester.tap(register);
      await tester.pump();
      final registered = find.textContaining(
        '${WaitlistStrings.registered} 42.',
      );
      // The Supabase SDK encodes and decodes function bodies in a real isolate.
      for (
        var attempt = 0;
        attempt < 100 && registered.evaluate().isEmpty;
        attempt++
      ) {
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
      }
      expect(summary, findsNothing);
      expect(registered, findsOneWidget);
      final requests = supabase.requests.where(
        (request) => request.url.path.endsWith('/waitlist-commands'),
      );
      expect(requests, hasLength(1));
      final packet = jsonDecode(requests.single.body) as Map;
      expect(packet['operation'], 'register');
      final payload = packet['payload'] as Map;
      expect(payload['form_revision'], 'waitlist-revision');
      expect(payload['fields'], [
        {'1': 'jana@example.com'},
        {'2': 'Sobota'},
        {'3': 'Děkuji'},
      ]);
    },
  );
}
