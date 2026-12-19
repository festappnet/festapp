import 'package:fstapp/components/eshop/order_item_strings.dart';
import 'package:festapp_core/forms.dart';
import 'package:festapp_core/formatting.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:fstapp/components/_shared/common_strings.dart';
import 'package:fstapp/components/inventory/views/inventory_strings.dart';

class FormStrings {
  static String get contributionAutoPresets =>
      'FormContribution.autoPresets'.tr();
  static String get contributionDuplicateLevels =>
      'FormContribution.duplicateLevels'.tr();
  static String get contributionPreselect =>
      'FormContribution.preselect'.tr();
  static String get contributionDefaultHint =>
      'FormContribution.defaultHint'.tr();
  static String get contributionNoDefault =>
      'FormContribution.noDefault'.tr();
  static String get contributionDefaultPercent =>
      'FormContribution.defaultPercent'.tr();
  static String get contributionDefaultAmount =>
      'FormContribution.defaultAmount'.tr();
  static String get contributionMidpoint =>
      'FormContribution.midpoint'.tr();
  static String get contributionInvalidDefault =>
      'FormContribution.invalidDefault'.tr();
  static String get contributionLastPreview =>
      'FormContribution.lastPreview'.tr();
  static String get contributionUsePreview =>
      'FormContribution.usePreview'.tr();
  static String get contributionCustom => 'FormContribution.custom'.tr();
  static String get contributionDone => 'FormContribution.done'.tr();
  static String contributionRateOf(String percent, String subtotal) =>
      'FormContribution.rateOf'.tr(namedArgs: {'percent': percent, 'subtotal': subtotal});
  static String newsletter(String key) => 'FormNewsletter.$key'.tr();
  static String newsletterConsent(String organizer) =>
      'FormNewsletter.consent'.tr(namedArgs: {'organizer': organizer});
  static String contributionCurrencyScope(String currency) =>
      'FormContribution.currencyScope'.tr(namedArgs: {'currency': currency});
  static String get contributionSharedAmounts =>
      'FormContribution.sharedAmounts'.tr();
  static String contributionCurrencyProfile(String currency) =>
      'FormContribution.currencyProfile'.tr(namedArgs: {'currency': currency});
  static String contributionSuggestedAmounts(String currency) =>
      'FormContribution.suggestedAmounts'.tr(namedArgs: {'currency': currency});
  static String contributionSuggestAmounts(String currency) =>
      'FormContribution.suggestAmounts'.tr(namedArgs: {'currency': currency});
  static String get contributionOrderScope =>
      'FormContribution.orderScope'.tr();
  static String get contributionCustomSliderHint =>
      'FormContribution.customSliderHint'.tr();
  static String get contributionShowSliderPoints =>
      'FormContribution.showSliderPoints'.tr();
  static String get contributionImpact =>
      'FormContribution.impact'.tr();
  static String get contributionImpactHint => 'FormContribution.impactHint'.tr();
  static String contributionImpactFrom(String threshold) =>
      'FormContribution.impactFrom'.tr(namedArgs: {'threshold': threshold});
  static String get contributionPurpose =>
      'FormContribution.purpose'.tr();
  static String get contributionInvalidPoints =>
      'FormContribution.invalidPoints'.tr();
  static String get contributionImpactTooLong =>
      'FormContribution.impactTooLong'.tr();
  static String get contributionRestricted =>
      'FormContribution.restricted'.tr();
  static String get contributionUnavailable =>
      'FormContribution.unavailable'.tr();
  static String get contributionFixedAmount =>
      'FormContribution.fixedAmount'.tr();
  static String get contributionPreview =>
      'FormContribution.preview'.tr();
  static String contributionExample(String subtotal) =>
      'FormContribution.example'.tr(namedArgs: {'subtotal': subtotal});
  static String get contributionSettings =>
      'FormContribution.settings'.tr();
  static String get contributionPresentation =>
      'FormContribution.presentation'.tr();
  static String get contributionPresets =>
      'FormContribution.presets'.tr();
  static String get contributionSlider =>
      'FormContribution.slider'.tr();
  static String get contributionBoth =>
      'FormContribution.both'.tr();
  static String get contributionCalculation =>
      'FormContribution.calculation'.tr();
  static String get contributionPercentage =>
      'FormContribution.percentage'.tr();
  static String get contributionFixed =>
      'FormContribution.fixed'.tr();
  static String get contributionAllowCustom =>
      'FormContribution.allowCustom'.tr();
  static String get contributionLevels =>
      'FormContribution.levels'.tr();
  static String get contributionMax =>
      'FormContribution.max'.tr();
  static String get contributionStep =>
      'FormContribution.step'.tr();
  static String contributionInvalidLevels(String limit) =>
      'FormContribution.invalidLevels'.tr(namedArgs: {'limit': limit});
  static String contributionInvalidRange(String limit) =>
      'FormContribution.invalidRange'.tr(namedArgs: {'limit': limit});
  static String get contribution =>
      'FormContribution.label'.tr();
  static String get contributionOptionalLabel =>
      'FormContribution.optionalLabel'.tr();
  static String get contributionPercent =>
      'FormContribution.percent'.tr();
  static String get contributionWholeCzk => 'FormContribution.wholeCzk'.tr();
  static String get contributionBasis => 'FormContribution.basis'.tr();
  static String get contributionAmount =>
      'FormContribution.amount'.tr();
  static String get contributionOptional =>
      'FormContribution.optional'.tr();
  static String get contributionRequired =>
      'FormContribution.required'.tr();
  static String get contributionSkip =>
      'FormContribution.skip'.tr();
  static String get contributionInvalid =>
      'FormContribution.invalid'.tr();

  static String defaultPageTitle(int index) =>
      page('defaultTitle').replaceAll('{0}', '${index + 1}');
  static String page(String key) => 'FormPages.$key'.tr();
  static String pageProgress(int index, int count) =>
      page('progress')
          .replaceAll('{0}', '${index + 1}')
          .replaceAll('{1}', '$count');
  static String get purchaseTiming => 'FeatureFormSettings.purchaseTiming'.tr();
  static String get purchaseTimingHelp =>
      'FeatureFormSettings.purchaseTimingHelp'.tr();
  static String get measurementBrowserChannel =>
      'FeatureFormSettings.measurementBrowserChannel'.tr();
  static String get measurementMetaCapiHelp =>
      'FeatureFormSettings.measurementMetaCapiHelp'.tr();
  static String get measurementFirstApprovalHelp =>
      'FeatureFormSettings.measurementFirstApprovalHelp'.tr();
  static String get measurementRuntimePending =>
      'FeatureFormSettings.measurementRuntimePending'.tr();
  static String get measurementPlatformPending =>
      'FeatureFormSettings.measurementPlatformPending'.tr();
  static String get measurementPlatformUnknown =>
      'FeatureFormSettings.measurementPlatformUnknown'.tr();
  static String get cmsPolicyChangedHelp =>
      'FeatureFormSettings.cmsPolicyChangedHelp'.tr();
  static String measurementHelpFor(String topic) =>
      'FeatureFormSettings.measurementHelp'.tr(namedArgs: {'topic': topic});
  static String get cmsStepSave => 'FeatureFormSettings.cmsStepSave'.tr();
  static String get cmsWixLocation => 'FeatureFormSettings.cmsWixLocation'.tr();
  static String get cmsWixStepSave => 'FeatureFormSettings.cmsWixStepSave'.tr();
  static String get cmsReloadHelp => 'FeatureFormSettings.cmsReloadHelp'.tr();
  static String get cmsDisableHelp => 'FeatureFormSettings.cmsDisableHelp'.tr();
  static String get cmsPolicyMeaning =>
      'FeatureFormSettings.cmsPolicyMeaning'.tr();
  static String get measurementUnsavedHelp =>
      'FeatureFormSettings.measurementUnsavedHelp'.tr();
  static String get cmsReadyHelp => 'FeatureFormSettings.cmsReadyHelp'.tr();
  static String get cmsDraftHelp => 'FeatureFormSettings.cmsDraftHelp'.tr();
  static String get cmsDisabledHelp =>
      'FeatureFormSettings.cmsDisabledHelp'.tr();
  static String get cmsUnavailableHelp =>
      'FeatureFormSettings.cmsUnavailableHelp'.tr();
  static String cmsCopyFor(String platform) =>
      'FeatureFormSettings.cmsCopyFor'.tr(namedArgs: {'platform': platform});
  static String cmsInstallHint(String field) =>
      'FeatureFormSettings.cmsInstallHint'.tr(namedArgs: {'field': field});
  static String cmsHtmlInstallHint(String field) =>
      'FeatureFormSettings.cmsHtmlInstallHint'.tr(
        namedArgs: {
          'field': field,
          'generator': embedAction,
          'enable': cmsEnableImport,
        },
      );

  static String cmsStateHelp(String state) => switch (state) {
    'ready' => cmsReadyHelp,
    'draft' => cmsDraftHelp,
    'disabled' => cmsDisabledHelp,
    'confirmation_required' => cmsPolicyChangedHelp,
    _ => cmsUnavailableHelp,
  };
  static String cmsInstallField(String platform) => switch (platform) {
    'html' => cmsImportLabel,
    'wix' => 'FeatureFormSettings.cmsWixImportLabel'.tr(),
    _ => 'FeatureFormSettings.cmsPluginImportLabel'.tr(),
  };

  static List<String> cmsInstallSteps(String platform) {
    final field = cmsInstallField(platform);
    String text(String key, [Map<String, String>? args]) =>
        'FeatureFormSettings.$key'.tr(namedArgs: args);
    if (platform == 'html') {
      return [
        text('cmsHtmlStepOpen', {'generator': embedAction}),
        text('cmsHtmlStepPaste', {'field': field, 'enable': cmsEnableImport}),
        text('cmsHtmlStepSave'),
      ];
    }
    final location = switch (platform) {
      'joomla' => text('cmsJoomlaLocation'),
      'wix' => cmsWixLocation,
      _ => text('cmsWordPressLocation'),
    };
    final enable = text(
      platform == 'wix' ? 'cmsWixEnableImport' : 'cmsPluginEnableImport',
    );
    return [
      text('cmsStepOpen', {'location': location}),
      text('cmsStepPaste', {'field': field, 'enable': enable}),
      platform == 'wix' ? cmsWixStepSave : cmsStepSave,
    ];
  }

  static String get measurementPolicySummary =>
      'FeatureFormSettings.measurementPolicySummary'.tr();
  static String get measurementBannerFallback =>
      'FeatureFormSettings.measurementBannerFallback'.tr();

  static String get measurementBasics =>
      'FeatureFormSettings.measurementBasics'.tr();
  static String get measurementOn => 'FeatureFormSettings.measurementOn'.tr();
  static String get measurementOff => 'FeatureFormSettings.measurementOff'.tr();
  static String get measurementAddWebsite =>
      'FeatureFormSettings.measurementAddWebsite'.tr();
  static String measurementRemoveWebsite(String website) =>
      'FeatureFormSettings.measurementRemoveWebsite'.tr(
        namedArgs: {'website': website},
      );
  static String get measurementFinishAddingWebsite =>
      'FeatureFormSettings.measurementFinishAddingWebsite'.tr();
  static String get measurementBridgeHelp =>
      'FeatureFormSettings.measurementBridgeHelp'.tr();
  static String get measurementTermsAccepted =>
      'FeatureFormSettings.measurementTermsAccepted'.tr();
  static String get measurementShowTerms =>
      'FeatureFormSettings.measurementShowTerms'.tr();
  static String get measurementOwnBanner =>
      'FeatureFormSettings.measurementOwnBanner'.tr();
  static String get measurementHowItWorks =>
      'FeatureFormSettings.measurementHowItWorks'.tr();
  static String get cmsPolicyFromWebsite =>
      'FeatureFormSettings.cmsPolicyFromWebsite'.tr();
  static String cmsPolicyNumber(String id) =>
      'FeatureFormSettings.cmsPolicyNumber'.tr(namedArgs: {'id': id});
  static String get cmsEnableImport =>
      'FeatureFormSettings.cmsEnableImport'.tr();
  static String get cmsImportLabel => 'FeatureFormSettings.cmsImportLabel'.tr();
  static String get cmsImportInvalid =>
      'FeatureFormSettings.cmsImportInvalid'.tr();
  static String get cmsHtmlImportHelp =>
      'FeatureFormSettings.cmsHtmlImportHelp'.tr();
  static String get cmsHtml => 'FeatureFormSettings.cmsHtml'.tr();
  static String get cmsPlatform => 'FeatureFormSettings.cmsPlatform'.tr();
  static String get cmsFreshChoiceHelp =>
      'FeatureFormSettings.cmsFreshChoiceHelp'.tr();
  static String get cmsPolicySaved => 'FeatureFormSettings.cmsPolicySaved'.tr();
  static String get cmsPolicyChanged =>
      'FeatureFormSettings.cmsPolicyChanged'.tr();
  static String get cmsPolicyDetectionFailed =>
      'FeatureFormSettings.cmsPolicyDetectionFailed'.tr();
  static String get cmsPolicyManual =>
      'FeatureFormSettings.cmsPolicyManual'.tr();
  static String get cmsPolicyReload =>
      'FeatureFormSettings.cmsPolicyReload'.tr();
  static String get cmsPolicyId => 'FeatureFormSettings.cmsPolicyId'.tr();
  static String get cmsProvider => 'FeatureFormSettings.cmsProvider'.tr();
  static String get cmsAnalyticsCategory =>
      'FeatureFormSettings.cmsAnalyticsCategory'.tr();
  static String get cmsMarketingCategory =>
      'FeatureFormSettings.cmsMarketingCategory'.tr();
  static String get cmsAdvancedCategories =>
      'FeatureFormSettings.cmsAdvancedCategories'.tr();
  static String get cmsPolicyIdHelp =>
      'FeatureFormSettings.cmsPolicyIdHelp'.tr();
  static String get cmsPolicyIdInvalid =>
      'FeatureFormSettings.cmsPolicyIdInvalid'.tr();
  static String get cmsCategoriesInvalid =>
      'FeatureFormSettings.cmsCategoriesInvalid'.tr();
  static String get cmsSaveDraft => 'FeatureFormSettings.cmsSaveDraft'.tr();
  static String get cmsChangesPending =>
      'FeatureFormSettings.cmsChangesPending'.tr();
  static String get cmsCoverageDetails =>
      'FeatureFormSettings.cmsCoverageDetails'.tr();
  static String get cmsShowConfiguration =>
      'FeatureFormSettings.cmsShowConfiguration'.tr();
  static String get cmsCoverage => 'FeatureFormSettings.cmsCoverage'.tr();
  static String get cmsConfirm => 'FeatureFormSettings.cmsConfirm'.tr();
  static String get cmsDisable => 'FeatureFormSettings.cmsDisable'.tr();
  static String get cmsUnavailable => 'FeatureFormSettings.cmsUnavailable'.tr();
  static String cmsState(String state) =>
      'FeatureFormSettings.cmsState_$state'.tr();

  static String get formPreview => 'FormEditorLayout.formPreview'.tr();
  static String get publicPage => 'FormEditorLayout.publicPage'.tr();
  static String get formIntroduction =>
      'FormEditorLayout.formIntroduction'.tr();
  static String get formOutline => 'FormEditorLayout.formOutline'.tr();

  static String get measurementFormUnitBlocked =>
      'FeatureFormSettings.measurementFormUnitBlocked'.tr();
  static String get measurementOpenUnitSettings =>
      'FeatureFormSettings.measurementOpenUnitSettings'.tr();
  static String get measurementAskUnitManager =>
      'FeatureFormSettings.measurementAskUnitManager'.tr();

  static String get measurementUnitDisabled =>
      'FeatureFormSettings.measurementUnitDisabled'.tr();
  static String get measurementActivationHelp =>
      'FeatureFormSettings.measurementActivationHelp'.tr();
  static String get measurementApprovalRequired =>
      'FeatureFormSettings.measurementApprovalRequired'.tr();
  static String get measurementApprovalRequest =>
      'FeatureFormSettings.measurementApprovalRequest'.tr();
  static String measurementApprovalRequested(String date) =>
      'FeatureFormSettings.measurementApprovalRequested'.tr(
        namedArgs: {'date': date},
      );
  static String get gtmContainer => 'FeatureFormSettings.gtmContainer'.tr();
  static String get gtmHelp => 'FeatureFormSettings.gtmHelp'.tr();
  static String get measurementOrganizationEnabled =>
      'FeatureFormSettings.measurementOrganizationEnabled'.tr();
  static String get measurementOrganizationHelp =>
      'FeatureFormSettings.measurementOrganizationHelp'.tr();
  static String get measurementUnitEnabled =>
      'FeatureFormSettings.measurementUnitEnabled'.tr();
  static String get measurementWebsites =>
      'FeatureFormSettings.measurementWebsites'.tr();
  static String get measurementWebsitesHelp =>
      'FeatureFormSettings.measurementWebsitesHelp'.tr();
  static String get measurementWebsitesInvalid =>
      'FeatureFormSettings.measurementWebsitesInvalid'.tr();
  static String get measurementWebsiteDraft =>
      'FeatureFormSettings.measurementWebsiteDraft'.tr();
  static String get measurementWebsitesSaveFirst =>
      'FeatureFormSettings.measurementWebsitesSaveFirst'.tr();
  static String get measurementApprovalRetry =>
      'FeatureFormSettings.measurementApprovalRetry'.tr();
  static String get measurementConsentBridge =>
      'FeatureFormSettings.measurementConsentBridge'.tr();
  static String get measurementConsentBridgeConfirmation =>
      'FeatureFormSettings.measurementConsentBridgeConfirmation'.tr();
  static String get measurementUnitHelp =>
      'FeatureFormSettings.measurementUnitHelp'.tr();
  static String get measurementFormHelp =>
      'FeatureFormSettings.measurementFormHelp'.tr();
  static String get measurementEnabled =>
      'FeatureFormSettings.measurementEnabled'.tr();
  static String get measurementDisabled =>
      'FeatureFormSettings.measurementDisabled'.tr();
  static String get measurementOrganizationBlocked =>
      'FeatureFormSettings.measurementOrganizationBlocked'.tr();
  static String get measurementRuntimeBlocked =>
      'FeatureFormSettings.measurementRuntimeBlocked'.tr();
  static String get measurementPlatformBlocked =>
      'FeatureFormSettings.measurementPlatformBlocked'.tr();
  static String get measurementAdvanced =>
      'FeatureFormSettings.measurementAdvanced'.tr();
  static String get measurementNoDestination =>
      'FeatureFormSettings.measurementNoDestination'.tr();
  static String get measurementRequestNoRecipient =>
      'FeatureFormSettings.measurementRequestNoRecipient'.tr();
  static String get measurementNotificationOriginMissing =>
      'FeatureFormSettings.measurementNotificationOriginMissing'.tr();
  static String get measurementReady =>
      'FeatureFormSettings.measurementReady'.tr();
  static String get measurementConsentLayout =>
      'FeatureFormSettings.measurementConsentLayout'.tr();
  static String get measurementConsentLayoutBar =>
      'FeatureFormSettings.measurementConsentLayoutBar'.tr();
  static String get measurementConsentLayoutModal =>
      'FeatureFormSettings.measurementConsentLayoutModal'.tr();
  static String get measurementConsentCustomTitle =>
      'FeatureFormSettings.measurementConsentCustomTitle'.tr();
  static String get measurementConsentCustomTitleHelp =>
      'FeatureFormSettings.measurementConsentCustomTitleHelp'.tr();
  static String get measurementConsentCustomText =>
      'FeatureFormSettings.measurementConsentCustomText'.tr();
  static String get measurementConsentCustomTextHelp =>
      'FeatureFormSettings.measurementConsentCustomTextHelp'.tr();
  static String get measurementConsentRestoreDefault =>
      'FeatureFormSettings.measurementConsentRestoreDefault'.tr();

  /// Defaults shown prefilled in the Unit editor; saving them unchanged stores
  /// null so visitors keep the default in their own language.
  static String get measurementConsentDefaultTitle =>
      'FeatureFormSettings.measurementConsentTitle'.tr();
  static String get measurementConsentDefaultText =>
      'FeatureFormSettings.measurementConsentDescription'.tr();
  static String get measurementPrivacyUrlRequired =>
      'FeatureFormSettings.measurementPrivacyUrlRequired'.tr();
  static String get measurementNoPrivacyPolicy =>
      'FeatureFormSettings.measurementNoPrivacyPolicy'.tr();
  static String get measurementPrivacyUrl =>
      'FeatureFormSettings.measurementPrivacyUrl'.tr();
  static String get measurementPrivacyUrlHelp =>
      'FeatureFormSettings.measurementPrivacyUrlHelp'.tr();
  static String get measurementPrivacyUrlInvalid =>
      'FeatureFormSettings.measurementPrivacyUrlInvalid'.tr();
  static String get measurementTitle =>
      'FeatureFormSettings.measurementTitle'.tr();
  static String get measurementScripts =>
      'FeatureFormSettings.measurementScripts'.tr();
  static String get measurementScriptsHelp =>
      'FeatureFormSettings.measurementScriptsHelp'.tr();
  static String get measurementScriptsTooLong =>
      'FeatureFormSettings.measurementScriptsTooLong'.tr(
        namedArgs: {'limit': '$formMeasurementScriptLimit'},
      );
  static String get gtmInvalid => 'FeatureFormSettings.gtmInvalid'.tr();
  static String appearanceLabel(String key) => 'OccasionSetup.ui.$key'.tr();

  static String emailDomainSuggestion(String domain) =>
      'EmailDomainSuffix.suggestion'.tr(namedArgs: {'domain': domain});

  static String emailSuffixWarning(String suffix, {bool informal = false}) =>
      'EmailDomainSuffix.${informal ? 'warningInformal' : 'warning'}'.tr(
        namedArgs: {'suffix': suffix},
      );
  static String get emailSuffixConfirm => 'EmailDomainSuffix.confirm'.tr();

  static String get productsAndPrices =>
      'FeatureFormSettings.productsAndPrices'.tr();
  static String get embedAction => 'FeatureFormSettings.embedAction'.tr();
  static String get embedTitle => 'FeatureFormSettings.embedTitle'.tr();
  static String get embedFallback => 'FeatureFormSettings.embedFallback'.tr();
  static String get embedHelp => 'FeatureFormSettings.embedHelp'.tr();
  static String get embedDisplay => 'FeatureFormSettings.embedDisplay'.tr();
  static String get embedScriptHint =>
      'FeatureFormSettings.embedScriptHint'.tr();
  static String get embedTracking => 'FeatureFormSettings.embedTracking'.tr();
  static String get embedHostHint => 'FeatureFormSettings.embedHostHint'.tr();
  static String get embedOrganizerHint =>
      'FeatureFormSettings.embedOrganizerHint'.tr();
  static String get embedConversionHint =>
      'FeatureFormSettings.embedConversionHint'.tr();
  static String get embedPreview => 'FeatureFormSettings.embedPreview'.tr();
  static String get embedCopy => 'FeatureFormSettings.embedCopy'.tr();
  static String get embedSaveFirst => 'FeatureFormSettings.embedSaveFirst'.tr();
  static String get embedAutomatic => 'FeatureFormSettings.embedAutomatic'.tr();
  static String get embedFixed => 'FeatureFormSettings.embedFixed'.tr();
  static String get embedHostDataLayer =>
      'FeatureFormSettings.embedHostDataLayer'.tr();
  static String get embedOpenAppearance =>
      'FeatureFormSettings.embedOpenAppearance'.tr();

  static String get embedInheritStyle =>
      'FeatureFormSettings.embedInheritStyle'.tr();
  static String get embedInheritStyleHelp =>
      'FeatureFormSettings.embedInheritStyleHelp'.tr();

  static String get openPublicLink => 'FeatureFormSettings.openPublicLink'.tr();
  static String get openFormTab => 'FeatureFormSettings.openFormTab'.tr();
  static String get publicLinkSettings =>
      'FeatureFormSettings.publicLinkSettings'.tr();
  static String get resolvePaymentMethod =>
      'FeatureFormSettings.resolvePaymentMethod'.tr();
  static String get changePaymentMethod =>
      'FeatureFormSettings.changePaymentMethod'.tr();
  static String get transferDetails =>
      'FeatureFormSettings.transferDetails'.tr();
  static String get paymentDeadlineLabel =>
      'FeatureFormSettings.paymentDeadlineLabel'.tr();
  static String customPaymentDeadline(num days) =>
      'FeatureFormSettings.customPaymentDeadline'.tr(
        args: [formatDisplayNumber(days)],
      );
  static String inheritedPaymentDeadline(num days) =>
      'FeatureFormSettings.inheritedPaymentDeadline'.tr(
        args: [formatDisplayNumber(days)],
      );
  static String get immediatePaymentReminder =>
      'FeatureFormSettings.immediatePaymentReminder'.tr();
  static String get openOccasionPaymentDefaults =>
      'FeatureFormSettings.openOccasionPaymentDefaults'.tr();
  static String get occasionPaymentDefaultsTitle =>
      'FeatureFormSettings.occasionPaymentDefaultsTitle'.tr();
  static String get noBankPaymentTiming =>
      'FeatureFormSettings.noBankPaymentTiming'.tr();
  static String get retryPaymentTiming =>
      'FeatureFormSettings.retryPaymentTiming'.tr();
  static String paymentReminderTiming(num days, {required bool inherited}) =>
      'FeatureFormSettings.${inherited ? 'inheritedReminderTiming' : 'customReminderTiming'}'
          .tr(args: [formatDisplayNumber(days)]);
  static String get invalidPaymentDeadline =>
      'FeatureFormSettings.invalidPaymentDeadline'.tr();
  static String methodDisabled(String method) =>
      'FeatureFormSettings.methodDisabled'.tr(args: [method]);
  static String get noPaidProducts => 'FeatureFormSettings.noPaidProducts'.tr();
  static String get cardPaymentAtCheckout =>
      'FeatureFormSettings.cardPaymentAtCheckout'.tr();
  static String get cardRecipientVerified =>
      'FeatureFormSettings.cardRecipientVerified'.tr();
  static String get cardUnverified => 'FeatureFormSettings.cardUnverified'.tr();
  static String get customerEmails => 'FeatureFormSettings.customerEmails'.tr();
  static String get reminderSummaryOff =>
      'FeatureFormSettings.reminderSummaryOff'.tr();
  static String get reminderSummaryInherited =>
      'FeatureFormSettings.reminderSummaryInherited'.tr();
  static String get reminderSummaryOn =>
      'FeatureFormSettings.reminderSummaryOn'.tr();
  static String get orderCancellation =>
      'FeatureFormSettings.orderCancellation'.tr();
  static String get cancellationIncomplete =>
      'FeatureFormSettings.cancellationIncomplete'.tr();
  static String get cancellationEnded =>
      'FeatureFormSettings.cancellationEnded'.tr();
  static String paymentQrSummary(bool enabled) =>
      (enabled
              ? 'FeatureFormSettings.paymentQrSummaryOn'
              : 'FeatureFormSettings.paymentQrSummaryOff')
          .tr();

  static String get savedPublicLink =>
      'FeatureFormSettings.savedPublicLink'.tr();
  static String get publicLinkPreview =>
      'FeatureFormSettings.publicLinkPreview'.tr();
  static String get automaticPublicLink =>
      'FeatureFormSettings.automaticPublicLink'.tr();
  static String get publicLinkHistoryHelp =>
      'FeatureFormSettings.publicLinkHistoryHelp'.tr();
  static String get demoNotice => 'DemoOccasions.formNotice'.tr();
  static String get demoComplete => 'DemoOccasions.formComplete'.tr();
  static String get demoResult => 'DemoOccasions.formResult'.tr();
  static String get formPaymentDefaultsHelp =>
      'FeatureFormSettings.formPaymentDefaultsHelp'.tr();
  static String get occasionPaymentDefaultsHelp =>
      'FeatureFormSettings.occasionPaymentDefaultsHelp'.tr();
  static String get remindersOn => 'FeatureFormSettings.remindersOn'.tr();
  static String get remindersOff => 'FeatureFormSettings.remindersOff'.tr();
  static String get nonNegativeDays =>
      'FeatureFormSettings.nonNegativeDays'.tr();
  static String inheritReminder(bool enabled) =>
      'FeatureFormSettings.inheritReminder'.tr(
        args: [enabled ? remindersOn : remindersOff],
      );
  static String inheritDays(num days) => 'FeatureFormSettings.inheritDays'.tr(
    args: [days % 1 == 0 ? days.toInt().toString() : days.toString()],
  );

  static String deletionReason(String? reason) =>
      'FormsFeature.deleteBlocked.${reason ?? 'unknown'}'.tr();

  static String saveError(Object error, {String? fallback}) {
    final message = error.toString();
    if (message.contains('INVALID_FORM_PAGE_MEMBERSHIP')) {
      return page('membership');
    }
    if (message.contains('INVALID_FORM_PAGES')) {
      return page('invalid');
    }
    if (message.contains('FORM_PAGES_CLIENT_UPDATE_REQUIRED')) {
      return page('update');
    }
    if (message.contains('ROOM_FORM_SEX_FIELD_REQUIRED')) {
      return InventoryStrings.roomSetupFormFieldRequired;
    }
    if (message.contains('FORM_SAVE_CONFLICT')) {
      return 'FormsFeature.saveConflict'.tr();
    }
    if (message.contains('PAYMENT_CONFIGURATION_INCOMPLETE')) {
      return 'FormsFeature.savePaymentRequired'.tr();
    }
    if (message.contains('FORM_PREVIOUS_SAVE_CONFIRMED')) {
      return 'FormsFeature.previousSaveConfirmed'.tr();
    }
    if (message.contains('FORM_SAVE_RECOVERY_EXPIRED')) {
      return 'FormsFeature.saveRecoveryExpired'.tr();
    }
    if (message.contains('FORM_SELECTION_OPTIONS_REQUIRED')) {
      return selectionOptionsRequired;
    }
    for (final reason in [
      'responses',
      'orders',
      'blueprint',
      'inventory',
      'shared',
      'primary_product',
      'changed',
    ]) {
      if (message.contains('FORM_DELETE_$reason')) {
        return 'FormsFeature.deleteSaveFailed'.tr(
          args: [deletionReason(reason)],
        );
      }
    }
    return fallback ?? message.replaceFirst('Exception: ', '');
  }

  static String get moreFonts => 'FeatureFormSettings.moreFonts'.tr();
  static String get fontSearchHint => 'FeatureFormSettings.fontSearchHint'.tr();
  // Form Settings Feature
  static String get formSettingsTitle => 'FeatureFormSettings.title'.tr();
  static String get formNotFound => 'FeatureFormSettings.formNotFound'.tr();
  static String get labelFormTitle => 'FeatureFormSettings.labelFormTitle'.tr();
  static String get labelFormLink => 'FeatureFormSettings.labelFormLink'.tr();
  static String get validationLinkRequired =>
      'FeatureFormSettings.validationLinkRequired'.tr();
  static String get validationLinkInvalidChars =>
      'FeatureFormSettings.validationLinkInvalidChars'.tr();
  static String get validationLinkInUse =>
      'FeatureFormSettings.validationLinkInUse'.tr();
  static String get labelDeadlineDays =>
      'FeatureFormSettings.labelDeadlineDays'.tr();
  static String get helperDeadlineDays =>
      'FeatureFormSettings.helperDeadlineDays'.tr();
  static String get formAppearance => 'FeatureFormSettings.formAppearance'.tr();
  static String get formAppearanceHint =>
      'FeatureFormSettings.formAppearanceHint'.tr();
  static String get appearanceSystem =>
      'FeatureFormSettings.appearanceSystem'.tr();
  static String get appearanceLight =>
      'FeatureFormSettings.appearanceLight'.tr();
  static String get appearanceDark => 'FeatureFormSettings.appearanceDark'.tr();

  static String get labelCardDesign =>
      'FeatureFormSettings.labelCardDesign'.tr();
  static String get subtitleCardDesign =>
      'FeatureFormSettings.subtitleCardDesign'.tr();
  static String get errorFixBeforeSave =>
      'FeatureFormSettings.errorFixBeforeSave'.tr();
  static String get labelUseExternalForm =>
      'FeatureFormSettings.labelUseExternalForm'.tr();
  static String get labelReservationLink =>
      'FeatureFormSettings.labelReservationLink'.tr();
  static String get helperReservationLink =>
      'FeatureFormSettings.helperReservationLink'.tr();
  static String get labelAdvancedSettings =>
      'FeatureFormSettings.labelAdvancedSettings'.tr();
  static String get labelReserveButtonTitle =>
      'FeatureFormSettings.labelReserveButtonTitle'.tr();
  static String get labelDeadlineDuration =>
      'FeatureFormSettings.labelDeadlineDuration'.tr();
  static String get helperDeadlineDuration =>
      'FeatureFormSettings.helperDeadlineDuration'.tr();
  static String get labelReminderEnabled =>
      'FeatureFormSettings.labelReminderEnabled'.tr();
  static String get helperReminderEnabled =>
      'FeatureFormSettings.helperReminderEnabled'.tr();
  static String get labelReminderInterval =>
      'FeatureFormSettings.labelReminderInterval'.tr();
  static String get helperReminderInterval =>
      'FeatureFormSettings.helperReminderInterval'.tr();
  static String get validationReminderInterval =>
      'FeatureFormSettings.validationReminderInterval'.tr();
  static String get labelEnableReminders =>
      'FeatureFormSettings.labelEnableReminders'.tr();
  static String get subtitleEnableReminders =>
      'FeatureFormSettings.subtitleEnableReminders'.tr();
  static String get subtitleRemindersDisabled =>
      'FeatureFormSettings.subtitleRemindersDisabled'.tr();
  static String get paymentDetailsTitle =>
      'FeatureFormSettings.paymentDetailsTitle'.tr();
  static String get labelVariableSymbol =>
      'FeatureFormSettings.labelVariableSymbol'.tr();
  static String get vsTypeRandom => 'FeatureFormSettings.vsTypeRandom'.tr();
  static String get vsTypeSequence => 'FeatureFormSettings.vsTypeSequence'.tr();
  static String get invalidVariableSymbolPolicy =>
      'FeatureFormSettings.invalidVariableSymbolPolicy'.tr();
  static String get repairVariableSymbolPolicy =>
      'FeatureFormSettings.repairVariableSymbolPolicy'.tr();

  static String get labelStartingNumber =>
      'FeatureFormSettings.labelStartingNumber'.tr();
  static String get helperStartingNumber =>
      'FeatureFormSettings.helperStartingNumber'.tr();
  static String get labelPaymentMessage =>
      'FeatureFormSettings.labelPaymentMessage'.tr();
  static String get msgTypeNameSurname =>
      'FeatureFormSettings.msgTypeNameSurname'.tr();
  static String get msgTypeNone => 'FeatureFormSettings.msgTypeNone'.tr();
  static String get msgTypeOccasionTitle =>
      'FeatureFormSettings.msgTypeOccasionTitle'.tr();

  static String get communicationToneTitle =>
      'FeatureFormSettings.communicationToneTitle'.tr(); // "Communication Tone"
  static String get helperCommunicationTone =>
      'FeatureFormSettings.helperCommunicationTone'.tr(); // "Select the tone for automated communications, like payment confirmation emails or reminders. This will affect the wording in the email templates."
  static String get labelPaymentQrInEmail =>
      'FeatureFormSettings.labelPaymentQrInEmail'.tr();
  static String get helperPaymentQrInEmail =>
      'FeatureFormSettings.helperPaymentQrInEmail'.tr();
  static String get labelCommunicationTone =>
      'FeatureFormSettings.labelCommunicationTone'.tr(); // "Tone"
  static String get toneFormal =>
      'FeatureFormSettings.toneFormal'.tr(); // "Formal"
  static String toneInherit(String tone) =>
      'FeatureFormSettings.toneInherit'.tr(namedArgs: {'tone': tone});
  static String get toneInformal =>
      'FeatureFormSettings.toneInformal'.tr(); // "Informal "
  static String get pickColor =>
      'FeatureFormSettings.pickColor'.tr(); // "Pick a color"
  static String get buttonGotIt =>
      'FeatureFormSettings.buttonGotIt'.tr(); // "Got it"
  static String get designPresets =>
      'FeatureFormSettings.designPresets'.tr(); // "Design Presets"
  static String get more => 'FeatureFormSettings.more'.tr(); // "More"
  static String get less => 'FeatureFormSettings.less'.tr(); // "Less"
  static String get customColors =>
      'FeatureFormSettings.customColors'.tr(); // "Custom Colors"
  static String get primaryColor =>
      'FeatureFormSettings.primaryColor'.tr(); // "Primary Color"
  static String get typography =>
      'FeatureFormSettings.typography'.tr(); // "Typography"
  static String get browseGoogleFonts =>
      'FeatureFormSettings.browseGoogleFonts'.tr(); // "Browse Google Fonts"
  static String get fontLoadFailed => 'FeatureFormSettings.fontLoadFailed'.tr();
  static String get currentFont =>
      'FeatureFormSettings.currentFont'.tr(); // "Current Font: "
  static String get defaultFont =>
      'FeatureFormSettings.defaultFont'.tr(); // "Default"
  static String get resetToDefault =>
      'FeatureFormSettings.resetToDefault'.tr(); // "Reset to Default"
  static String get choosePopularFonts =>
      'FeatureFormSettings.choosePopularFonts'
          .tr(); // "Choose from Popular Fonts"
  static String get selectFromList =>
      'FeatureFormSettings.selectFromList'.tr(); // "Select from list..."
  static String get or => 'FeatureFormSettings.or'.tr(); // "OR"
  static String get customFontNameLabel =>
      'FeatureFormSettings.customFontNameLabel'
          .tr(); // "Custom Google Font Name"
  static String get customFontHelper =>
      'FeatureFormSettings.customFontHelper'.tr(); // "Paste the exact font title from Google Fonts (e.g. 'Roboto Condensed')."
  static String get fontNotFound => 'FeatureFormSettings.fontNotFound'.tr(); // "Font not found. Please paste the exact name from fonts.google.com"
  static String get hexCodeLabel =>
      'FeatureFormSettings.hexCodeLabel'.tr(); // "Hex Code"
  static String get days => 'FeatureFormSettings.days'.tr(); // "Days"
  static String get hours => 'FeatureFormSettings.hours'.tr(); // "Hours"
  static String get minutes => 'FeatureFormSettings.minutes'.tr(); // "Minutes"
  static String get seconds => 'FeatureFormSettings.seconds'.tr(); // "Seconds"
  static String get previewMode =>
      'FeatureFormSettings.previewMode'.tr(); // "PREVIEW MODE"
  static String get registrationStart =>
      'FeatureFormSettings.registrationStart'.tr(); // "Registration Start"
  static String get reservationUnavailable =>
      'FeatureFormSettings.reservationUnavailable'
          .tr(); // "Reservation Unavailable"
  static String get reservationUnavailableMessage =>
      'FeatureFormSettings.reservationUnavailableMessage'.tr(); // "Reservation for the selected event is currently unavailable."
  static String get availability =>
      'FeatureFormSettings.availability'.tr(); // "Availability"
  static String get formClosedMessage =>
      'FeatureFormSettings.formClosedMessage'.tr(); // "Form is CLOSED."
  static String scheduledWithTime(String time) =>
      'FeatureFormSettings.scheduledWithTime'.tr(
        namedArgs: {'time': time},
      ); // "Scheduled (Starts: {time})"
  static String endedWithTime(String time) =>
      'FeatureFormSettings.endedWithTime'.tr(
        namedArgs: {'time': time},
      ); // "Ended (Closed: {time})"
  static String get formOpenMessage =>
      'FeatureFormSettings.formOpenMessage'.tr();
  static String get scheduleAndLimits =>
      'FeatureFormSettings.scheduleAndLimits'.tr(); // "Schedule & Limits"
  static String get autoOpenHelp =>
      'FeatureFormSettings.autoOpenHelp'.tr(); // "Auto-open/close times."
  static String get labelStartTime =>
      'FeatureFormSettings.labelStartTime'.tr(); // "Start Time"
  static String get defaultClosingTime => 'OccasionSales.endDefault'.tr();
  static String get labelEndTime =>
      'FeatureFormSettings.labelEndTime'.tr(); // "End Time"
  static String get errorEndTimeBeforeStartTime =>
      'FeatureFormSettings.errorEndTimeBeforeStartTime'
          .tr(); // "End time cannot be before start time."
  static String get labelCountdownTimer =>
      'FeatureFormSettings.labelCountdownTimer'.tr(); // "Countdown Timer"
  static String get requiresStartTime =>
      'FeatureFormSettings.requiresStartTime'.tr(); // "Requires Start Time."
  static String get countdownDescription =>
      'FeatureFormSettings.countdownDescription'
          .tr(); // "Displayed before scheduled start time."
  static String get labelShowBeforeStartMessage =>
      'FeatureFormSettings.labelShowBeforeStartMessage'.tr();
  static String get helperBeforeStartMessage =>
      'FeatureFormSettings.helperBeforeStartMessage'.tr();
  static String get labelBeforeStartMessage =>
      'FeatureFormSettings.labelBeforeStartMessage'.tr();
  static String get labelCountdownMessage =>
      'FeatureFormSettings.labelCountdownMessage'.tr(); // "Countdown Message:"
  static String get labelClosedMessage =>
      'FeatureFormSettings.labelClosedMessage'.tr(); // "Closed Message"
  static String get labelMessageContent =>
      'FeatureFormSettings.labelMessageContent'.tr(); // "Message Content"
  static String get helperClosedMessage =>
      'FeatureFormSettings.helperClosedMessage'
          .tr(); // "Shown when form is closed / inactive."
  static String get notSet => 'FeatureFormSettings.notSet'.tr(); // "Not set"
  static String get publicView =>
      'FeatureFormSettings.publicView'.tr(); // "Public View"
  static String get editorPreview =>
      'FeatureFormSettings.editorPreview'.tr(); // "Editor Preview"
  static String get buttonContinue =>
      CommonStrings.continueAction; // "Continue" (Global key)

  // --- Form Fields (General) ---
  static String get noOptionsForCurrency =>
      'FormsFeature.noOptionsForCurrency'.tr();
  static String get clearSelection => 'FormsFeature.clearSelection'.tr();
  static String get unavailable => 'FormsFeature.unavailable'.tr();
  static String get inWhatCurrency => 'FormsFeature.inWhatCurrency'.tr();
  static String get depositOnSite => 'OrderGridColumns.depositOnSite'.tr();
  static String get depositInfo => 'OrderGridColumns.depositInfo'.tr();

  // --- FormsTab (Main Grid View) ---
  static String get formsTitle => 'FormsFeature.formsTitle'.tr(); // "Forms"
  static String get createNewForm =>
      'FormsFeature.createNewForm'.tr(); // "Create/Copy Form"
  // --- There are no forms for this event. Click '{createNew}' to add one.
  static String noFormsForEventPrompt(String createNew) =>
      'FormsFeature.noFormsForEventPrompt'.tr(
        namedArgs: {'createNew': createNew},
      );
  static String get createCopy =>
      'FormsFeature.createCopy'.tr(); // "Create Copy"
  static String get statusOpen =>
      'FormsFeature.statusOpen'.tr(); // "Form is Open"
  static String get statusClosed =>
      'FormsFeature.statusClosed'.tr(); // "Closed"
  static String get responses => 'FormsFeature.responses'.tr(); // "Responses"
  static String get duplicateSuccess =>
      'FormsFeature.duplicateSuccess'.tr(); // "Form duplicated successfully!"
  static String get deleteFormTitle => 'FormsFeature.deleteFormTitle'.tr();
  static String get deleteFormContent => 'FormsFeature.deleteFormContent'.tr();
  static String get cannotDeleteFormWithResponses =>
      'FormsFeature.cannotDeleteFormWithResponses'.tr();

  // --- FormTab (The TabBar holder) ---
  static String get tabForm => 'FormsFeature.tabForm'.tr(); // "Form"
  static String get tabResponses =>
      'FormsFeature.tabResponses'.tr(); // "Responses" (can be reused)

  // --- FormCreationHelper (Creation Dialog) ---
  static String get defaultFormTitle =>
      'FormsFeature.defaultFormTitle'.tr(); // "new-form"
  static String get formAvailableAt =>
      'FormsFeature.formAvailableAt'.tr(); // "This form will be available at"
  static String get formCreatedSuccess =>
      'FormsFeature.formCreatedSuccess'.tr(); // "Form created successfully!"

  // --- FormEditorContent (Form Editor Tab) ---
  static String get formTurnedOff =>
      'FormsFeature.formTurnedOff'.tr(); // "This form is currently turned off"
  static String get editOffText =>
      'FormsFeature.editOffText'.tr(); // "Edit off text"
  static String get editContent =>
      'FormsFeature.editContent'.tr(); // "Edit content"
  static String get dragToReorder =>
      'FormsFeature.dragToReorder'.tr(); // "Drag to reorder fields"
  static String get addFieldTitle =>
      'FormsFeature.addFieldTitle'.tr(); // "Add Field"
  static String get personalInfo =>
      'FormsFeature.personalInfo'.tr(); // "Personal Info"
  static String get noFieldsAvailable =>
      'FormsFeature.noFieldsAvailable'.tr(); // "No fields available to add."

  // --- Form Editor (Ticket Editor) ---
  static String get addProductTypeTitle =>
      'FormsFeature.addProductTypeTitle'.tr();
  static String get createNewProductTypeOption =>
      'FormsFeature.createNewProductTypeOption'.tr();
  static String get untitledProductType =>
      'FormsFeature.untitledProductType'.tr();
  static String get noProductTypesToAdd =>
      'FormsFeature.noProductTypesToAdd'.tr();
  static String get newProductTypeDefaultName =>
      'FormsFeature.newProductTypeDefaultName'.tr();

  static String get typeHere => 'FormsFeature.typeHere'.tr();
  static String get typeHere_informal => 'FormsFeature.typeHere_informal'.tr();
  static String get phoneFormatHint => 'FormsFeature.phoneFormatHint'.tr();
  static String get phoneFormatValidation =>
      'FormsFeature.phoneFormatValidation'.tr();

  // --- Strings from TicketEditorWidgets ---
  static String get productsInBlueprint =>
      'FormsFeature.productsInBlueprint'.tr();

  static String get noProductTypes =>
      'FormsFeature.noProductTypes'.tr(); // "No Product Types"
  static String get productTypes =>
      'FormsFeature.productTypes'.tr(); // "ProductTypes"
  static String get seatSelection =>
      'FormsFeature.seatSelection'.tr(); // "Seat selection"
  static String get note => 'FormsFeature.note'.tr(); // "Note"
  // --- Strings for TicketEditorWidgets (Max Tickets) ---
  static String get labelMaxTicketsPerOrder => OrderItemStrings.text(
    'FormsFeature.labelMaxTicketsPerOrder',
  ); // "Max tickets per order:"
  static String get helperMaxTicketsPerOrder => OrderItemStrings.text(
    'FormsFeature.helperMaxTicketsPerOrder',
  ); // "How many tickets a user can buy in a single order (default: 1)."
  static String get validationMaxTicketsInvalid =>
      'FormsFeature.validationMaxTicketsInvalid'
          .tr(); // "Please enter a valid number (1 or more)."
  static String get showDepositDescription =>
      'FormsFeature.showDepositDescription'.tr();
  static String get defaultSelectionHintSingle =>
      'FormsFeature.defaultSelectionHintSingle'.tr();
  static String get defaultSelectionHintMulti =>
      'FormsFeature.defaultSelectionHintMulti'.tr();
  static String get defaultProductSelected =>
      'FormsFeature.defaultProductSelected'.tr();
  static String get setDefaultProduct => 'FormsFeature.setDefaultProduct'.tr();
  static String get clearDefaultSelection =>
      'FormsFeature.clearDefaultSelection'.tr();

  // --- Create/Copy Dialog (_CreateOrCopyFormDialog) ---
  static String get createFormTitle =>
      'FormsFeature.createFormTitle'.tr(); // "Create a Form"
  static String get createNewBlankForm =>
      'FormsFeature.createNewBlankForm'.tr(); // "Create a new blank form"
  static String get orCreateFromCopy => 'FormsFeature.orCreateFromCopy'
      .tr(); // "Or create a copy from an existing form:"
  static String get searchFormsToCopy =>
      'FormsFeature.searchFormsToCopy'.tr(); // "Search forms to copy..."
  static String get groupHappeningNow =>
      'FormsFeature.groupHappeningNow'.tr(); // "Happening Now"
  static String get groupUpcoming =>
      'FormsFeature.groupUpcoming'.tr(); // "Upcoming"
  static String get groupOther => 'FormsFeature.groupOther'.tr(); // "Other"
  static String numberOfResponsesTooltip(int count) =>
      'FormsFeature.numberOfResponsesTooltip'.tr(
        namedArgs: {'count': count.toString()},
      ); // "Number of responses: {count}"

  // --- Field & Product Editors (widgets_editor) ---
  static String get addProduct =>
      'FormsFeature.addProduct'.tr(); // "Add Product"
  static String get addDescription =>
      'FormsFeature.addDescription'.tr(); // "Add description"
  static String get additionalSettings =>
      'FormsFeature.additionalSettings'.tr(); // "Additional Settings"
  static String get productSettings => 'FormsFeature.productSettings'.tr();
  static String get answerText =>
      'FormsFeature.answerText'.tr(); // "Answer text"
  static String get constraints =>
      'FormsFeature.constraints'.tr(); // "Constraints"
  static String get enterZeroForUnlimited =>
      'FormsFeature.enterZeroForUnlimited'.tr(); // "Enter 0 for unlimited"
  static String get enterOptionValue =>
      'FormsFeature.enterOptionValue'.tr(); // "Enter option value"
  static String get expiryDateLabel =>
      'FormsFeature.expiryDateLabel'.tr(); // "Expiry Date Label"
  static String get idCardPassportNumber =>
      'FormsFeature.idCardPassportNumber'.tr(); // "ID Card / Passport Number"
  static String get minAge => 'FormsFeature.minAge'.tr(); // "Min Age"
  static String get maxAge => 'FormsFeature.maxAge'.tr(); // "Max Age"
  static String get maxAgeLowerThanMinAge =>
      'FormsFeature.maxAgeLowerThanMinAge'
          .tr(); // "Max age cannot be lower than min age."
  static String get multipleChoice =>
      'FormsFeature.multipleChoice'.tr(); // "Multiple Choice"
  static String get singleChoice =>
      'FormsFeature.singleChoice'.tr(); // "Single Choice"
  static String get newProduct =>
      'FormsFeature.newProduct'.tr(); // "New Product"
  static String get noProducts =>
      'FormsFeature.noProducts'.tr(); // "No Products"
  static String get selectionOptionsRequired =>
      'FormsFeature.selectionOptionsRequired'.tr();
  static String get noOptions => 'FormsFeature.noOptions'.tr(); // "No options"
  static String get options => 'FormsFeature.options'.tr(); // "Options"
  static String get productQuantity =>
      'ProductBuyerFields.totalStock'.tr();
  static String get productType =>
      'FormsFeature.productType'.tr(); // "Product Type"
  static String get productTypeTitle =>
      'FormsFeature.productTypeTitle'.tr(); // "Product Type Title"
  static String get requiredLabel =>
      'FormsFeature.requiredLabel'.tr(); // "Required"
  static String get show => 'FormsFeature.show'.tr(); // "Show"
  static String get showExpiryDate =>
      'FormsFeature.showExpiryDate'.tr(); // "Show Expiry Date"
  static String get strict => 'FormsFeature.strict'.tr(); // "Strict"
  static String get strictValidation =>
      'FormsFeature.strictValidation'.tr(); // "Strict Validation"
  static String get validationMode =>
      'FormsFeature.validationMode'.tr(); // "Validation Mode"
  static String get textFieldType =>
      'FormsFeature.textFieldType'.tr(); // "Text"
  static String get viewMore => 'FormsFeature.viewMore'.tr(); // "View more"
  static String get tabDesign => 'FormsFeature.tabDesign'.tr(); // "Design"
}
