#!/bin/bash
# Vercel build for the Flutter web app (runs on every Git push).
#
# Required Vercel environment variables (Project Settings -> Environment Variables):
#   SUPABASE_URL        e.g. https://<project-ref>.supabase.co
#   SUPABASE_ANON_KEY   the public (publishable) anon key
# Optional:
#   APP_ENV             defaults to "production"
#   FLUTTER_VERSION     defaults to the version below (keep in step with local)
#
# If a required variable is missing the build fails, so Vercel keeps serving
# the previous deployment instead of publishing a broken or empty site.
set -euo pipefail

FLUTTER_VERSION="${FLUTTER_VERSION:-3.44.0}"
FLUTTER_DIR="$HOME/flutter-$FLUTTER_VERSION"

if [ -z "${SUPABASE_URL:-}" ] || [ -z "${SUPABASE_ANON_KEY:-}" ]; then
  echo "ERROR: SUPABASE_URL and SUPABASE_ANON_KEY must be set as Vercel environment variables." >&2
  exit 1
fi

echo "=== Installing build tools ==="
if ! command -v unzip >/dev/null 2>&1; then
  dnf install -y unzip xz >/dev/null 2>&1 || yum install -y unzip xz >/dev/null 2>&1 || true
fi

echo "=== Installing Flutter $FLUTTER_VERSION ==="
if [ ! -x "$FLUTTER_DIR/bin/flutter" ]; then
  git clone https://github.com/flutter/flutter.git --depth 1 -b "$FLUTTER_VERSION" "$FLUTTER_DIR"
fi
export PATH="$FLUTTER_DIR/bin:$PATH"

flutter config --no-analytics >/dev/null
flutter --version

echo "=== Building Flutter web (release) ==="
flutter pub get
flutter build web --release \
  --dart-define=SUPABASE_URL="$SUPABASE_URL" \
  --dart-define=SUPABASE_ANON_KEY="$SUPABASE_ANON_KEY" \
  --dart-define=APP_ENV="${APP_ENV:-production}" \
  --dart-define=TURNSTILE_SITE_KEY="${TURNSTILE_SITE_KEY:-}"

# CAPTCHA: TURNSTILE_SITE_KEY (public) must be set exactly when CAPTCHA
# protection is enabled in Supabase Auth; otherwise sign-in breaks.
if [ -n "${TURNSTILE_SITE_KEY:-}" ]; then echo "CAPTCHA: enabled"; else echo "CAPTCHA: disabled (no TURNSTILE_SITE_KEY)"; fi

test -f build/web/index.html || { echo "ERROR: build/web/index.html missing" >&2; exit 1; }
echo "=== Build complete ==="
