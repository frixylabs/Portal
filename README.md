<p align="center"><img src="Assets/AppIcon.png" width="128" alt="Portal icon"></p>

<h1 align="center">Portal</h1>

<p align="center"><b>Your Mac on your iPhone and iPad: see it, control it, hear it.</b><br>
Low-latency screen streaming and remote control, encrypted end to end, with no servers and no accounts.</p>

<p align="center">
Swift · SwiftUI · ScreenCaptureKit · VideoToolbox (HEVC) · Network.framework (TLS-PSK) · Core Graphics events · StoreKit 2
</p>

---

Portal is two native apps that work together:

- **Portal Host**, a macOS menu-bar app that captures the screen and sound, encodes them in real time and carries out the input it receives.
- **Portal**, an iPhone and iPad app that shows the Mac's screen and turns touches, trackpad gestures and keyboard input into real mouse and keyboard events on the Mac.

The two talk directly to each other over the local network, or from anywhere through Tailscale. There is no cloud service in between, and nothing is collected.

## Features

- **Live screen at up to 120 fps** with hardware HEVC encoding, tuned for the lowest possible delay
- **Mac sound** streamed to the phone
- **Two control styles:** touch (tap where you want to click) or trackpad (relative pointer with acceleration)
- **iPad trackpad panel** that works like a MacBook trackpad: tap to click, two-finger scroll with momentum, pinch to zoom, three-finger swipes between desktops and to Mission Control, four-finger spread for Show Desktop
- **iPad Magic Keyboard, trackpad and mouse** support, with the Mac's pointer following the iPad's
- **Keyboard** in any language the device has (including Hebrew and Arabic), plus a key bar for ⌘ ⌥ ⌃ ⇧, Esc, Tab and the arrows
- **Privacy Curtain:** blacks out the Mac's own displays and locks its keyboard and trackpad, while the phone still sees and controls everything
- **Pick what to stream:** the whole screen, another display, or a single window
- **Quick actions:** volume, media keys, brightness, Spotlight, Mission Control, open any app, lock the Mac
- **Clipboard sync** and **file transfer** in both directions
- **Face ID lock** on the phone app, and a notification on the Mac whenever a phone connects
- **Free 5-minute sessions** with a one-time unlock (StoreKit 2)

## How it works

```mermaid
flowchart LR
    subgraph Mac["Portal Host (macOS)"]
        SCK["ScreenCaptureKit<br/>screen + audio"] --> VT["VideoToolbox<br/>HEVC, real time"]
        INJ["Input injector<br/>CGEvent"]
    end
    subgraph Phone["Portal (iOS / iPadOS)"]
        DEC["AVSampleBufferDisplayLayer<br/>decode + display"]
        GES["Gestures, trackpad,<br/>keyboard"]
        AUD["AVAudioEngine"]
    end
    VT -- "video + audio frames" --> DEC
    VT -.-> AUD
    GES -- "pointer, keys, gestures" --> INJ
    Mac <== "TCP + TLS 1.2 PSK<br/>Bonjour on Wi-Fi, Tailscale away" ==> Phone
```

### Keeping the delay low

- **Capture:** ScreenCaptureKit with a short frame queue, so frames are never more than a moment old.
- **Encode:** VideoToolbox HEVC in low-latency rate-control mode with frame reordering turned off, so every frame can be shown as soon as it arrives.
- **Back-pressure:** when the network falls behind, frames are dropped *before* encoding rather than queued, so delay never builds up.
- **Transport:** one TCP connection with Nagle's algorithm off and the interactive-video service class, plus peer-to-peer Wi-Fi when the devices are close.
- **Display:** decoded frames are shown immediately, without the player's usual buffering.

### Wire format

Every message is `[type: 1 byte][length: 4 bytes][payload]`. Video, audio and file chunks are binary. Everything else, such as pointer moves, keys, settings and window lists, is a small JSON-encoded Swift enum shared by both apps in the `PortalKit` package. File transfers are cut into 64 KB chunks so a large file never holds up the video.

### Security

- Pairing is a QR code shown on the Mac. It holds a random **256-bit key** that never leaves the two devices.
- Every connection uses **TLS 1.2 with that key as a pre-shared key**. Without it, nobody can finish the handshake, so nobody can see the screen or send input.
- The Mac stores the key in the Keychain. **New Key** on the Mac unpairs every phone at once.
- File browsing is limited to the Mac user's home folder, and paths that try to escape it are refused (covered by tests).
- Clipboard items that password managers mark as concealed are never sent.
- No analytics, no third-party code, no servers. The App Store privacy label is *Data Not Collected*.

### Interesting problems

- **A curtain the phone can't see.** The black curtain windows belong to Portal Host, which removes its own windows from the capture. That way the Mac's real screen is hidden while the stream stays clear.
- **Locking the Mac's keyboard but not Portal's.** A Core Graphics event tap drops every input event while the curtain is up, except events Portal itself posts. Those carry a private tag in the event's source data.
- **A MacBook trackpad on an iPad.** The trackpad panel reads raw touches instead of gesture recognizers, and a small state machine tells taps, scrolls, pinches, drags and multi-finger swipes apart the way macOS does. Pinch-to-zoom is sent to the Mac as a real trackpad magnify gesture.
- **Campus and hotel Wi-Fi.** Networks that block device-to-device traffic are detected, and the app falls back to the Mac's Tailscale address on its own.

## Project structure

```
Sources/
  PortalKit/       Shared: wire format, control messages, pairing link, TLS-PSK setup
  PortalHost/      macOS menu-bar app
    Streamer.swift         ScreenCaptureKit capture + VideoToolbox HEVC encoder
    Server.swift           Bonjour listener, sessions, clipboard, files
    InputInjector.swift    Pointer, scroll and keyboard events
    InputLock.swift        Event tap that locks local input under the curtain
    TrackpadGesture.swift  Trackpad magnify gestures
    MacServices.swift      Privacy Curtain, quick actions, files, clipboard
    PortalHostApp.swift    Menu bar UI, pairing QR, permissions
iOS/Portal/        iPhone and iPad app (SwiftUI + UIKit)
    Client.swift           Connection, route fallback, video and audio decode
    RemoteScreenView.swift Screen view, touch and pointer gestures, keyboard
    TrackpadView.swift     iPad MacBook-style trackpad
    Store.swift            Free sessions and one-time unlock
Tests/PortalTests/ Real TLS round trips on localhost, key rejection, file transfer, path safety
```

## Building it

You need Xcode 26 or later.

- **Mac:** run `./build.sh`. It builds Portal Host, signs it with your development certificate if you have one, and installs it in Applications.
- **iPhone and iPad:** open `iOS/Portal.xcodeproj`, choose your own team and bundle identifier under Signing & Capabilities, and run it on your device.
- **Tests:** `swift test`

## Using it

1. Open **Portal Host** on the Mac and allow **Screen Recording** and **Accessibility**.
2. Click the menu-bar icon, choose **Pair iPhone…**, and scan the QR code with Portal on the phone.
3. That's it. Turn the phone sideways for a bigger picture.

To use it away from home, install [Tailscale](https://tailscale.com/download) on both devices with the same account, then pair once more so the phone learns the Mac's Tailscale address.

| On the phone (trackpad mode, the default) | On the Mac |
|---|---|
| Slide one finger | Move the pointer |
| Tap | Click |
| Two-finger tap | Right-click |
| Two fingers up or down | Scroll |
| Hold until it buzzes, then slide | Drag |
| Pinch | Zoom the picture |

## Requirements

- Mac: macOS 15 or later, Apple silicon or Intel
- iPhone or iPad: iOS / iPadOS 26 or later

---

© Frixy Labs. All rights reserved.
