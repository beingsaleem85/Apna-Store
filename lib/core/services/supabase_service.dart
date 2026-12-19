import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../errors/failures.dart';
import 'app_auth_provider.dart';

class SupabaseService extends ChangeNotifier {
  final SupabaseClient? _injected;
  SupabaseClient get _supabase => _injected ?? Supabase.instance.client;
  
  bool _isLoading = false;
  String? _userRole;

  SupabaseService({SupabaseClient? client}) : _injected = client;

  bool get isLoading => _isLoading;
  String? get userRole => _userRole;
  User? get currentUser => _supabase.auth.currentUser;

  // 1. Email Password Login
  Future<String?> login(String email, String password, {String? captchaToken}) async {
    _isLoading = true;
    notifyListeners();

    try {
      final AuthResponse response = await _supabase.auth.signInWithPassword(
        email: email,
        password: password,
        captchaToken: captchaToken,
      );

      if (response.user != null) {
        // Role comes from the protected user_roles table, never from the
        // user-editable profiles row.
        final rows = await _supabase
            .from('user_roles')
            .select('role')
            .eq('user_id', response.user!.id);

        _userRole = AppAuthProvider.pickHighestRole(rows as List);
        _isLoading = false;
        notifyListeners();
        return _userRole;
      }
      _isLoading = false;
      notifyListeners();
      return null;
    } catch (e, st) {
      _isLoading = false;
      notifyListeners();
      throw FailureMapper.mapException(e, st);
    }
  }

  // 2. Email Password Sign Up
  Future<User?> signUp(String email, String password, {String role = 'buyer', String? captchaToken}) async {
    _isLoading = true;
    notifyListeners();

    try {
      final AuthResponse response = await _supabase.auth.signUp(
        email: email,
        password: password,
        data: {'role': role},
        captchaToken: captchaToken,
      );

      _isLoading = false;
      notifyListeners();
      return response.user;
    } catch (e, st) {
      _isLoading = false;
      notifyListeners();
      throw FailureMapper.mapException(e, st);
    }
  }

  // 3. Logout
  Future<void> logout() async {
    try {
      await _supabase.auth.signOut();
      _userRole = null;
      notifyListeners();
    } catch (e, st) {
      throw FailureMapper.mapException(e, st);
    }
  }
}
