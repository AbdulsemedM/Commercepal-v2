import 'package:intl_phone_field/countries.dart';

/// Country list and default for every phone field (login, sign-up, affiliate, checkout).
class PhoneCountries {
  PhoneCountries._();

  /// Country the app detected at launch (or last launch, or the selected market).
  /// Set by MarketAutoDetect before the first screen; Ethiopia until then.
  static String defaultCode = 'ET';

  /// intl_phone_field defines Kenya as exactly 10 digits, counting the leading 0. After +254 a
  /// Kenyan mobile is 9 digits (7XXXXXXXX), so a correct number was rejected as invalid
  /// (iOS, 2026-12-04: "711108311" -> "Please enter a valid phone number", 9/10).
  /// Accept 9, or 10 with the leading 0 that [nationalDigits] drops.
  static final List<Country> all = countries
      .map((Country c) => c.code == 'KE'
          ? Country(
              name: c.name,
              nameTranslations: c.nameTranslations,
              flag: c.flag,
              code: c.code,
              dialCode: c.dialCode,
              regionCode: c.regionCode,
              minLength: 9,
              maxLength: 10,
            )
          : c)
      .toList(growable: false);

  /// Whether [code] is a country the phone fields know.
  static bool isKnown(String? code) =>
      code != null && all.any((Country c) => c.code == code.toUpperCase());

  /// National number without a trunk 0 ("0711108311" -> "711108311").
  static String nationalDigits(String number) {
    final String digits = number.replaceAll(RegExp(r'\D'), '');
    return digits.length > 1 && digits.startsWith('0') ? digits.substring(1) : digits;
  }

  /// "+<dial><national>" with any trunk 0 removed (+2540711108311 -> +254711108311).
  static String completeNumber(String dialCode, String number) {
    final String dial = dialCode.replaceAll(RegExp(r'\D'), '');
    return '+$dial${nationalDigits(number)}';
  }
}
