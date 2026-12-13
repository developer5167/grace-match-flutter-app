import 'package:dio/dio.dart';
import '../../../core/network/dio_client.dart';
import '../../../core/constants/app_constants.dart';

class SubscriptionRepository {
  final _dio = DioClient.instance;

  /// Same catalog the website reads. Auth adds whether this member already
  /// holds the plan; if that call fails we still show the public list so the
  /// screen is never empty while the site has prices.
  Future<List<Map<String, dynamic>>> fetchPlans() async {
    try {
      final response = await _dio.get(ApiEndpoints.plans);
      final plans = _parsePlanList(response.data);
      if (plans.isNotEmpty) return plans;
    } catch (_) {
      // Fall through to the public catalog.
    }

    final public = await _dio.get(ApiEndpoints.publicPlans);
    return _parsePlanList(public.data);
  }

  /// Creates the order. [couponCode] is priced by the server, never here —
  /// the amount the sheet opens with has to be the amount the server charges.
  Future<Map<String, dynamic>> createOrder(
    dynamic planId, {
    String? couponCode,
  }) async {
    final id = planId.toString().trim();
    final response = await _dio.post(
      ApiEndpoints.razorpayOrder,
      data: {
        'plan_id': id,
        if (couponCode != null && couponCode.trim().isNotEmpty)
          'coupon_code': couponCode.trim().toUpperCase(),
      },
    );
    return _asMap(
      response.data is Map
          ? (response.data['data'] ?? response.data)
          : response.data,
    );
  }

  /// Verifies the payment signature server-side and activates the subscription.
  Future<bool> verifyPayment({
    required String orderId,
    required String paymentId,
    required String signature,
  }) async {
    try {
      final response = await _dio.post(
        ApiEndpoints.razorpayVerify,
        data: {
          'razorpay_order_id': orderId,
          'razorpay_payment_id': paymentId,
          'razorpay_signature': signature,
        },
      );
      return response.data['success'] == true;
    } catch (_) {
      return false;
    }
  }

  /// Hands Apple's signed transaction to the server, which checks it with
  /// Apple's certificates and activates the plan.
  ///
  /// [AppleVerifyResult.retry] means "do not finish this transaction with
  /// Apple yet": the network failed, the member is signed out, the server is
  /// not set up, or the product is not mapped to a plan. StoreKit redelivers
  /// unfinished transactions, so nothing a member paid for is ever dropped.
  Future<AppleVerifyResult> verifyApplePurchase(
    String signedTransaction,
  ) async {
    try {
      final response = await _dio.post(
        ApiEndpoints.appleVerify,
        data: {'signed_transaction': signedTransaction},
      );
      final body = _asMap(response.data);
      return AppleVerifyResult(
        ok: body['success'] == true,
        retry: false,
        activated:
            body['success'] == true &&
            body['already'] != true &&
            body['expired'] != true,
        message: body['message']?.toString(),
      );
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      final body = _asMap(e.response?.data);
      final retry =
          status == null || status >= 500 || status == 401 || status == 422;
      return AppleVerifyResult(
        ok: false,
        retry: retry,
        activated: false,
        message: body['message']?.toString(),
      );
    }
  }

  Future<void> abandonOrder(String orderId) async {
    if (orderId.isEmpty) return;
    try {
      await _dio.post(
        ApiEndpoints.razorpayAbandon,
        data: {'razorpay_order_id': orderId},
      );
    } catch (_) {}
  }
}

Map<String, dynamic> _asMap(dynamic value) {
  if (value is Map<String, dynamic>) return Map<String, dynamic>.from(value);
  if (value is Map) {
    return value.map((key, val) => MapEntry(key.toString(), val));
  }
  return <String, dynamic>{};
}

List<Map<String, dynamic>> _parsePlanList(dynamic payload) {
  dynamic raw = payload;
  if (raw is Map) {
    raw = raw['data'] ?? raw['plans'];
  }
  if (raw is Map) {
    raw = raw['plans'] ?? raw['data'];
  }
  if (raw is! List) return [];

  return raw.map<Map<String, dynamic>>((item) {
    final plan = _asMap(item);
    if (plan['features'] is Map) {
      plan['features'] = _asMap(plan['features']);
    }
    if (plan['entitlements'] is List) {
      plan['entitlements'] = (plan['entitlements'] as List)
          .map<Map<String, dynamic>>(_asMap)
          .toList();
    }
    if (plan['current_subscription'] is Map) {
      plan['current_subscription'] = _asMap(plan['current_subscription']);
    }
    return plan;
  }).toList();
}

class AppleVerifyResult {
  final bool ok;
  final bool retry;

  /// A plan was switched on just now (not a repeat, not an ended term).
  final bool activated;
  final String? message;

  const AppleVerifyResult({
    required this.ok,
    required this.retry,
    required this.activated,
    this.message,
  });
}
