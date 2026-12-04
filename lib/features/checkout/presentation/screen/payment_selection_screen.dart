import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:go_router/go_router.dart';
import 'package:commercepal/core/auth/session_error.dart';
import 'package:commercepal/core/storage/storage.dart';
import 'package:commercepal/core/theme/colors.dart';
import 'package:commercepal/core/constants/country_currency_constants.dart';
import 'package:commercepal/core/design_system.dart';
import 'package:commercepal/core/widgets/checkout_step_indicator.dart';
import 'package:commercepal/core/widgets/checkout_screen_header.dart';
import 'package:commercepal/core/utils/platform_utils.dart';
import 'package:commercepal/services/auth_service.dart';
import 'package:commercepal/services/localization_service.dart';
import 'package:uuid/uuid.dart';
import '../../../../app/router/app_router.dart';
import '../../../addresses/data/models/address.dart';
import '../../../cart/bloc/cart_bloc.dart';
import '../../../cart/data/models/cart.dart';
import '../../../cart/data/repository/cart_repository.dart';
import '../../data/models/checkout_request.dart';
import '../../data/models/payment_method_variant.dart';
import '../../data/models/payment_constants.dart';
import '../../data/models/payment_method_assets.dart';
import '../../data/repository/checkout_repository.dart';
import '../../data/repository/payment_methods_repository.dart';
import '../../data/repository/exchange_rates_repository.dart';
import '../../data/models/exchange_rates_response.dart';
import '../utils/payment_phone_utils.dart';
import '../utils/checkout_payment_navigation.dart';
import '../utils/checkout_error_utils.dart';
import '../widgets/payment_account_phone_field.dart';
import '../widgets/paypal_payment_summary.dart';
import '../widgets/payment_method_card.dart';
import '../widgets/payment_hint_banner.dart';

/// Helper class to represent a selectable payment method
class _SelectablePaymentMethod {
  final String id;
  final String displayName;
  final String? iconUrl;
  final String providerCode;
  final String variantCode;
  final String currency;
  final bool hasVariants;
  final List<PaymentMethodVariant> variants;
  final String? paymentInstruction;
  final bool? requireAccountNumberOnInitiation;
  final bool requiresAccount;

  _SelectablePaymentMethod({
    required this.id,
    required this.displayName,
    this.iconUrl,
    required this.providerCode,
    required this.variantCode,
    required this.currency,
    required this.hasVariants,
    this.variants = const [],
    this.paymentInstruction,
    this.requireAccountNumberOnInitiation,
    this.requiresAccount = true,
  });
}

/// Helper class to represent a payment method category
class _PaymentMethodCategory {
  final String categoryName;
  final String categoryCode;
  final String categoryIconUrl;
  final List<_SelectablePaymentMethod> methods;

  _PaymentMethodCategory({
    required this.categoryName,
    required this.categoryCode,
    required this.categoryIconUrl,
    required this.methods,
  });
}

class PaymentSelectionScreen extends StatefulWidget {
  const PaymentSelectionScreen({super.key});

  @override
  State<PaymentSelectionScreen> createState() => _PaymentSelectionScreenState();
}

class _PaymentSelectionScreenState extends State<PaymentSelectionScreen>
    with SingleTickerProviderStateMixin {
  String? _selectedPaymentMethodId;
  String? _selectedVariantCode; // Store selected variant code separately
  bool _isPlacingOrder = false;
  bool _isLoadingPaymentMethods = true;
  String? _errorMessage;
  String? _cartCurrency; // Cart currency for filtering payment methods (e.g. ETB, USD)
  final CheckoutRepository _checkoutRepository = CheckoutRepository();
  final PaymentMethodsRepository _paymentMethodsRepository =
      PaymentMethodsRepository();
  final ExchangeRatesRepository _exchangeRatesRepository =
      ExchangeRatesRepository();
  List<_PaymentMethodCategory> _paymentMethodCategories = [];
  bool _paymentMethodsLoadStarted = false;
  ExchangeRatesData? _exchangeRates;
  bool _isLoadingExchangeRates = false;
  String? _exchangeRatesError;
  final TextEditingController _paymentPhoneController = TextEditingController();
  String? _paymentPhoneNumber;
  String _initialCountryCode = 'ET';
  bool _paymentPhonePrefilled = false;
  late final PaymentHintController _paymentHint;

  @override
  void initState() {
    super.initState();
    _paymentHint = PaymentHintController(vsync: this);
    _paymentHint.startIntro();
    WidgetsBinding.instance.addPostFrameCallback((_) => _prefillPaymentPhone());
  }

  Future<void> _prefillPaymentPhone() async {
    if (_paymentPhonePrefilled || !mounted) return;

    final extra = GoRouterState.of(context).extra;
    final fallbackPhone = extra is Map<String, dynamic>
        ? extra['phoneNumber'] as String?
        : null;

    final raw = await loadDefaultPaymentPhone(fallbackPhone: fallbackPhone);
    if (!mounted || raw == null || raw.isEmpty) return;

    final parsed = parseProfilePhoneForField(raw);
    // Don't prefill an Ethiopian number into a Kenyan (M-Pesa) checkout.
    if ((_cartCurrency ?? '').toUpperCase() == 'KES' &&
        parsed.initialCountryCode != 'KE') {
      return;
    }
    setState(() {
      _paymentPhonePrefilled = true;
      _initialCountryCode = parsed.initialCountryCode;
      _paymentPhoneController.text = parsed.localNumber;
      _paymentPhoneNumber = parsed.completeNumber;
    });
  }

  @override
  void dispose() {
    _paymentHint.dispose();
    _paymentPhoneController.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Read cart currency from route extra here (not in initState) because
    // GoRouterState.of(context) uses inherited widgets.
    if (_cartCurrency == null) {
      final extra = GoRouterState.of(context).extra;
      if (extra is Map<String, dynamic>) {
        final cart = extra['cart'];
        if (cart is Cart) {
          _cartCurrency = cart.currency;
          // Kenyan shoppers pay with M-Pesa: start the phone field at +254.
          if (cart.currency.toUpperCase() == 'KES') {
            _initialCountryCode = 'KE';
          }
        }
      }
    }
    if (!_paymentMethodsLoadStarted) {
      _paymentMethodsLoadStarted = true;
      _loadPaymentMethods();
      _loadExchangeRatesIfNeeded();
    }
  }

  bool _currencyMatches(String? methodCurrency) {
    if (_cartCurrency == null || methodCurrency == null) return true;
    return _cartCurrency!.toUpperCase() == methodCurrency.toUpperCase();
  }

  bool _methodVisibleForCart(String itemCode, String? methodCurrency) {
    if (PaymentConstants.isPayPal(itemCode) &&
        PaymentConstants.isPayPalSupportedCartCurrency(_cartCurrency)) {
      return true;
    }
    return _currencyMatches(methodCurrency);
  }

  _SelectablePaymentMethod? _getSelectedMethod() {
    if (_selectedPaymentMethodId == null) return null;
    for (final category in _paymentMethodCategories) {
      for (final method in category.methods) {
        if (method.id == _selectedPaymentMethodId) {
          return method;
        }
      }
    }
    return null;
  }

  String? get _selectedPaymentProviderCode {
    final method = _getSelectedMethod();
    if (method == null) return null;
    return method.hasVariants && _selectedVariantCode != null
        ? _selectedVariantCode
        : method.id;
  }

  bool get _isPayPalSelected =>
      PaymentConstants.isPayPal(_selectedPaymentProviderCode);

  /// M-Pesa Kenya (KasaPay) needs a Kenyan Safaricom number, not +251.
  bool get _isKasaPaySelected {
    final _SelectablePaymentMethod? method = _getSelectedMethod();
    return PaymentConstants.isKasaPayMpesa(
      _selectedPaymentProviderCode,
      displayName: method?.displayName,
    );
  }

  bool _isPaymentPhoneValid(String? raw) => _isKasaPaySelected
      ? isValidKenyanMpesaNumber(raw)
      : isValidPaymentAccount(raw);

  String _normalizedPaymentPhone(String raw) => normalizePaymentAccount(
        raw,
        countryCode: _isKasaPaySelected ? 'KE' : null,
      );

  bool get _requiresPaymentPhone {
    final String? providerCode = _selectedPaymentProviderCode;
    if (providerCode == null || providerCode.isEmpty) return false;

    final _SelectablePaymentMethod? method = _getSelectedMethod();
    return PaymentConstants.shouldCollectPaymentAccount(
      providerCode,
      displayName: method?.displayName,
      apiRequiresAccount: method?.requiresAccount ?? false,
      legacyRequireAccountOnInitiation:
          method?.requireAccountNumberOnInitiation,
    );
  }

  bool _paypalReadyForCheckout(String cartCurrency) {
    if (!_isPayPalSelected) return true;
    final String code = cartCurrency.toUpperCase();
    if (code == 'USD') return true;
    return !_isLoadingExchangeRates &&
        _exchangeRatesError == null &&
        _exchangeRates != null &&
        _exchangeRates!.hasRateFor(code);
  }

  Future<void> _loadExchangeRatesIfNeeded() async {
    if (!PaymentConstants.isPayPalSupportedCartCurrency(_cartCurrency)) {
      return;
    }
    if (_cartCurrency!.toUpperCase() == 'USD') {
      return;
    }
    setState(() {
      _isLoadingExchangeRates = true;
      _exchangeRatesError = null;
    });
    try {
      final rates = await _exchangeRatesRepository.getExchangeRates();
      if (!mounted) return;
      setState(() {
        _exchangeRates = rates;
        _isLoadingExchangeRates = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _isLoadingExchangeRates = false;
        _exchangeRatesError = LocalizationService.t(
          context,
          'checkout.paypalRatesUnavailable',
        );
      });
    }
  }

  /// Flat list of every selectable method across categories (for the grid).
  List<_SelectablePaymentMethod> get _allSelectableMethods => [
        for (final category in _paymentMethodCategories) ...category.methods,
      ];

  Future<void> _loadPaymentMethods() async {
    setState(() {
      _isLoadingPaymentMethods = true;
      _errorMessage = null;
    });

    try {
      final providers = await _paymentMethodsRepository.getSelectableProviders(
        cartCurrency: _cartCurrency,
      );
      // The screen may have been closed while methods were loading.
      if (!mounted) return;

      final List<_SelectablePaymentMethod> selectable = providers
          .where((p) => _methodVisibleForCart(p.providerCode, _cartCurrency))
          .map(
            (p) => _SelectablePaymentMethod(
              id: p.providerCode,
              // Shown as on the website: "M-Pesa" with its logo, not the gateway name.
              displayName: PaymentConstants.isKasaPayMpesa(p.providerCode,
                      displayName: p.displayName)
                  ? 'M-Pesa'
                  : p.displayName,
              iconUrl: PaymentConstants.isKasaPayMpesa(p.providerCode,
                          displayName: p.displayName) &&
                      (p.iconUrl ?? '').isEmpty
                  ? 'https://commercepal.com/images/payment/mpesa.png'
                  : p.iconUrl,
              providerCode: p.providerCode,
              variantCode: p.providerCode,
              currency: _cartCurrency ?? '',
              hasVariants: false,
              requiresAccount: p.requiresAccount,
            ),
          )
          .toList();

      final List<_PaymentMethodCategory> categories = selectable.isEmpty
          ? <_PaymentMethodCategory>[]
          : <_PaymentMethodCategory>[
              _PaymentMethodCategory(
                categoryName: LocalizationService.t(
                  context,
                  'checkout.selectPaymentMethod',
                ),
                categoryCode: 'ALL',
                categoryIconUrl: '',
                methods: selectable,
              ),
            ];

      if (mounted) {
        setState(() {
          _paymentMethodCategories = categories;
          _isLoadingPaymentMethods = false;
          // Kenya: M-Pesa is the way to pay, so start with it selected (as on the website);
          // the shopper only checks the phone number and places the order.
          if (_selectedPaymentMethodId == null &&
              (_cartCurrency ?? '').toUpperCase() == 'KES') {
            for (final _SelectablePaymentMethod m in selectable) {
              if (PaymentConstants.isKasaPayMpesa(m.id)) {
                _selectedPaymentMethodId = m.id;
                _selectedVariantCode = null;
                break;
              }
            }
          }
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoadingPaymentMethods = false;
          _errorMessage = LocalizationService.t(context, 'checkout.failedToLoadPaymentMethods');
        });

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(_errorMessage!),
            backgroundColor: AppColors.error,
            duration: const Duration(seconds: 3),
          ),
        );
      }
    }
  }

  Future<void> _showVariantSelectionDialog(
    BuildContext context,
    _SelectablePaymentMethod method,
  ) async {
    final selectedVariant = await showDialog<PaymentMethodVariant>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(method.displayName),
        content: SizedBox(
          width: double.maxFinite,
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: method.variants.length,
            itemBuilder: (context, index) {
              final variant = method.variants[index];
              return ListTile(
                leading: PaymentMethodAssets.logo(
                  size: 40,
                  name: variant.displayName,
                  code: variant.variantCode,
                  iconUrl: variant.iconUrl,
                ),
                title: Text(variant.displayName),
                onTap: () {
                  Navigator.of(context).pop(variant);
                },
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(LocalizationService.t(context, 'cart.cancel')),
          ),
        ],
      ),
    );

    if (selectedVariant != null && mounted) {
      setState(() {
        _selectedPaymentMethodId = method.id;
        _selectedVariantCode = selectedVariant.variantCode;
      });
    }
  }

  /// Reads the server's new total from a CHECKOUT_PRICE_CHANGED refusal, if this is one.
  static ({double total, String currency})? _priceChangedFrom(Object error) {
    if (error is! DioException) return null;
    final data = error.response?.data;
    final String message = data is Map ? '${data['message'] ?? ''}' : '$data';
    final match =
        RegExp(r'\|actualTotal=([\d.]+)\|currency=([A-Z]{3})').firstMatch(message);
    if (match == null) return null;
    final double? total = double.tryParse(match.group(1)!);
    return total == null ? null : (total: total, currency: match.group(2)!);
  }

  Future<void> _placeOrder(
    Cart cart,
    Address address,
    String? phoneNumber, {
    double? acceptedTotal,
  }) async {
    if (_selectedPaymentMethodId == null) return;

    setState(() {
      _isPlacingOrder = true;
    });

    try {
      // Find the selected method from categories
      _SelectablePaymentMethod? selectedMethod;
      for (final category in _paymentMethodCategories) {
        try {
          selectedMethod = category.methods.firstWhere(
            (method) => method.id == _selectedPaymentMethodId,
          );
          break;
        } catch (e) {
          // Continue searching in next category
        }
      }

      if (selectedMethod == null) {
        throw Exception('Selected payment method not found');
      }

      // paymentProviderCode = selected option's item code (variant itemCode when has variants, else payment item's itemCode)
      final paymentProviderCode = selectedMethod.hasVariants && _selectedVariantCode != null
          ? _selectedVariantCode!
          : selectedMethod.id;

      final bool needsPaymentAccount =
          PaymentConstants.shouldCollectPaymentAccount(
        paymentProviderCode,
        displayName: selectedMethod.displayName,
        apiRequiresAccount: selectedMethod.requiresAccount,
        legacyRequireAccountOnInitiation:
            selectedMethod.requireAccountNumberOnInitiation,
      );

      // Sahay: customer lookup, show customer name and confirm before placing order
      if (PaymentConstants.isSahay(paymentProviderCode)) {
        if (phoneNumber == null || phoneNumber.isEmpty) {
          if (mounted) {
            setState(() => _isPlacingOrder = false);
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(LocalizationService.t(context, 'checkout.pleaseEnterValidPhone')),
                backgroundColor: AppColors.warning,
              ),
            );
          }
          return;
        }
        final lookup = await _checkoutRepository.verifySahayAccount(phoneNumber);
        if (!mounted) return;
        if (!lookup.success) {
          setState(() => _isPlacingOrder = false);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                lookup.message ?? LocalizationService.t(context, 'checkout.phoneNumberCouldNotBeVerified'),
              ),
              backgroundColor: AppColors.error,
            ),
          );
          return;
        }
        final customerName = lookup.customerName ?? lookup.accountHolderName;
        final confirmed = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => AlertDialog(
            title: Text(LocalizationService.t(ctx, 'checkout.sahayConfirmTitle')),
            content: Text(
              LocalizationService.t(ctx, 'checkout.sahayConfirmMessage')
                  .replaceAll('{name}', customerName ?? ''),
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: Text(LocalizationService.t(ctx, 'checkout.cancel')),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: Text(LocalizationService.t(ctx, 'checkout.sahayConfirm')),
              ),
            ],
          ),
        );
        if (!mounted) return;
        if (confirmed != true) {
          setState(() => _isPlacingOrder = false);
          return;
        }
      }

      final String? paymentAccount;
      if (!needsPaymentAccount) {
        paymentAccount = null;
      } else {
        paymentAccount = phoneNumber != null && phoneNumber.isNotEmpty
            ? _normalizedPaymentPhone(phoneNumber)
            : null;

        if (paymentAccount == null || !_isPaymentPhoneValid(phoneNumber)) {
          if (mounted) {
            setState(() => _isPlacingOrder = false);
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  LocalizationService.t(context, 'checkout.pleaseEnterValidPhone'),
                ),
                backgroundColor: AppColors.warning,
              ),
            );
          }
          return;
        }
      }

      final Cart refreshedCart;
      try {
        refreshedCart = await CartRepository().prepareCartForCheckout();
      } on DioException catch (e) {
        if (e.response?.statusCode == 401 || isUnauthorizedError(e)) {
          if (mounted) {
            setState(() => _isPlacingOrder = false);
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  LocalizationService.t(context, 'checkout.sessionExpired'),
                ),
                backgroundColor: AppColors.warning,
              ),
            );
            context.push(AppRoutes.login);
          }
          return;
        }
        rethrow;
      }

      if (refreshedCart.items.isEmpty) {
        if (mounted) {
          setState(() => _isPlacingOrder = false);
          final bool needsLogin = !AuthService().isLoggedIn;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                LocalizationService.t(
                  context,
                  needsLogin
                      ? 'checkout.sessionExpired'
                      : 'checkout.invalidOrderData',
                ),
              ),
              backgroundColor: AppColors.warning,
            ),
          );
          if (needsLogin) {
            context.push(AppRoutes.login);
          }
        }
        return;
      }

      final List<CheckoutItem> checkoutItems = refreshedCart.items
          .map(
            (item) => CheckoutItem(
              itemId: item.productId,
              configId: item.configId,
              quantity: item.quantity,
            ),
          )
          .toList();

      final String checkoutProviderCode =
          PaymentConstants.toCheckoutProviderCode(paymentProviderCode);

      final checkoutRequest = CheckoutRequest(
        channel: PlatformUtils.getChannel(),
        currency: refreshedCart.currency,
        deliveryAddressId: address.id,
        items: checkoutItems,
        paymentProviderCode: checkoutProviderCode,
        paymentAccount: needsPaymentAccount ? paymentAccount : null,
        idempotencyKey: 'checkout-${const Uuid().v4()}',
        promoCode: null,
        affiliateReferralCode: await Storage().getAffiliateReferralCode(),
        // M-Pesa (Kenya) sends the PIN prompt inside checkout, so the server must refuse
        // first if the price is not what the shopper was shown.
        expectedTotal: PaymentConstants.isKasaPayMpesa(checkoutProviderCode)
            ? (acceptedTotal ?? cart.estimatedTotal)
            : null,
      );

      final response = await _checkoutRepository.checkout(checkoutRequest);

      if (mounted) {
        setState(() {
          _isPlacingOrder = false;
        });
      }

      if (!context.mounted) return;

      void onPaymentSuccess() =>
          context.read<CartBloc>().add(CartClearRequested());

      await navigateAfterCheckout(
        context,
        response: response,
        paymentProviderCode: checkoutProviderCode,
        paymentAccount: paymentAccount,
        onPaymentSuccess: response.shouldClearCartAfterCheckout(checkoutProviderCode)
            ? onPaymentSuccess
            : null,
      );
    } catch (e) {
      final priceChanged = _priceChangedFrom(e);
      if (priceChanged != null && mounted) {
        setState(() => _isPlacingOrder = false);
        final String newTotal =
            '${priceChanged.currency} ${priceChanged.total.toStringAsFixed(2)}';
        final bool? goOn = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (ctx) => AlertDialog(
            title: const Text('Price updated'),
            content: Text(
              'The supplier price changed. Your total is now $newTotal '
              '(was ${priceChanged.currency} ${cart.estimatedTotal.toStringAsFixed(2)}). '
              'Nothing has been charged. Continue at the new price?',
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: Text(LocalizationService.t(ctx, 'checkout.cancel')),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: const Text('Continue'),
              ),
            ],
          ),
        );
        if (goOn == true && mounted) {
          await _placeOrder(cart, address, phoneNumber,
              acceptedTotal: priceChanged.total);
        }
        return;
      }
      if (mounted) {
        setState(() {
          _isPlacingOrder = false;
        });

        String errorMessage = mapCheckoutApiError(
          e,
          defaultMessage:
              LocalizationService.t(context, 'checkout.failedToPlaceOrder'),
          sessionExpiredMessage:
              LocalizationService.t(context, 'checkout.sessionExpired'),
          invalidOrderDataMessage:
              LocalizationService.t(context, 'checkout.invalidOrderData'),
          serverErrorMessage:
              LocalizationService.t(context, 'checkout.serverError'),
          serviceUnavailableMessage: LocalizationService.t(
            context,
            'checkout.serverError',
          ),
          conflictMessage: LocalizationService.t(
            context,
            'checkout.invalidOrderData',
          ),
        );
        if (errorMessage ==
            LocalizationService.t(context, 'checkout.failedToPlaceOrder')) {
          if (isUnauthorizedError(e)) {
            errorMessage =
                LocalizationService.t(context, 'checkout.sessionExpired');
          } else if (e.toString().isNotEmpty) {
            final errorStr = e.toString();
            if (errorStr.contains('Exception:')) {
              errorMessage = errorStr.split('Exception:').last.trim();
            }
          }
        }

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(errorMessage),
            backgroundColor: AppColors.error,
            duration: const Duration(seconds: 5),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // Get cart and address from route extra parameter
    final extra = GoRouterState.of(context).extra as Map<String, dynamic>?;
    final cart = extra?['cart'] as Cart?;
    final address = extra?['address'] as Address?;

    if (cart == null || address == null) {
      return Scaffold(
          body: SafeArea(
          child: Column(
            children: <Widget>[
              CheckoutScreenHeader(
                title: LocalizationService.t(context, 'checkout.payment'),
              ),
              Expanded(
                child: Center(
                  child: Text(
                    LocalizationService.t(
                      context,
                      'checkout.missingCheckoutData',
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    final bool canPlace = _selectedPaymentMethodId != null &&
        !_isPlacingOrder &&
        (_isPayPalSelected
            ? _paypalReadyForCheckout(cart.currency)
            : !_requiresPaymentPhone || _isPaymentPhoneValid(_paymentPhoneNumber));

    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            CheckoutScreenHeader(
              title: LocalizationService.t(
                context,
                'checkout.selectPaymentMethod',
              ),
              trailing: _paymentHint.buildIcon(),
            ),
            CheckoutStepIndicator(
              currentStep: 2,
              totalSteps: 3,
              labels: <String>[
                LocalizationService.t(context, 'checkout.stepCart'),
                LocalizationService.t(context, 'checkout.stepPayment'),
                LocalizationService.t(context, 'checkout.stepConfirm'),
              ],
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _paymentHint.buildBanner(
                    message: LocalizationService.t(
                      context,
                      'checkout.choosePreferredPaymentMethod',
                    ),
                  ),
                  Expanded(
                    child: _isLoadingPaymentMethods
                        ? ListView(
                            physics: const NeverScrollableScrollPhysics(),
                            children: List<Widget>.generate(
                              5,
                              (_) => const ListTileShimmer(leadingSize: 48),
                            ),
                          )
                        : _errorMessage != null
                            ? AppEmptyState(
                                isError: true,
                                icon: Icons.credit_card_off_outlined,
                                title: _errorMessage!,
                                primaryLabel: context.tr('common.retry'),
                                onPrimary: _loadPaymentMethods,
                              )
                            : _paymentMethodCategories.isEmpty
                                ? AppEmptyState(
                                    icon: Icons.credit_card_off_outlined,
                                    title: context.tr(
                                      'checkout.noPaymentMethodsAvailable',
                                    ),
                                  )
                                : ListView.separated(
  padding: const EdgeInsets.all(Spacing.gutter),
  separatorBuilder: (_, __) => const SizedBox(height: Spacing.xs),
                                    itemCount: _allSelectableMethods.length,
                                    itemBuilder: (context, index) {
                                      final method =
                                          _allSelectableMethods[index];
                                      return PaymentMethodCard(
                                        paymentMethodId: method.id,
                                        paymentMethodName: method.displayName,
                                        iconUrl: method.iconUrl,
                                        isSelected:
                                            _selectedPaymentMethodId ==
                                                method.id,
                                        glow: PaymentConstants.isQPay(
                                          method.id,
                                          displayName: method.displayName,
                                        ),
                                        onTap: () {
                                          if (method.hasVariants) {
                                            _showVariantSelectionDialog(
                                              context,
                                              method,
                                            );
                                          } else {
                                            setState(() {
                                              _selectedPaymentMethodId =
                                                  method.id;
                                              _selectedVariantCode = null;
                                            });
                                          }
                                        },
                                      );
                                    },
                                  ),
                  ),
                ],
              ),
            ),
          if (_isPayPalSelected)
            PayPalPaymentSummary(
              cartCurrency: cart.currency,
              orderTotal: cart.estimatedTotal,
              exchangeRates: _exchangeRates,
              isLoading: _isLoadingExchangeRates &&
                  cart.currency.toUpperCase() != 'USD',
              errorMessage: cart.currency.toUpperCase() != 'USD'
                  ? _exchangeRatesError
                  : null,
            )
          else if (!_requiresPaymentPhone)
            const SizedBox.shrink()
          else
            PaymentAccountPhoneField(
              controller: _paymentPhoneController,
              initialCountryCode: _initialCountryCode,
              onChanged: (value) {
                setState(() {
                  _paymentPhoneNumber = value;
                });
              },
            ),
          // Place order bar
          DecoratedBox(
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surface,
              border: Border(
                top: BorderSide(color: context.commerce.border),
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                Spacing.gutter,
                Spacing.sm,
                Spacing.gutter,
                Spacing.sm,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          context.tr('checkout.total'),
                          style: Theme.of(context)
                              .textTheme
                              .bodyMedium
                              ?.copyWith(
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant,
                              ),
                        ),
                      ),
                      PriceTag(
                        amount: cart.estimatedTotal,
                        currency: CountryCurrencyConstants.getCurrencySymbol(
                          cart.currency,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: Spacing.sm),
                  AppButton.primary(
                    label: context.tr('checkout.placeOrder'),
                    icon: Icons.lock_outline_rounded,
                    loading: _isPlacingOrder,
                    onPressed: canPlace
                        ? () {
                            if (_isPayPalSelected || !_requiresPaymentPhone) {
                              _placeOrder(cart, address, null);
                            } else {
                              final phone = _normalizedPaymentPhone(
                                _paymentPhoneNumber!,
                              );
                              _placeOrder(cart, address, phone);
                            }
                          }
                        : null,
                  ),
                ],
              ),
            ),
          ),
        ],
        ),
      ),
    );
  }
}
