import 'package:apna_store/core/errors/failures.dart';
import 'package:apna_store/core/widgets/captcha_field.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  group('CaptchaController', () {
    test('CAPTCHA off: forms work without a token', () {
      final c = CaptchaController(required: false);
      expect(c.isRequired, isFalse);
      expect(c.isReady, isTrue);
      expect(c.requireToken(), isNull);
    });

    test('CAPTCHA on: blocks until the check is solved', () {
      final c = CaptchaController(required: true);
      expect(c.isReady, isFalse);
      expect(() => c.requireToken(), throwsA(isA<ValidationFailure>()));

      c.setToken('tok');
      expect(c.isReady, isTrue);
      expect(c.requireToken(), 'tok');
    });

    test('an expired or empty token is not accepted', () {
      final c = CaptchaController(required: true)..setToken('tok');
      c.setToken(null);
      expect(c.isReady, isFalse);
      c.setToken('');
      expect(c.isReady, isFalse);
    });

    test('default build has CAPTCHA off (no TURNSTILE_SITE_KEY)', () {
      expect(CaptchaController().isRequired, isFalse);
    });
  });

  testWidgets('CaptchaField renders nothing while CAPTCHA is off', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: CaptchaField(controller: CaptchaController(required: false))),
    ));
    expect(find.byType(SizedBox), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  test('a rejected CAPTCHA maps to a clear message', () {
    final f = FailureMapper.mapException(
      const AuthException('captcha protection: request disallowed (timeout-or-duplicate)',
          statusCode: '400', code: 'captcha_failed'),
    );
    expect(f.code, 'captcha_failed');
    expect(f.message, FailureMapper.captchaFailedMessage);
  });
}
