# HAMS — Voice Keyboard

كيبورد آيفون عربي مجاني ومحلي بالكامل: زر 🎙️ يحوّل صوتك لنص داخل واتساب
(وأي تطبيق)، وزر ✨ ينظّف النص. بدون إنترنت، بدون اشتراك، بدون حساب.

A free, fully on-device Arabic voice keyboard for iPhone: 🎙️ dictates into
WhatsApp (or any app), ✨ cleans up the text. No internet, no subscription,
no account.

## كيف يعمل / How it works

- **النسخ الصوتي** بمحرك [tinyasr](https://github.com/dkaraush/tinyasr)
  مفتوح المصدر من تليغرام، مع نموذجه العربي (~30MB). جُرّب على صوت شامي
  حقيقي وكانت الدقة عالية، ونسخ 67 ثانية في ~3 ثوانٍ.
- Transcription uses Telegram's open-source **tinyasr** engine and its Arabic
  model (~30 MB), tested on real Levantine (Shami) speech with high accuracy.
- iOS keyboard extensions cannot use the microphone, so the main app keeps a
  background audio session alive and the keyboard commands it over a
  localhost (127.0.0.1) socket, with Darwin notifications + App Group state
  as a fallback — free re-signing can strip the App Group entitlement, the
  loopback socket needs no entitlement and never leaves the device.
  Default mode is per-dictation: tap 🎙️ in WhatsApp, the app opens briefly
  and returns you automatically while recording, speak (live partial text
  in the panel), tap ⏹, the text is inserted at the cursor and the
  mic/session closes. An in-app setting switches to a long pre-armed
  session (up to 4 hours, renewed on every dictation) for dictating
  without the brief app open.
- The live preview glass box **expands with the dictated text** (multi-line,
  Telegram-style, spring-animated) up to a capped height, then scrolls
  internally keeping the latest words visible; it shrinks back after the
  text is inserted or recording is cancelled.
- **✨ Ai Enhance (0.3.4)** restructures the dictated idea with an
  on-device LLM (Qwen2.5-3B-Instruct Q4_K_M GGUF, ~2.1 GB, downloaded
  once in the app, then fully offline via llama.cpp in the main app):
  logical reordering, clarification, misheard-word correction from
  sentence/idea context, self-corrections removed, Levantine dialect
  preserved (شو stays شو). Without the model — or if it fails — the
  deterministic rule-based layer runs and the status says so.

- **Orange-dot tradeoff (0.4.6):** the recording engine is never paused
  between dictations (background resume throws `what` 2003329396);
  tap is removed and input disconnected, samples captured only while
  dictating. iOS may still show the orange mic dot during the 30-minute
  session window — inherent to the Background Audio architecture.

## البناء بدون ماك / Building without a Mac

The GitHub Actions workflow (`.github/workflows/build.yml`) does everything on
a macOS runner: installs XcodeGen, builds `libtinyasr.a` for arm64 iOS from
source (`Scripts/build-tinyasr.sh`), downloads the Arabic model + Silero VAD
from Hugging Face (`Scripts/download-models.sh`), generates the Xcode project
from `project.yml`, builds unsigned, and uploads `VoiceKeyboard-unsigned.ipa`
as an artifact.

## التثبيت / Installing (iloader)

1. Download the IPA artifact from the GitHub Actions run (sign in to GitHub,
   open the run, Artifacts → `VoiceKeyboard-unsigned-ipa`, unzip).
2. On Windows, install iTunes (iPhone drivers) and
   [iloader](https://github.com/nab138/iloader/releases); connect the iPhone
   by cable, Trust the computer, sign in to iloader with a free Apple ID
   used only for signing (never in iPhone Settings), and **Import IPA**.
3. On the iPhone: Settings → General → VPN & Device Management → Trust the
   signing account; enable Developer Mode if asked. Enable the keyboard in
   Settings → General → Keyboard → Keyboards → Add "HAMS", then turn
   on **Allow Full Access** (needed for the keyboard to talk to the app).
4. In WhatsApp, switch to the HAMS keyboard and tap 🎙️; allow microphone
   access when the app asks. It returns you to WhatsApp while recording.

### حدود معروفة / Known limitations

- **7-day re-signing**: free Apple ID sideloading expires every 7 days;
  re-import the IPA with iloader over the cable to refresh. (LocalDevVPN,
  which SideStore relied on for on-device refresh, was removed from the
  App Store in December 2026.)
- In per-dictation mode each 🎙️ tap opens the app briefly (iOS
  restriction; every voice keyboard on iPhone works this way), returns to
  WhatsApp by itself while recording, and closes the mic after inserting.
  Long-session mode avoids the brief open at the cost of the orange mic
  indicator staying on.
- The keyboard cannot read incoming WhatsApp voice notes — use WhatsApp's
  built-in transcripts for those.
- Enhance only sees text before the cursor (`documentContextBeforeInput` is
  limited by iOS), so very long messages are cleaned partially.
- Dictation capped at 5 minutes per recording. Per-dictation mode (default)
  closes the mic after each result; long-session mode keeps it armed up to
  4 hours with the orange indicator on and extra battery use.
- App Groups under free provisioning can be stripped by re-signing (the
  first device test showed the keyboard never saw shared state), so
  app↔keyboard communication now runs over a 127.0.0.1 socket instead,
  with App Group state only as a fallback.

## خارطة الطريق / Roadmap

- **Enhance LLM quality**: 3B shipped in 0.3.4 after local tests showed
  1.5B mostly copied the input and failed misheard-word correction,
  while 3B corrected it from context. Note Qwen2.5-3B uses the Qwen
  license (not Apache-2.0).
- Streaming partial results on the keyboard while speaking.
- English model pack + language toggle.
- Share extension to transcribe incoming voice notes.

## الرخصة / License

GPL-3.0 (see `LICENSE`), because tinyasr and its models are GPL-3.0-or-later.
This app is open source; if you distribute it, keep it that way.

- **0.3.5** crash-on-launch fix: CPU-only llama (no Metal/BLAS), lazy LLM/model init, delayed auto-activation, crash-loop safe mode.

<!-- build retrigger 2026-12-27 -->

<!-- retrigger 0.3.8 build: macOS runner capacity -->

<!-- retrigger 0.3.9 build: macOS runner capacity -->


## 0.4.7 notes (2026-12-27)
- Session works in all apps with no exit; orange dot during the active
  session window is the known Background Audio trade-off (mic samples
  are only captured while dictating).
- Enhance speed: Metal GPU cannot run while HAMS is backgrounded in
  the chat app, so speed is CPU-side — Fast Qwen2.5-1.5B model option
  (default), cached system-prompt KV prefix, model warmed on Activate,
  shorter prompt, greedy decoding, instant deterministic result first
  with smart refine replacing it.
- Keyboard keys matched to Apple metrics (height 46, row gap 11,
  gap 6, radius 8.5, Arabic 27pt / Latin 24pt).
- WKWebView getUserMedia in-keyboard capture (stephancill/
  ios-keyboard-dictation) evaluated as experiment only: it could remove
  the session/orange dot, but it is an unofficial workaround Apple may
  break; the working session architecture stays the default until a
  separate experiment proves it on-device.

## 0.4.8 notes (2026-12-27) — WKWebView experiment
Experimental in-keyboard capture behind the flask toggle in the keyboard
top row (OFF by default; session architecture remains fallback/default,
0.4.7 is the rollback). Technique from
stephancill/ios-keyboard-dictation (MIT): hidden 1x1 WKWebView,
getUserMedia in WebKit's processes, 16kHz Int16 PCM chunks to native,
heartbeat dead-man's switch. HAMS routes chunks over the loopback
socket to the main app's tinyasr (model stays out of the keyboard's
tight memory limit); the app never opens its own mic or arms
keep-alive in this mode. Risks: unofficial workaround Apple may break
in any iOS update; keyboard memory/jetsam; mic permission prompt
behaviour in extension. Test: install over old, open HAMS once (no
Activate), WhatsApp keyboard, tap flask (orange), dictate, check
orange dot only while recording and no session needed; flask off =
proven session mode.

<!-- build retrigger 2026-12-28 -->
<!-- retrigger 0.4.21 build -->

<!-- build 0.4.24 final -->

<!-- build 0.4.24 retry -->

<!-- build 0.4.26 -->

<!-- build 0.4.26 retry 2 -->

<!-- stable tag retry -->

<!-- build 0.4.28 final -->

<!-- build 0.4.28 retry 2 -->

<!-- 0.4.33 build retrigger (runner queue) -->
