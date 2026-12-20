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

- **Talk**: Press and hold the big button and speak; releasing it sends
  your voice to your Muse, and the reply is shown as text and read
  aloud (can be turned off in settings). Slide your finger away while
  holding to cancel instead
- **Show**: Take a photo and ask about it by voice; Muse answers about
  the picture (the question is transcribed on-device)
- **Avatar sync**: Your Muse's current avatar (still image and videos)
  syncs to the device and changes with the app's state (idle / listening /
  thinking / replying). The initial state is NOIMAGE; no personal assets
  are bundled
- **On-device read-aloud**: Bundles chibi-tts + chibi-yomi (Simulacra,
  Apache-2.0, about 10 MB total). Settings offer three modes: server
  voice (your account voice), all on-device chibi, or server-first
  with chibi only when no server audio exists — the last mode also
  reads proactive messages and briefings aloud in an on-device voice
  (mio / yamato)
- **Pushed display**: Muse can show a text or image card on the home
  screen with `display.text` / `display.draw_url`
  (`display.show_animation` clears it)
- **Setup guide**: On first launch, the app walks you through pairing
- **Japanese / English UI**

## Limitations

- Due to iOS restrictions, the connection stays alive only while the app
  is in the foreground
- Pairing requires a second phone running the Muse app (Developer Mode)
- With a free Personal Team signature, the app expires after 7 days
  (run it again from Xcode to revive it)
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

## Documents

To have your own Muse work from this repository, point it at
[AGENTS.md](AGENTS.md): it maps each kind of request to the right
guide and lists the ground rules (no secrets in chat, approval before
anything external, and so on).

For humans, most documents are in Japanese; this is the reading order
by purpose.

- Getting started: [files/SETUP.md](files/SETUP.md) (setup),
  [files/BUILD.md](files/BUILD.md) (building)
- Checking status: [files/DIAGNOSTICS.md](files/DIAGNOSTICS.md)
  (the in-app connection view), [files/DASHBOARD.md](files/DASHBOARD.md)
  (building a Muse-side status dashboard: the `device.health` command
  shape and a recipe for having your own Muse build it)
- Proactive messages: [files/PUSH.md](files/PUSH.md)
  (instructions for streaming scheduled updates to the gadget)
- Going deeper: [files/PROTOCOL.md](files/PROTOCOL.md) (protocol),
  [files/GADGET_API.md](files/GADGET_API.md) (Gadget API survey),
  [files/DESIGN.md](files/DESIGN.md) (design),
  [files/ROADMAP.md](files/ROADMAP.md) (roadmap)

## Layout

- `app/` — Xcode project (SwiftUI, iOS 17+)
  - `app/App/` — the app itself (UI, BLE pairing, Noise, link, chat)
  - `app/tools/` — verification harnesses (official test vectors, etc.)
- `files/` — documents (see "Documents" above)

## Status

Version 0.1, a personal project. Verified on a real device (iPhone SE
2nd generation, iOS 26.2): pairing, voice conversation, avatar sync, and
camera questions.

## License

The code of this app is under the MIT License (see the LICENSE file).

Bundled third-party components remain under their own licenses.

### chibi-tts / chibi-yomi / chibi-runtime (on-device speech)

- License: Apache License 2.0 (see the bundled `app/chibi/LICENSE`)
- Copyright: Simulacra Inc.
- Projects:
  - chibi-tts: https://github.com/simulacra-inc/chibi-tts
  - chibi-yomi: https://github.com/simulacra-inc/chibi-yomi
  - chibi-runtime: https://github.com/simulacra-inc/chibi-runtime
  - Article: https://nyosegawa.com/posts/chibi-tts-and-chibi-yomi/
- Bundled under `app/chibi/`:
  - chibi-runtime 0.2.0 JavaScript and WebAssembly (SIMD build)
  - Model weights (int4) for chibi-tts and chibi-yomi, taken from
    simulacra-inc/chibi-tts and simulacra-inc/chibi-yomi on
    Hugging Face at pinned revisions
  - The English word dictionary `words.tsv`
- Both the code and the model weights are published under
  Apache-2.0, which permits commercial use and redistribution.
  When redistributing, follow the Apache-2.0 terms (keep the
  license text and copyright notices)

### Other

- The Muse Gadget protocol was reimplemented in Swift from the
  official documentation and the public Linux SDK implementation.
  No SDK code is included in this app
- For the Gadget SDK token terms, see the limitations section above
