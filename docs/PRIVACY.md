# PencilPad privacy policy

PencilPad sends no data to DHR Labs. It has no accounts, analytics, advertising, or tracking.

- The iPad app talks to your Mac over your local network or Apple's direct iPad-to-Mac link. It loads nothing from the internet.
- The iPad app uses Local Network permission to find your Mac and communicate with it.
- The pairing token never leaves the iPad. It answers the Mac's pairing challenge. Pasted pictures travel over that same paired connection: from the Mac to the iPad, and from the iPad to a paired Mac that does not have one yet, so that Mac can show and save the page. The connection is not encrypted, so use a network you trust.

## What the iPad stores

| What | Where | How long |
|---|---|---|
| The current Board page, including text still being typed when you leave the app | The app's local storage | Until you clear it, move to the next page, or delete the app |
| Pages kept with Next page | The app's local storage | Until Save all writes them to the Mac and the Mac confirms, or you delete the app |
| Pictures pasted onto the board | The app's local storage | As long as the current page, its undo history, or a kept page uses them, then they are deleted |
| The pairing link | Keychain, this iPad only | Until you unpair or pair with another Mac |
| Toolbar choices, zoom areas, and the last Mac's name | The app's settings | Until you delete the app |

Each Mac that pastes a picture, or receives it from the iPad, stores it in `~/Library/Application Support/PencilPad/Images` until you delete them, and writes the exports you ask for to its Desktop.

## How to delete it

- Current page: tap **Clear the board**.
- Kept pages: tap **Save all**, which removes them from the iPad once the Mac has them, or delete the app.
- Pairing link: open the connection menu at the top left and tap **Unpair**. Do this before deleting the app, because iPadOS can keep Keychain items after an app is deleted.
- Everything else: delete the app.

Questions: open an issue at https://github.com/DHRlabs/pencil-pad/issues.
