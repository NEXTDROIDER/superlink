Superlink: Android-проект (замена исходникам APK из Appmint)

APK из Appmint — это оболочка Capacitor вокруг www/index.html. Здесь то же самое в виде обычного проекта:

  npm install
  npx cap add android
  npx cap sync android
  npx cap open android      (Android Studio)

В android/app/src/main/AndroidManifest.xml добавить права (как в APK):
  INTERNET, ACCESS_NETWORK_STATE, CAMERA, RECORD_AUDIO, MODIFY_AUDIO_SETTINGS,
  POST_NOTIFICATIONS, VIBRATE, READ_EXTERNAL_STORAGE

Для звонков в WebView: onPermissionRequest в BridgeWebChromeClient должен выдавать RECORD_AUDIO и CAMERA
(в Capacitor это делается автоматически, если права есть в манифесте и выданы в рантайме).

Что НЕ входит: ключ подписи (keystore) владельца. Для своих тестов собирай debug-сборку.
Приложение работает с боевым Supabase (URL и publishable-ключ вверху www/index.html).
Свои тесты лучше направить на отдельный тестовый проект Supabase.
