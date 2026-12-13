import 'package:flutter/material.dart';
import '../../../core/l10n/app_language.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:intl/intl.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_text_styles.dart';
import '../../../core/theme/membership_palette.dart';
import '../bloc/subscription_bloc.dart';
import '../../profile/bloc/profile_bloc.dart';
import '../../profile/bloc/profile_event.dart';
import '../../offers/data/offers_repository.dart';
import 'package:go_router/go_router.dart';
import '../../../core/utils/app_haptics.dart';
import '../../../core/utils/store_policy.dart';
import '../../calls/data/call_manager.dart';
import '../data/apple_store.dart';
import 'dart:async';
import 'package:in_app_purchase_platform_interface/in_app_purchase_platform_interface.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../../core/constants/app_constants.dart';

class SubscriptionScreen extends StatefulWidget {
  /// Prefilled when the member arrived by tapping an offer, so they never have
  /// to retype a code the app just showed them.
  final String? initialCoupon;

  const SubscriptionScreen({super.key, this.initialCoupon});

  @override
  State<SubscriptionScreen> createState() => _SubscriptionScreenState();
}

class _SubscriptionScreenState extends State<SubscriptionScreen> {
  /// Kept across [PaymentPending] / [PaymentProcessed] / [SubscriptionError]
  /// so the plan list does not disappear when checkout opens or fails.
  List<Map<String, dynamic>> _cachedPlans = [];

  // ── Coupon state.
  //
  // Held per plan, because the same code can be valid on one plan and not
  // another, and a preview shown against the wrong plan is a quoted price the
  // member will not be charged.
  late final TextEditingController _couponCtl = TextEditingController(
    text: widget.initialCoupon ?? '',
  );
  final _offers = OffersRepository();
  final Map<String, CouponPreview> _applied = {};
  String? _couponError;
  bool _checking = false;

  // ── iPhone: Apple In-App Purchase.
  //
  // Plans, terms and features come from the server (the admin panel); the
  // price shown and charged is Apple's, from App Store Connect.
  Map<String, ProductDetails> _appleProducts = {};
  bool _appleLoaded = false;
  String? _appleBuying; // product id with Apple's sheet open
  bool _restoring = false;
  StreamSubscription<AppleEvent>? _appleSub;

  @override
  void initState() {
    super.initState();
    context.read<SubscriptionBloc>().add(FetchPlansEvent());
    if (sellsThroughApple) {
      _appleSub = AppleStore.instance.events.listen(_onAppleEvent);
    }
  }

  @override
  void dispose() {
    _appleSub?.cancel();
    _couponCtl.dispose();
    super.dispose();
  }

  Future<void> _loadAppleProducts(List<Map<String, dynamic>> plans) async {
    final ids = plans
        .map((p) => p['apple_product_id']?.toString() ?? '')
        .where((id) => id.isNotEmpty)
        .toSet();
    Map<String, ProductDetails> found = {};
    try {
      found = await AppleStore.instance.products(ids);
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _appleProducts = found;
      _appleLoaded = true;
    });
  }

  void _snack(String text, {Color? color}) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(text), backgroundColor: color));
  }

  void _onAppleEvent(AppleEvent e) {
    if (!mounted) return;
    final wasRestoring = _restoring;
    setState(() {
      if (e.outcome != AppleOutcome.pending) _appleBuying = null;
      _restoring = false;
    });
    switch (e.outcome) {
      case AppleOutcome.activated:
        _snack(
          tr('🎉 Premium Activated! Enjoy unlimited matches.'),
          color: Colors.green,
        );
        _afterPlanChange(close: true);
      case AppleOutcome.pending:
        _snack(tr('Waiting for the purchase to be approved.'));
      case AppleOutcome.cancelled:
        break;
      case AppleOutcome.unchanged:
        if (wasRestoring) _snack(tr('Your purchases are up to date.'));
      case AppleOutcome.later:
        _snack(
          tr(
            'Payment received. Your plan will be activated shortly. If it does not appear, open this screen again or contact support.',
          ),
        );
      case AppleOutcome.failed:
        _snack(
          e.message ?? tr('The purchase did not go through.'),
          color: Colors.red,
        );
    }
  }

  void _afterPlanChange({bool close = false}) {
    context.read<SubscriptionBloc>().add(FetchPlansEvent());
    context.read<ProfileBloc>().add(
      const FetchProfileEvent(silentRefresh: true),
    );
    CallManager.instance.entitlements(refresh: true);
    if (close) {
      Future.delayed(const Duration(milliseconds: 350), () {
        if (mounted) Navigator.of(context).maybePop();
      });
    }
  }

  Future<void> _buyWithApple(ProductDetails product) async {
    AppHaptics.selection();
    setState(() => _appleBuying = product.id);
    try {
      await AppleStore.instance.buy(product);
    } catch (e) {
      if (!mounted) return;
      setState(() => _appleBuying = null);
      _snack(tr('The purchase did not go through.'), color: Colors.red);
    }
  }

  Future<void> _restoreApple() async {
    AppHaptics.selection();
    setState(() => _restoring = true);
    try {
      await AppleStore.instance.restore();
    } catch (_) {}
    // Restore reports nothing at all when this Apple ID has no purchases.
    Future.delayed(const Duration(seconds: 6), () {
      if (mounted && _restoring) {
        setState(() => _restoring = false);
        _snack(tr('No purchases found to restore.'));
      }
    });
  }

  Future<void> _applyCoupon(String planId) async {
    final code = _couponCtl.text.trim();
    if (code.isEmpty) return;

    setState(() {
      _checking = true;
      _couponError = null;
    });
    try {
      final preview = await _offers.validate(code: code, planId: planId);
      if (!mounted) return;
      setState(() {
        _applied[planId] = preview;
        _checking = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _applied.remove(planId);
        _couponError = e.toString().replaceFirst('Exception: ', '');
        _checking = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return BlocConsumer<SubscriptionBloc, SubscriptionState>(
      listener: (context, state) {
        if (state is PlansLoaded) {
          setState(
            () => _cachedPlans = List<Map<String, dynamic>>.from(state.plans),
          );
          if (sellsThroughApple) _loadAppleProducts(_cachedPlans);
        }
        if (state is PaymentProcessed) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                state.message ?? (state.success ? 'Success' : 'Failed'),
              ),
              backgroundColor: state.success ? Colors.green : Colors.red,
            ),
          );
          if (state.success) {
            // Refresh premium plans immediately (disables current active plan).
            context.read<SubscriptionBloc>().add(FetchPlansEvent());
            // Refresh My Profile so premium badge/plan updates immediately.
            context.read<ProfileBloc>().add(
              const FetchProfileEvent(silentRefresh: true),
            );
            // Chats read call buttons from a short cache; a plan that adds
            // calls should show them on the next chat opened.
            CallManager.instance.entitlements(refresh: true);
            // Auto close premium screen after a successful purchase so user
            // instantly sees updated profile state without manual restart.
            Future.delayed(const Duration(milliseconds: 350), () {
              if (mounted) Navigator.of(context).maybePop();
            });
          }
        } else if (state is SubscriptionError) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(state.message), backgroundColor: Colors.red),
          );
        }
      },
      builder: (context, state) {
        if (state is SubscriptionLoading && _cachedPlans.isEmpty) {
          return Scaffold(
            backgroundColor: AppColors.background,
            appBar: AppBar(
              title: Text(
                tr('Premium Plans'),
                style: AppTextStyles.headlineMedium,
              ),
              elevation: 0,
              backgroundColor: AppColors.background,
            ),
            body: Center(
              child: CircularProgressIndicator(color: AppColors.gold),
            ),
          );
        }

        if (state is SubscriptionError && _cachedPlans.isEmpty) {
          return Scaffold(
            backgroundColor: AppColors.background,
            appBar: AppBar(
              title: Text(
                tr('Premium Plans'),
                style: AppTextStyles.headlineMedium,
              ),
              elevation: 0,
              backgroundColor: AppColors.background,
            ),
            body: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  state.message,
                  style: const TextStyle(color: Colors.white),
                  textAlign: TextAlign.center,
                ),
              ),
            ),
          );
        }

        final plans = _cachedPlans;
        final isProcessing = state is PaymentPending;

        if (plans.isEmpty) {
          return Scaffold(
            backgroundColor: AppColors.background,
            appBar: AppBar(
              title: Text(
                tr('Premium Plans'),
                style: AppTextStyles.headlineMedium,
              ),
              elevation: 0,
              backgroundColor: AppColors.background,
            ),
            body: Center(
              child: Text(
                tr('No active plans found.'),
                style: TextStyle(color: Colors.white),
              ),
            ),
          );
        }

        return Scaffold(
          backgroundColor: AppColors.background,
          appBar: AppBar(
            title: Text(
              tr('Premium Plans'),
              style: AppTextStyles.headlineMedium,
            ),
            elevation: 0,
            backgroundColor: AppColors.background,
          ),
          body: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  tr('Find your life partner sooner'),
                  style: AppTextStyles.displaySmall,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 8),
                Text(
                  tr(
                    'Get direct contacts, unlimited matches, and priority spotlight.',
                  ),
                  style: AppTextStyles.bodyMedium,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                // Asked for here because this is where a payment problem
                // happens. Making somebody hunt through Settings while they
                // are already annoyed is how a fixable problem becomes a
                // refund request.
                Center(
                  child: TextButton.icon(
                    onPressed: () {
                      AppHaptics.selection();
                      context.push('/support/new?category=payment');
                    },
                    icon: const Icon(
                      Icons.support_agent_rounded,
                      size: 16,
                      color: AppColors.textSecondary,
                    ),
                    label: Text(
                      tr('Problem with a payment?'),
                      style: AppTextStyles.labelSmall.copyWith(
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 24),
                ...plans.map(
                  (plan) => Padding(
                    padding: const EdgeInsets.only(bottom: 24),
                    child: _buildPlanCard(
                      plan: plan,
                      context: context,
                      isProcessing: isProcessing,
                    ),
                  ),
                ),
                if (sellsThroughApple) _appleFooter(),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Restore, and what Apple's purchase means, under the plans (Apple asks
  /// for both before the purchase button is pressed).
  Widget _appleFooter() {
    final muted = AppTextStyles.bodySmall.copyWith(
      color: AppColors.textSecondary,
    );
    return Column(
      children: [
        TextButton(
          onPressed: _restoring ? null : _restoreApple,
          child: _restoring
              ? SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: AppColors.gold,
                  ),
                )
              : Text(
                  tr('Restore purchases'),
                  style: AppTextStyles.labelMedium.copyWith(
                    color: AppColors.gold,
                  ),
                ),
        ),
        const SizedBox(height: 8),
        Text(
          tr(
            'Payment is charged to your Apple ID when you confirm the purchase. Each plan is a one-time payment for the period shown and does not renew automatically.',
          ),
          textAlign: TextAlign.center,
          style: muted,
        ),
        const SizedBox(height: 8),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            TextButton(
              onPressed: () => context.push('/terms'),
              child: Text(tr('Terms of Use'), style: muted),
            ),
            Text('·', style: muted),
            TextButton(
              onPressed: () => launchUrl(
                Uri.parse('${AppConstants.siteUrl}/privacy'),
                mode: LaunchMode.externalApplication,
              ),
              child: Text(tr('Privacy Policy'), style: muted),
            ),
          ],
        ),
        const SizedBox(height: 16),
      ],
    );
  }

  /// The coupon box, and what it did to this plan's price.
  Widget _couponRow(Map<String, dynamic> plan) {
    final planId = plan['id'].toString();
    final applied = _applied[planId];

    if (applied != null) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: AppColors.goldSubtle,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: AppColors.goldMild),
        ),
        child: Row(
          children: [
            Icon(Icons.local_offer_rounded, size: 15, color: AppColors.gold),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${applied.code} applied',
                    style: AppTextStyles.labelMedium.copyWith(
                      color: AppColors.gold,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '₹${applied.discountInr} off — you pay ₹${applied.finalInr}',
                    style: AppTextStyles.bodySmall.copyWith(
                      color: AppColors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            GestureDetector(
              onTap: () => setState(() {
                _applied.remove(planId);
                _couponError = null;
              }),
              child: const Icon(
                Icons.close_rounded,
                size: 16,
                color: AppColors.textTertiary,
              ),
            ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _couponCtl,
                textCapitalization: TextCapitalization.characters,
                style: AppTextStyles.labelMedium.copyWith(letterSpacing: 1.2),
                decoration: InputDecoration(
                  hintText: tr('Have an offer code?'),
                  hintStyle: AppTextStyles.bodySmall.copyWith(
                    color: AppColors.textTertiary,
                  ),
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 13,
                  ),
                  filled: true,
                  fillColor: AppColors.background,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: const BorderSide(
                      color: AppColors.surfaceHighest,
                    ),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: const BorderSide(
                      color: AppColors.surfaceHighest,
                    ),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide(color: AppColors.goldMild),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            TextButton(
              onPressed: _checking ? null : () => _applyCoupon(planId),
              style: TextButton.styleFrom(
                backgroundColor: AppColors.surfaceHighest,
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 14,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              child: _checking
                  ? SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        color: AppColors.gold,
                        strokeWidth: 2,
                      ),
                    )
                  : Text(
                      'Apply',
                      style: AppTextStyles.labelMedium.copyWith(
                        color: AppColors.gold,
                      ),
                    ),
            ),
          ],
        ),
        if (_couponError != null) ...[
          const SizedBox(height: 8),
          Text(
            _couponError!,
            style: AppTextStyles.bodySmall.copyWith(color: AppColors.roseDark),
          ),
        ],
      ],
    );
  }

  /// Same entitlement rows the website shows, in catalog order.
  List<Map<String, dynamic>> _entitlements(Map<String, dynamic> plan) {
    final ents = plan['entitlements'];
    if (ents is List && ents.isNotEmpty) {
      return ents.map<Map<String, dynamic>>((e) {
        if (e is Map<String, dynamic>) return e;
        if (e is Map) return Map<String, dynamic>.from(e);
        return <String, dynamic>{};
      }).toList();
    }

    // Older API: rebuild the list from the features blob so the card is never
    // blank just because entitlements were missing.
    final raw = plan['features'];
    if (raw is! Map) return [];
    final map = Map<String, dynamic>.from(raw);
    final catalog = <List<String>>[
      ['daily_matches', '20 curated matches / day'],
      ['see_who_viewed', tr('See who viewed your profile')],
      ['voice_calls', tr('Voice calls with matches')],
      ['video_calls', tr('Video calls with matches')],
      ['priority_discover', tr('Priority in discovery')],
      ['dedicated_support', tr('Dedicated support')],
    ];
    final rows = <Map<String, dynamic>>[];
    for (final row in catalog) {
      final on = map[row[0]] == true;
      rows.add({
        'key': row[0],
        'label': row[1],
        'compare': row[1],
        'included': on,
      });
    }

    String intLabel(dynamic v, String one, String many, String unlimited) {
      if (v == -1 || v == true) return unlimited;
      final n = int.tryParse(v?.toString() ?? '') ?? 0;
      if (n <= 0) return many;
      return '$n ${n == 1 ? one : many}';
    }

    bool intOn(dynamic v) {
      if (v == -1 || v == true) return true;
      final n = int.tryParse(v?.toString() ?? '') ?? 0;
      return n > 0;
    }

    rows.add({
      'key': 'contact_reveals_per_month',
      'label': intLabel(
        map['contact_reveals_per_month'],
        'contact reveal / month',
        'contact reveals / month',
        tr('Unlimited contact reveals'),
      ),
      'compare': tr('Contact reveals per month'),
      'included': intOn(map['contact_reveals_per_month']),
    });
    rows.add({
      'key': 'spotlight_boosts',
      'label': intLabel(
        map['spotlight_boosts'],
        'spotlight boost',
        'spotlight boosts',
        tr('Unlimited spotlight boosts'),
      ),
      'compare': tr('Spotlight boosts'),
      'included': intOn(map['spotlight_boosts']),
    });
    rows.add({
      'key': 'super_interests',
      'label': intLabel(
        map['super_interests'],
        'super interest',
        'super interests',
        tr('Unlimited super interests'),
      ),
      'compare': tr('Super interests'),
      'included': intOn(map['super_interests']),
    });
    return rows;
  }

  String _rupees(dynamic value) {
    final n = num.tryParse(value?.toString() ?? '') ?? 0;
    return '₹${n.toStringAsFixed(0)}';
  }

  /// Plan feature lines come from the server in English ("5 contact
  /// reveals / month"); translate the count pattern or the whole line.
  String _featureText(String en) {
    final m = RegExp(r'^(\d+) (.+)$').firstMatch(en);
    if (m != null) return tr('{n} ${m[2]}', {'n': m[1]});
    return tr(en);
  }

  String _termLabel(dynamic months) {
    final n = int.tryParse(months?.toString() ?? '') ?? 0;
    if (n == 1) return tr('1 Month');
    return tr('{n} Months', {'n': n});
  }

  String? _formatExpiry(dynamic value) {
    if (value == null) return null;
    try {
      final dt = DateTime.parse(value.toString()).toLocal();
      return DateFormat('dd MMM yyyy, hh:mm a').format(dt);
    } catch (_) {
      return null;
    }
  }

  Widget _buildPlanCard({
    required Map<String, dynamic> plan,
    required BuildContext context,
    required bool isProcessing,
  }) {
    final palette = MembershipPalette.of(plan['name']?.toString());
    final bool isPopular =
        plan['featured'] == true ||
        plan['name']?.toString().toLowerCase() == 'gold';
    final List<Map<String, dynamic>> entitlements = _entitlements(plan);
    final bool isCurrentActive = plan['is_current_active'] == true;
    final bool isFree =
        plan['is_free'] == true ||
        (num.tryParse(plan['price_inr']?.toString() ?? '') ?? 0) <= 0;
    final bool canPurchase = !isFree && plan['can_purchase'] != false;
    final String appleId = plan['apple_product_id']?.toString() ?? '';
    final ProductDetails? appleProduct = sellsThroughApple
        ? _appleProducts[appleId]
        : null;
    // iPhone: sold only when Apple knows the product.
    final bool unavailableOnIphone =
        sellsThroughApple && !isFree && appleProduct == null;
    final bool appleBusy = sellsThroughApple && _appleBuying != null;
    final bool buttonDisabled =
        isProcessing || !canPurchase || unavailableOnIphone || appleBusy;
    final currentSub = plan['current_subscription'];
    final expiryText = currentSub is Map
        ? _formatExpiry(currentSub['expires_at'])
        : null;

    return Container(
      decoration: BoxDecoration(
        color: AppColors.surfaceElevated,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(
          color: isCurrentActive || isPopular ? palette.metal : palette.mild,
          width: isCurrentActive || isPopular ? 2 : 1,
        ),
        gradient: LinearGradient(
          colors: [AppColors.surfaceElevated, palette.metal.withAlpha(22)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(vertical: 8),
            decoration: BoxDecoration(
              gradient: palette.gradient,
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(22),
                topRight: Radius.circular(22),
              ),
            ),
            child: Text(
              isPopular
                  ? tr('MOST POPULAR · {plan}', {
                      'plan': palette.label.toUpperCase(),
                    })
                  : palette.label.toUpperCase(),
              textAlign: TextAlign.center,
              style: AppTextStyles.labelSmall.copyWith(
                color: palette.onMetal,
                fontWeight: FontWeight.w800,
                letterSpacing: 1.5,
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      plan['display_name']?.toString() ??
                          plan['name'] ??
                          'Plan',
                      style: AppTextStyles.headlineLarge.copyWith(
                        color: palette.metal,
                      ),
                    ),
                    Text(
                      isFree ? 'Always' : _termLabel(plan['duration_months']),
                      style: AppTextStyles.labelLarge,
                    ),
                  ],
                ),
                if (canSellPlansHere || isFree || appleProduct != null) ...[
                  const SizedBox(height: 16),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        isFree
                            ? 'Free'
                            : appleProduct != null
                            ? appleProduct.price
                            : _rupees(plan['price_inr']),
                        style: AppTextStyles.displayMedium,
                      ),
                      const SizedBox(width: 8),
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Text(
                          isFree ? 'forever' : 'Total',
                          style: AppTextStyles.bodyMedium,
                        ),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: 24),
                ...entitlements.map((f) {
                  final included = f['included'] == true;
                  final text = included
                      ? (f['label']?.toString() ?? '')
                      : (f['compare']?.toString() ??
                            f['label']?.toString() ??
                            '');
                  if (text.isEmpty) return const SizedBox.shrink();
                  final shown = _featureText(text);
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Row(
                      children: [
                        Icon(
                          included
                              ? Icons.check_circle_rounded
                              : Icons.remove_circle_outline_rounded,
                          color: included
                              ? palette.metal
                              : AppColors.textTertiary,
                          size: 20,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            shown,
                            style: AppTextStyles.bodyMedium.copyWith(
                              color: included ? null : AppColors.textTertiary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                }),
                if (isCurrentActive) ...[
                  Container(
                    margin: const EdgeInsets.only(bottom: 12),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.blessingSubtle,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: AppColors.blessing.withAlpha(80),
                      ),
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.verified_rounded,
                          color: AppColors.blessing,
                          size: 16,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            tr('Current active plan'),
                            style: AppTextStyles.labelSmall.copyWith(
                              color: AppColors.blessing,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (expiryText != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(
                        tr('Active until {date}', {'date': expiryText}),
                        style: AppTextStyles.bodySmall.copyWith(
                          color: AppColors.textSecondary,
                        ),
                      ),
                    ),
                ],
                const SizedBox(height: 20),

                if (canPurchase && canSellPlansHere) _couponRow(plan),

                const SizedBox(height: 20),
                ElevatedButton(
                  onPressed: buttonDisabled
                      ? null
                      : () {
                          if (sellsThroughApple) {
                            if (appleProduct != null) {
                              _buyWithApple(appleProduct);
                            }
                            return;
                          }
                          final planId = plan['id'].toString();
                          context.read<SubscriptionBloc>().add(
                            InitiatePaymentEvent(
                              plan,
                              couponCode: _applied.containsKey(planId)
                                  ? _applied[planId]!.code
                                  : null,
                            ),
                          );
                        },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: palette.metal,
                    foregroundColor: palette.onMetal,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(100),
                    ),
                    minimumSize: const Size(double.infinity, 56),
                  ),
                  child:
                      isProcessing ||
                          _appleBuying == appleId && appleId.isNotEmpty
                      ? const SizedBox(
                          height: 20,
                          width: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : Text(
                          isFree
                              ? (isCurrentActive
                                    ? tr('Your plan')
                                    : tr('Included free'))
                              : isCurrentActive
                              ? tr('Current Plan')
                              : unavailableOnIphone
                              ? (_appleLoaded
                                    ? tr('Not available on iPhone yet')
                                    : tr('Loading…'))
                              : (isPopular
                                    ? tr('Subscribe Now')
                                    : tr('Choose Plan')),
                        ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
