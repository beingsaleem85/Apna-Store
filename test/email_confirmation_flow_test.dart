import 'package:apna_store/core/errors/failures.dart';
import 'package:apna_store/core/services/app_auth_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  const user = User(
    id: '00000000-0000-0000-0000-000000000001',
    appMetadata: {},
    userMetadata: {},
    aud: 'authenticated',
    createdAt: '2026-12-20T00:00:00Z',
  );

  group('SignUpResult', () {
    test('needs confirmation when sign-up returns a user but no session', () {
      final result = SignUpResult.fromResponse(AuthResponse(user: user));
      expect(result.user?.id, user.id);
      expect(result.needsEmailConfirmation, isTrue);
    });

    test('signed in immediately when sign-up returns a session', () {
      final session = Session(accessToken: 'token', tokenType: 'bearer', user: user);
      final result = SignUpResult.fromResponse(AuthResponse(session: session, user: user));
      expect(result.needsEmailConfirmation, isFalse);
    });
  });

  group('FailureMapper', () {
    test('unconfirmed email login gets a clear message', () {
      final failure = FailureMapper.mapException(
        const AuthException('Email not confirmed', statusCode: '400', code: 'email_not_confirmed'),
      );
      expect(failure, isA<AuthenticationFailure>());
      expect(failure.code, 'email_not_confirmed');
      expect(failure.message, FailureMapper.emailNotConfirmedMessage);
    });

    test('older servers without an error code are matched by message', () {
      final failure = FailureMapper.mapException(const AuthException('Email not confirmed'));
      expect(failure.code, 'email_not_confirmed');
    });

    test('other auth errors keep their own message', () {
      final failure = FailureMapper.mapException(
        const AuthException('Invalid login credentials', statusCode: '400', code: 'invalid_credentials'),
      );
      expect(failure.code, isNot('email_not_confirmed'));
      expect(failure.message, 'Invalid login credentials');
    });
  });
}
