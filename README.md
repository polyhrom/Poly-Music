# Poly Music

Кроссплатформенный музыкальный плеер для **Android**, **Windows**, **Linux** и **macOS** на базе **Flutter + Rust**.
Без рекламы, с офлайн-кэшем, синхронизированными текстами песен, «Моей волной», совместным прослушиванием и переносом плейлистов из других сервисов.

> **English summary:** Poly Music is a cross-platform Flutter + Rust music player for Android, Windows, Linux, and macOS. This repository publishes the **full client source code** under a [Source-Available / All Rights Reserved](LICENSE) license so anyone can independently audit the app's network, storage, and audio behavior.

---

## Скриншоты

<table>
  <tr>
    <td width="72%" align="center">
      <b>ПК (Windows / Linux)</b><br><br>
      <img src="docs/screenshots/desktop.jpg" alt="Poly Music Desktop" width="100%">
    </td>
    <td width="28%" align="center">
      <b>Телефон (Android)</b><br><br>
      <img src="docs/screenshots/mobile.jpg" alt="Poly Music Mobile" width="100%">
    </td>
  </tr>
</table>

---

## Возможности

- **Интерфейс Flow Matrix и Flow Paper:** две фирменные темы (чистый OLED-чёрный Flow Matrix и светлая галерейная бумага Flow Paper), единый дизайн для ПК и Android.
- **Нативное Rust-ядро (`crates/` + `flutter_app/rust/`)** — собственный локальный аудио-прокси, WASAPI/ALSA вывод, ReplayGain / нормализация громкости, кэширование и поиск без внешних CLI-зависимостей.
- **Платформы:** Android (APK), Windows (единый `.exe` без установки зависимостей), Linux (`.AppImage` и `.deb`), [локальная сборка macOS](#macos-dmg) (`.dmg`, Apple Silicon).
- **Интеграция с ПК:** перебиндиваемые локальные и глобальные горячие клавиши (работают даже в фоне и в трее), интеграция с системным плеером Windows (SMTC) и Linux (MPRIS).
- **Музыкальные источники:** SoundCloud, YouTube Music, Spotify, Bandcamp, локальные аудиофайлы с тегами и обложками, а также настраиваемый пресет поиска «Своё».
- **Плейлисты и перенос:** перенос плейлистов, альбомов и «Любимого» из Яндекс Музыки, VK Музыки, Spotify, YouTube Music и SoundCloud.
- **Видео в полноэкранном плеере на ПК.** Canvas запускается автоматически. Если плеер нашёл клип, под обложкой появляется переключатель. Нажмите на хлопушку, чтобы загрузить видео без звуковой дорожки до 1080p. Звук остаётся у текущего трека. Плеер хранит до 512 МБ видео в локальном кэше. При сниженной анимации и для локальных файлов поиск отключён.
- **Тексты песен и альбомы:** синхронизированные тексты (LRC) с автопрокруткой, страницы артистов с дискографией и альбомами.
- **Офлайн-режим:** сохранение треков и плейлистов в локальный кэш для прослушивания без интернета.
- **Социальные функции и синхронизация (опционально):** аккаунт синхронизирует библиотеку, историю и «Мою волну» между телефоном и ПК; работают комнаты совместного прослушивания.

---

## Скачать официальные сборки

Все актуальные сборки (с контрольными суммами `SHA256SUMS.txt`) доступны в разделе **[GitHub Releases](https://github.com/polyhrom/Poly-Music/releases)** и на сайте **[music.polyhrome.online](https://music.polyhrome.online)**:

- **GitHub Releases (ПК и Android):** [Все релизы →](https://github.com/polyhrom/Poly-Music/releases)
- **Android (APK):** [latest.apk](https://music.polyhrome.online/latest.apk)
- **Windows (единый EXE):** [latest.exe](https://music.polyhrome.online/latest.exe)
- **Linux (AppImage):** [latest.AppImage](https://music.polyhrome.online/latest.AppImage)
- **Linux (Debian/Ubuntu `.deb`):** [latest.deb](https://music.polyhrome.online/latest.deb)

---

## Прозрачность и безопасность

Этот репозиторий открыт специально для **доверия и независимого аудита**:

1. **Полный исходный код клиента открыт** (`flutter_app/lib/`, `flutter_app/rust/`, `crates/`). Вы можете проверить каждый сетевой запрос, каждое разрешение Android/Windows/Linux и всю работу с файлами.
2. **Нет рекламы, скрытых трекеров и фоновой слежки.** Приложение обращается только к:
   - `music.polyhrome.online` — опциональный бэкенд синхронизации, аккаунтов, «Моей волны» и проверки обновлений (плеер работает и в автономном режиме);
   - каталогу Canvas Downloader для поиска артиста, Spotify oEmbed для сверки названия и `canvaz.scdn.co` для показа Canvas. Для поиска клипа плеер отправляет название и исполнителя в YouTube Music, сравнивает превью с `i.ytimg.com` и при необходимости повторяет поиск на YouTube через `yt-dlp`;
   - публичным эндпоинтам музыкальных источников (SoundCloud, YouTube Music, Bandcamp) и метаданных обложек/альбомов/текстов (Deezer, iTunes, LRCLIB, Genius).
3. **Почему официальные релизы обфусцированы, а сервер закрыт?**
   - Серверная часть (рекомендательный движок «Моей волны», аккаунты, инфраструктура синхронизации и админ-панель) хранится в приватном репозитории для защиты сервиса от злоупотреблений и несанкционированного клонирования.
   - Официальные бинарники собираются с флагами Flutter `--obfuscate --split-debug-info` и очисткой отладочных символов Rust (`strip = "symbols"`, `--remap-path-prefix`), чтобы затруднить нелегальный ребрендинг и подмену сборок.

Подробнее о сетевых запросах, разрешениях и сообщении об уязвимостях см. в [SECURITY.md](SECURITY.md).

---

## Структура репозитория

```text
├── crates/                 # Rust-библиотеки аудио-движка, БД, текстов и провайдеров
│   ├── audio/              # Низкоуровневое воспроизведение (desktop)
│   ├── db/                 # Локальное SQLite-хранилище библиотеки
│   ├── engine/             # Ядро библиотеки, лайков, плейлистов и кэша
│   ├── lyrics/             # Поиск и парсинг синхронизированных текстов
│   ├── provider-*/         # Клиентские провайдеры (SoundCloud, YouTube Music, Bandcamp)
│   └── shared/             # Общие модели
├── flutter_app/
│   ├── lib/                # UI клиента на Flutter (Mobile + Desktop)
│   ├── rust/               # FFI-мост (flutter_rust_bridge) и локальный аудио-прокси
│   ├── android/            # Конфигурация Android
│   ├── windows/            # Конфигурация Windows и упаковщик единого EXE
│   ├── linux/              # Конфигурация Linux и упаковка .deb / AppImage
│   └── test/               # Автотесты
├── LICENSE                 # Source-Available / All Rights Reserved
└── SECURITY.md             # Политика безопасности и прозрачности
```

---

<a id="macos-dmg"></a>
## Сборка DMG для macOS

Целевая платформа — Mac с Apple Silicon и macOS 13 или новее. Для сборки нужны полный Xcode с установленными компонентами, Flutter с Dart 3.13.5 или новее, Rust с Cargo, CocoaPods и Python 3. Скрипт проверялся с Flutter 3.50.4 и Xcode 27. Команды выполняются из корня репозитория.

```bash
cd flutter_app
python3 -m venv build/dmg-env
source build/dmg-env/bin/activate
python -m pip install dmgbuild==1.6.5
./scripts/build-macos.sh
```

Скрипт собирает Rust в режиме release, создаёт временный проект macOS без Firebase Push и Crashlytics, добавляет `libpoly_core.dylib` и подписывает приложение локально (ad hoc). После проверки подписи и образа файл появится в `flutter_app/build/PolyMusic-<версия>-macOS-arm64.dmg`. Версия берётся из `pubspec.yaml`. Для распространения через Developer ID нужны отдельная подпись и нотарификация.

Откройте DMG и перетащите PolyMusic в Applications. Для клипов установите `brew install yt-dlp` на том Mac, где слушаете музыку. Без него доступны Canvas и уже закэшированные клипы. Если YouTube требует входа, можно скопировать ссылку на найденное видео. Фон Finder для обычных и Retina-дисплеев и координаты значков находятся в [macos_packaging](flutter_app/macos_packaging).

Для сборки видеоплеера на Linux нужны заголовки `libmpv` и `libepoxy` (в Debian/Ubuntu — `libmpv-dev libepoxy-dev`).

## Локальная проверка и тесты

Для аудита и запуска тестов (требуются Flutter SDK и Rust/Cargo):

```bash
# Тесты Rust-ядра
cd flutter_app/rust && cargo test --lib

# Анализ и тесты Flutter-клиента
cd flutter_app
flutter pub get
flutter analyze --no-pub lib test
flutter test --no-pub
```

> Для локальной сборки Android потребуется собственный `flutter_app/android/app/google-services.json` (пример структуры лежит в `google-services.example.json`) и собственный ключ подписи.

---

## Лицензия

**Copyright © 2025–2026 Polyhrom. All Rights Reserved.**

Исходный код открыт **только для просмотра, аудита безопасности и личной проверки**. Копирование, распространение, ребрендинг, публикация сторонних сборок и коммерческое использование без письменного разрешения автора запрещены. Полный текст: [LICENSE](LICENSE).
