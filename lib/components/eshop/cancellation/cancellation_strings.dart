import 'package:material_ui/material_ui.dart';

abstract final class CancellationStrings {
  static String text(BuildContext context, String key) {
    final copy = _copy[key]!;
    return switch (Localizations.localeOf(context).languageCode) {
      'cs' => copy.$1,
      'sk' => _sk[key] ?? copy.$2,
      _ => copy.$2,
    };
  }

  static const _sk = {
    'policies': 'Storno podmienky',
    'eventPolicies': 'Storno podmienky podujatia',
    'formPolicies': 'Storno podmienky formulára',
    'ownEvent': 'Vlastné podmienky podujatia',
    'inheritEvent': 'Prevziať z podujatia',
    'unitSource': 'Organizácia',
    'inheritUnit': 'Prevziať podmienky organizácie',
    'organizationRulesMissing':
        'Organizácia zatiaľ nemá predvolené storno podmienky.',
    'eventPolicyLocation': 'Podmienky podujatia upravíte v časti Nastavenia → Pokročilé nastavenia → Storno podmienky.',
    'backfillUnit': 'Predvolené podmienky organizácie pre podujatia a formuláre bez vlastnej výnimky.',
    'policySettingsSummary':
        'Predvolené podmienky organizácie a výnimky pre formuláre',
    'renamePolicy': 'Premenovať podmienky',
    'policyNameInvalid': 'Zadajte názov s dĺžkou 1 až 120 znakov.',
    'unpaidReservationFree': 'Nezaplatená rezervácia bez storno poplatku',
    'unpaidReservationFreeHelp': 'Zapnite, ak je rezervácia podľa zmluvy záväzná až po prvej platbe. Pri storne celej rezervácie pred prvou úhradou prevodom bude poplatok nulový aj po splatnosti.',
  };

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

  static const _copy = <String, (String, String)>{
    'unitSource': ('Organizace', 'Organization'),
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
    'inheritUnit': ('Převzít podmínky organizace', 'Use organization policy'),
    'organizationRulesMissing': (
      'Organizace zatím nemá výchozí storno podmínky.',
      'The organization has not set a default cancellation policy.',
    ),
    'eventPolicyLocation': (
      'Podmínky akce upravíte v části Nastavení → Pokročilá nastavení → Storno podmínky.',
      'To edit the event policy, open Settings → Advanced Settings → Cancellation policy.',
    ),
    'openOrganizerSettings': (
      'Nastavit výchozí storno podmínky pořadatele',
      'Set the organizer’s default cancellation policy',
    ),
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
      'Výchozí podmínky organizace pro akce a formuláře bez vlastní výjimky.',
      'Organization defaults for events and forms without an override.',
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
      'Výchozí podmínky organizace a výjimky pro formuláře',
      'Organization defaults and form exceptions',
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
    'nowUsing': ('Pro nové objednávky', 'For new orders'),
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
      'Podmínky pro tento důvod neurčují částku.',
      'The terms do not set an amount for this reason.',
    ),
    'reviewDay': (
      'Podmínky pro toto období neurčují částku.',
      'The terms do not set an amount for this period.',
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
    'saveReview': ('Uložit rozpracované storno', 'Save cancellation draft'),
    'resumeReview': ('Otevřít rozpracované storno', 'Open cancellation draft'),
    'recordCash': (
      'Hotovost mimo evidenci objednávky',
      'Cash outside the order records',
    ),
    'cashReceiptHelp': (
      'Zadejte jen přijatou hotovost, která dosud není v platbách objednávky. Jinak se platba započítá dvakrát.',
      'Only enter cash received that is missing from the order payments. Otherwise the payment will be counted twice.',
    ),
    'cashReceived': ('Přijatá částka', 'Cash amount received'),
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
    'contractDocument': ('Smluvní podklad', 'Contract document'),
    'contractDocumentTerms': ('Podmínky objednávky', 'Order terms'),
    'contractDocumentBackfill': (
      'Doklad ke zpětnému přiřazení',
      'Evidence for assigned terms',
    ),
    'contractDocumentOpen': ('Otevřít podklad', 'Open document'),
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
    'appliedTerms': ('Použité podmínky', 'Applied terms'),
    'appliedBand': (
      'Pásmo ve dnech před začátkem',
      'Band in days before start',
    ),
    'priceDetail': ('Cena a slevy', 'Price and discounts'),
    'appliedPayment': ('Započtené platby', 'Payments applied'),
    'priorRefunds': ('Již vráceno', 'Already refunded'),
    'percentSign': (' %', '%'),
    'feeBasis': ('Výpočet poplatku', 'Fee calculation'),
    'policyFee': ('Poplatek podle podmínek', 'Fee under the policy'),
    'blockedDue': (
      'Doplatek čeká na dokončení vratky',
      'Payment on hold pending a refund',
    ),
    'adjustedFee': ('Upravený storno poplatek', 'Adjusted cancellation fee'),
    'difference': ('Rozdíl', 'Balance'),
    'previousFee': ('Dříve potvrzený poplatek', 'Previously confirmed fee'),
    'policyRate': ('Podle podmínek', 'Policy rate'),
    'continueToEmail': ('Pokračovat k e-mailu', 'Continue to email'),
    'reviewCancellation': ('Zkontrolovat storno', 'Review cancellation'),
    'confirmSendEmail': ('Potvrdit a odeslat e-mail', 'Confirm and send email'),
    'refundOtherPending': (
      'U této objednávky už běží jiná platební operace. Otevřete ji přes tlačítko mínus v platbách.',
      'Another payment operation is already in progress. Open it using the minus button in payments.',
    ),
    'refundRemainingAfter': (
      'Z této vratky zbývá',
      'Remaining for this refund',
    ),
    'refundChoose': ('Vyberte storno', 'Select a cancellation'),
    'refundAdditional': ('Vrátit další částku', 'Refund an additional amount'),
    'refundNothingAvailable': (
      'K vrácení už nezbývá žádná částka.',
      'There is no amount left to refund.',
    ),
    'refundAfterCancelTitle': ('Storno je potvrzené', 'Cancellation confirmed'),
    'refundAfterCancelBody': (
      'Vratku můžete připravit hned nebo později v detailu objednávky.',
      'You can prepare the refund now or return to it later in the order details.',
    ),
    'refundLater': ('Později', 'Later'),
    'refundNow': ('Vrátit peníze teď', 'Refund now'),
    'refundOriginalPayment': ('Původní platba', 'Original payment'),
    'refundCash': ('V hotovosti', 'In cash'),
    'refundDueOn': ('Plánovaný termín vratky', 'Planned refund date'),
    'onSiteFeeBasis': (
      'Doplatek na místě v základu',
      'On-site amount in the fee basis',
    ),
    'refundOriginalAccounts': (
      'Účet původní platby',
      'Original payment account',
    ),
    'refundSuggestedAccount': (
      'Navržený účet pro vratku',
      'Suggested refund account',
    ),
    'refundPendingAccount': (
      'Účet probíhající vratky',
      'Account for pending refund',
    ),
    'refundDestination': ('Účet pro vratku', 'Refund account'),
    'refundAccountUnconfirmed': (
      'Účet ještě není potvrzený',
      'Account not yet confirmed',
    ),
    'refundDateDefault': ('Použít lhůtu z podmínek', 'Use policy deadline'),
    'refundInPayments': (
      'Případnou vratku můžete vyřídit v Platbách.',
      'You can handle any refund in Payments.',
    ),
    'cancellationEmailNotice': (
      'Pokud má objednávka kontaktní e-mail, odešle se oznámení o stornu.',
      'A cancellation notice is sent if the order has a contact email.',
    ),
    'wholeOrdersCancellation': (
      'Storno vybraných objednávek',
      'Cancel selected orders',
    ),
    'cancelSelectedOrders': ('Potvrdit storno', 'Confirm cancellation'),
    'wholeCancellation': ('Storno celé objednávky', 'Cancel the entire order'),
    'settlementRevision': (
      'Úprava vypořádání storna',
      'Revise cancellation settlement',
    ),
    'partialCancellationScope': (
      'Ostatní místa v objednávce zůstanou platná.',
      'The other places on this order remain valid.',
    ),
    'orderFullyCancelled': (
      'Celá objednávka je stornovaná',
      'The entire order is cancelled',
    ),
    'orderPartiallyCancelled': (
      'Část objednávky je stornovaná',
      'Part of the order is cancelled',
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
    'editBalance': ('Upravit výslednou částku', 'Edit final amount'),
    'adjustBalance': ('Výsledná částka', 'Final amount'),
    'switchToPayment': ('Změnit na doplatek (+)', 'Switch to payment due (+)'),
    'switchToRefund': ('Změnit na vratku (−)', 'Switch to refund (−)'),
    'roundBalance': ('Zaokrouhlit na celé', 'Round to whole units'),
    'settlementExchangeRate': ('Přepočet měny', 'Currency conversion'),
    'amountHelp': (
      'Pro vratku zadejte zápornou částku, pro doplatek kladnou.',
      'Enter a negative amount for a refund or a positive amount for a payment due.',
    ),
    'enterAmount': ('Zadat částku', 'Enter amount'),
    'assignPayments': ('Přiřadit platby', 'Allocate payments'),
    'draftAvailable': (
      'Pro toto storno máte uložený koncept. Objednávka je stále v platnosti.',
      'This cancellation has a saved draft. The order is still active.',
    ),
    'startNewReview': ('Začít znovu', 'Start over'),
    'deferEmailHelp': (
      'Po potvrzení se objednávka stornuje. V jejím detailu potom zvolte Platby → Dokončit vypořádání.',
      'Confirming cancels the order. To finish settlement, open the order and go to Payments → Finish settlement.',
    ),
    'deferPartialEmailHelp': (
      'Po potvrzení se stornují jen vybraná místa. V detailu objednávky potom zvolte Platby → Dokončit vypořádání.',
      'Confirming cancels only the selected places. To finish settlement, open the order and go to Payments → Finish settlement.',
    ),
    'completeSettlement': ('Dokončit vypořádání', 'Finish settlement'),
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
    'settlement': ('Vypořádání storna', 'Cancellation settlement'),
    'check': ('Zobrazit návrh', 'Calculate preview'),
    'loadingOrderTerms': (
      'Načítám storno podmínky…',
      'Loading cancellation terms…',
    ),
    'orderTermsLoadError': (
      'Storno podmínky se nepodařilo načíst.',
      'Could not load cancellation terms.',
    ),
    'reviewUnavailable': (
      'Objednávku teď nelze stornovat. Obnovte její detail a zkontrolujte stav.',
      'This order cannot be cancelled now. Refresh its details and check its status.',
    ),
    'retryOrderTerms': ('Zkusit znovu', 'Try again'),
    'renamePolicy': ('Přejmenovat podmínky', 'Rename policy'),
    'policyNameInvalid': (
      'Zadejte název o délce 1 až 120 znaků.',
      'Enter a name between 1 and 120 characters.',
    ),
    'unpaidReservationFree': (
      'Nezaplacená rezervace bez stornopoplatku',
      'No cancellation fee for unpaid reservations',
    ),
    'unpaidReservationFreeHelp': (
      'Zapněte, pokud je rezervace podle smlouvy závazná až po první platbě. Při stornu celé rezervace před první úhradou převodem bude poplatek nulový i po splatnosti.',
      'Enable if the contract makes a reservation binding upon its first payment. Cancelling the entire reservation before its first bank payment has a zero fee, including after the payment deadline.',
    ),
    'defer': ('Stornovat bez vypořádání', 'Cancel without settlement'),
    'effectiveAt': (
      'Datum a čas účinku storna',
      'Effective cancellation date and time',
    ),
    'customerDue': ('Zákazník doplatí', 'Customer pays'),
    'refundLoadFailed': (
      'Storno je uložené. Vratku se nepodařilo načíst. Otevřete ji v historii storna.',
      'Cancellation saved. The refund could not be loaded. Open it from the cancellation history.',
    ),
    'prepareRefund': ('Připravit vratku', 'Prepare refund'),
    'refund': ('Vrátíme zákazníkovi', 'Refund to customer'),
    'even': ('Vyrovnáno', 'Settled'),
    'reviewStatus': ('Vypořádání není dokončeno', 'Settlement incomplete'),
    'waitingRate': (
      'Čeká na ověřený kurz ČNB',
      'Waiting for a verified CNB fixing',
    ),
    'unpublishedRate': (
      'Čekáme na zveřejnění kurzu ČNB.',
      'The CNB fixing is awaiting publication.',
    ),
    'tryRate': ('Ověřit kurz ČNB', 'Check CNB rate'),
    'checkingFixing': ('Ověřuji kurz ČNB…', 'Checking the CNB fixing…'),
    'fixingVerified': (
      'Kurz ČNB je ověřený. Výpočet je aktuální.',
      'The CNB fixing is verified. The calculation is current.',
    ),
    'dailyFixing': ('Denní kurz ČNB', 'Daily CNB rate'),
    'fallbackFixing': ('Náhradní kurz ČNB', 'Fallback CNB rate'),
    'historicalFixing': (
      'Kurz ČNB k danému datu',
      'CNB rate for the selected date',
    ),
    'contractFixing': ('Smluvní kurz', 'Contract rate'),
    'previousFixing': ('Předchozí kurz ČNB', 'Previous CNB fixing'),
    'previousFixingHelp': (
      'Do zveřejnění dnešního kurzu použijeme poslední ověřený kurz ČNB.',
      'Until today’s fixing is published, we use the latest verified CNB fixing.',
    ),
    'frozenFixingHelp': (
      'Výpočet používá kurz uložený při potvrzení vypořádání.',
      'This calculation uses the fixing saved when the settlement was confirmed.',
    ),
    'fixingNotPublished': (
      'ČNB zveřejňuje denní kurz v pracovní dny kolem 14:30. Zkuste ověření později.',
      'The CNB publishes its daily fixing around 14:30 Prague time on business days. Try again later.',
    ),
    'fixingNotAvailable': (
      'Pro požadované datum zatím nemáme ověřený kurz ČNB.',
      'The CNB fixing is still unavailable for the requested date.',
    ),
    'fixingCheckFailed': (
      'Kurz se nepodařilo ověřit. Zobrazený výpočet se nezměnil.',
      'Could not verify the fixing. The displayed calculation is unchanged.',
    ),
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
    'applyFx': ('Přepočítat s tímto kurzem', 'Apply rate and recalculate'),
    'discardFx': ('Zahodit úpravu kurzu', 'Discard rate edit'),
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
    'email': ('Náhled e-mailu zákazníkovi', 'Customer email preview'),
    'emailUnavailable': (
      'Náhled e-mailu se nepodařilo načíst. Před potvrzením jej zkuste načíst znovu.',
      'The email preview could not be loaded. Retry the preview before confirming.',
    ),
    'retryEmail': ('Načíst náhled znovu', 'Retry preview'),
    'emailMissingRecipient': (
      'Objednávka nemá e-mailovou adresu. Po potvrzení se e-mail neodešle.',
      'The order has no email address. No email will be sent on confirmation.',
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
    'invoiceCancelOld': (
      'Festapp ověří a stornuje původní neuhrazenou zálohovku. Potom odešle potvrzení storna.',
      'Festapp will verify and cancel the original unpaid proforma before sending the cancellation email.',
    ),
    'invoiceReplaceOld': (
      'Festapp ověří původní zálohovku a nahradí ji novou platební výzvou. E-mail odešle, jakmile bude nový QR kód připravený.',
      'Festapp will verify the original proforma and replace it with a new payment request. The email will be sent when the new QR code is ready.',
    ),
    'invoicePreparing': (
      'Storno je potvrzené. Připravujeme doklad ve Fakturoidu. Stav najdete v historii storna.',
      'Cancellation confirmed. We are preparing the Fakturoid document. See the cancellation history for progress.',
    ),
    'invoicePrepared': ('Nový doklad ve Fakturoidu', 'New Fakturoid document'),
    'invoiceLatePayment': (
      'Mezitím přišla platba. Ověřte úhradu u původního dokladu ve Fakturoidu a vypořádání upravte podle ní.',
      'A payment arrived. Check the original document in Fakturoid and reconcile the settlement against that payment.',
    ),
    'invoiceHasAccounting': (
      'Původní doklad má úhradu nebo navazující doklad. Zpracujte vypořádání ve Fakturoidu a platební údaje pošlete odtud.',
      'The original document has a payment or a related document. Complete the settlement in Fakturoid and send any payment instructions from there.',
    ),
    'invoiceCreationRejected': (
      'Fakturoid zamítl vystavení výzvy. Ověřte připojení Fakturoidu a nastavení účtu, potom přípravu spusťte znovu.',
      'Fakturoid rejected the payment request. Check the Fakturoid connection and bank account setup, then prepare it again.',
    ),
    'invoiceReplacementUncertain': (
      'Fakturoid nepotvrdil nový doklad. V účetnictví ověřte, zda už výzva vznikla, a pokračujte s tímto dokladem.',
      'Fakturoid did not confirm the new document. Check whether it already exists and continue with that document in your invoicing system.',
    ),
    'invoiceNeedsCheck': (
      'Původní doklad se nepodařilo bezpečně ověřit. Najděte ho ve Fakturoidu a dokončete vypořádání v účetnictví.',
      'We could not verify the original document. Find it in Fakturoid and finish the settlement in your invoicing system.',
    ),
    'invoiceAccountingDone': (
      'Potvrdit kontrolu dokladu',
      'Confirm document review',
    ),
    'invoicePreparePayment': (
      'Připravit platební výzvu',
      'Prepare payment request',
    ),
    'invoiceAccountingConfirm': (
      'Potvrďte, že původní doklad je v účetnictví vyřešený. Festapp připraví novou platební výzvu na zbývající doplatek a pošle ji zákazníkovi.',
      'Confirm that the original document has been handled in your invoicing system. Festapp will prepare a payment request for the remaining amount and email it to the customer.',
    ),
    'invoiceReviewDue': (
      'Doplatek po kontrole dokladu',
      'Balance due after document review',
    ),
    'legacyInvoiceReview': (
      'Zkontrolujte původní doklad v účetnictví a platební údaje pošlete zákazníkovi odtud.',
      'Check the original invoice and send the customer payment instructions from your invoicing system.',
    ),
    'invoiceReview': (
      'Zkontrolujte původní doklad ve Fakturoidu. Pak v historii storna zvolte „Potvrdit kontrolu dokladu“. Festapp vystaví výzvu na zbývající doplatek a pošle ji zákazníkovi.',
      'Check the original document in Fakturoid, then use “Confirm document review” in the cancellation history. Festapp will issue and email the request for the remaining amount.',
    ),
    'invoiceReviewPaid': (
      'U objednávky už je evidovaná platba. Zkontrolujte původní doklad ve Fakturoidu a v historii storna zvolte „Potvrdit kontrolu dokladu“. Festapp pak vystaví a odešle výzvu na zbývající doplatek.',
      'A payment is already recorded. Check the original document in Fakturoid and use “Confirm document review” in the cancellation history. Festapp will then issue and send the request for the remaining amount.',
    ),
    'paymentReference': (
      'Platební referenci přidělíme po potvrzení storna.',
      'The payment reference is assigned after confirmation.',
    ),
    'pendingInvoiceAttachment': (
      'K e-mailu přiložíme PDF zálohové faktury k doplatku, až ji Fakturoid vystaví.',
      'We’ll attach the PDF payment request once Fakturoid issues it.',
    ),
    'paymentQrPreview': (
      'QR kód v náhledu slouží jen jako ukázka. Zákazník dostane platební kód.',
      'The QR code in the preview is a sample. The customer will receive a payable code.',
    ),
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
