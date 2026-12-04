import 'dart:async';

import 'package:commercepal/core/logging/app_logger.dart';
import 'package:commercepal/core/storage/storage.dart';
import 'package:commercepal/services/api_service.dart';
import 'package:dio/dio.dart';
import 'package:commercepal/core/utils/phone_countries.dart';

/// Picks the shopping market from where the shopper is right now, like the
/// website does. Kenya → Kenya / KES (shilling prices + M-Pesa); a shopper
/// auto-switched to Kenya who is now elsewhere goes back to Ethiopia / ETB.
///
/// Runs on every launch (not just the first one), so someone who installed the
/// app in Ethiopia and later opens it in Nairobi still gets KES. A country or
/// currency the shopper picked in Settings always wins and is never changed.
class MarketAutoDetect {
  MarketAutoDetect._();

  /// Set when the shopper picks a country or currency in Settings.
  static const String userChosenKey = 'market_user_chosen';

  /// Website lookup (Cloudflare country header / IP lookup). The API host has
  /// no geo endpoint, so the app asks the storefront, as the website does.
  static const String _websiteGeoUrl = 'https://commercepal.com/api/geo';

  static const Map<String, String> _currencyByCountry = <String, String>{
    'KE': 'KES',
  };

  static const String _defaultCountry = 'ET';
  static const String _defaultCurrency = 'ETB';

  /// Kept for existing call sites.
  static Future<void> runOnce({ApiService? api, Dio? http}) =>
      run(api: api, http: http);

  /// Last country the geo lookup returned (any country, not only special markets).
  static const String detectedCountryKey = 'detected_country';

  static Future<void> run({ApiService? api, Dio? http}) async {
    final Storage storage = Storage();
    try {
      await _setPhoneDefault(storage, null);
      final String? country = await _lookupCountry(api: api, http: http);
      if (country != null) {
        await storage.writeData(key: detectedCountryKey, value: country);
        await _setPhoneDefault(storage, country);
      }

      if (await storage.readData(userChosenKey) == 'true') return;
      if (country == null) return; // unknown: leave the current market alone

      final String currentCountry = await storage.getSelectedCountry();
      final String? marketCurrency = _currencyByCountry[country];

      if (marketCurrency != null) {
        if (currentCountry != country ||
            await storage.getSelectedCurrency() != marketCurrency) {
          await storage.saveSelectedCountry(country);
          await storage.saveSelectedCurrency(marketCurrency);
          AppLogger.i('Market auto-detected: $country / $marketCurrency');
        }
      } else if (_currencyByCountry.containsKey(currentCountry)) {
        // Was auto-switched to a special market (e.g. Kenya) but is now
        // somewhere else: back to the default market.
        await storage.saveSelectedCountry(_defaultCountry);
        await storage.saveSelectedCurrency(_defaultCurrency);
        AppLogger.i('Market auto-detected: $country → $_defaultCountry / $_defaultCurrency');
      }
    } catch (e) {
      AppLogger.w('Market auto-detect skipped: $e');
    }
  }

  /// Phone fields open on the country the app is used in: this launch's lookup, else the last
  /// one, else the selected market.
  static Future<void> _setPhoneDefault(Storage storage, String? detected) async {
    try {
      final String? last = await storage.readData(detectedCountryKey);
      final String market = await storage.getSelectedCountry();
      for (final String? code in <String?>[detected, last, market]) {
        if (PhoneCountries.isKnown(code)) {
          PhoneCountries.defaultCode = code!.toUpperCase();
          return;
        }
      }
    } catch (_) {}
  }

  static Future<String?> _lookupCountry({ApiService? api, Dio? http}) async {
    try {
      final Dio client = http ??
          Dio(BaseOptions(
            connectTimeout: const Duration(seconds: 4),
            receiveTimeout: const Duration(seconds: 4),
            headers: <String, String>{'Accept': 'application/json'},
          ));
      final Response<dynamic> res = await client.get<dynamic>(_websiteGeoUrl);
      final String? code = _code(res.data);
      if (code != null) return code;
    } catch (e) {
      AppLogger.w('Website geo lookup failed: $e');
    }
    try {
      final response =
          await (api ?? ApiService()).get<Map<String, dynamic>>('/api/geo');
      return _code(response.data);
    } catch (_) {
      return null;
    }
  }

  static String? _code(Object? data) {
    if (data is Map) {
      final Object? code = data['countryCode'];
      if (code is String && RegExp(r'^[A-Za-z]{2}$').hasMatch(code.trim())) {
        return code.trim().toUpperCase();
      }
    }
    return null;
  }
}
