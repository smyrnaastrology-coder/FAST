import 'package:flutter/foundation.dart';
import 'package:purchases_flutter/purchases_flutter.dart';
import 'astro_consult_service.dart';
import 'billing_service.dart';

/// RevenueCat iskeleti — API key .env / --dart-define ile verilir.
/// Gerçek ürünler: sub_daily ($14.99), sub_daily_yearly ($49.99), pdf_single ($9.99)
class RevenueCatService {
  static bool _inited = false;
  static String? _currentAppUserId;

  /// Ürün ID -> yerelleştirilmiş (bölgesel) fiyat etiketi.
  /// RevenueCat offering'inden getirilir; yoksa '14.99' gibi sabit düşer.
  static Map<String, String> _prices = {};

  /// Google aboneliklerinde identifier `urun:temelplan` formatindadir
  /// (orn. `sub_daily:aylik-temel`). Hem birebir hem one ekli eslesme.
  static bool _matchesProduct(String identifier, String productId) {
    return identifier == productId || identifier.startsWith('$productId:');
  }

  static String _baseId(String identifier) {
    final i = identifier.indexOf(':');
    return i < 0 ? identifier : identifier.substring(0, i);
  }

  /// Pro erişimi yalnızca iki abonelik ürününden gelir. PDF gibi tek seferlik
  /// satın alımların/başka entitlement'ların Pro kapısını açmasını engeller.
  static bool _hasProSubscription(CustomerInfo info) =>
      info.activeSubscriptions.any(
        (id) =>
            _matchesProduct(id, 'sub_daily') ||
            _matchesProduct(id, 'sub_daily_yearly'),
      );

  static Future<void> _loadPrices() async {
    if (!_inited) return;
    final byId = <String, String>{};

    void addPackage(Package pkg) {
      final id = pkg.storeProduct.identifier;
      final price = pkg.storeProduct.priceString;
      if (price.isEmpty) return;
      byId[id] = price;
      byId.putIfAbsent(_baseId(id), () => price);
    }

    try {
      final offerings = await Purchases.getOfferings();
      // Önce güncel offering, sonra kalan tüm offering'ler. `current` boşsa
      // (ya da current hiç tanımlı değilse) diğer paketler yine okunmalı.
      final current = offerings.current;
      if (current != null) {
        for (final pkg in current.availablePackages) {
          addPackage(pkg);
        }
      }
      for (final off in offerings.all.values) {
        for (final pkg in off.availablePackages) {
          addPackage(pkg);
        }
      }
    } catch (e) {
      if (kDebugMode) print('[RC] price fetch err $e');
    }

    // Tek seferlik ürünler (consumable) offering'e bağlı olmayabilir. Bu
    // durumda fiyatı doğrudan mağazadan çek; aksi hâlde ekranda yanlış
    // (offering'deki başka bir ürünün) fiyatı görünür.
    final missing = <String>{
      AstroConsultService.singleQuestionProductId,
    }.where((id) => !byId.containsKey(id)).toList();
    if (missing.isNotEmpty) {
      try {
        final products = await Purchases.getProducts(missing);
        for (final p in products) {
          if (p.priceString.isEmpty) continue;
          byId[p.identifier] = p.priceString;
          byId.putIfAbsent(_baseId(p.identifier), () => p.priceString);
        }
      } catch (e) {
        if (kDebugMode) print('[RC] direct price fetch err $e');
      }
    }

    _prices = byId;
  }

  static String priceFor(String productId, {String fallback = ''}) {
    final price = _prices[productId];
    return (price == null || price.isEmpty) ? fallback : price;
  }

  static Future<void> init() async {
    const androidKey = String.fromEnvironment(
      'REVENUECAT_API_KEY',
      defaultValue: '',
    );
    const iosKey = String.fromEnvironment(
      'REVENUECAT_API_KEY_IOS',
      defaultValue: '',
    );
    final key = defaultTargetPlatform == TargetPlatform.iOS
        ? (iosKey.isNotEmpty ? iosKey : androidKey)
        : androidKey;
    if (key.isEmpty) {
      if (kDebugMode) print('[RC] API key yok — iskelet mod (mock)');
      return;
    }
    try {
      // RevenueCat debug logs can contain customer and purchase diagnostics.
      // Keep verbose SDK logging confined to debug builds.
      await Purchases.setLogLevel(kDebugMode ? LogLevel.debug : LogLevel.warn);
      final uid = await BillingService.getBillingUid();
      PurchasesConfiguration config = PurchasesConfiguration(key)
        ..appUserID = uid;
      await Purchases.configure(config);
      _currentAppUserId = uid;
      _inited = true;
      await _loadPrices();
      if (kDebugMode) print('[RC] init ok uid=$uid prices=$_prices');
    } catch (e) {
      // Yanlis/gecersiz key'de uygulama acilista kirilmasin — mock moda dus.
      _inited = false;
      if (kDebugMode) print('[RC] init hata (mock mod): $e');
    }
  }

  /// Son purchase() çağrısı Google Play'de "bu öğe zaten sizde var"
  /// (ALREADY_OWNED) ile reddedildiyse true olur. PDF akışı bunu yakalayıp
  /// kullanıcıyı girişe yönlendirir (hak, satın alan Google hesabındadır).
  static bool lastAlreadyOwned = false;
  static bool lastConsumablePurchaseSucceeded = false;

  static Future<bool> purchase(String productId) async {
    lastAlreadyOwned = false;
    if (!_inited) {
      // Debug: backend'e direkt webhook simülasyonu.
      // Release: RevenueCat ayarlanmamişsa sahte başarı DÖNDÜRME — gerçek satın alma açılsın.
      if (kDebugMode) {
        print('[RC mock] purchase $productId');
        return true;
      }
      return false;
    }
    try {
      final offerings = await Purchases.getOfferings();
      Package? pkg;
      for (final off in offerings.all.values) {
        for (final p in off.availablePackages) {
          if (_matchesProduct(p.storeProduct.identifier, productId)) {
            pkg = p;
            break;
          }
        }
        if (pkg != null) break;
      }
      if (pkg == null) {
        if (kDebugMode) print('[RC] product bulunamadı: $productId');
        return false;
      }
      final res = await Purchases.purchase(PurchaseParams.package(pkg));
      return _hasProSubscription(res.customerInfo);
    } catch (e) {
      final s = e.toString().toLowerCase();
      if (s.contains('already')) lastAlreadyOwned = true;
      if (kDebugMode) print('[RC] purchase err $e');
      return false;
    }
  }

  /// Consumable purchase: question credits are granted by the server after
  /// RevenueCat verifies the transaction. Success here only means the store
  /// purchase completed; the app still refreshes the server balance.
  static Future<bool> purchaseConsumable(String productId) async {
    lastAlreadyOwned = false;
    if (!_inited) {
      if (kDebugMode) {
        print('[RC mock] purchase consumable $productId');
        return true;
      }
      return false;
    }
    try {
      final offerings = await Purchases.getOfferings();
      Package? pkg;
      for (final off in offerings.all.values) {
        for (final p in off.availablePackages) {
          if (_matchesProduct(p.storeProduct.identifier, productId)) {
            pkg = p;
            break;
          }
        }
        if (pkg != null) break;
      }
      if (pkg == null) {
        if (kDebugMode) print('[RC] consumable bulunamadı: $productId');
        return false;
      }
      await Purchases.purchase(PurchaseParams.package(pkg));
      return true;
    } catch (e) {
      final s = e.toString().toLowerCase();
      if (s.contains('already')) lastAlreadyOwned = true;
      if (kDebugMode) print('[RC] consumable purchase err $e');
      return false;
    }
  }

  /// Consumable purchase variant used by Astroloğa Sor. Returns the Play
  /// store transaction id so the backend can verify that exact purchase with
  /// RevenueCat before opening the question.
  static Future<String?> purchaseConsumableWithTransaction(
    String productId,
  ) async {
    lastAlreadyOwned = false;
    lastConsumablePurchaseSucceeded = false;
    if (!_inited) {
      if (kDebugMode) print('[RC mock] purchase consumable $productId');
      return null;
    }
    try {
      final offerings = await Purchases.getOfferings();
      Package? pkg;
      for (final offering in offerings.all.values) {
        for (final candidate in offering.availablePackages) {
          if (_matchesProduct(candidate.storeProduct.identifier, productId)) {
            pkg = candidate;
            break;
          }
        }
        if (pkg != null) break;
      }
      if (pkg == null) {
        // Consumables are not always attached to an offering; fall back to
        // fetching the store product directly so the purchase can still run.
        StoreProduct? direct;
        try {
          final products = await Purchases.getProducts([productId]);
          if (products.isNotEmpty) direct = products.first;
        } catch (e) {
          if (kDebugMode) print('[RC] getProducts err $e');
        }
        if (direct == null) {
          if (kDebugMode) print('[RC] consumable not found: $productId');
          return null;
        }
        final beforeDirect = await Purchases.getCustomerInfo();
        final previousDirect = beforeDirect.nonSubscriptionTransactions
            .where((t) => _matchesProduct(t.productIdentifier, productId))
            .map((t) => t.transactionIdentifier)
            .where((id) => id.isNotEmpty)
            .toSet();
        final directResult = await Purchases.purchase(
          PurchaseParams.storeProduct(direct),
        );
        lastConsumablePurchaseSucceeded = true;
        final directMatching =
            directResult.customerInfo.nonSubscriptionTransactions
                .where((t) => _matchesProduct(t.productIdentifier, productId))
                .toList()
              ..sort((a, b) => b.purchaseDate.compareTo(a.purchaseDate));
        for (final transaction in directMatching) {
          if (transaction.transactionIdentifier.isNotEmpty &&
              !previousDirect.contains(transaction.transactionIdentifier)) {
            return transaction.transactionIdentifier;
          }
        }
        return directMatching.isNotEmpty &&
                directMatching.first.transactionIdentifier.isNotEmpty
            ? directMatching.first.transactionIdentifier
            : null;
      }

      final before = await Purchases.getCustomerInfo();
      final previousTransactionIds = before.nonSubscriptionTransactions
          .where((t) => _matchesProduct(t.productIdentifier, productId))
          .map((t) => t.transactionIdentifier)
          .where((id) => id.isNotEmpty)
          .toSet();

      final result = await Purchases.purchase(PurchaseParams.package(pkg));
      lastConsumablePurchaseSucceeded = true;
      final matching =
          result.customerInfo.nonSubscriptionTransactions
              .where((t) => _matchesProduct(t.productIdentifier, productId))
              .toList()
            ..sort((a, b) => b.purchaseDate.compareTo(a.purchaseDate));
      for (final transaction in matching) {
        if (transaction.transactionIdentifier.isNotEmpty &&
            !previousTransactionIds.contains(
              transaction.transactionIdentifier,
            )) {
          return transaction.transactionIdentifier;
        }
      }
      // Some stores don't include the new transaction in the immediate
      // CustomerInfo response; the server can still locate the latest one.
      return matching.isNotEmpty &&
              matching.first.transactionIdentifier.isNotEmpty
          ? matching.first.transactionIdentifier
          : null;
    } catch (e) {
      final s = e.toString().toLowerCase();
      if (s.contains('already')) lastAlreadyOwned = true;
      if (kDebugMode) print('[RC] consumable transaction purchase err $e');
      return null;
    }
  }

  static Future<bool> isSubscribed({bool refresh = false}) async {
    if (!_inited) {
      final s = await BillingService.getStatus();
      return s['is_subscribed'] == true;
    }
    try {
      if (refresh) await Purchases.invalidateCustomerInfoCache();
      final info = await Purchases.getCustomerInfo();
      return _hasProSubscription(info);
    } catch (_) {
      return false;
    }
  }

  /// Play'deki mevcut sahiplenmeyi RC'ye geri yükle (reinstall / uid
  /// değişimi sonrası "zaten sizde var" kilidini açmak için).
  static Future<void> restore() async {
    if (!_inited) return;
    try {
      await Purchases.restorePurchases();
    } catch (e) {
      if (kDebugMode) print('[RC] restore err $e');
    }
  }

  /// Giriş yapan kullanıcıyı RevenueCat'te kimliklendir (app_user_id = Supabase userId).
  /// Böylece abonelik hesaba bağlanır, cihaz değişse de kaybolmaz.
  static Future<void> identify(String userId) async {
    if (!_inited || userId.isEmpty || userId == _currentAppUserId) return;
    try {
      await Purchases.logIn(userId);
      _currentAppUserId = userId;
      if (kDebugMode) print('[RC] identified $userId');
    } catch (e) {
      if (kDebugMode) print('[RC] identify err $e');
    }
  }

  /// Çıkış yapınca RevenueCat'i anonim uid'e döndür.
  static Future<void> reset() async {
    if (!_inited) return;
    try {
      await Purchases.logOut();
      final uid = await BillingService.getBillingUid();
      await Purchases.logIn(uid);
      _currentAppUserId = uid;
    } catch (e) {
      if (kDebugMode) print('[RC] reset err $e');
    }
  }
}
