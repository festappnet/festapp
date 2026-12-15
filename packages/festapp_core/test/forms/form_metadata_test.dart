import 'package:test/test.dart';
import 'package:festapp_core/forms.dart';

void main() {
  test('contribution notes use the highest reached monetary threshold', () {
    final settings = ContributionSettings.fromData({
      'contribution': {
        ...ContributionSettings.defaults.toJson(),
        'presets': [5, 10, 12, 15],
        'impact': {'10': 'Venue', '15': 'Equipment'},
      },
    });
    final options = ContributionOptions(settings, 45000, 'CZK');
    expect(options.impactFor(0), isNull);
    expect(options.impactFor(4400), isNull);
    expect(options.impactFor(4500), 'Venue');
    expect(options.impactFor(6000), 'Venue');
    expect(options.impactFor(6700), 'Venue');
    expect(options.impactFor(6800), 'Equipment');
    expect(options.impactFor(25000), 'Equipment');

    final roundedToSameAmount = ContributionOptions(settings, 500, 'CZK');
    expect(roundedToSameAmount.impactFor(100), 'Equipment');
    final emptyBasket = ContributionOptions(settings, 0, 'CZK');
    expect(emptyBasket.impactFor(100), isNull);
  });

  test(
    'slider marks are opt-in for existing sliders and preserve exact preset notes',
    () {
      final raw = {
        ...ContributionSettings.defaults.toJson(),
        'presentation': 'slider',
      };
      ContributionSettings parse(Map<String, Object> changes) =>
          ContributionSettings.fromData({
            'contribution': {...raw, ...changes},
          });
      expect(parse({}).showSliderPoints, isFalse);
      expect(ContributionSettings.defaults.showSliderPoints, isTrue);
      final settings = parse({
        'showSliderPoints': true,
        'impact': {'10': 'Water for volunteers'},
      });
      expect(settings.isPoint(10), isTrue);
      expect(settings.impact[10], 'Water for volunteers');
      expect(settings.toJson()['impact'], {'10': 'Water for volunteers'});
      expect(
        ContributionSettings.fromData(settings.applyTo(null)).showSliderPoints,
        isTrue,
      );
      expect(
        () => parse({
          'showSliderPoints': true,
          'presets': [26],
        }),
        throwsFormatException,
      );
      expect(
        () => parse({
          'showSliderPoints': true,
          'step': 5,
          'presets': [7],
        }),
        throwsFormatException,
      );
      expect(
        () => parse({
          'impact': {'7': 'Invalid level'},
        }),
        throwsFormatException,
      );
      expect(
        () => parse({
          'impact': {'5': '  '},
        }),
        throwsFormatException,
      );
      expect(
        () => parse({
          'impact': {'5': 'a' * 241},
        }),
        throwsFormatException,
      );
      final both = parse({
        'presentation': 'both',
        'presets': [5, 7, 30],
        'step': 5,
      });
      expect(both.presets.where(both.isPoint), [5]);
      expect(ContributionOptions(both, 10000, 'CZK').levels, [5, 7, 30]);
    },
  );

  test(
    'legacy contribution options round CZK and preserve unrestricted amounts',
    () {
      final defaults = ContributionSettings.fromData(null);
      expect(defaults.applyTo(null), isNull);
      expect(defaults.defaultLevel, isNull);
      expect(defaults.automaticPresets, isTrue);
      expect(defaults.suggestedDefaultLevel, 10);
      expect(ContributionOptions(defaults, 45000, 'CZK').defaultAmountMinor, 0);
      expect(ContributionSettings.recommendedLevels(300, 10), [80, 150, 220]);
      for (final divisions in [1, 2, 3]) {
        final levels = ContributionSettings.recommendedLevels(
          divisions * 10,
          10,
        );
        expect(
          ContributionSettings.validLevels(levels, ContributionBasis.fixed),
          isTrue,
        );
        expect(
          ContributionSettings.validPoints(levels, divisions * 10, 10),
          isTrue,
        );
      }
      ContributionSettings withDefault(Map<String, Object> fields) =>
          ContributionSettings.fromData({
            'contribution': {...defaults.toJson(), ...fields},
          });
      final suggested = withDefault({'defaultLevel': 5, 'autoPresets': false});
      final restored = ContributionSettings.fromData(suggested.applyTo(null));
      expect(restored.defaultLevel, 5);
      expect(restored.automaticPresets, isFalse);
      expect(
        ContributionOptions(restored, 45000, 'CZK').defaultAmountMinor,
        2300,
      );
      expect(ContributionOptions(restored, 0, 'CZK').defaultAmountMinor, 0);
      expect(
        ContributionOptions(restored, 20000, 'CZK').defaultAmountMinor,
        1000,
      );
      expect(() => withDefault({'defaultLevel': 0}), throwsFormatException);
      expect(
        () => withDefault({'defaultLevel': 9, 'step': 5}),
        throwsFormatException,
      );
      expect(
        () => withDefault({'presentation': 'presets', 'defaultLevel': 12}),
        throwsFormatException,
      );
      expect(
        defaults.applyTo({'contribution': defaults.toJson(), 'other': true}),
        {'other': true},
      );
      final options = ContributionOptions(defaults, 45000, 'CZK');
      expect(options.levels.map(options.amountFor), [2300, 4500, 6800]);
      expect(options.sliderMax, 20);
      expect(options.accepts(11250), isFalse); // Fractional CZK stays invalid.
      expect(options.accepts(11300), isTrue); // Custom amount above 20%.
      final saved = ContributionSettings.fromData({
        'contribution': {...defaults.toJson(), 'max': 25},
      });
      expect(ContributionOptions(saved, 45000, 'CZK').sliderMax, 25);
      expect(ContributionSettings.fromData(saved.applyTo(null)).max, 25);
      expect(options.accepts(1700), isTrue);
      expect(options.accepts(1750), isFalse);
      final smallOrder = ContributionOptions(defaults, 100, 'CZK');
      expect(smallOrder.levels, [5, 10, 15]);
      expect(smallOrder.levels.map(smallOrder.amountFor), [100, 100, 100]);
      expect(ContributionOptions(defaults, 0, 'CZK').available, isFalse);
      expect(ContributionOptions(defaults, 0, 'CZK').accepts(100), isTrue);

      final shared = ContributionSettings(
        presentation: ContributionPresentation.presets,
        basis: ContributionBasis.fixed,
        allowCustom: false,
        presets: const [75, 150],
        max: 150,
        step: 25,
        defaultLevel: 75,
        impact: const {75: 'Support for the venue'},
      );
      final eur = shared.recommendedFixedProfile('EUR');
      expect(eur.presets, [5, 10, 15]);
      expect(eur.step, 1);
      expect(eur.presentation, shared.presentation);
      expect(eur.allowCustom, isFalse);
      expect(eur.defaultLevel, isNull);
      expect(eur.impact, isEmpty);
      final separate = shared.withCurrencyProfile('EUR', eur, ['CZK', 'EUR']);
      expect(separate.forCurrency('CZK').toJson(), shared.toJson());
      final edited = separate.withCurrencyProfile('EUR', eur, [
        'CZK',
        'EUR',
        'GBP',
      ]);
      final reopened = ContributionSettings.fromData(
        edited.applyTo({'other': true}),
      );
      expect(edited.applyTo({'other': true})?['other'], isTrue);
      expect(reopened.currencyProfiles.keys, ['CZK', 'EUR']);
      expect(reopened.forCurrency('CZK').toJson(), shared.toJson());
      expect(reopened.forCurrency('EUR').toJson(), eur.toJson());
      expect(reopened.forCurrency('GBP').presets, [5, 10, 15]);
    },
  );

  test(
    'fixed contribution configuration round trips and works on free orders',
    () {
      final settings = ContributionSettings(
        presentation: ContributionPresentation.both,
        basis: ContributionBasis.fixed,
        allowCustom: false,
        presets: [33, 250],
        max: 100,
        step: 10,
      );
      final field = FormFieldDefinition(
        type: FormMetadata.fieldTypeContribution,
        data: {'contribution': settings.toJson()},
      );
      final restored = ContributionSettings.fromData(
        FormFieldDefinition.fromJson(field.toJson()).data,
      );
      expect(restored.toJson(), settings.toJson());
      final options = ContributionOptions(restored, 0, 'EUR');
      expect(options.accepts(3300), isTrue);
      expect(options.accepts(25000), isTrue);
      expect(options.accepts(4000), isTrue);
      expect(options.accepts(4100), isFalse);
      expect(options.accepts(11000), isFalse);
      expect(options.sliderPosition(3300, 33), 30);
      expect(options.sliderPosition(25000, 250), 100);
    },
  );

  test(
    'restricted percentage contributions respect visibility, rounding and basket changes',
    () {
      ContributionOptions options(String presentation, int subtotal) =>
          ContributionOptions(
            ContributionSettings.fromData({
              'contribution': {
                ...ContributionSettings.defaults.toJson(),
                'presentation': presentation,
                'allowCustom': false,
                'presets': [7],
                'step': 5.0,
              },
            }),
            subtotal,
            'EUR',
          );
      final presets = options('presets', 4999);
      expect(presets.sliderMax, 0);
      expect(presets.accepts(350), isTrue);
      expect(presets.accepts(500), isFalse);
      final slider = options('slider', 4999);
      expect(slider.levels, isEmpty);
      expect(slider.accepts(350), isFalse);
      expect(slider.accepts(500), isTrue);
      expect(options('slider', 6000).accepts(500), isFalse);
      expect(options('both', 0).accepts(500), isFalse);
      expect(options('both', 0).accepts(0), isTrue);
    },
  );

  test('contribution editor rejects invalid presets and slider ranges', () {
    const percent = ContributionBasis.percent;
    for (final levels in <List<int>>[
      [],
      [0],
      [1, 1],
      [2, 1],
      [101],
      [1, 2, 3, 4, 5, 6, 7],
    ]) {
      expect(ContributionSettings.validLevels(levels, percent), isFalse);
    }
    expect(ContributionSettings.validRange(100, 0, percent), isFalse);
    expect(ContributionSettings.validRange(100, 3, percent), isFalse);
    expect(ContributionSettings.validRange(101, 1, percent), isFalse);
    expect(
      ContributionSettings.validRange(1000000, 1, ContributionBasis.fixed),
      isTrue,
    );
  });

  test('payment QR setting is sent only when present', () {
    const key = FormMetadata.metaShowPaymentQrInEmail;
    expect(FormMetadata.showPaymentQrInEmail(null), true);
    expect(FormMetadata.showPaymentQrInEmail({}), true);
    expect(FormMetadata.authoringSettingsSnapshot({}), isNot(contains(key)));
    for (final value in [false, true]) {
      expect(FormMetadata.showPaymentQrInEmail({key: value}), value);
      expect(FormMetadata.authoringSettingsSnapshot({key: value})[key], value);
    }
  });

  test(
    'measurement settings serialize independently from read-only policy',
    () {
      final loaded = FormDefinition.fromJson({
        'data': {
          'analytics': {'enabled': false},
        },
        'measurement_status': {
          'organization_allowed': false,
          'policy_revision': 2,
        },
      });
      expect(loaded.measurementStatus?['organization_allowed'], false);
      expect(
        loaded.copyWith(title: 'Concert').measurementStatus,
        loaded.measurementStatus,
      );
      expect(
        () => loaded.measurementStatus!['organization_allowed'] = true,
        throwsUnsupportedError,
      );
      expect(loaded.toJson().containsKey('measurement_status'), false);
      for (final enabled in [false, true]) {
        final changed = loaded.copyWith(
          data: {
            'analytics': {
              'enabled': enabled,
              'purchase_timing': 'paid',
              'gtm_container': 'GTM-AB12',
            },
          },
        );
        final patch = FormMetadata.authoringSettingsSnapshot(
          changed.data,
        )['analytics'];
        expect(patch['enabled'], enabled);
        expect(patch, {'enabled': enabled, 'purchase_timing': 'paid'});
      }
      expect(FormMetadata.authoringSettingsSnapshot(loaded.data)['analytics'], {
        'enabled': false,
        'purchase_timing': null,
      });
    },
  );

  test(
    'embed preference defaults on, persists both values and preserves design',
    () {
      final original = FormDefinition(
        data: {
          'design': {'font_family': 'Noto Sans'},
        },
      );
      expect(original.embedInheritStyle, isTrue);
      for (final enabled in [false, true]) {
        final changed = original.withEmbedInheritStyle(enabled);
        expect(
          FormMetadata.authoringSettingsSnapshot(
            changed.data,
          )['design']['embed_inherit_style'],
          enabled,
        );
        final restored = FormDefinition.fromJson({'data': changed.data});
        expect(restored.embedInheritStyle, enabled);
        expect(restored.fontFamily, 'Noto Sans');
      }
      expect(
        original.data!['design'].containsKey('embed_inherit_style'),
        isFalse,
      );
    },
  );
  test(
    'form appearance defaults to system and survives the authoring snapshot',
    () {
      final original = FormDefinition(data: {});
      expect(original.themeMode, 'system');
      expect(original.data, isEmpty);
      for (final mode in ['system', 'light', 'dark']) {
        final form = original.withThemeMode(mode);
        final settings = FormMetadata.authoringSettingsSnapshot(form.data);
        expect(settings['design']['theme_mode'], mode);
        expect(FormDefinition.fromJson({'data': form.data}).themeMode, mode);
      }
      expect(() => original.withThemeMode('auto'), throwsArgumentError);
      expect(
        FormDefinition(
          data: {
            'design': {'theme_mode': 'unknown'},
          },
        ).themeMode,
        'system',
      );
    },
  );
  test('wizard background survives the form editor settings snapshot', () {
    for (final mode in ['solid', 'gradient']) {
      final data = <String, dynamic>{
        'design': {
          'primary_color': '#14284B',
          'secondary_color': '#A87F28',
          'background_mode': mode,
          'font_family': 'Roboto Slab',
        },
      };
      final saved = FormMetadata.authoringSettingsSnapshot(data);
      expect(saved['design']['background_mode'], mode);
      final form = FormDefinition.fromJson({'data': data});
      expect(form.backgroundMode, mode);
      final cleared = form.withBackgroundMode(null);
      expect(cleared.backgroundMode, isNull);
      expect(cleared.primaryColor, form.primaryColor);
      expect(cleared.secondaryColor, form.secondaryColor);
      expect(cleared.fontFamily, form.fontFamily);
    }
  });
  test('setup forms accept explicitly null schedule dates', () {
    final form = FormDefinition.fromJson({
      'data': {
        'schedule': {
          'start_time': null,
          'end_time': null,
          'sale_preparation': true,
          'enable_countdown': false,
        },
      },
    });
    expect(form.startTimeUtc, isNull);
    expect(form.endTimeUtc, isNull);
    final scheduled = form.withStartTimeUtc(DateTime.utc(2027, 2, 12));
    expect(scheduled.startTimeUtc, DateTime.utc(2027, 2, 12));
    expect(scheduled.endTimeUtc, isNull);
  });

  group('form_metadata', () {
    test(
      'reading design and schedule defaults does not create an unsaved change',
      () {
        var form = FormDefinition(data: {});
        expect(form.startTimeUtc, isNull);
        expect(form.endTimeUtc, isNull);
        expect(form.enableCountdown, false);
        expect(form.primaryColor, isNull);
        expect(form.fontFamily, isNull);
        expect(form.data, isEmpty);
        form = form.withPrimaryColor(0xff123456);
        form = form.withEnableCountdown(true);
        expect(form.primaryColor, 0xff123456);
        expect(form.enableCountdown, true);
      },
    );
    test('festapp2025 metadata loads and saves as an object', () {
      final form = FormDefinition.fromJson({
        'id': 22,
        'occasion': 59,
        'link': 'festapp2025',
        'data': [
          null,
          {'phone_prefixes': null},
        ],
      });
      expect(form.startTimeUtc, isNull);
      expect(form.data!['phone_prefixes'], isNull);
      expect(form.toJson()['data'], isA<Map<String, dynamic>>());
    });

    test('concatenated metadata preserves settings in merge order', () {
      final form = FormDefinition.fromJson({
        'data': [
          {
            'design': {'primary_color': '#123456'},
            'custom': 'first',
          },
          null,
          {
            'custom': 'last',
            'phone_prefixes': ['+420'],
          },
        ],
      });
      expect(form.data!['design'], {'primary_color': '#123456'});
      expect(form.data!['custom'], 'last');
      expect(form.data!['phone_prefixes'], ['+420']);
    });

    test('object and absent metadata keep their existing contract', () {
      expect(
        FormDefinition.fromJson({
          'data': {'custom': 1},
        }).data,
        {'custom': 1},
      );
      expect(FormDefinition.fromJson({'data': null}).data, isNull);
    });
  });
}
