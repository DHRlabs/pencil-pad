<p align="center">
  <img src="docs/hero.png" alt="The PencilPad page on an iPad, mid-stroke with Apple Pencil" width="900">
</p>

# <img src="docs/icon.png" alt="" width="44" align="top"> PencilPad

**Your iPad and Apple Pencil, working as a drawing tablet for your Mac.**

PencilPad turns an iPad and an Apple Pencil into a pen tablet for your Mac. Open the Mac's web page in Safari and add it to the Home Screen, or build the native iPad app from this repository.

Everything runs on your own network. Nothing loads from the internet while you use it.

## Supported iPads and Pencils

PencilPad needs a real Apple Pencil. A generic or capacitive stylus looks like a finger to the iPad, and PencilPad ignores fingers so a resting palm never clicks, so it will not move the cursor.

Any iPad that pairs with one of these four Pencils works. Pick the Pencil that matches your iPad:

| Apple Pencil | Pressure | Works with |
|---|---|---|
| Apple Pencil Pro | Yes | iPad Pro (M4, M5), iPad Air (M2, M3, M4), iPad mini (A17 Pro, A20 Pro) |
| Apple Pencil (2nd generation) | Yes | iPad Pro 11-inch (1st to 4th generation), iPad Pro 12.9-inch (3rd to 6th generation), iPad Air (4th and 5th generation), iPad mini (6th generation) |
| Apple Pencil (1st generation) | Yes | iPad (6th to 10th generation), iPad (A16), iPad Air (3rd generation), iPad mini (5th generation), iPad Pro 9.7-inch, 10.5-inch, and 12.9-inch (1st and 2nd generation) |
| Apple Pencil (USB-C) | No | Every iPad listed for the Pro and 2nd generation Pencils, plus iPad (10th generation) and iPad (A16) |

- **Pressure matters.** With pressure, a light touch moves the cursor and a firmer press clicks (the Aim button), and pressure-aware Mac apps vary line weight. The Apple Pencil (USB-C) has no pressure, so every touch clicks and lines stay one weight. Everything else works.
- **Lowest cost with full support:** iPad (A16) with the Apple Pencil (1st generation). The USB-C adapter it needs for that iPad comes in the Pencil's box.
- **Lowest cost that works at all:** iPad (A16) with the Apple Pencil (USB-C), without pressure.
- **Already have an iPad?** Check it against the table first. If it is listed, you only need the matching Pencil. Apple's refurbished store often has the iPad (10th generation), which works the same as the iPad (A16) here.
- **Hover is a bonus.** On iPad Pro (M4, M5), iPad Pro 11-inch (4th generation), iPad Pro 12.9-inch (6th generation), iPad Air (M2 and later), and iPad mini (A17 Pro and later), the cursor follows the Pencil while it is just above the glass.

Compatibility follows Apple's own list: [Apple Pencil compatibility](https://support.apple.com/en-us/108937). The Apple Pencil Pro needs iPadOS 17.5 or later, and the Apple Pencil (USB-C) needs iPadOS 17.1.1 or later.

## Pencil in, cursor out

- Only the Pencil moves the cursor. Palms and fingers never click.
- Fingers press the buttons on the page. Tap Zoom, then pinch or drag to zoom into part of a screen.
- Pressure and tilt are sent along with every point, so pressure-aware apps respond.
- Pick a whole screen or a single Mac window as the target.

## The toolbar

One worded row on top holds what you use mid-call; everything else is one tap away under **More**, each with a word.

- **Mouse:** Mouse | Board, Window (the app being targeted; tap it again to choose another window), Show, Annotate, Zoom, Undo, More. While you annotate, Save picture, Next page, and Wipe marks join the row. More holds Redo, Escape, Right-click, Aim, Effects, Other screen, Full screen, and Hide toolbar.
- **Board:** Mouse | Board, Pen, Eraser, Color, Size, Undo, Next page, the page number, Save all (once you have kept a page), More. Color and Size open a small menu. More holds Marker, Shape, Text, Sticky note, Redo, Clear page, Background, Paste picture, Copy page, Save this page, and Hide toolbar.
- Hide toolbar leaves a status dot and one arrow that brings the toolbar back. The dot is green while connected.

## Mouse mode and Board mode

- Mouse mode: the Pencil drives the Mac cursor on the screen or window you picked.
- If another window covers your target window where you tap, PencilPad brings it forward and clicks at its updated frame. Input such as a second tap or Undo waits and runs in order after the click. If the window resized, the iPad refits once the waiting input has played back and the Pencil is up. Double-clicks use the original tap timing. If the tap takes more than half a second or the input queue overflows, PencilPad drops the tap and its waiting input and shows a message.
- If macOS cannot identify a window you pick, the iPad shows a message, keeps the previous target, and leaves the Mac's windows in place.
- Board mode: the Pencil draws into a Board window on the Mac, and no mouse or key events are sent.
- Switch modes from the iPad page.

## The Board window

<img src="docs/board.png" alt="The PencilPad Board window on a Mac" width="720">

- A plain Mac window that shows only the drawing, so you can share it in a video call.
- Pen, marker, and eraser, plus shapes (line, arrow, rectangle, ellipse), text labels, and sticky notes.
- Paste an image from the Mac clipboard onto the board.
- Copy the board to the clipboard as a PNG, or save it to the Desktop as a PNG. If a pasted picture cannot be read, Copy and Save stop and the iPad explains why.
- The Mac has 30 seconds to prepare a Copy or Save and up to 100 seconds for Save all. If it runs out of time before delivery, the iPad says **The Mac took too long**. A canceled copy preserves the clipboard and a canceled save leaves the Desktop alone. Tapping one that is still waiting says it is still in progress.
- Backgrounds: dark, white, grid, or dots. Undo is on the iPad toolbar and redo is under More. Opening More keeps a text or sticky note draft open. Undo and Redo discard the draft.
- Next page: one tap keeps the page you drew, slides it off to the left, and gives you a fresh one to keep drawing on, on the iPad and in the Board window. Pages pile up on the iPad (a reload keeps them; a page that cannot be stored stays on the board, and the page says so), and Save all writes every page to a new Desktop folder as `Page 01.png`, `Page 02.png`, and so on, plus one `Pages.pdf`.
- Tabs in the same browser share the kept pages. Save all keeps any pages added during the save. If a pasted picture cannot be read, Save all reports the affected page and keeps the pile.

## Show mode

- Show streams the target Mac window or screen onto the iPad, so you can see what you are drawing on.
- Tap Zoom and pinch into part of a screen, and the stream follows the part you zoomed to.
- The zoom outline can flash when the Pencil returns after 10 seconds away. A dropped tap preserves that timer.
- The page effects stop while it shows (and on the Board), and the Pencil keeps driving the Mac.

## Features

- Works over the local network only, with nothing loading from the internet.
- No app needed on the iPad: the page runs in Safari from the Home Screen, or use the native iPad app.
- A link with a token pairs the iPad. The Mac accepts input after the client proves it has that token.
- Pencil only for the cursor, so a resting palm does nothing.
- Mouse mode and Board mode, picked on the iPad.
- Board window made for sharing in a video call.
- Show mode projects a Mac window or screen onto the iPad.
- Annotate: mark up a Mac window with the Pencil. The marks show on the Mac (and so on a projector or in a shared screen) and on the iPad, and one tap saves a PNG of the window with the marks to the Desktop.
- Clear the marks with one tap and move on to the next page. Next page saves the PNG, then clears the marks with a slide to the left. The iPad reports if the save worked but the Mac did not confirm the clear.
- Next page in Board mode: keep every page you draw during a call, then save them all at once as PNGs and one PDF.
- Undo, Redo, and Escape buttons send those keys to the Mac (Redo and Escape are under More).
- Menu bar app with no Dock icon. It opens at login once it is installed in Applications.

## The iPad app

The native iPad app (`ios/`) connects to a Mac build from this checkout. It shares the web client's Mouse, Board, and Annotate commands and uses a challenge response for WebSocket pairing.

- Needs iPadOS 17 or later, an iPad from the [supported list](#supported-ipads-and-pencils) that runs it, and the PencilPad Mac app. The page still works on iPads that stop at iPadOS 16.
- Uses Bonjour to find the Mac on shared Wi-Fi or Apple's direct iPad-to-Mac link. To pair, choose **Copy iPad link** in the Mac menu, then tap **Paste** in the app and pick your Mac. **Unpair** in the connection menu forgets the link.
- Includes Mouse mode, Aim, Zoom, the window picker, Show, Annotate, and Board with Next page and Save all.
- The Board keeps working with no Mac: **Try the Board without a Mac** on the first screen opens it, and a finger draws there too. Copy, Save, Paste and Mouse mode need the Mac.
- One Copy, Save, or Save all runs at a time. Save all writes the pages that exist when you tap it, so a page you keep while it runs stays on the iPad. Closing the Board window on the Mac before the request is made cancels it with a message.
- The board, the page pile and their pasted pictures are kept on the iPad, so Save all works on whichever paired Mac you use. If the Mac's Board window closes during a replay, reopening it retries the missing pictures.
- Uses Apple frameworks only, and loads nothing from the internet. Pasted pictures travel over the paired connection.

Open `ios/PencilPad.xcodeproj` in Xcode and build the `PencilPad` scheme for the iOS Simulator. For a device build, select your signing team locally. See the [App Store submission guide](docs/APP_STORE.md) and [privacy policy](docs/PRIVACY.md).

## Install

Requirements: macOS 15 or later, the Xcode Command Line Tools, and a [supported iPad and Apple Pencil](#supported-ipads-and-pencils) on the same network.

```sh
git clone https://github.com/DHRlabs/pencil-pad.git
cd pencil-pad
bash scripts/build-app.sh --install
```

That builds the app, puts it in `/Applications/PencilPad.app`, and opens it. The script signs with your Apple Development certificate when you have one. Without one the build is signed ad hoc and macOS asks for Accessibility again after each rebuild.

## Setup

1. Allow **Accessibility** when PencilPad asks at launch, so it can control the cursor. Allow **Local Network** access if macOS asks.
2. Click the pencil icon in the menu bar and choose **Copy iPad link**.
3. Open that link in Safari on the iPad.
4. Tap Share, then **Add to Home Screen**, and open PencilPad from the Home Screen.
5. Allow **Screen Recording** for PencilPad if you want to use Show.
6. Set the iPad's Auto-Lock to **Never** while you use it, so the page stays awake.

## How it works

The Mac app serves the iPad page over HTTP on port 8710 and takes Pencil input over a WebSocket on port 8711. The page URL includes a token, and the first frame on the socket has to prove that token or the Mac closes the connection. The page draws its effects on a plain 2D canvas, so nothing is fetched from the internet at runtime. One iPad is connected at a time. If the connection drops in the middle of a stroke, the Mac releases the mouse button.

## Requirements and notes

- macOS 15 or later.
- Accessibility is needed for cursor control. Screen Recording is needed for Show.
- The Safari page needs the iPad and Mac on the same local network. The native app also supports Apple's direct link.
- Pasted board images are stored on the Mac. The native iPad app also keeps the ones its pages use.
- The board is saved on the iPad, so reloading the page keeps your drawing.

## License

PencilPad is licensed under the [GNU General Public License v3.0](LICENSE).
