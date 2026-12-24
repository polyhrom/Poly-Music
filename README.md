# Poly Music

Кроссплатформенный музыкальный плеер для **Android**, **Windows** и **Linux** на базе **Flutter + Rust**.
Без рекламы, с офлайн-кэшем, синхронизированными текстами песен, «Моей волной», совместным прослушиванием и переносом плейлистов из других сервисов.

> **English summary:** Poly Music is a cross-platform Flutter + Rust music player for Android, Windows, and Linux. This repository publishes the **full client source code** under a [Source-Available / All Rights Reserved](LICENSE) license so anyone can independently audit the app's network, storage, and audio behavior.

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
- **Платформы:** Android (APK), Windows (единый `.exe` без установки зависимостей), Linux (`.AppImage` и `.deb`).
- **Интеграция с ПК:** перебиндиваемые локальные и глобальные горячие клавиши (работают даже в фоне и в трее), интеграция с системным плеером Windows (SMTC) и Linux (MPRIS).
- **Музыкальные источники:** SoundCloud, YouTube Music, Spotify, Bandcamp, локальные аудиофайлы с тегами и обложками, а также настраиваемый пресет поиска «Своё».
- **Плейлисты и перенос:** перенос плейлистов, альбомов и «Любимого» из Яндекс Музыки, VK Музыки, Spotify, YouTube Music и SoundCloud.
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

### TinyASR

Automatic lyric timing uses the TinyASR music decoder and en-ru-uk / Silero models from
[mokaGram](https://github.com/mokagram/mokagram/tree/ab8706b744/Telegram/ThirdParty/tinyasr).
Based on mokaGram by @ecronx (https://t.me/ecronx). https://github.com/mokagram/mokagram

The vendored Rust crate retains its [GPL-3.0-or-later license](flutter_app/rust/vendor/tinyasr/LICENSE)
and [notice](flutter_app/rust/vendor/tinyasr/MOKAGRAM_NOTICE.md). The standalone release
profile was removed. Poly Music adds local decoding and alignment for untimed lyrics.
