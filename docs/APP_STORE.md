# PencilPad for iPad: App Store submission pack

Free, iPad only, iPadOS 17 or later. Bundle id `com.dhrlabs.pencilpad.ipad`, team `V6B57939MJ`, version 0.1.0 build 1 (set `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `ios/PencilPad.xcodeproj` before each upload).

## 1. Listing

**Name** (30 max): `PencilPad`. If Apple says it is taken: `PencilPad: Mac Pen Tablet` (25).

**Subtitle** (30 max): `Pen tablet for your Mac` (23)

**Category**: Productivity. Secondary: Graphics & Design.

**Promotional text** (170 max):
> Turn your iPad and Apple Pencil into a pen tablet for your Mac. Draw, mark up any window, and share a clean board in a video call.

**Keywords** (100 max, comma-separated, no spaces):
```
pen tablet,apple pencil,wacom,whiteboard,annotate,draw,mac,sidecar,stylus,markup,teams,board
```

**Description** (4000 max):
```
PencilPad turns your iPad and Apple Pencil into a pen tablet for your Mac. It needs the free PencilPad Mac app, which runs in the menu bar.

MOUSE MODE
The Pencil drives the Mac cursor on the screen or the window you pick. Touch lightly to aim, press to click. Pressure and tilt go to apps that use them. Pinch to zoom into part of the screen. Fingers and palms never click.

SHOW
See the Mac window or screen live on the iPad while you draw on it.

ANNOTATE
Mark up a Mac window in red. The marks appear on the Mac, so a projector or a shared screen shows them, and on the iPad. Save a PNG of the window with its marks, or tap Next page to save and start clean.

BOARD
Draw on a clean board that shows in its own Mac window, made for sharing in a video call. Pen, marker, eraser, shapes, text, sticky notes, pasted pictures, four backgrounds, undo and redo. Next page keeps the page and gives you a fresh one. Save all writes every page to a Mac folder as PNGs and one PDF.

PRIVATE AND LOCAL
PencilPad finds your Mac by name, on shared Wi-Fi or over Apple's direct link with no shared network. Nothing goes to the internet, and there are no accounts, ads, or tracking.

Needs: an Apple Pencil, a Mac with the PencilPad app (macOS 15 or later, free from github.com/DHRlabs/pencil-pad), and a supported iPad. The Board also opens without a Mac so you can try it.
```

**What's New** (0.1.0):
```
The first release of PencilPad for iPad.
```

**Support URL**: https://github.com/DHRlabs/pencil-pad
**Marketing URL**: https://github.com/DHRlabs/pencil-pad
**Privacy Policy URL**: https://github.com/DHRlabs/pencil-pad/blob/main/docs/PRIVACY.md
**Copyright**: set by the owner.

## 2. Price and age

Price: Free, no in-app purchases, no subscriptions. Age rating: 4+ (answer No to every content question).

## 3. App Privacy

Data Not Collected. The app has no analytics or third-party code. `ios/PencilPad/PrivacyInfo.xcprivacy` declares no tracking, no collected data types, and two required-reason APIs: UserDefaults (CA92.1) and system uptime (35F9.1, elapsed time).

Export compliance: the app uses Apple's CryptoKit only to sign the Mac's challenge (HMAC-SHA256) and the Keychain for the pairing link. `ITSAppUsesNonExemptEncryption` is `NO`.

## 4. Screenshots

iPad is the only device family. Required sizes: 13-inch (2064 x 2752) and 11-inch (1668 x 2420). Take them from the iOS Simulator (iPad Pro 13-inch (M5) and iPad Pro 11-inch (M5)) with `xcrun simctl io <device> screenshot`. Show: Board with a drawing, Mouse mode with a projected window and red marks, the page pile with Save all.

## 5. App Review

Apple's reviewers have no Mac running PencilPad and no Apple Pencil, so give them these notes.

**Review notes** (paste into App Review Information):
```
PencilPad is a client for a free companion Mac app (menu bar, macOS 15+) that turns the iPad and an Apple Pencil into a pen tablet for the Mac.

Without a Mac: on the first screen tap "Try the Board without a Mac". The whole Board (pen, marker, eraser, shapes, text, sticky notes, backgrounds, undo and redo, Next page, page pile) works there, and a finger draws as well as a Pencil. Copy, Save, Paste and Mouse mode need the Mac.

With a Mac: download PencilPad-mac.zip from https://github.com/DHRlabs/pencil-pad/releases (notarized), open it, allow Accessibility and Local Network, click the pencil icon in the menu bar, choose "Copy iPad link", then in the iPad app tap Paste. The app finds the Mac by Bonjour and connects. Mouse mode, Annotate, and drawing on a connected Board need an Apple Pencil; by design a finger never moves the Mac cursor or draws on a connected board, and only presses buttons and zooms.

Local Network permission is used to find and talk to the user's own Mac. Nothing is sent to the internet.
```

**Demo plan**: a recording of the iPad app connected to a Mac (Board, Annotate over a window, Save all) attached in App Review Information, in case the reviewer does not install the Mac app.

**What Apple needs from the owner**: a notarized Mac app zip on a GitHub Release (below), the demo recording, and contact details for App Review.

## 6. Release steps (all need the owner; nothing here has been done)

1. Register the App ID `com.dhrlabs.pencilpad.ipad` (Certificates, Identifiers & Profiles), with no capabilities beyond the defaults.
2. Create the app in App Store Connect (platform iOS, iPad only, the name above, bundle id above, SKU `pencilpad-ipad`). Price Free. Paste the metadata above. Set the privacy answers and the age rating.
3. Build the Mac app for the review: `bash scripts/build-app.sh`, then notarize it with a Developer ID Application certificate (`xcrun notarytool submit` with the App Store Connect API key, then `xcrun stapler staple`), zip it as `PencilPad-mac.zip`, and publish it as a GitHub Release. The current build is signed with an Apple Development certificate, which Gatekeeper rejects on other Macs.
4. Archive and upload the iPad build: `xcodebuild -project ios/PencilPad.xcodeproj -scheme PencilPad -destination 'generic/platform=iOS' -archivePath build/PencilPad.xcarchive archive`, export with an App Store export options plist, and upload with `xcrun altool --upload-app` using the API key (`dhrsecrets get apple/asc_api_key_id`, `apple/asc_api_issuer_id`).
5. Take the screenshots, attach the build, add the review notes and the demo recording, and submit for review.
6. The repository is GPL-3.0. App Store terms conflict with the GPL for code from other contributors, so the owner, as the only copyright holder, publishes the App Store build under his own terms. Confirm that no one else has contributed code before submitting.
7. Test on a real iPad with a real Apple Pencil first (see the verification list in the pull request).
