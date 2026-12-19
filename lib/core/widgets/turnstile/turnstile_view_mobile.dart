import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:webview_flutter/webview_flutter.dart';

import 'turnstile_view_base.dart';

/// Android/iOS: renders Cloudflare Turnstile in a small web view whose origin
/// is [TurnstileConfig.mobileBaseUrl], so Cloudflare accepts the hostname.
class TurnstileView extends StatefulWidget {
  const TurnstileView({super.key, required this.config});

  final TurnstileConfig config;

  @override
  State<TurnstileView> createState() => _TurnstileViewState();
}

class _TurnstileViewState extends State<TurnstileView> {
  late final WebViewController _controller;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    final cfg = widget.config;
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0x00000000))
      ..addJavaScriptChannel('TurnstileBridge', onMessageReceived: (message) {
        if (_disposed) return;
        cfg.onToken(message.message.isEmpty ? null : message.message);
      })
      ..loadHtmlString(_html(cfg), baseUrl: TurnstileConfig.mobileBaseUrl);
    cfg.bindReset(_reset);
  }

  static String _html(TurnstileConfig cfg) {
    // jsonEncode makes the values safe to embed as JS string literals.
    final siteKey = jsonEncode(cfg.siteKey);
    final action = jsonEncode(cfg.action);
    return '''<!DOCTYPE html>
<html><head><meta name="viewport" content="width=device-width, initial-scale=1">
<style>html,body{margin:0;padding:0;background:transparent;overflow:hidden}</style>
<script>
function send(t){ TurnstileBridge.postMessage(t || ''); }
function onApiLoad(){
  turnstile.render('#w', {
    sitekey: $siteKey, action: $action, theme: 'light',
    callback: send,
    'expired-callback': function(){ send(''); },
    'error-callback': function(){ send(''); }
  });
}
</script>
<script src="https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit&onload=onApiLoad" async defer></script>
</head><body><div id="w"></div></body></html>''';
  }

  void _reset() {
    _controller.runJavaScript("if (window.turnstile) { turnstile.reset(); }");
  }

  @override
  void dispose() {
    _disposed = true;
    widget.config.bindReset(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: TurnstileConfig.width,
      height: TurnstileConfig.height,
      child: WebViewWidget(controller: _controller),
    );
  }
}
