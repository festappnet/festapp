import 'package:material_ui/material_ui.dart';

abstract final class CancellationStrings {
  static String text(BuildContext context, String key) {
    final copy = _copy[key]!;
    return Localizations.localeOf(context).languageCode == 'cs'
        ? copy.$1
        : copy.$2;
  }

  static String reasonLabel(BuildContext context, String key, {Map? labels}) {
    final custom = labels?[key]?.toString().trim();
    if (custom != null && custom.isNotEmpty) return custom;
    switch (key) {
      case 'cancelled_by_organizer':
        return text(context, 'organizer');
      case 'withdrawal':
      case 'nonpayment':
      case 'organizer':
      case 'extraordinary':
      case 'no_show':
      case 'other':
      case 'unpaid_contract_unconfirmed':
      case 'material_change':
        return text(context, key);
      default:
        final words = key.replaceAll('_', ' ').trim();
        if (words.isEmpty) return text(context, 'other');
        return key.contains('_')
            ? words[0].toUpperCase() + words.substring(1)
            : words;
    }
  }

  static String places(BuildContext context, int count) {
    final cs = Localizations.localeOf(context).languageCode == 'cs';
    final unit = switch (count) {
      1 => cs ? 'místo' : 'place',
      >= 2 && <= 4 when cs => 'místa',
      _ => cs ? 'míst' : 'places',
    };
    return '$count $unit';
  }

  static String timing(BuildContext context, int days) {
    final cs = Localizations.localeOf(context).languageCode == 'cs';
    if (days == 0) return cs ? 'V den zahájení' : 'On the start date';
    final count = days.abs();
    if (!cs) {
      final unit = count == 1 ? 'day' : 'days';
      return '$count $unit ${days < 0 ? 'after' : 'before'} start';
    }
    final unit = count == 1
        ? 'den'
        : count < 5
        ? 'dny'
        : 'dní';
    return '$count $unit ${days < 0 ? 'po začátku' : 'do začátku'}';
  }

  static String customerPolicy(
    BuildContext context, {
    int? days,
    String? rate,
    String? surcharge,
  }) {
    final cs = Localizations.localeOf(context).languageCode == 'cs';
    var timing = '';
    if (days != null && days >= 0) {
      if (days == 0) {
        timing = cs
            ? 'Ke stornu došlo v den akce. '
            : 'The cancellation was made on the day of the event. ';
      } else {
        final day = days == 1
            ? 'den'
            : days < 5
            ? 'dny'
            : 'dní';
        timing = cs
            ? 'Ke stornu došlo $days $day před akcí. '
            : 'The cancellation was made $days ${days == 1 ? 'day' : 'days'} before the event. ';
      }
    }
    if (cs) {
      final policy = rate == null
          ? 'Podle storno podmínek neúčtujeme základní poplatek.'
          : 'Podle storno podmínek účtujeme $rate.';
      return '$timing$policy${surcharge == null ? '' : ' V částce jsou i příplatky ve výši $surcharge.'}';
    }
    final policy = rate == null
        ? 'The cancellation policy waives the base fee.'
        : 'Under the cancellation policy, we charge $rate.';
    return '$timing$policy${surcharge == null ? '' : ' The total includes surcharges of $surcharge.'}';
  }

  static String settlementExplanation(
    BuildContext context,
    String fee,
    String paid,
    String? returned,
  ) {
    if (Localizations.localeOf(context).languageCode == 'cs') {
      return 'Storno poplatek činí $fee. Započítali jsme platby ve výši $paid.'
          '${returned == null ? '' : ' Z toho jsme vám již vrátili $returned.'}';
    }
    return 'The cancellation fee is $fee. We have credited $paid in payments.'
        '${returned == null ? '' : ' We have already refunded $returned of this amount.'}';
  }

  static const _copy = <String, (String, String)>{
    'unitSource': ('Pořadatel', 'Organizer'),
    'eventSource': ('Akce', 'Event'),
    'formSource': ('Formulář', 'Form'),
    'eventPolicies': ('Storno podmínky akce', 'Event cancellation policy'),
    'formPolicies': ('Storno podmínky formuláře', 'Form cancellation policy'),
    'eventPolicyHelp': (
      'Výchozí podmínky pro formuláře této akce.',
      'Default policy for forms at this event.',
    ),
    'formPolicyHelp': (
      'Převzít podmínky akce, nastavit vlastní nebo je vypnout.',
      'Use the event policy, set your own or turn it off.',
    ),
    'parentScheduled': (
      'Změna nadřazených podmínek od',
      'Parent policy changes on',
    ),
    'inheritedDetails': (
      'Převzaté sazby a výjimky',
      'Inherited rates and exceptions',
    ),
    'inheritUnit': ('Převzít od pořadatele', 'Use organizer settings'),
    'inheritEvent': ('Převzít z akce', 'Use event settings'),
    'ownEvent': ('Vlastní podmínky akce', 'Custom event policy'),
    'ownForm': ('Vlastní podmínky formuláře', 'Custom form policy'),
    'ownEventHelp': (
      'Platí pro formuláře, které přebírají nastavení akce.',
      'Applies to forms that use the event settings.',
    ),
    'ownFormHelp': (
      'Platí pouze pro tento formulář.',
      'Applies only to this form.',
    ),
    'withoutPolicy': ('Bez storno podmínek', 'No cancellation policy'),
    'withoutPolicyHelp': (
      'Žádné podmínky se nepřevezmou. Objednávky můžete dál stornovat běžným způsobem.',
      'No policy is inherited. Orders can still be cancelled as usual.',
    ),
    'backfill': (
      'Přiřadit podmínky starším objednávkám',
      'Assign terms to earlier bookings',
    ),
    'backfillUnit': (
      'Výchozí podmínky pořadatele pro akce a formuláře bez vlastní výjimky.',
      'Organizer defaults for events and forms without an override.',
    ),
    'backfillDateStep': (
      '1 ze 2 · Období objednávek',
      '1 of 2 · Booking period',
    ),
    'backfillConfirmStep': (
      '2 ze 2 · Kontrola a potvrzení',
      '2 of 2 · Review and confirm',
    ),
    'backfillComplete': ('Podmínky byly přiřazeny', 'Terms assigned'),
    'backfillLoading': ('Načítám náhled…', 'Loading preview…'),
    'backfillSaving': ('Přiřazuji podmínky…', 'Assigning terms…'),
    'backfillUntil': ('do okamžiku náhledu', 'until the preview'),
    'backfillHelp': (
      'Vyberte den, od kterého jste tyto podmínky sjednávali se zákazníky. Podmínky lze přiřadit jen aktivním objednávkám bez uložených podmínek. Dosavadní storna zůstanou beze změny.',
      'Choose the day you started agreeing these terms with customers. Only active bookings without existing terms can be updated. Previous cancellations stay unchanged.',
    ),
    'backfillFrom': (
      'Objednávky vytvořené od tohoto dne včetně',
      'Bookings created on or after',
    ),
    'backfillPick': ('Vyberte datum', 'Choose date'),
    'backfillPreview': ('Zobrazit náhled', 'Preview bookings'),
    'backfillApply': ('Potvrdit přiřazení', 'Confirm assignment'),
    'backfillEligible': ('Objednávky k přiřazení', 'Bookings to update'),
    'backfillApplied': (
      'Objednávky s nově přiřazenými podmínkami',
      'Bookings updated',
    ),
    'backfillReview': (
      'Z toho k ručnímu posouzení',
      'Of these, requiring manual review',
    ),
    'backfillSkipped': ('Vynechané objednávky', 'Skipped bookings'),
    'backfillReviewHelp': (
      'Podmínky se vztahují i na objednávky k ručnímu posouzení. Při stornu u nich doplníte podklady pro výpočet.',
      'Bookings flagged for review also receive the terms. If cancelled, they will need additional information entered manually for the calculation.',
    ),
    'backfillEmpty': (
      'Od vybraného data nelze podmínky přiřadit žádné objednávce.',
      'No bookings qualify from the selected date.',
    ),
    'backfillAgreement': (
      'Přiřazení potvrďte jen tehdy, pokud jste tyto podmínky sjednali u všech vybraných objednávek. Uveďte, čím to můžete doložit.',
      'Confirm only if these terms were already agreed for all eligible bookings. Provide a reference to the supporting evidence.',
    ),
    'backfillExample': (
      'Např. článek 5 smlouvy přiložené k potvrzení objednávky',
      'For example, clause 5 of the agreement attached to the booking confirmation',
    ),
    'backfillEffects': (
      'Přiřazením podmínek žádnou objednávku nestornujete, neodešlete e-mail ani nezměníte platby.',
      'Assigning terms does not cancel bookings, send email or change payments.',
    ),
    'backfillChanged': (
      'Výběr objednávek se změnil. Zobrazte nový náhled a zkontrolujte počty.',
      'The bookings have changed. Preview again and check the counts.',
    ),
    'backfillPolicyChanged': (
      'Účinná verze se změnila. Obnovte přehled, ověřte podmínky a zobrazte nový náhled.',
      'The effective policy has changed. Refresh the overview, check the terms and preview again.',
    ),
    'backfillPreviewError': (
      'Náhled se nepodařilo načíst. Zkuste to znovu.',
      'Could not load the preview. Please try again.',
    ),
    'backfillApplyError': (
      'Výsledek přiřazení se nepodařilo ověřit. Zobrazte nový náhled.',
      'Could not verify the assignment. Preview the bookings again.',
    ),
    'policySettingsSummary': (
      'Výchozí podmínky pořadatele a výjimky pro formuláře',
      'Organizer defaults and form exceptions',
    ),
    'unpaid_contract_unconfirmed': (
      'Nezaplacení bez potvrzené smlouvy',
      'Non-payment without a confirmed contract',
    ),
    'material_change': ('Podstatná změna podmínek', 'Material change of terms'),
    'create': ('Vytvořit podmínky', 'Create policy'),
    'empty': (
      'Pro nové objednávky zatím platí běžné storno. Nastavte, kdy se má účtovat poplatek a pro které formuláře pravidla platí.',
      'New bookings currently use standard cancellation. Choose when to charge a fee and which forms to cover.',
    ),
    'noPolicy': ('Běžné storno', 'Standard cancellation'),
    'newHelp': (
      'Nejdřív pojmenujte podmínky. Sazby a přiřazení doplníte v přehledu.',
      'Name your policy first. Set rates and assignments in the overview.',
    ),
    'viewDraft': ('Zobrazit koncept', 'View draft'),
    'viewEffective': ('Zobrazit účinné podmínky', 'View effective policy'),
    'viewScheduled': ('Zobrazit naplánované podmínky', 'View scheduled policy'),
    'since': ('Účinná verze od', 'Effective since'),
    'scheduled': ('Naplánovaná verze od', 'Scheduled for'),
    'draft': ('Koncept', 'Draft'),
    'unsaved': ('Neuložené změny', 'Unsaved changes'),
    'leaveHelp': (
      'Před odchodem můžete změny uložit jako koncept.',
      'You can save your changes as a draft before leaving.',
    ),
    'stay': ('Pokračovat v úpravách', 'Keep editing'),
    'discard': ('Zahodit změny', 'Discard changes'),
    'concurrent': (
      'Podmínky mezitím někdo upravil. Vaše změny zůstávají v editoru. Před uložením verze porovnejte.',
      'The policy changed elsewhere. Your edits are still here. Compare versions before saving.',
    ),
    'compare': ('Porovnat s aktuální verzí', 'Compare with latest'),
    'useRemote': (
      'Zahodit moje změny a načíst aktuální verzi',
      'Discard my changes and reload',
    ),
    'keepMine': ('Ponechat moje změny', 'Keep my changes'),
    'compareHelp': (
      'Vlevo je poslední uložená verze, vpravo vaše změny. Při dalším uložení nahradíte celý koncept.',
      'The latest saved version is on the left and yours is on the right. Saving again replaces the entire draft.',
    ),
    'saveError': (
      'Změny se nepodařilo uložit. Zkontrolujte připojení a zkuste to znovu.',
      'Could not save your changes. Check your connection and try again.',
    ),
    'publishedSuccess': ('Podmínky byly publikovány.', 'Policy published.'),
    'impactError': (
      'Dopad změn se nepodařilo ověřit. Zkuste kontrolu znovu.',
      'Could not verify the impact. Try reviewing again.',
    ),
    'conflictRefresh': (
      'Přiřazení se změnilo. Zkontrolujte dopad znovu.',
      'Assignments changed. Review the impact again.',
    ),
    'assignmentConflict': (
      'Pro tento formulář už platí jiné podmínky.',
      'Another policy already applies to this form.',
    ),
    'acceptAssignment': (
      'Potvrzuji uvedené změny přiřazení formulářů.',
      'I confirm the assignment changes shown above.',
    ),
    'changeImpact': ('Dopad na formuláře', 'Impact on forms'),
    'exceptions': (
      'Výjimka z výchozích podmínek jednotky',
      'Exception to the unit default',
    ),
    'notVerified': (
      'Aktuální přiřazení nelze ověřit.',
      'Current assignment unavailable.',
    ),
    'nowUsing': ('Nyní platí', 'Currently using'),
    'changes': ('Změny podmínek', 'Policy changes'),
    'unchanged': ('Pravidla zůstávají stejná.', 'The rules are unchanged.'),
    'reviewPublish': ('Zkontrolovat a publikovat', 'Review and publish'),
    'newBookings': (
      'Změna platí pro nové objednávky od uvedeného okamžiku, nejdříve od publikace. U dřívějších objednávek zůstanou původní podmínky.',
      'Changes apply to new bookings from the selected time, no earlier than publication. Existing bookings keep their original terms.',
    ),
    'editRates': ('Upravit sazby', 'Edit rates'),
    'editScope': ('Změnit přiřazení', 'Change assignment'),
    'editFinance': ('Upravit vypořádání', 'Edit settlement'),
    'editReasons': ('Upravit důvody', 'Edit reasons'),
    'editDetails': ('Upravit údaje', 'Edit details'),
    'assignment': ('Kde pravidla platí', 'Where the policy applies'),
    'details': ('Název a účinnost', 'Name and effective date'),
    'finance': ('Finanční vypořádání', 'Financial settlement'),
    'mode': ('Režim vypořádání', 'Settlement mode'),
    'modelOnly': ('Pouze modelový výpočet', 'Simulation only'),
    'staffMode': (
      'Vypořádání po potvrzení obsluhou',
      'Settlement after staff confirmation',
    ),
    'modelHelp': (
      'Storno lze zaznamenat. U objednávek s touto verzí se peníze vypořádají mimo tento postup.',
      'Staff can record cancellations. Payments and refunds for bookings with this version are handled separately.',
    ),
    'staffHelp': (
      'Výpočet je návrh. Obsluha může částku upravit a poté ji potvrdí.',
      'The calculation is a proposal. Staff can adjust the amount before confirming it.',
    ),
    'activating': (
      'Zapínáte finanční vypořádání pro nové objednávky.',
      'You are enabling settlement for new bookings.',
    ),
    'beforeOccasion': (
      'Dny před začátkem akce',
      'Days before the event starts',
    ),
    'beforeService': (
      'Dny před první sjednanou službou',
      'Days before the first contracted service',
    ),
    'untilStart': ('Až do začátku akce', 'Until the event starts'),
    'atStart': ('Od okamžiku zahájení', 'At or after the start'),
    'untilService': (
      'Do začátku první služby',
      'Until the first service starts',
    ),
    'unknownZone': (
      'Zadejte platné časové pásmo, například Europe/Prague.',
      'Enter a valid time zone, such as Europe/Prague.',
    ),
    'convertEnd': (
      'Toto pásmo má konečnou hranici. Pokud má platit i pro dřívější storna, zvolte Bez horní hranice.',
      'This band has a finite limit. Select No upper limit to include earlier cancellations.',
    ),
    'oneOrMore': ('1 den a více', '1 day or more'),
    'oneDay': ('1 den', '1 day'),
    'orMore': ('dnů a více', 'days or more'),
    'dayUnit': ('dnů', 'days'),
    'partialHelp': (
      'Při částečném stornu se počítá jen cena dotčených osob nebo položek.',
      'Partial cancellation uses only the price of the people or items being cancelled.',
    ),
    'fillGap': ('Doplnit pásmo', 'Fill gap'),
    'uncoveredBands': ('Nepokrytá období', 'Uncovered periods'),
    'bandBoundaries': ('Hranice pásma ve dnech', 'Band boundaries in days'),
    'sliderLimits': (
      'Hranice nad 365 dnů zadejte přímo do pole.',
      'Enter boundaries above 365 days directly in the field.',
    ),
    'openEnd': ('Bez horní hranice', 'No upper limit'),
    'splitBand': ('Rozdělit pásmo', 'Split band'),
    'splitAt': ('Rozdělit ode dne', 'Split at day'),
    'split': ('Rozdělit', 'Split'),
    'invalidSplit': (
      'Zadejte den uvnitř pásma po prvním dni.',
      'Choose a day within the band after its first day.',
    ),
    'invalidRange': (
      'Zadejte celé dny od 0 do 99 999. Horní hranice nesmí být nižší než dolní.',
      'Enter whole days from 0 to 99,999. The upper limit cannot be below the lower limit.',
    ),
    'day': ('Den', 'Day'),
    'inTwo': ('je ve dvou pásmech.', 'belongs to two bands.'),
    'shift': ('Posunout hranici na den', 'Move boundary to day'),
    'useBands': ('Použít sazebník', 'Use fee schedule'),
    'reasonName': ('Název důvodu', 'Reason name'),
    'duplicateReason': (
      'Každý důvod musí mít jedinečný název.',
      'Each reason must have a unique name.',
    ),
    'nonpaymentHint': (
      'Nezaplacení je samostatný důvod storna. I u neuhrazené objednávky může podle jiného pravidla vzniknout doplatek.',
      'Non-payment is a specific cancellation reason. Other rules can still result in a payment due on an unpaid booking.',
    ),
    'searchForms': ('Hledat akci nebo formulář', 'Search events or forms'),
    'selected': ('Vybráno', 'Selected'),
    'selectForm': (
      'Vyberte platný formulář této jednotky.',
      'Select a valid form in this unit.',
    ),
    'openForm': ('Otevřít editor formuláře', 'Open form editor'),
    'dateMissing': (
      'Začátek akce není k dispozici.',
      'Event start unavailable.',
    ),
    'form': ('Formulář', 'Form'),
    'noForms': ('Žádné odpovídající formuláře.', 'No matching forms.'),
    'customModel': ('Vlastní příklad', 'Custom scenario'),
    'modelHelpDate': (
      'Zadejte modelový začátek. Údaje akce se nezmění.',
      'Set a model start time. This does not change the event.',
    ),
    'firstServiceDate': (
      'Začátek první sjednané služby',
      'First contracted service start',
    ),
    'modelCancel': ('Okamžik modelového storna', 'Model cancellation time'),
    'modelDue': ('Modelový doplatek', 'Model payment due'),
    'modelRefund': ('Modelová vratka', 'Model refund'),
    'simulationHelp': (
      'Zkouška pro jednu osobu nemění objednávky, platby ani e-maily.',
      'This example for one person does not change bookings, payments or emails.',
    ),
    'calculationError': (
      'Výpočet se nezdařil. Zkuste to znovu.',
      'Calculation failed. Please try again.',
    ),
    'reviewGap': (
      'Pro tento den není nastavena sazba.',
      'No rate is set for this day.',
    ),
    'reviewReason': (
      'Zvolený důvod vyžaduje ruční posouzení.',
      'This reason requires manual review.',
    ),
    'reviewDay': (
      'Pro toto období je nastaveno ruční posouzení.',
      'This period requires manual review.',
    ),
    'invalidTime': (
      'Čas v tomto pásmu neexistuje nebo nastává dvakrát. Vyberte jiný.',
      'This time is missing or repeated in this time zone. Choose another time.',
    ),
    'chooseTime': ('Vybrat datum a čas', 'Choose date and time'),
    'yes': ('Ano', 'Yes'),
    'no': ('Ne', 'No'),
    'back': ('Zpět', 'Back'),
    'done': ('Hotovo', 'Done'),
    'saveReview': ('Uložit k posouzení', 'Save for review'),
    'resumeReview': ('Otevřít uložené posouzení', 'Resume review'),
    'recordCash': ('Evidovat doloženou hotovost', 'Record documented cash'),
    'receivedDate': ('Okamžik převzetí hotovosti', 'Cash received at'),
    'contractEvidence': (
      'Doplnit smluvní podklady',
      'Record contract evidence',
    ),
    'contractHelp': (
      'Zadejte sjednané ceny a původní podíly slev pro každou osobu a měnu.',
      'Enter the agreed prices and original discount shares for each person and currency.',
    ),
    'evidence': ('Doklad nebo popis podkladu', 'Evidence reference'),
    'ordinaryDiscount': ('Přiznaná cenová sleva', 'Granted price discount'),
    'codeDiscount': ('Přiznaná sleva z kódu', 'Granted code discount'),
    'discountSource': (
      'Interní identifikátor nebo doklad slevy',
      'Internal reference or discount evidence',
    ),
    'invalidDiscount': (
      'Sleva je vyšší než sjednaná cena před slevou.',
      'The discount exceeds the price before discounts.',
    ),
    'missingLine': (
      'Doplňte alespoň jednu cenovou položku pro každou osobu.',
      'Add at least one price line for each person.',
    ),
    'addLine': ('Přidat cenovou položku', 'Add price line'),
    'removeLine': ('Odebrat cenovou položku', 'Remove price line'),
    'saveEvidence': ('Uložit podklad', 'Save evidence'),
    'newPolicy': ('Nové podmínky', 'New policy'),
    'saveDraft': ('Uložit koncept', 'Save draft'),
    'draftSaved': ('Koncept je uložený.', 'Draft saved.'),
    'policies': ('Storno podmínky', 'Cancellation policy'),
    'name': ('Název podmínek', 'Policy name'),
    'scope': ('Platí pro nové objednávky', 'Apply to new bookings'),
    'disabled': ('Vypnuto', 'Disabled'),
    'disabledHelp': (
      'Pro tyto objednávky platí běžné storno.',
      'Bookings in this scope use the standard cancellation flow.',
    ),
    'replacesScheduled': (
      'Nahradí plánovanou verzi od',
      'Replaces version scheduled for',
    ),
    'disabledUnit': (
      'Vypnuto pro celou jednotku',
      'Disabled for the whole unit',
    ),
    'disabledForms': (
      'Vypnuto pro vybrané formuláře',
      'Disabled for selected forms',
    ),
    'unit': ('Všechny formuláře této jednotky', 'All forms in this unit'),
    'forms': ('Vybrané formuláře', 'Selected forms'),
    'terms': ('Verze nebo odkaz na VOP', 'Terms version or link'),
    'effective': ('Účinnost', 'Effective date'),
    'publish': ('Publikovat podmínky', 'Publish policy'),
    'published': ('Publikovaná verze', 'Published version'),
    'unpublished': (
      'Podmínky zatím nebyly publikovány.',
      'No policy has been published.',
    ),
    'bands': ('Sazebník', 'Fee schedule'),
    'bandHelp': (
      'Obě hranice platí včetně zadaného dne. Mezera znamená ruční posouzení.',
      'Both boundaries are inclusive. Uncovered dates go to manual review.',
    ),
    'from': ('Od (dní)', 'From (days)'),
    'to': ('Do (dní)', 'To (days)'),
    'overlap': (
      'Pásma se překrývají. Upravte jejich hranice.',
      'Adjust the overlapping bands.',
    ),
    'method': ('Výpočet poplatku', 'Fee calculation'),
    'percent': ('Procentní sazba', 'Percentage'),
    'fixed': ('Pevný poplatek', 'Fixed amount'),
    'zero': ('Bez poplatku', 'No fee'),
    'review': ('Ruční posouzení', 'Manual review'),
    'value': ('Sazba nebo částka', 'Rate or amount'),
    'addBand': ('Přidat pásmo', 'Add band'),
    'removeBand': ('Odebrat pásmo', 'Remove band'),
    'per': ('Účtovat', 'Charge per'),
    'ticket': ('Za osobu', 'Person'),
    'order': ('Za objednávku', 'Booking'),
    'basis': ('Základ pro procentní sazbu', 'Percentage basis'),
    'gross': ('Cena před slevami', 'Price before discounts'),
    'net': ('Cena po slevách', 'Price after discounts'),
    'discount': ('Slevy', 'Discounts'),
    'advanced': ('Termíny, důvody a měny', 'Dates, reasons and currencies'),
    'reasons': (
      'Důvody storna a výjimky',
      'Cancellation reasons and exceptions',
    ),
    'reason': ('Důvod storna', 'Cancellation reason'),
    'addReason': ('Přidat důvod', 'Add reason'),
    'removeReason': ('Odebrat důvod', 'Remove reason'),
    'withdrawal': ('Odstoupení zákazníka', 'Customer withdrawal'),
    'no_show': ('Nedostavení se', 'No-show'),
    'nonpayment': ('Nezaplacení', 'Non-payment'),
    'organizer': ('Zrušení pořadatelem', 'Cancellation by organizer'),
    'extraordinary': (
      'Změna nebo mimořádné okolnosti',
      'Change or extraordinary circumstances',
    ),
    'other': ('Individuální posouzení', 'Individual review'),
    'when': ('Počítat do', 'Count days until'),
    'occasion': ('Začátku akce', 'Event start'),
    'first_service': ('První sjednané služby', 'First contracted service'),
    'timezone': ('Časové pásmo', 'Time zone'),
    'currency': ('Měna', 'Currency'),
    'settlementCurrency': ('Zúčtovací měna', 'Settlement currency'),
    'testOrderCurrency': ('Měna zkušební objednávky', 'Test order currency'),
    'orderCurrencyHelp': (
      'Vypořádání u skutečné objednávky se počítá a hradí v její původní měně.',
      'A real order is settled and paid in its original currency.',
    ),
    'fxMode': ('Kurzový režim', 'Exchange rate mode'),
    'cnb': ('Kurz ČNB k účinnému dni', 'CNB fixing on the effective date'),
    'contract': ('Sjednaný pevný kurz', 'Contractual fixed rate'),
    'historical': ('Historický fix ČNB', 'Historical CNB fixing'),
    'fixingDate': ('Datum kurzu (RRRR-MM-DD)', 'Fixing date (YYYY-MM-DD)'),
    'fixedRate': ('CZK za 1 EUR', 'CZK per EUR'),
    'fixingEvidence': ('Doklad ke sjednanému kurzu', 'Fixed rate evidence'),
    'refundDueDays': ('Lhůta vratky (dní)', 'Refund deadline (days)'),
    'fallbackMode': (
      'Při výpadku kurzu ČNB',
      'If the CNB fixing is unavailable',
    ),
    'wait': ('Počkat na kurz', 'Wait for the fixing'),
    'fallback': (
      'Nabídnout poslední známý kurz',
      'Offer the last verified fixing',
    ),
    'fallbackDays': ('Nejvyšší stáří (dní)', 'Maximum age (days)'),
    'dueDays': ('Splatnost doplatku (dní)', 'Collection deadline (days)'),
    'customerBreakdown': (
      'Uvést rozpis ceny v e-mailu',
      'Include the price breakdown in the email',
    ),
    'simulationOnly': (
      'Pouze simulace a ruční posouzení',
      'Simulation and manual review only',
    ),
    'simulate': ('Vyzkoušet výpočet', 'Simulate settlement'),
    'modelStart': ('Začátek akce', 'Event start'),
    'price': ('Sjednaná cena', 'Contract price'),
    'paid': ('Přijaté platby', 'Payments received'),
    'number': ('Zadejte platné číslo.', 'Enter a valid number.'),
    'required': ('Vyplňte toto pole.', 'Complete this field.'),
    'grossRate': (' % z ceny před slevami', '% of the price before discounts'),
    'netRate': (' % z ceny po slevách', '% of the discounted price'),
    'ticketRate': ('za osobu', 'per person'),
    'orderRate': ('za objednávku', 'per order'),
    'noBaseFee': ('Základní poplatek je nulový', 'No base fee'),
    'withSurcharge': ('plus příplatek', 'plus surcharge'),
    'policyVersion': ('Verze storno podmínek', 'Cancellation policy version'),
    'percentSign': (' %', '%'),
    'feeBasis': ('Výpočet poplatku', 'Fee calculation'),
    'policyFee': ('Poplatek podle podmínek', 'Fee under the policy'),
    'individualFee': (
      'Výši storno poplatku stanovil pořadatel individuálně.',
      'The organizer set the cancellation fee individually for this booking.',
    ),
    'blockedDue': (
      'Doplatek čeká na dokončení vratky',
      'Payment on hold pending a refund',
    ),
    'adjustedFee': ('Upravený storno poplatek', 'Adjusted cancellation fee'),
    'difference': ('Rozdíl', 'Balance'),
    'previousFee': ('Dříve potvrzený poplatek', 'Previously confirmed fee'),
    'policyRate': ('Podle podmínek', 'Policy rate'),
    'jumpToEmail': ('Přejít na shrnutí e-mailu', 'Go to email summary'),
    'notifyCustomer': (
      'Po potvrzení zařadíme e-mail k odeslání, pokud má objednávka platnou e-mailovou adresu.',
      'After confirmation, the email will be queued if the order has a valid email address.',
    ),
    'wholeBooking': ('Celá objednávka', 'Entire order'),
    'selectedPlaces': ('Částečné storno', 'Partial cancellation'),
    'cancelBooking': ('Stornovat objednávku', 'Cancel order'),
    'cancelPlaces': ('Stornovat vybraná místa', 'Cancel selected places'),
    'calculating': ('Počítám vypořádání…', 'Calculating settlement…'),
    'stalePreview': (
      'Údaje se změnily. Před potvrzením zobrazte nový návrh.',
      'Details changed. Calculate a new preview before confirming.',
    ),
    'resetAmount': ('Obnovit výpočet', 'Restore calculation'),
    'customAmount': ('Ruční úprava', 'Manual adjustment'),
    'adjustField': ('Co chcete upravit?', 'What would you like to adjust?'),
    'adjustBalance': ('Výsledná částka', 'Final amount'),
    'amountHelp': (
      'Pro vratku zadejte zápornou částku, pro doplatek kladnou.',
      'Enter a negative amount for a refund or a positive amount for a payment due.',
    ),
    'deferHelp': (
      'Uložením k posouzení zůstane objednávka v platnosti. Při stornu se částka dořeší později.',
      'Saving for review keeps the booking active. If you cancel now, settlement follows later.',
    ),
    'reviewAllocation': (
      'Zkontrolujte přiřazení plateb a vratek.',
      'Review payment and refund allocations.',
    ),
    'reviewExternal': (
      'Platby mimo rezervaci vyžadují kontrolu.',
      'External payments need review.',
    ),
    'revisionRecalculate': (
      'Přepočítat poplatek podle podmínek',
      'Recalculate the fee under the policy',
    ),
    'refundHelp': (
      'Potvrzením se peníze neodešlou. Vratku vyřídíte samostatně.',
      'Confirmation does not send money. Process the refund separately.',
    ),
    'settlement': ('Vypořádání storna', 'Cancellation settlement'),
    'check': ('Zobrazit návrh', 'Calculate preview'),
    'defer': ('Stornovat, částku doplnit později', 'Cancel and settle later'),
    'effectiveAt': (
      'Datum a čas účinku storna',
      'Effective cancellation date and time',
    ),
    'customerDue': ('Zákazník doplatí', 'Customer pays'),
    'prepareRefund': ('Připravit vratku', 'Prepare refund'),
    'refund': ('Vrátíme zákazníkovi', 'Refund to customer'),
    'even': ('Vyrovnáno', 'Settled'),
    'reviewStatus': ('Vyžaduje posouzení', 'Review required'),
    'waitingRate': (
      'Čeká na ověřený kurz ČNB',
      'Waiting for a verified CNB fixing',
    ),
    'unpublishedRate': (
      'Čekáme na zveřejnění kurzu ČNB.',
      'The CNB fixing is awaiting publication.',
    ),
    'tryRate': ('Znovu ověřit kurz ČNB', 'Check the CNB fixing again'),
    'acceptFixing': (
      'Potvrzuji použití uvedeného náhradního kurzu.',
      'I confirm use of this fallback fixing.',
    ),
    'requestedFixing': ('Požadované datum', 'Requested fixing date'),
    'usedFixing': ('Datum použitého kurzu', 'Fixing date used'),
    'days': ('Dny do zahájení', 'Days before start'),
    'age': ('Stáří kurzu (dní)', 'Fixing age (days)'),
    'rate': ('Použitý kurz', 'Exchange rate'),
    'manualFx': ('Ručně zadaný kurz', 'Manual exchange rate'),
    'convertedBasis': ('Přepočet základu poplatku', 'Fee basis conversion'),
    'convertedPayment': ('Přepočet doplatku', 'Payment conversion'),
    'editFx': ('Upravit kurz', 'Edit exchange rate'),
    'resetFx': ('Použít kurz podle podmínek', 'Use policy rate'),
    'resetFrozenFx': ('Použít původní kurz', 'Use original rate'),
    'manualFxHint': (
      'Zadejte hodnotu 1 EUR v CZK. Kurz platí jen pro toto vypořádání, v obou směrech.',
      'Enter the value of 1 EUR in CZK. This rate applies in both directions for this settlement only.',
    ),
    'invalidFxRate': (
      'Zadejte kladný kurz s nejvýše 7 číslicemi před čárkou a 6 za ní.',
      'Enter a positive rate with up to 7 whole digits and 6 decimal places.',
    ),
    'adjust': ('Upravit vypořádání', 'Adjust settlement'),
    'fee': ('Storno poplatek', 'Cancellation fee'),
    'note': ('Poznámka (volitelná)', 'Note (optional)'),
    'proposal': ('Původní návrh', 'Original proposal'),
    'confirmed': ('Potvrzená částka', 'Confirmed amount'),
    'breakdown': ('Rozpis výpočtu', 'Calculation breakdown'),
    'returned': ('Potvrzené vratky', 'Confirmed refunds'),
    'pending': ('Vratka v běhu', 'Refund in progress'),
    'available': ('Dostupná nová vratka', 'Available new refund'),
    'allocation': (
      'Přiřazení plateb a vratek',
      'Allocate payments and refunds',
    ),
    'allocateHelp': (
      'Zadejte část každého pohybu, která patří ke stornovaným položkám.',
      'Enter the portion of each movement that belongs to the cancelled items.',
    ),
    'allocationEvidence': ('Podklad k alokaci', 'Allocation evidence'),
    'allocationConfirmed': (
      'Zkontroloval/a jsem přiřazení pohybů.',
      'I have checked the movement allocations.',
    ),
    'surcharge': ('Doložený příplatek', 'Documented surcharge'),
    'surchargeEvidence': ('Podklad k příplatku', 'Surcharge evidence'),
    'email': ('Shrnutí e-mailu zákazníkovi', 'Customer email summary'),
    'emailCancelled': (
      'Objednávka byla stornována.',
      'The booking was cancelled.',
    ),
    'emailPartial': (
      'Ostatní místa zůstávají v platnosti.',
      'The rest of the booking remains valid.',
    ),
    'emailNoAccount': (
      'Pro tento formulář a měnu doplatku nelze vystavit platební výzvu. Zkontrolujte účet a nastavení bankovních plateb.',
      'A payment request cannot be issued for this form and currency. Check the bank account and transfer settings.',
    ),
    'emailNoAmount': (
      'V měně doplatku nevznikla kladná částka k úhradě. Platební výzva se nevystaví.',
      'There is no positive amount in the collection currency. No payment request will be issued.',
    ),
    'emailNoRecipient': (
      'E-mail se neodeslal. U objednávky chybí e-mailová adresa.',
      'No email was sent because the order has no email address.',
    ),
    'emailNoRecipientSharePayment': (
      'U objednávky chybí e-mailová adresa. Platební údaje z historie storna předejte zákazníkovi ručně.',
      'The order has no email address. Share the payment details from the cancellation history with the customer.',
    ),
    'invoiceReviewDue': (
      'Doplatek po kontrole dokladu',
      'Balance due after invoice review',
    ),
    'invoiceReview': (
      'Festapp nevystaví novou platební výzvu. Zkontrolujte původní doklad v účetnictví.',
      'Festapp will not issue a new payment request. Review the original invoice in your invoicing system.',
    ),
    'emailInvoiceReview': (
      'Původní doklad ověřujeme. S platbou prosím vyčkejte.',
      'We are checking the original invoice. Please wait before paying.',
    ),
    'emailWait': (
      'Platební údaje nejsou k dispozici. Zatím nic neplaťte.',
      'Payment details are unavailable. Please do not pay yet.',
    ),
    'emailPending': (
      'Předchozí vratku ještě zpracováváme. Zatím nic neplaťte.',
      'A previous refund is still in progress. Please do not pay yet.',
    ),
    'plannedRefund': ('Plánovaná vratka', 'Planned refund'),
    'refundBy': ('Termín vratky', 'Refund due by'),
    'emailEven': ('Nic dalšího nehradíte.', 'No further payment is due.'),
    'emailRequest': ('Prosíme o úhradu', 'Please pay'),
    'amountDue': ('Doplatek', 'Amount due'),
    'paymentReference': (
      'Platební referenci přidělíme při potvrzení storna.',
      'The payment reference is assigned when you confirm the cancellation.',
    ),
    'emailAccount': ('Účet pro doplatek', 'Collection account'),
    'due': ('Splatnost', 'Due date'),
    'count': ('Počet stornovaných míst', 'Places cancelled'),
    'revisions': ('Historie vypořádání', 'Settlement history'),
    'revise': ('Otevřít nový návrh', 'Open a new revision'),
    'saveRevision': ('Potvrdit revizi', 'Confirm revision'),
    'resend': ('Odeslat znovu', 'Resend'),
    'updated': (
      'Platby nebo podklady se změnily. Zkontrolujte nový návrh.',
      'Payments or evidence changed. Review the new preview.',
    ),
    'loadError': ('Údaje se nepodařilo načíst.', 'Could not load the details.'),
    'refresh': ('Obnovit', 'Refresh'),
    'cancel': ('Zrušit', 'Cancel'),
    'close': ('Zavřít', 'Close'),
  };
}
