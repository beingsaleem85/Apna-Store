import 'package:flutter/material.dart';

import '../config/app_config.dart';
import '../errors/failures.dart';
import 'turnstile/turnstile_view_base.dart';
import 'turnstile/turnstile_view_mobile.dart'
    if (dart.library.js_interop) 'turnstile/turnstile_view_web.dart';

/// Holds the Cloudflare Turnstile token for one auth form.
///
/// Supabase Auth checks this token on sign-in, sign-up and password reset
/// when CAPTCHA protection is enabled. Tokens are single-use, so call
/// [reset] after every attempt, successful or not.
class CaptchaController extends ChangeNotifier {
  CaptchaController({bool? required}) : _required = required ?? AppConfig.captchaEnabled;

  static const String missingTokenMessage = 'Please complete the security check.';

  final bool _required;
  String? _token;
  VoidCallback? _resetView;

  /// False when no Turnstile site key is configured: forms work as before.
  bool get isRequired => _required;
  String? get token => _token;
  bool get isReady => !_required || (_token?.isNotEmpty ?? false);

  void setToken(String? value) {
    final next = (value == null || value.isEmpty) ? null : value;
    if (next == _token) return;
    _token = next;
    notifyListeners();
  }

  /// The token to send to Supabase, or null when CAPTCHA is off.
  /// Throws a [ValidationFailure] when CAPTCHA is on and not yet solved.
  String? requireToken() {
    if (!_required) return null;
    final t = _token;
    if (t == null) throw const ValidationFailure(message: missingTokenMessage);
    return t;
  }

  /// Discards the used token and asks Turnstile for a new one.
  void reset() {
    if (!_required) return;
    setToken(null);
    try {
      _resetView?.call();
    } catch (e) {
      debugPrint('Turnstile reset failed: $e');
    }
  }

  void _bindReset(VoidCallback? reset) => _resetView = reset;
}

/// Renders the Turnstile check when CAPTCHA is enabled; nothing otherwise.
class CaptchaField extends StatelessWidget {
  const CaptchaField({super.key, required this.controller, this.action = 'auth'});

  final CaptchaController controller;

  /// Shown in Cloudflare analytics, e.g. "login" or "signup".
  final String action;

  @override
  Widget build(BuildContext context) {
    if (!controller.isRequired) return const SizedBox.shrink();
    // A deep link builds the routes underneath too; render only on the route
    // the user sees. This rebuilds when the route becomes current again.
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Center(
        child: TurnstileView(
          // A new action (e.g. login -> signup) gets a fresh widget.
          key: ValueKey(action),
          config: TurnstileConfig(
            siteKey: AppConfig.turnstileSiteKey,
            action: action,
            onToken: controller.setToken,
            bindReset: controller._bindReset,
          ),
        ),
      ),
    );
  }
}
