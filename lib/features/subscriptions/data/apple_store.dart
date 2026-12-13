import 'dart:async';

import 'package:in_app_purchase_platform_interface/in_app_purchase_platform_interface.dart';
import 'package:in_app_purchase_storekit/in_app_purchase_storekit.dart';

import '../../../core/storage/app_storage.dart';
import '../../../core/utils/store_policy.dart';
import 'subscription_repository.dart';

/// What happened to one Apple purchase, for the plans screen to show.
enum AppleOutcome { pending, activated, unchanged, cancelled, failed, later }

class AppleEvent {
  final AppleOutcome outcome;
  final String? message;
  const AppleEvent(this.outcome, [this.message]);
}

/// iPhone plan purchases through Apple In-App Purchase (StoreKit 2).
///
/// Listens for the whole life of the app, not just while the plans screen is
/// open: StoreKit delivers interrupted, Ask-to-Buy and unfinished purchases
/// whenever it likes, often at launch. Every purchase is sent to the server
/// and only finished with Apple once the server has activated it, so a
/// payment is never lost between Apple and GraceMatch.
class AppleStore {
  AppleStore._();
  static final AppleStore instance = AppleStore._();

  // StoreKit only: the Android app never links Google Play Billing.
  InAppPurchasePlatform get _iap => InAppPurchasePlatform.instance;
  final SubscriptionRepository _repo = SubscriptionRepository();
  final StreamController<AppleEvent> _events =
      StreamController<AppleEvent>.broadcast();
  StreamSubscription<List<PurchaseDetails>>? _sub;

  Stream<AppleEvent> get events => _events.stream;

  /// Called once at launch. Does nothing off iPhone.
  void start() {
    if (!sellsThroughApple || _sub != null) return;
    InAppPurchaseStoreKitPlatform.registerPlatform();
    _sub = _iap.purchaseStream.listen(
      _onPurchases,
      onError: (_) => _events.add(const AppleEvent(AppleOutcome.failed)),
    );
  }

  /// Apple's products for these ids, keyed by id. Missing ids are not set up
  /// (or not approved yet) in App Store Connect.
  Future<Map<String, ProductDetails>> products(Set<String> ids) async {
    if (!sellsThroughApple || ids.isEmpty) return {};
    if (!await _iap.isAvailable()) return {};
    final response = await _iap.queryProductDetails(ids);
    return {for (final p in response.productDetails) p.id: p};
  }

  /// Opens Apple's purchase sheet. The result arrives on [events].
  Future<void> buy(ProductDetails product) async {
    final userId = await AppStorage.getUserId();
    await _iap.buyNonConsumable(
      purchaseParam: PurchaseParam(
        productDetails: product,
        // Becomes the transaction's appAccountToken: the server refuses the
        // purchase for any other GraceMatch account.
        applicationUserName: userId,
      ),
    );
  }

  /// Sends every purchase this Apple ID has made back through the server.
  Future<void> restore() async {
    final userId = await AppStorage.getUserId();
    await _iap.restorePurchases(applicationUserName: userId);
  }

  Future<void> _onPurchases(List<PurchaseDetails> purchases) async {
    for (final p in purchases) {
      switch (p.status) {
        case PurchaseStatus.pending:
          _events.add(const AppleEvent(AppleOutcome.pending));
        case PurchaseStatus.canceled:
          await _finish(p);
          _events.add(const AppleEvent(AppleOutcome.cancelled));
        case PurchaseStatus.error:
          await _finish(p);
          _events.add(AppleEvent(AppleOutcome.failed, p.error?.message));
        case PurchaseStatus.purchased:
        case PurchaseStatus.restored:
          await _deliver(p);
      }
    }
  }

  Future<void> _deliver(PurchaseDetails p) async {
    final jws = p.verificationData.serverVerificationData;
    final result = await _repo.verifyApplePurchase(jws);
    if (result.retry) {
      // Left unfinished on purpose: StoreKit hands it back on a later launch.
      _events.add(AppleEvent(AppleOutcome.later, result.message));
      return;
    }
    await _finish(p);
    if (result.activated) {
      _events.add(AppleEvent(AppleOutcome.activated, result.message));
    } else if (result.ok) {
      _events.add(AppleEvent(AppleOutcome.unchanged, result.message));
    } else {
      _events.add(AppleEvent(AppleOutcome.failed, result.message));
    }
  }

  Future<void> _finish(PurchaseDetails p) async {
    if (p.pendingCompletePurchase) {
      try {
        await _iap.completePurchase(p);
      } catch (_) {}
    }
  }
}
