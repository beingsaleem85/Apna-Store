import 'package:flutter/foundation.dart';

/// What a platform Turnstile view needs from the form that hosts it.
class TurnstileConfig {
  TurnstileConfig({
    required this.siteKey,
    required this.action,
    required this.onToken,
    required this.bindReset,
  });

  /// Size of Cloudflare's "normal" widget.
  static const double width = 300;
  static const double height = 65;

  /// Origin the mobile web view pretends to load from; it must be in the
  /// Turnstile widget's hostname list.
  static const String mobileBaseUrl = 'https://apna-store-sigma.vercel.app/';

  final String siteKey;

  /// Label shown in Cloudflare analytics (letters, digits, - and _ only).
  final String action;

  /// Called with a fresh token, or null when it expired or failed.
  final void Function(String? token) onToken;

  /// The view registers (or clears, with null) a function that requests a new token.
  final void Function(VoidCallback? reset) bindReset;
}
