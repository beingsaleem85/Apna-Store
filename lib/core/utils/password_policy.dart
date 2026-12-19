/// Password rules for NEW passwords (sign-up and password change).
/// Mirrors the Supabase Auth settings: minimum 8 characters with lowercase,
/// uppercase and a digit. Do not apply this to login forms: existing users
/// may still have older, shorter passwords.
class PasswordPolicy {
  PasswordPolicy._();

  static const int minLength = 8;

  /// Returns an error message, or null when the password is acceptable.
  static String? validateNew(String? password) {
    if (password == null || password.isEmpty) return 'Required';
    if (password.length < minLength) return 'Use at least $minLength characters.';
    if (!RegExp(r'[a-z]').hasMatch(password)) return 'Add a lowercase letter.';
    if (!RegExp(r'[A-Z]').hasMatch(password)) return 'Add an uppercase letter.';
    if (!RegExp(r'[0-9]').hasMatch(password)) return 'Add a number.';
    return null;
  }
}
