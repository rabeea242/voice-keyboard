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
- **✨ Enhance v1 is honest rule-based cleanup** (punctuation spacing, filler
  removal, repeated-word collapse, a few known mishearings) — it is *not* an
  AI model yet. It sits behind a `TextEnhancer` protocol for v2.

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

- **v2 Enhance with a local LLM**: Qwen2.5-1.5B-Instruct GGUF Q4_K_M is
  ~1.0 GB and designed for on-device llama.cpp inference; Qwen2.5-3B Q4 is
  ~2 GB / ~4 GB RAM, feasible on iPhone 16 Pro Max (8 GB) but must run in
  the main app (keyboard extensions have a ~50 MB memory limit), so Enhance
  would round-trip through the App Group like dictation does. Arabic quality
  at 1.5B is modest — test on Shami cleanup prompts before committing; 3B is
  the quality pick if latency/heat allow. Note Qwen2.5-3B uses the Qwen
  license (not Apache-2.0); 1.5B is Apache-2.0.
- Streaming partial results on the keyboard while speaking.
- English model pack + language toggle.
- Share extension to transcribe incoming voice notes.

## الرخصة / License

GPL-3.0 (see `LICENSE`), because tinyasr and its models are GPL-3.0-or-later.
This app is open source; if you distribute it, keep it that way.
