# Muse Gadget for iPhone

<img src="files/icon.png" width="120" alt="Muse Gadget icon">

[日本語](README.md)

Turn a spare iPhone into a dedicated conversation
gadget for your own Muse (Meta's personal AI agent) — without replacing
iOS. Press one big button, talk, and your Muse answers: a Charm-like
single-purpose device built around your own agent.

There is no official iOS version of the Gadget SDK, so this project
reimplements the Gadget protocol in Swift (BLE pairing, Noise encryption,
link connection), using the official documentation and the Linux Python
implementation as the specification. No SDK code is included.

## Features

- **Talk**: Press the big button and speak; your voice reaches your Muse
  and the reply comes back as text. Recording stops and sends
  automatically when you finish speaking
- **Show**: Take a photo and ask about it by voice; Muse answers about
  the picture (the question is transcribed on-device)
- **Avatar sync**: Your Muse's current avatar (still image and videos)
  syncs to the device and changes with the app's state (idle / listening /
  thinking / replying). The initial state is NOIMAGE; no personal assets
  are bundled
- **Setup guide**: On first launch, the app walks you through pairing
- **Japanese / English UI**

## Limitations

- Due to iOS restrictions, the connection stays alive only while the app
  is in the foreground
- Pairing requires a second phone running the Muse app (Developer Mode)
- With a free Personal Team signature, the app expires after 7 days
  (run it again from Xcode to revive it)
- Spoken replies (TTS) are an opt-in feature: on iOS 18 or later, they are enabled only when a reference voice clip named reply-reference.wav is bundled with the app (a one-time model download of about 1.46 GiB happens on first use). Without the clip, replies remain text only, as before
- The voice model for spoken replies is Irodori-TTS-v5-Small-MF by Aratako (model card: https://huggingface.co/Aratako/Irodori-TTS-v5-Small-MF); the Core ML build is downloaded from https://huggingface.co/AILogDev/Irodori-TTS-v5-Small-MF-CoreML. It is MIT-licensed with additional ethical-use terms (no cloning a real person's voice without consent, no use for misinformation). Synthesis uses the Corvelis/irodori-tts-coreml package (Apache-2.0)
- The wake-word feature is experimental and sealed off by default
  (`WakeFeature.isEnabled`); recognition is unreliable
- This app contains no Gadget SDK token. Each user enters a token
  issued for their own Muse account. Under the Gadget SDK Token Terms
  of Use, tokens are for personal, non-commercial use with your own
  account, and selling, publicly offering, or store-listing a device
  with a token embedded requires Meta's prior written permission. The
  app (code) itself is MIT-licensed

## Requirements

- An iPhone running iOS 17 or later (developed on iPhone SE 2nd gen)
- A second phone with the Muse app (for pairing)
- A Mac with Xcode (to build and install)
- A Muse account and a Gadget SDK token (issued at gadgets.muse.ai)

## Setup

See [files/SETUP.md](files/SETUP.md). The in-app setup guide, shown on
first launch, covers the same steps.

## How it works

```text
[this app] ──BLE──> [Muse app on your other phone]   (pairing only)
      │ WebSocket + Noise encryption
      ▼
[Muse servers] ──relay──> [your Muse]
```

Protocol details are in [files/PROTOCOL.md](files/PROTOCOL.md), design
background in [files/DESIGN.md](files/DESIGN.md), and the plan in
[files/ROADMAP.md](files/ROADMAP.md).

## Layout

- `app/` — Xcode project (SwiftUI, iOS 17+)
  - `app/App/` — the app itself (UI, BLE pairing, Noise, link, chat)
  - `app/tools/` — verification harnesses (official test vectors, etc.)
- `files/` — documents (SETUP / DESIGN / PROTOCOL / BUILD / ROADMAP)

## Status

Version 0.1, a personal project. Verified on a real device (iPhone SE
2nd generation, iOS 26.2): pairing, voice conversation, avatar sync, and
camera questions.

## License

MIT License (see the LICENSE file).
