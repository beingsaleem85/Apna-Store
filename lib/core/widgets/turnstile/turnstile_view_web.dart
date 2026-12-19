import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:ui_web' as ui_web;

import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

import 'turnstile_view_base.dart';

/// Web: renders Cloudflare Turnstile into a DOM element via its JS API.
/// Each instance has its own callbacks, so several can coexist.
class TurnstileView extends StatefulWidget {
  const TurnstileView({super.key, required this.config});

  final TurnstileConfig config;

  @override
  State<TurnstileView> createState() => _TurnstileViewState();
}

class _TurnstileViewState extends State<TurnstileView> {
  static int _counter = 0;
  static Completer<void>? _scriptLoad;

  late final String _viewType = 'apna-turnstile-${_counter++}';
  final web.HTMLDivElement _container = web.HTMLDivElement();
  String? _widgetId;
  bool _disposed = false;
  bool _rendering = false;
  Timer? _watchdog;

  @override
  void initState() {
    super.initState();
    _container.style
      ..width = '100%'
      ..height = '100%';
    ui_web.platformViewRegistry.registerViewFactory(_viewType, (int _) => _container);
    widget.config.bindReset(_reset);
  }

  static JSObject? get _api => globalContext.getProperty<JSObject?>('turnstile'.toJS);

  static Future<void> _ensureScript() {
    if (_api != null) return Future.value();
    final existing = _scriptLoad;
    if (existing != null) return existing.future;
    final completer = _scriptLoad = Completer<void>();
    final script = web.HTMLScriptElement()
      ..src = 'https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit';
    script.onload = ((web.Event _) => completer.complete()).toJS;
    script.onerror = ((web.Event _) {
      _scriptLoad = null;
      completer.completeError(StateError('Turnstile script failed to load'));
    }).toJS;
    web.document.head!.append(script);
    return completer.future;
  }

  Future<void> _render() async {
    if (_rendering || _disposed) return;
    _rendering = true;
    try {
      await _renderOnce();
    } finally {
      _rendering = false;
    }
    // Flutter may detach and re-attach the platform view (route transitions,
    // relayout), which destroys Turnstile's iframe. Re-render when that happens.
    _watchdog ??= Timer.periodic(const Duration(seconds: 1), (_) => _checkAlive());
  }

  void _checkAlive() {
    if (_disposed || _rendering) return;
    final id = _widgetId;
    final api = _api;
    if (api == null) return;
    if (id == null) {
      // Lost while the view was detached: render again once it is back.
      if (_container.isConnected) _render();
      return;
    }
    var alive = _container.isConnected;
    if (alive) {
      try {
        api.callMethod<JSAny?>('isExpired'.toJS, id.toJS);
      } catch (_) {
        alive = false; // Turnstile no longer knows this widget
      }
    }
    if (alive) return;
    try {
      api.callMethod<JSAny?>('remove'.toJS, id.toJS);
    } catch (_) {}
    _widgetId = null;
    while (_container.firstChild != null) {
      _container.removeChild(_container.firstChild!);
    }
    widget.config.onToken(null);
    if (_container.isConnected) _render();
  }

  Future<void> _renderOnce() async {
    // Wait for the page transition to finish so the view stops moving.
    final animation = ModalRoute.of(context)?.animation;
    for (var i = 0; i < 40 && animation != null && !animation.isCompleted; i++) {
      if (_disposed) return;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    try {
      await _ensureScript();
    } catch (e) {
      debugPrint('$e');
      widget.config.onToken(null);
      return;
    }
    // The platform view is attached to the DOM a frame after creation.
    for (var i = 0; i < 50 && !_container.isConnected; i++) {
      if (_disposed) return;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final api = _api;
    if (_disposed || api == null || _widgetId != null) return;

    final cfg = widget.config;
    final options = JSObject()
      ..setProperty('sitekey'.toJS, cfg.siteKey.toJS)
      ..setProperty('action'.toJS, cfg.action.toJS)
      ..setProperty('theme'.toJS, 'light'.toJS)
      ..setProperty('callback'.toJS, ((JSString t) {
        if (!_disposed) cfg.onToken(t.toDart);
      }).toJS)
      ..setProperty('expired-callback'.toJS, (() {
        if (!_disposed) cfg.onToken(null);
      }).toJS)
      ..setProperty('error-callback'.toJS, ((JSAny? _) {
        if (!_disposed) cfg.onToken(null);
      }).toJS);
    final id = api.callMethod<JSAny?>('render'.toJS, _container, options);
    _widgetId = (id as JSString?)?.toDart;
  }

  void _reset() {
    final id = _widgetId;
    final api = _api;
    if (id == null || api == null) return;
    api.callMethod<JSAny?>('reset'.toJS, id.toJS);
  }

  @override
  void dispose() {
    _disposed = true;
    _watchdog?.cancel();
    widget.config.bindReset(null);
    final id = _widgetId;
    final api = _api;
    if (id != null && api != null) {
      try {
        api.callMethod<JSAny?>('remove'.toJS, id.toJS);
      } catch (_) {}
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: TurnstileConfig.width,
      height: TurnstileConfig.height,
      child: HtmlElementView(
        viewType: _viewType,
        onPlatformViewCreated: (_) => _render(),
      ),
    );
  }
}
