# Sama Business — Android package

## Packaging model

The Next.js application is exported as static web assets and wrapped by Capacitor.
The same responsive React application remains the desktop/web application; the
Android package hosts those assets in a native Android WebView.

- Capacitor application ID: com.sama.business
- App display name: Sama Business
- Static asset directory: web/out
- Capacitor toolchain pinned by CI: 8.6.3
- CI output: installable debug APK for internal testing.

## Build in GitHub Actions

The workflow is .github/workflows/android-apk.yml. It runs when relevant files
change on feat/update-6-global-platform-v2, and can also be started manually
from GitHub Actions using Run workflow.

After a successful run, download the artifact named
sama-business-android-debug. The artifact is a debug build; it is not a
Play Store release and is not signed with a production upload key.

## Reproduce locally

Requirements: Node.js 22.18+, Android Studio/Android SDK, JDK 21, and an Android
SDK platform/build-tools version compatible with the Capacitor Android project.

From the repository root:

    cd web
    npm ci
    npm run build
    npm install --no-save --package-lock=false @capacitor/core@8.6.3 @capacitor/cli@8.6.3 @capacitor/android@8.6.3
    npx cap add android
    npx cap sync android
    cd android
    ./gradlew assembleDebug

The generated APK is at:

    web/android/app/build/outputs/apk/debug/app-debug.apk

## Supabase build configuration

For a connected test APK, add these repository Actions secrets in
**Settings → Secrets and variables → Actions**:

- `NEXT_PUBLIC_SUPABASE_URL`
- `NEXT_PUBLIC_SUPABASE_ANON_KEY` (legacy public anon key), or
  `NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY` (preferred publishable key).

Only the public anon/publishable client key belongs in a browser or APK.
Never add `service_role`, database passwords, signing passwords, or other
server-only credentials to a `NEXT_PUBLIC_*` variable.

When the public URL/key secrets are missing, the workflow deliberately builds
a UI-preview APK with placeholder Supabase settings. That APK can verify
packaging and layout but cannot sign in or connect to the real business data.
The workflow emits a warning when it uses this fallback.

## Important release and data boundaries

1. The workflow reads the public Supabase URL and anon/publishable key from
   repository Actions secrets. If they are absent, it falls back to placeholders
   and the APK is preview-only. Never place a service-role key in the app.
2. A signed production APK/AAB requires a separately managed Android signing key
   and protected GitHub Actions secrets. This workflow intentionally does not
   sign a production release.
3. The web service worker caches static assets and an offline fallback page only.
   It does not cache authenticated pages, RPC responses, financial records, or
   customer data. A local draft outbox and verified conflict-safe synchronization
   are still separate work and must not be represented as complete.
4. Financial posting, receipts, supplier payments, stock movements, and period
   closing remain server-confirmed operations.
5. The native wrapper does not by itself prove device compatibility. Test on
   supported Android versions, screen sizes, printers, barcode scanners, and
   biometric/device integrations before production release.
