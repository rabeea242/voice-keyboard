# كيبورد الصوت — Voice Keyboard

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
  background audio session alive and the keyboard commands it via Darwin
  notifications + App Group shared state. First 🎙️ tap opens the app and
  starts recording; return to WhatsApp, speak, tap 🎙️ again to stop and the
  text is inserted at the cursor. The session stays armed for 15 minutes.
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

## التثبيت / Installing (SideStore)

1. Download the IPA artifact from the GitHub Actions run.
2. Install [SideStore](https://sidestore.io) and sign in with a free Apple ID.
3. In SideStore, install the IPA. Enable the keyboard in
   Settings → General → Keyboard → Keyboards → Add "كيبورد الصوت", then turn
   on **Allow Full Access** (needed for App Group sharing with the app).
4. Open the app once and allow microphone access.

### حدود معروفة / Known limitations

- **7-day re-signing**: free Apple ID sideloading expires every 7 days;
  SideStore can refresh over Wi-Fi with its local VPN.
- First 🎙️ tap of a session opens the app briefly (iOS restriction; every
  voice keyboard on iPhone works this way).
- The keyboard cannot read incoming WhatsApp voice notes — use WhatsApp's
  built-in transcripts for those.
- Enhance only sees text before the cursor (`documentContextBeforeInput` is
  limited by iOS), so very long messages are cleaned partially.
- Dictation capped at 5 minutes per recording; session auto-ends after
  15 minutes idle to save battery. The orange mic indicator shows while the
  session is armed.
- App Groups under free provisioning: SideStore re-signs the app; if the
  App Group entitlement is stripped, app↔keyboard sharing will not work and
  a paid developer account or TestFlight would be needed. Untested until the
  first device install.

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
