<p align="center">
  <img src="images/logo.png" width="128" alt="">
</p>

<h1 align="center">PoE2Pad</h1>

<p align="center">
  Native controller support for Path of Exile 2 on Mac
</p>

<p align="center">
  <a href="https://github.com/coperius/PoE2Pad/releases/latest/download/PoE2Pad-macos-arm64.dmg"><img src="https://img.shields.io/badge/Download-macOS-E0B25A?style=for-the-badge&labelColor=1A1A1A" alt="Download for macOS"></a>
</p>

<p align="center">
  <a href="README.ru.md">Русский</a> · <b>English</b>
</p>

The Mac client of Path of Exile 2 only works with a mouse and keyboard, although the Windows client and the consoles have
full controller play. PoE2Pad turns it on for the Mac: the game sees the controller as its own, shows the controller UI and
button prompts, the character moves with the sticks and uses skills with the buttons. No mouse or keyboard emulation.

## Features

- **Controller play as in the Windows client.** Menus, character selection, the in-game UI, button prompts, movement and skills.
- **Chosen in the game options.** The Input Method list gets a Controller entry, along with the game's own controller
  options.
- **Xbox or PlayStation button icons:** by the connected controller or by choice in the menu.
- **Several controllers and local co-op.** The second player joins on the character selection screen, as in the Windows
  client; switching the controller or swapping the players' controllers works from the controller or from the menu.
- **Stays installed.** After a game update or a new PoE2Pad version the support in the game is put back automatically.

## Requirements

- A Mac with Apple Silicon, macOS 13 or newer.
- Path of Exile 2 from [pathofexile2.com](https://pathofexile2.com) or Steam. PoE2Pad finds the game by itself; with
  several copies, choose the one you play in the menu ("Game Copy"), and add a copy it did not find there ("Add Game
  Copy…").
- Tested with game version 1.0.0cc (build 27464856). Newer builds usually work without an update;
  if not, see [Troubleshooting](#troubleshooting).
- A controller macOS recognises: Xbox, DualSense, DualShock 4, Pro Controller and compatible ones.

## Installation

1. Download PoE2Pad with the button above or from [Releases](https://github.com/coperius/PoE2Pad/releases).
2. Open `PoE2Pad-macos-arm64.dmg` and drag PoE2Pad to Applications.

<p align="center">
  <img src="images/dmg.png" width="460" alt="The disk image window: PoE2Pad and the Applications folder">
</p>

PoE2Pad is not notarized by Apple, so macOS won't open it the first time:
- macOS 15 and newer — "Apple could not verify “PoE2Pad” is free of malware…". Click Done, open System Settings →
  Privacy & Security, click Open Anyway next to PoE2Pad in the Security section and confirm with your password or Touch ID.

<p align="center">
  <img src="images/gatekeeper-en.png" width="270" alt="macOS dialog: “PoE2Pad” Not Opened">
  <img src="images/open-anyway-en.png" width="470" alt="Privacy & Security: the Open Anyway button">
</p>

- macOS 13–14 — "…can't be opened because Apple cannot check it for malicious software". Click OK, then right-click
  PoE2Pad in Applications, choose Open and confirm.

After that PoE2Pad opens as usual. On any version you can instead run once in Terminal:
`xattr -cr "/Applications/PoE2Pad.app"`.

3. Launch PoE2Pad: its icon appears in the menu bar. Choose "Install in Game" in the menu. With several game copies,
   first choose the one you play in "Game Copy"; if PoE2Pad did not find the game, add it there with "Add Game
   Copy…".
4. The first time macOS won't let PoE2Pad change the game files, and PoE2Pad offers to open the settings. Turn PoE2Pad on in
   Privacy & Security → App Management and choose "Install in Game" again.

The support works from the next game launch. PoE2Pad does not have to stay open while you play, but it is what puts the
support back after a game update, so it is handy to add it to System Settings → General → Login Items.

## Usage

Connect the controller and start the game. The input method is chosen in the game options, in the Input Method list:
Controller, Click to Move or WASD. Choosing, Save and Cancel work as usual. With the controller chosen, the same options page
shows the game's controller options: Controller Deadzone Size, Item Snapping, Navigation Speed.

The controller works in menus, at character selection and in the world. By default, controller mode hides the cursor.
You can change this in the PoE2Pad menu under “Cursor in Controller Mode”.

With automatic input switching enabled in the game options, press a controller button or move a stick past halfway
to switch to the controller during solo play. To return to your last keyboard mode, move or click the mouse or press
WASD, Q, E, R, T or 1–5. Close menus and chat first. The first input may only switch modes.

You can still choose an input method manually. If a panel is open, the change takes effect when you close it.

If the controller disconnects or runs out of battery, a single-player game moves to another connected
controller. If there is no other controller, the game setting “Auto Log Out” (the “Game” tab, “Controller” section)
decides: when it is on, the game returns to the main menu; when it is off, a single-player game moves to the mouse and
returns to the controller when it reconnects, and in co-op the game waits for the controller in its waiting window.

With several controllers connected, the game goes to the one on which a button was pressed last and stays with it. To move
to the next controller, press both sticks in (L3 + R3) on the active controller and hold them for two seconds, or choose
"Switch Controller" in the PoE2Pad menu. The second player joins on the character selection screen by pressing a button on
their controller. In co-op the same combination on the first player's controller swaps the players' controllers; it does
nothing on the second player's controller.

Whether the game starts with the controller or the mouse is set by "Controller at Game Start" in the PoE2Pad menu; it does
not switch anything while you play.

The PoE2Pad icon in the menu bar shows the input method in the game or, while the game is not running, the one it will
start with. A circle on the right means an action is needed; the icon's tooltip says which.

| Icon | Meaning |
|---|---|
| <picture><source media="(prefers-color-scheme: dark)" srcset="images/icon-gamepad-dark.png"><img src="images/icon-gamepad.png" height="22" alt="Icon: controller"></picture> | Controller. |
| <picture><source media="(prefers-color-scheme: dark)" srcset="images/icon-mouse-dark.png"><img src="images/icon-mouse.png" height="22" alt="Icon: mouse and keyboard"></picture> | Mouse and keyboard. |
| <picture><source media="(prefers-color-scheme: dark)" srcset="images/icon-install-dark.png"><img src="images/icon-install.png" height="22" alt="Icon with a down arrow"></picture> | The support is not installed in the game: choose "Install in Game". |
| <picture><source media="(prefers-color-scheme: dark)" srcset="images/icon-update-dark.png"><img src="images/icon-update.png" height="22" alt="Icon with a circular arrow"></picture> | The game has the support from a previous PoE2Pad version: choose "Update in Game". |
| <picture><source media="(prefers-color-scheme: dark)" srcset="images/icon-game-dark.png"><img src="images/icon-game.png" height="22" alt="Icon with a question mark"></picture> | PoE2Pad did not find the game, or the current game copy is unavailable, deleted or not supported: choose or add a copy in "Game Copy". |
| <picture><source media="(prefers-color-scheme: dark)" srcset="images/icon-new-dark.png"><img src="images/icon-new.png" height="22" alt="Icon with an up arrow"></picture> | A new PoE2Pad version is out: the menu gets "Download Version …". |

The PoE2Pad menu:

<p align="center">
  <img src="images/menu-en.png" width="696" alt="The PoE2Pad menu with the Game Copy submenu open">
</p>

- the connected controllers, with "Player 1" or "Player 2" on the players' controllers;
- "Switch Controller" — while the game is on the controller and two or more controllers are connected; in co-op,
  "Swap Players' Controllers" instead;
- "Controller at Game Start" — start the game with the controller;
- while the game is running: "In game now: controller" or "…mouse and keyboard"; if PoE2Pad is not working in the
  running game, the line says why, for example "Restart the game to turn on PoE2Pad";
- "Button Icons" — Auto, Xbox or PlayStation;
- "Cursor in Controller Mode" — Hide, Hide When the Mouse Is Idle for 5 Seconds or Show;
- "Language" — System, English or Русский;
- "Game is running from another copy" — when the game runs from a copy other than the chosen one; "Switch to Running
  Game" chooses that copy, "Copy Path" copies its path;
- the support state in the chosen game copy, with its path, version and build, and "Install in Game", "Update in Game"
  or "Remove from Game";
- "Game Copy" — the game copies with their paths, versions, builds and PoE2Pad state; choose the one to work with.
  "Add Game Copy…" adds a copy by hand; "Remove Copy from List" removes the chosen copy added by hand, for example one
  on a disk that will not be connected again;
- "Keep Log" and "Show Log";
- "Check for Updates…" (with the PoE2Pad version under it) — whether a new version is out; PoE2Pad also checks by
  itself at launch and once a day, and marks a version it finds with an up arrow on the icon and the "Download Version …"
  item.

## Uninstalling

In the PoE2Pad menu, for each game copy PoE2Pad is installed in, choose the copy in "Game Copy" and then "Remove from
Game". Then delete PoE2Pad from Applications. If PoE2Pad is
already gone, download the game app again from pathofexile2.com or, in Steam, choose Properties → Installed Files → Verify
integrity of game files.

## Troubleshooting

Turn on "Keep Log" in the PoE2Pad menu (it is off by default) and start the game, or restart it if it is running. Then
open the log ("Show Log", `~/Library/Logs/PoE2Pad/gamepad.log`). The log is in the language chosen in the PoE2Pad menu.
The line `search: core found` means PoE2Pad found everything it needs in the game and will try to work with it. It does
not guarantee that the support works: if the game changed inside the functions found, it may work incorrectly, and a
new PoE2Pad version is needed. If the line says `core NOT FOUND`, PoE2Pad did not find what it needs in this game
version: the game starts as usual, without the controller, until a new PoE2Pad version is out.

## Important

An unofficial project, not affiliated with Grinding Gear Games; the game rules forbid modifying the client, so use it
at your own risk.

How PoE2Pad works and how to build it: see the [technical description](docs/en/README.md).
