Superlink: сборка iOS (.ipa) — нужен Mac с Xcode и Apple ID

1) npm install
2) npx cap add ios
3) npx cap sync ios
4) npx cap open ios    (откроется Xcode)

В Xcode:
- Target App -> Signing & Capabilities -> выбери свой Team (Apple ID подойдёт для тестов).
- Bundle Identifier: com.webapp.superlink.csnq (или свой, если занят).
- Capabilities: добавь Push Notifications / Background Modes только если нужно.

В ios/App/App/Info.plist добавь:
  NSCameraUsageDescription       = "Камера нужна для видеозвонков и фото"
  NSMicrophoneUsageDescription   = "Микрофон нужен для звонков"
  NSPhotoLibraryUsageDescription = "Доступ к фото для отправки изображений"

Получение .ipa:
- Product -> Archive -> Distribute App -> Ad Hoc / Development (для своих устройств)
  или App Store Connect -> TestFlight (платный Apple Developer, $99/год).
- Для звонков в WKWebView (iOS 14.3+) WebRTC работает, но камера/микрофон
  запрашиваются через системный диалог — описания выше обязательны.


--- Без Mac: unsigned IPA через GitHub Actions ---
1) Создай репозиторий на GitHub и залей туда содержимое папки superlink.
2) Actions -> "Build unsigned IPA" -> Run workflow.
3) Через ~5-10 минут скачай артефакт Superlink-unsigned-ipa.
4) Установка: AltStore / Sideloadly (подпишут твоим Apple ID) или TrollStore.
