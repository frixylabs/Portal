<p align="center"><img src="Assets/AppIcon.png" width="128" alt="Portal icon"></p>

<h1 align="center">Portal</h1>

<p align="center">Your Mac on your iPhone: see it, control it, hear it. Fast, private, and only between your own devices.</p>

---

## What you need

- A Mac with **macOS 15** or later
- An iPhone with **iOS 26** or later
- Both on the same Wi-Fi for the first setup

## 1. Set up your Mac

1. Download **Portal Host** from the [Releases](../../releases/latest) page and unzip it.
2. Drag **Portal Host** into your **Applications** folder and open it. A small iPhone icon appears in your menu bar.
3. macOS asks for two permissions. Allow both:
   - **Screen Recording**, so your iPhone can see the screen
   - **Accessibility**, so your iPhone can move the mouse and type
4. Quit and reopen Portal Host once, so the Screen Recording permission takes effect.
5. Click the menu-bar icon and turn on **Open at Login**.

## 2. Set up your iPhone

1. Install **TestFlight** from the App Store.
2. Open the Portal **TestFlight invite link** you were sent and tap **Install**.

## 3. Pair them (once)

1. On the Mac, click the menu-bar icon and choose **Pair iPhone…**. A QR code appears.
2. On the iPhone, open **Portal** and tap **Scan Pairing Code**.

That's it. Your Mac's screen appears on your iPhone. Turn the phone sideways for a bigger picture.

> The QR code is your private key. Don't share it or post a photo of it. If you ever lose your phone, click **New Key (unpair all)** on the Mac.

## Using Portal

| On the iPhone | On the Mac |
|---|---|
| Slide one finger | Moves the pointer |
| Tap | Click (tap twice to double-click) |
| Two-finger tap | Right-click |
| Two fingers up or down | Scroll |
| Hold until it buzzes, then slide | Drag (select text, move windows) |
| Pinch | Zoom in on the picture |

The buttons at the top of the screen:

- **⚡ Quick Actions:** volume, play/pause, brightness, Spotlight, open any app, lock the Mac, the **Privacy Curtain** (blacks out the Mac's own screen and locks its keyboard and trackpad while you use it; it lifts as soon as you disconnect), and sending photos and files.
- **Show:** show the whole screen, another display, or just one window.
- **Keyboard:** type on the Mac. The extra row has ⌘ ⌥ ⌃ ⇧, Esc, Tab and the arrow keys.
- **Settings:** picture quality, 60 or 120 fps, sound, Face ID lock.

Anything you copy on the Mac lands on your iPhone's clipboard. Files you send from the iPhone arrive in **Downloads › From iPhone**.

## Using it away from home

Portal works on any network with the free app **[Tailscale](https://tailscale.com/download)**:

1. Install Tailscale on your Mac and your iPhone and sign in to **the same account** on both.
2. Leave Tailscale running on the Mac.
3. When you're away, switch Tailscale on in the iPhone app, then open Portal. It connects on its own.

If you use another VPN on your iPhone, switch it off while you use Portal; iPhones only run one VPN at a time.

## Good to know

- Your Mac has to be **awake**. To keep it reachable, plug it in and, in **System Settings › Battery › Options**, turn on *Prevent automatic sleeping on power adapter when the display is off*.
- If your Mac is locked, you may not be able to type its password from the iPhone. Leave it unlocked while you're away.
- Portal has no servers or accounts. Your iPhone talks to your Mac directly, encrypted with the key from the QR code. (Away from home, Tailscale sometimes passes the already-encrypted connection through one of its relays.)

## Troubleshooting

| Problem | Fix |
|---|---|
| "Couldn't find your Mac" | Make sure Portal Host is running and both devices are on the same Wi-Fi, or that Tailscale is on. |
| Black picture | Check that Portal Host has **Screen Recording** permission, then quit and reopen it. |
| You can see the Mac but can't click | Give Portal Host **Accessibility** permission in System Settings › Privacy & Security. |
| "The Mac rejected the key" | Pair again: **Pair iPhone…** on the Mac, then scan the code. |
| Laggy picture | In Settings, choose **Fast** quality. |

## Building it yourself

You need Xcode 26 or later.

- **Mac:** run `./build.sh`. It builds Portal Host and installs it in Applications.
- **iPhone:** open `iOS/Portal.xcodeproj`. Under Signing & Capabilities, pick your own team and change the bundle identifier to one of your own, then run it on your iPhone.
