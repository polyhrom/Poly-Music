# Security & Privacy Policy — Poly Music

## Transparency

Poly Music publishes its complete **client source code** (`flutter_app/` and `crates/`) so users and security researchers can verify exactly what the application does on Android, Windows, and Linux.

### Network Destinations

The client communicates only with the following services:

| Destination | Purpose | Required? |
|---|---|---|
| `music.polyhrome.online` | Optional account login, library sync, Smart Wave, shared rooms, curated album catalog, and OTA update checks | Optional (local playback & search work standalone) |
| `soundcloud.com` / `api-v2.soundcloud.com` | Track search and audio streaming | Only when using SoundCloud |
| `youtube.com` / `music.youtube.com` / `googlevideo.com` | Track search and audio streaming | Only when using YouTube Music |
| `bandcamp.com` | Track search and audio streaming | Only when using Bandcamp |
| `api.deezer.com` / `itunes.apple.com` | Public album tracklists and cover art metadata | Only when viewing albums / artist discographies |
| `lrclib.net` / `genius.com` | Song lyrics lookup | Only when opening lyrics |
| `open.spotify.com` / `api.music.yandex.net` | Reading public playlist track names | Only when user explicitly imports a playlist link |

### Local Storage & Data

- All downloaded tracks, playlists, favorites, and settings are stored locally on your device.
- Auth tokens are stored in platform secure storage (`flutter_secure_storage`).
- The local audio proxy listens strictly on `127.0.0.1` (loopback only) with a per-launch random 128-bit session token (`PROXY_TOKEN`).

### Official Release Hardening

Official binaries distributed via `music.polyhrome.online` and GitHub Releases are compiled from this client codebase using:

- Flutter Dart AOT obfuscation (`--obfuscate --split-debug-info`)
- Stripped Rust native libraries (`strip = "symbols"`, `lto = "thin"`, `--remap-path-prefix`)
- Signed Android APKs (verified via release signing key)

## Reporting a Vulnerability

If you discover a security issue in Poly Music (client or backend), please do **not** open a public issue with exploit details. Instead:

- Use **GitHub Security Advisories** (Private Vulnerability Reporting) in this repository, or
- Contact the author directly via in-app Feedback or Telegram.

We review all security reports promptly and credit reporters who wish to be acknowledged.
