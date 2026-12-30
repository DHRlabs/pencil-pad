# PencilPad for iPad App Store submission guide

PencilPad is iPad only and targets iPadOS 17 or later. The Xcode project uses bundle ID `com.dhrlabs.pencilpad.ipad`, version 0.1.0, and build 1. Select the signing team locally for a signed build.

## 1. Listing

**Name** (30 max): `PencilPad`. If Apple says it is taken: `PencilPad: Mac Pen Tablet` (25).

**Subtitle** (30 max): `Pen tablet for your Mac` (23)

**Category**: Productivity. Secondary: Graphics & Design.

**Promotional text** (170 max):
> Turn your iPad and Apple Pencil into a pen tablet for your Mac. Draw, mark up any window, and share a clean board in a video call.

**Keywords** (100 max, comma-separated, no spaces):
```
pen tablet,apple pencil,whiteboard,annotate,draw,mac,stylus,markup,board
```

**Description** (4000 max):
```
PencilPad turns your iPad and Apple Pencil into a pen tablet for your Mac. It needs the free PencilPad Mac app, which runs in the menu bar.

MOUSE MODE
The Pencil drives the Mac cursor on the screen or the window you pick. Touch lightly to aim, press to click. On Apple Pencil models that support them, pressure and tilt go to apps that use them. Pinch to zoom into part of the screen. Fingers and palms never click.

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
**Privacy Policy URL**: https://dhrlabs.com/pencilpad/privacy/ (the published copy of [the policy](PRIVACY.md); verify that it opens before submitting).

## 2. Price and age

Price: Free, with no in-app purchases or subscriptions. Complete the age-rating questionnaire using the shipping build.

## 3. App Privacy

Data Not Collected. The app has no analytics or third-party code. `ios/PencilPad/PrivacyInfo.xcprivacy` declares no tracking, no collected data types, and two required-reason APIs: UserDefaults (CA92.1) and system uptime (35F9.1, elapsed time).

The app uses CryptoKit for the local pairing challenge and Keychain for the pairing link. Confirm the export compliance answers for the distribution build.

## 4. Screenshots

Capture iPad screenshots in the sizes requested by the listing. Show a finished Board, a projected window with annotations, and Save all with kept pages.

## 5. App Review

Use the following notes in App Review Information after publishing the companion Mac build. Confirm the download URL and release filename before submission.
```
PencilPad is a client for a free companion Mac app (menu bar, macOS 15+) that turns the iPad and an Apple Pencil into a pen tablet for the Mac.

Without a Mac: on the first screen tap "Try the Board without a Mac". The whole Board (pen, marker, eraser, shapes, text, sticky notes, backgrounds, undo and redo, Next page, page pile) works there, and a finger draws as well as a Pencil. Copy, Save, Paste and Mouse mode need the Mac.

With a Mac: download PencilPad-mac.zip from https://github.com/DHRlabs/pencil-pad/releases (notarized), open it, allow Accessibility and Local Network, click the pencil icon in the menu bar, choose "Copy iPad link", then in the iPad app tap Paste. The app lists the Macs it finds by Bonjour; tap the name of your Mac to connect. To try Show, also allow Screen Recording for PencilPad on the Mac (System Settings, Privacy & Security), then tap the eye button. Mouse mode, Annotate, and drawing on a connected Board need an Apple Pencil; by design a finger never moves the Mac cursor or draws on a connected board, and only presses buttons and zooms.

Local Network permission is used to find and talk to the user's own Mac. Nothing is sent to the internet.
```

## 6. Submission checklist

- Verify pairing, shared Wi-Fi and the direct link, Pencil input, rotation, Show, Annotate, and Board exports on a real iPad with an Apple Pencil.
- Confirm distribution rights for the complete build and assets under the intended App Store terms. The source repository is GPL-3.0.
- Collect iPad screenshots, record a paired demo of Board, Annotate, and Save all, and prepare App Review contact details.
- Owner authorization required. Register the App ID, create the iPad listing, and configure distribution signing, pricing, privacy, age rating, and export compliance.
- Owner authorization required. Sign the companion Mac app for distribution, notarize it, and publish the companion download for review.
- Owner authorization required. Archive the signed iPad build, upload it from Xcode Organizer, attach the review material, and submit.
