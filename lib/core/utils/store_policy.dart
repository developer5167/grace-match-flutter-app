import 'package:flutter/foundation.dart';

/// Razorpay checkout, offer codes and rupee prices from the server: Android
/// and the website. The iOS app may not sell through anything but Apple
/// (App Store guideline 3.1.1).
bool get canSellPlansHere =>
    kIsWeb || defaultTargetPlatform != TargetPlatform.iOS;

/// iPhone: plans are bought with Apple In-App Purchase, at the price set in
/// App Store Connect. Plan names, terms and features still come from the
/// admin panel.
bool get sellsThroughApple =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
