# RUSTECH Face (iOS) — Phase 1 + 2B

iOS port ng RUSTECH_APP_ESP32 para gawing "mukha" ng robot ang iPhone 8.
Naka-build sa GitHub Actions (walang Mac), unsigned `.ipa`, i-sideload gamit ang Sideloadly.

## Ano ang laman (Phase 1)
- RoboEyes (cyan na mata: kumukurap, lumilingon, happy / angry / searching) — port ng RoboEyesView.kt
- Front camera + Apple Vision face detection -> face tracking: LEFT / RIGHT / FORWARD / BACKWARD / STOP + servo (parehong logic at thresholds ng Android)
- ESP32 HTTP: `/command?dir=X&servo=N`, `/ping`, `dir=PLAY&track=N` (DFPlayer)
- Custom voice commands (CommandStore): "||" variants, pinakamahabang trigger ang panalo, may mga default galing sa Android, kasama ang `dfplayer play N`
- Voice input: Apple Speech (fil-PH, fallback en-PH / en-US)
- TTS: ElevenLabs na may fallback sa lokal na iOS TTS
- Voice Log, Settings (IP, ElevenLabs key / voice ID, thresholds, flip L/R, flip servo, ipakita ang camera)

## Phase 2B — Buong ESP32 protocol (kasama na)
- **Heartbeat / estado**: `/ping` kada 1s; sinusuri ang `PONG|<STATE>[|PIT=L]` (`MOVING`, `SLEEPING_*`, atbp.) at ang sleep state ng ESP32.
- **Auto-hanap ng robot**: kapag ~8 beses walang sagot, ini-scan ang local subnet (48 sabay, `/ping` -> `PONG` lang ang tinatanggap). Kung isa lang ang nakita, awtomatikong napapalitan ang IP; may backoff na 60s -> 600s.
- **PIT sensor (butas/bangin)**: hiwalay na 400ms poll; rising-edge lang ang nagti-trigger; servo 15 (tingin sa baba), alert eyes, sasabihin ang `pitPhrase` (o DFPlayer track kapag OFF ang app TTS), tapos babalik sa mukha pagkatapos ng >=3.5s at ng pagsasalita. May 6s cooldown at 9s safety window kung saan hindi makikialam ang face tracking.
- **Mga command**: `SAY&track`, `SHAKE&ms`, `SERVO&servo`, `WAKE`, `SLEEP_ON` / `SLEEP_OFF`, `NAV_LEFT` / `NAV_RIGHT` / `NAV_BACK` / `NAV_CLEAR` (+ servo), `VOICE_TEST`.
- **Boses sa robot speaker (TCP 8765)**: ElevenLabs MP3 (may disk cache) o lokal na iOS TTS -> 22050 Hz mono s16le -> `RVOX` header; hinihintay ang `'K'` at `'D'`. Kung hindi maabot ang ESP32, babalik muna sa boses ng phone (30s block bago subukan ulit).
- **Settings**: Test Ping na may estado, "Hanapin ang robot sa WiFi" (tappable results), auto-find toggle, PIT settings, robot-voice toggle, test PCM / VOICE_TEST, at mga test button ng SAY / SHAKE / SERVO / WAKE / SLEEP / NAV.

## Tumpak na Tagalog (Groq Whisper o Gemini)
- Walang Filipino (`fil-PH`) na speech recognizer ang iPhone, kaya kapag lokal lang ang Apple Speech ay English ang pag-intindi nito sa Tagalog (kaya mali-mali ang naririnig).
- Sa **Settings > Boses**, pumili ng **Speech engine**:
  - **Groq Whisper** - libreng key sa <https://console.groq.com> (`gsk_...`), `whisper-large-v3` (tumpak) o `turbo` (mabilis).
  - **Gemini** - libreng key sa <https://aistudio.google.com/apikey> (`AIza...`), `gemini-2.5-flash` (may fallback sa `gemini-2.0-flash`). Ito ang alternatibo kapag hindi gumana ang Groq.
- I-paste ang key, siguraduhing ON ang **"Tumpak na Tagalog (cloud speech)"**, tapos **"I-restart ang mic"**. Dapat lumabas: `Mic: nakikinig (Gemini, tl)` o `(Groq Whisper, tl)`.
- May filter laban sa "hallucinations" (`thank you for watching`, atbp.) at sinusuri ang `no_speech_prob` / `avg_logprob` / `compression_ratio` (Groq) o block reason (Gemini).
- Kailangan ng internet. Habang nakakabit sa SoftAP ng ESP32, gamitin ang **Cellular Data**.
- Walang bayad ang free tier ng dalawa; walang credit card na kailangan.

## Import / Export ng Settings
- **Settings > Backup ng Settings**: kayang i-import ang **eksaktong `.json` na gine-export ng Android app** (`rustech-settings` v1) - ESP32 IP, boses, ElevenLabs/Groq, face ratios, PIT, flip, camera, at lahat ng voice commands.
- May export din pabalik sa Android. Opsyonal ang pagsama ng API keys ("Isama ang secrets"); huwag ipamigay ang file kapag kasama ito.
- Hindi kasama: Gemini/AI, Smart Home/Tuya/IR, Face data, Android-only settings, at ang `expression` ng commands.

## Hindi pa kasama (Phase 2C / 2D)
Face enroll/recognition + greeting tracks, YOLO / Camera Nav (obstacle), Gemini, head scan, take-a-picture, Vosk offline.

## Paano i-build
1. Gumawa ng bagong GitHub repo (hal. `RUSTECH_APP_IOS`). Public para libre ang macOS minutes.
2. I-upload ang LAHAT ng laman ng zip na ito, kasama ang `.github/workflows/build-ios.yml`, sa `main` branch.
3. GitHub > Actions > "Build iOS (unsigned IPA)" > Run workflow (o automatic sa push).
4. Pag green na, i-download ang artifact `RustechFace-unsigned-ipa` (zip na may `RustechFace-unsigned.ipa`).
5. Kung may error: i-download ang artifact `build-log` at ipadala sa akin.

## Paano i-install sa iPhone 8
1. Sideloadly (Windows: iTunes at iCloud galing mismo sa apple.com).
2. Isaksak ang iPhone, i-drag ang `.ipa` sa Sideloadly, ilagay ang Apple ID, Start.
3. iPhone: Settings > General > VPN & Device Management > i-trust ang Apple ID mo.
4. iOS 16: Settings > Privacy & Security > Developer Mode > On (restart).
5. 7 days ang bisa — i-refresh gamit ang Sideloadly (o AltStore).

## Unang takbo
1. I-allow: Camera, Microphone, Speech Recognition, Local Network.
2. Connect ang iPhone sa WiFi ng ESP32 (SoftAP). Kapag tinanong "Use Without Internet Connection?" piliin ang **Use Without Internet**. Naka-ON ang Cellular Data para sa speech at ElevenLabs.
3. Gear icon (kanang-taas) > IP `192.168.4.1` > **Test Ping**.
4. Kung baliktad ang liko ng robot: i-toggle ang "Baliktad ang kaliwa/kanan". Kung baliktad ang tingin pataas/pababa: "Baliktad ang taas/baba".
5. ElevenLabs API key at voice ID: ilagay sa Settings > Boses (hindi ito naka-hardcode sa app).
