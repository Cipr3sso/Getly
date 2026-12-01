# Getly for iOS (SwiftUI + WKWebView Browser & Sniffer)

Versione nativa iOS 17+ di **Getly**, isolata nella cartella `ios/` con progetto **SwiftPM + `xtool`** pronto per generare `Getly.ipa` non firmato (da firmare col tuo certificato esterno).

## Funzionalità principali
- **Browser integrato (`WKWebView`)**: multi-tab, barra compatta in basso, modalità Desktop/Mobile, Start Page con ricerca e link rapidi.
- **Sniffer 3-livelli (`↓ N`)**:
  - `WKUserScript` at document-start su `fetch()`, `XMLHttpRequest`, `HTMLMediaElement.play()`, `<video>/<audio>/<source>`, `<a download>`, immagini grandi e `MutationObserver`.
  - `WKNavigationDelegate` per intercettare download diretti (`Content-Disposition: attachment` o MIME `video/*`, `audio/*`, `.pdf`, `.zip`, ecc.).
  - Cattura automatica di **Cookie**, **Referer** e **User-Agent** della sessione corrente per download protetti da login.
- **Bottom Sheet Sniffer (`.sheet`)**: divisa per *Video*, *Audio*, *File*, *Immagini* (selezione singola o *Scarica tutte*) e *Pagina / PDF* (`webView.pdf()` vettoriale + estrazione testo pulito in `.md`).
- **Motore di download resiliente nativo Swift**:
  - Multi-connessione HTTP `Range` parallela (1–8 connessioni) con gestione HTTP 429 (`Retry-After` + backoff esponenziale con jitter) e ripresa parziale.
  - `URLSessionConfiguration.background` per continuare i download anche a schermo spento.
  - Parser ed estrattore nativo **HLS `.m3u8`** (scelta qualità dalla Master Playlist e scaricamento segmenti concurrent).
  - File salvati automaticamente nell'app **File** di iOS in **Su iPhone → Getly → GetlyDownloads**, con anteprima **QuickLook**, **Condividi** e **Salva in Foto**.
- **Personalizzazione & Lingua**: 6 palette colori (*Oceano, Indaco, Smeraldo, Ambra, Rosa, Sistema*), tema Sistema/Scuro/Chiaro e cambio lingua **IT / EN** istantaneo.

---

## Compilazione `.ipa` (2 strade disponibili)

### Opzione A — GitHub Actions (macOS cloud, 0 installazioni sul PC)
Il workflow [`.github/workflows/build-ios-ipa.yml`](../.github/workflows/build-ios-ipa.yml) compila automaticamente in cloud su `macos-latest`:
1. Fai push su GitHub (oppure avvia manualmente **Actions → Build Getly iOS (.ipa) → Run workflow**).
2. Scarica l'artifact **`Getly-iOS-unsigned-ipa`** contenente `Getly.ipa` pronto per essere firmato col tuo certificato.

### Opzione B — Locale da Windows con WSL2 + `xtool`
1. Apri Ubuntu WSL2 ed esegui:
   ```bash
   bash /mnt/c/Users/carlo/Documents/antigravity/resilient-heisenberg/ios/scripts/setup-wsl-xtool.sh
   ```
2. Scarica `Xcode.xip` dal portale Apple Developer ed estrai l'SDK iOS una sola volta:
   ```bash
   xtool sdk install /mnt/c/Users/carlo/Downloads/Xcode_*.xip
   ```
3. Genera `ios/xtool/Getly.ipa` non firmato (non serve alcun Apple ID in `xtool`):
   ```bash
   cd /mnt/c/Users/carlo/Documents/antigravity/resilient-heisenberg/ios
   xtool dev build -c release --ipa
   ```

---

## Firma e installazione su iPhone
Una volta ottenuto `Getly.ipa` (non firmato):
- **Da iPhone**: aprilo e firmalo con **Feather**, **ESign** o **KSign** usando il tuo certificato `.p12` + `.mobileprovision`.
- **Da PC / CLI**: usa **Sideloadly** oppure `zsign -k cert.p12 -p password -m profile.mobileprovision -o Getly_signed.ipa Getly.ipa`.
