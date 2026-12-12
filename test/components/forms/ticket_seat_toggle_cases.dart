import 'package:fstapp/widgets/dependency_material_bridge.dart';
import '../../support/fixtures/widget_environment_fixture.dart';
import 'package:festapp_core/forms.dart';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:festapp_core/eshop.dart';
import 'package:fstapp/components/features/feature.dart';
import 'package:fstapp/components/features/feature_constants.dart';
import 'package:fstapp/components/features/services_feature.dart';
import 'package:fstapp/components/forms/form_strings.dart';
import 'package:fstapp/components/forms/models/form_field_draft.dart';
import 'package:fstapp/components/forms/models/form_editor_draft.dart';
import 'package:fstapp/components/forms/widgets_editor/ticket_editor_widgets.dart';
import 'package:fstapp/components/inventory/views/inventory_strings.dart';
import 'package:fstapp/components/occasion/occasion_link_model.dart';
import 'package:fstapp/components/occasion/occasion_model.dart';
import 'package:fstapp/data_services/rights_service.dart';

late WidgetEnvironmentFixture _environment;

void main() {
  WidgetEnvironmentFixture.register();
  setUpAll(() {
    _environment = WidgetEnvironmentFixture(
        locale: const Locale('cs'),
        translations:
            jsonDecode(File('assets/translations/cs.json').readAsStringSync())
                as Map<String, dynamic>);
  });

  testWidgetsWithEnvironment(() => _environment,
      'guest sex switch keeps the order field and reuses the guest field',
      (tester) async {
    final ticket = FormFieldDraft(type: FormMetadata.fieldTypeTicket);
    final orderSex = FormFieldDraft(
      id: 17,
      type: FormMetadata.fieldTypeSex,
      isTicketField: false,
      isHidden: false,
    );
    final services = ServicesFeature(
      code: FeatureConstants.services,
      mode: FeatureConstants.servicesModeCapacityGroups,
    );
    final form = FormEditorDraft(
      occasionId: 59,
      occasionModel: OccasionModel(
        isOpen: true,
        isHidden: false,
        isPromoted: false,
        features: [services],
      ),
      relatedFields: [ticket, orderSex],
    );
    late StateSetter refreshEditor;
    await _environment.pumpWidget(
      tester,
      MaterialApp(
        builder: DependencyMaterialBridge.builder,
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              refreshEditor = setState;
              return TicketEditorWidgets.buildTicketEditor(
                context, form, ticket, [], () => setState(() {}),
              );
            },
          ),
        ),
      ),
    );
    final toggle = find.widgetWithText(
      SwitchListTile, InventoryStrings.roomFormSexPerGuest,
    );
    expect(toggle, findsNothing);
    refreshEditor(() => services.isEnabled = true);
    await tester.pumpAndSettle();
    expect(toggle, findsNothing);
    refreshEditor(() => services.roomRulesEnabled = true);
    await tester.pumpAndSettle();
    expect(toggle, findsOneWidget);
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    final guestSex = form.relatedFields.singleWhere(
      (field) => field.definition.type == FormMetadata.fieldTypeSex &&
          field.definition.isTicketField == true,
    );
    expect(guestSex.definition.isRequired, isTrue);
    expect(guestSex.definition.isHidden, isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(guestSex.definition.isHidden, isTrue);
    expect(orderSex.definition.isHidden, isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(guestSex.definition.isHidden, isFalse);
    expect(form.relatedFields, [ticket, orderSex, guestSex]);
    refreshEditor(() => services.mode = FeatureConstants.servicesModeStay);
    await tester.pumpAndSettle();
    expect(toggle, findsNothing);
    expect(guestSex.definition.isHidden, isFalse);
  });

  for (final blueprintEnabled in [false, true]) {
    testWidgetsWithEnvironment(() => _environment,
        'order limit follows blueprint when tickets are disabled: $blueprintEnabled',
        (tester) async {
      RightsService.occasionLinkModelNotifier.value = OccasionLinkModel(
          occasion: OccasionModel(
              isOpen: true,
              isHidden: false,
              isPromoted: false,
              features: [
            SimpleFeature(
                code: FeatureConstants.blueprint, isEnabled: blueprintEnabled),
          ]));
      addTearDown(() => RightsService.occasionLinkModelNotifier.value = null);
      final ticket = FormFieldDraft(
          type: FormMetadata.fieldTypeTicket,
          data: {FormMetadata.maxTickets: 7});
      final form = FormEditorDraft(occasionId: 59, relatedFields: [ticket]);
      await _environment.pumpWidget(
          tester,
          MaterialApp(builder: DependencyMaterialBridge.builder,
              home: Scaffold(
            body: SingleChildScrollView(
                child: Builder(
                    builder: (context) => TicketEditorWidgets.buildTicketEditor(
                        context, form, ticket, [], () {}))),
          )));
      final limit = find.widgetWithText(
          TextFormField, FormStrings.labelMaxTicketsPerOrder);
      expect(limit, blueprintEnabled ? findsOneWidget : findsNothing);
      if (blueprintEnabled) await tester.enterText(limit, '4');
      expect(ticket.definition.data?[FormMetadata.maxTickets],
          blueprintEnabled ? 4 : 1);
      await _environment.pumpWidget(
          tester,
          MaterialApp(builder: DependencyMaterialBridge.builder,
              home: Scaffold(
            body: Builder(
                builder: (context) =>
                    TicketEditorWidgets.buildTicketEditorReadOnly(
                        context, form, ticket)),
          )));
      expect(find.text(FormStrings.labelMaxTicketsPerOrder),
          blueprintEnabled ? findsOneWidget : findsNothing);
      expect(find.text('4'), blueprintEnabled ? findsOneWidget : findsNothing);
    });
  }

  for (final depositEnabled in [false, true]) {
    testWidgetsWithEnvironment(() => _environment,
        'deposit description menu requires enabled deposit feature: $depositEnabled',
        (tester) async {
      RightsService.occasionLinkModelNotifier.value = OccasionLinkModel(
          occasion: OccasionModel(
              isOpen: true,
              isHidden: false,
              isPromoted: false,
              features: [
            SimpleFeature(code: FeatureConstants.ticket, isEnabled: true),
            SimpleFeature(
                code: FeatureConstants.deposit, isEnabled: depositEnabled),
          ]));
      addTearDown(() => RightsService.occasionLinkModelNotifier.value = null);
      final ticket = FormFieldDraft(type: FormMetadata.fieldTypeTicket);
      final form = FormEditorDraft(occasionId: 59, relatedFields: [ticket]);
      await _environment.pumpWidget(
          tester,
          MaterialApp(builder: DependencyMaterialBridge.builder,
              home: Scaffold(
                  body: SingleChildScrollView(
                      child: Builder(
                          builder: (context) =>
                              TicketEditorWidgets.buildTicketEditor(
                                  context, form, ticket, [], () {}))))));
      final menu = find.byType(PopupMenuButton<String>);
      expect(menu, depositEnabled ? findsOneWidget : findsNothing);
      if (depositEnabled) {
        await tester.tap(menu);
        await tester.pumpAndSettle();
        expect(find.text(FormStrings.showDepositDescription), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  }

  for (final hasExistingSpotField in [false, true]) {
    testWidgetsWithEnvironment(() => _environment,
        'disabling blueprint only shows already linked groups; existing field: $hasExistingSpotField',
        (tester) async {
      tester.view.physicalSize = const Size(1600, 1400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      RightsService.occasionLinkModelNotifier.value = OccasionLinkModel(
          occasion: OccasionModel(
              isOpen: true,
              isHidden: false,
              isPromoted: false,
              features: [
            SimpleFeature(code: FeatureConstants.blueprint, isEnabled: true),
          ]));
      addTearDown(() => RightsService.occasionLinkModelNotifier.value = null);
      final seats = ProductTypeModel(
          id: 10,
          title: 'Seats',
          type: ProductModel.spotType,
          products: [
            ProductModel(id: 100, title: 'Seat ticket', price: 200),
          ]);
      final meals = ProductTypeModel(id: 20, title: 'Meals', products: [
        ProductModel(id: 200, title: 'Dinner', price: 100),
      ]);
      final ticket = FormFieldDraft(type: FormMetadata.fieldTypeTicket);
      final seatGroup = FormFieldDraft(
          type: FormMetadata.fieldTypeProductType,
          isTicketField: true,
          isRequired: true,
          productType: seats);
      final form = FormEditorDraft(occasionId: 59, relatedFields: [
        ticket,
        FormFieldDraft(
            type: FormMetadata.fieldTypeSpot,
            isTicketField: true,
            isHidden: false),
        FormFieldDraft(
            type: FormMetadata.fieldTypeProductType,
            isTicketField: true,
            productType: meals),
        if (hasExistingSpotField) seatGroup,
      ]);
      await _environment.pumpWidget(tester, MaterialApp(builder: DependencyMaterialBridge.builder, home: Scaffold(body:
          SingleChildScrollView(
              child: StatefulBuilder(builder: (context, setState) {
        return TicketEditorWidgets.buildTicketEditor(
            context, form, ticket, [seats, meals], () => setState(() {}));
      })))));
      final seatToggle = find.descendant(
          of: find.widgetWithText(Card, FormStrings.seatSelection),
          matching: find.byType(Switch));
      final seatProduct = find.widgetWithText(TextField, 'Seat ticket');
      final mealProduct = find.widgetWithText(TextField, 'Dinner');
      expect(seatProduct, findsNothing);
      expect(mealProduct, findsOneWidget);
      for (var i = 0; i < 2; i++) {
        await tester.tap(seatToggle);
        await tester.pumpAndSettle();
        expect(seatProduct, hasExistingSpotField ? findsOneWidget : findsNothing);
        expect(mealProduct, findsOneWidget);
        final groups = form.relatedFields
            .where((field) => field.definition.productType?.id == seats.id)
            .toList();
        expect(groups, hasLength(hasExistingSpotField ? 1 : 0));
        if (hasExistingSpotField) {
          expect(groups.single, same(seatGroup));
          expect(groups.single.definition.isRequired, isTrue);
        }
        await tester.tap(seatToggle);
        await tester.pumpAndSettle();
        expect(seatProduct, findsNothing);
        expect(mealProduct, findsOneWidget);
      }
      if (!hasExistingSpotField) {
        await tester.tap(seatToggle);
        await tester.pumpAndSettle();
        await tester.tap(find.text(FormStrings.addProductTypeTitle));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(ListTile, 'Seats'));
        await tester.pumpAndSettle();
        expect(seatProduct, findsOneWidget);
        expect(
            form.relatedFields.where(
                (field) => field.definition.productType?.id == seats.id),
            hasLength(1));
      }
      expect(tester.takeException(), isNull);
    });
  }
}
