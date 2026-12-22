# Controllers

[← Contents](README.md) · [Русский](../ru/controllers.md)

The library reads the controllers through `GameController`, translates their state into the game engine's format and
gives it to the game through the hooked controller manager. This page also covers assigning controllers to players,
disconnection, switching the controller and local co-op.

## Controller table

- Up to four connected controllers, each in its own cell of the `pad` table. The game has two players; the other
  controllers can be switched to ([switching the controller](#switching-the-controller)).
- The device ID for the game is the cell number plus one. It does not change while the controller is connected,
  except when the players' controllers are swapped in co-op.
- A reconnected controller of the same model gets its previous ID back (`free_slot`). This way the players keep their
  controllers even if they were switched off and on in a different order.
- `rescan` reconciles the table with the connected controllers on every connection and disconnection.

> [!NOTE]
> Two controllers of the same model cannot be told apart: their IDs may swap.

## Controller state

On every change, `convert` translates the state into the 28-byte format of the engine and stores it in the
controller's cell under a lock. `read_snap` returns a copy; `m_state` returns these 28 bytes plus one more byte, the
“state is valid” flag.

| Bytes | Contents |
|---|---|
| 0 | ↑ ↓ ← → Start Back L3 R3 |
| 1 | LB RB A B X Y LT RT |
| 2–3 | unused |
| 4… | floats: left stick x, y (y up), right stick x, y, LT, RT |

- The thresholds come from the Windows client: a trigger counts as pressed from 30/255 of its travel; a stick
  deflection below 20% (6554/32767) is zeroed.
- Buttons are mapped by position, not by label: the bottom button is A, the right one is B. Nintendo controllers have
  the A/B and X/Y labels swapped, so for them the pairs are exchanged.
- Back is View on Xbox, − on the Pro Controller and Create on the DualSense (Share on the DualShock 4). On the
  DualSense and DualShock 4 a touchpad press is Back too: the PlayStation version of the game uses the touchpad for
  it, and macOS passes Create to apps only after the button is released.

## HID fallback

After the Mac wakes from sleep, `GameController` sometimes does not report a reconnected Nintendo Switch Pro
Controller. The library then parses its HID reports itself (`hid_report`) until the Pro Controller appears in
`GameController`, including when other controllers are connected. The fallback works for this model only.

## Steam virtual gamepad fallback

Some controllers are not reported by `GameController` at all. Tested case: a GameSir T4n Lite on its 2.4 GHz receiver,
which macOS sees as a wired Xbox 360 pad (vendor `0x3537`, product `0x1040`). With Steam Input enabled for the game
and the game started from Steam, Steam publishes a virtual Xbox 360 gamepad (`0x045E:0x028E`, transport `Virtual`).
The library parses its XInput-style reports (`steam_report`) while no controller is reported by `GameController`;
physical Xbox 360 pads are not matched. The vertical stick axes arrive inverted and are flipped. One player only:
several virtual gamepads are not told apart. Button icons are Xbox.

## Controller manager

The manager is an object inside the game's input system: `MGR_SINGLETON` returns the input system, and the pointer to
the manager is at `OFF_INPUT_MANAGER` in it. The game uses it to learn which controllers are connected, their type and
their state.

On the Mac the manager's methods are stubs that report no devices. The library hooks slots 3–12 of its vtable.

> [!IMPORTANT]
> The game calls the manager's methods from any thread. The hooks access only the library's own data, never game
> objects.

| Method | What it does |
|---|---|
| `m_devices`, `m_connected` | report to the game the controllers in the `shown` set while controller mode is on (`visible`) |
| `m_caps` | reports the type of each controller for the button icons: Xbox or PlayStation, from the device or from the `glyphType` preference |
| `m_state` | returns the 28 state bytes and the “state is valid” byte |
| `m_update` | every 60 calls (about once a second) re-reads the `logging`, `glyphType`, `cursorMode`, `language` and `swapPlayers` preferences |

## Which controllers the game sees

`update_shown` recomputes the `shown` set at the start of every step, on the main thread. It contains:

- the players' controllers;
- while player 1 has no controller, the one that player 1 will get;
- on the character selection screen, the other connected controllers, but only while a button is pressed on them: this
  is how the second player joins ([co-op](#local-co-op)).

In mouse mode the controllers are hidden from the game: when the game sees them, it builds extra UI elements on worker
threads at world entry, which is an unnecessary source of race conditions.

The exception is the device list request from the options tab
([game options](game-options.md#availability-of-the-item)): in mouse mode it gets every physically connected
controller, in controller mode the same ones as the game.

## Connection and disconnection notifications

The game reports events (controller connected, input mode changed) through listener lists:

- a list is a run of variable-size records laid out back to back in memory;
- each record has a method that returns its size and a notify method;
- the manager has two lists, “connected” and “disconnected” (`OFF_MANAGER_ON`, `OFF_MANAGER_OFF`).

The library walks them (`dispatch`) only from the enabling step, on the main thread. `sync_devices` reports each
controller that is shown or hidden, one per frame, including those connected and disconnected during play. The
order:

1. connection notifications;
2. player 1 moves to a connected controller;
3. disconnection notifications.

> [!WARNING]
> If the game learns that a controller still assigned to player 1 was disconnected, then with the setting
> `auto_logout_on_controller_disconnect` on it drops the session (“controller was disconnected”) and returns to the
> main menu. With the setting off, a single-player game switches to the mouse, and in co-op the game shows its
> waiting-for-controller window. This is why disconnections are reported last, once player 1 has moved to another
> controller.

## Player assignment

- **Player 1** is assigned by the library (`assign`): player 1 gets the controller on which a button was pressed last
  (`p0_candidate`), but not player 2's controller.
- **Player 2** is assigned by the game itself ([co-op](#local-co-op)).

Players are numbered from 1 here, as in the game and in the PoE2Pad menu. The code numbers them from 0: player 1 is
`p0_*`, player 2 is `p1_*`.

## Switching the controller

With one player, there are two ways to move to the next connected controller:

- hold both sticks pressed in (L3 + R3) for two seconds on player 1's controller;
- choose “Switch Controller” in the PoE2Pad menu.

The switch (`switch_controller`, `switch_to`): the new controller is first shown to the game, then assigned, and the
old one is hidden.

Why L3 + R3:

- the combination works only on the active controller, so the game cannot be taken over from another one;
- Menu cannot be used: holding it opens the game's radial menu;
- neither can View + Menu: macOS passes a press of Create on the DualSense to apps only after the button is released,
  so holding it is not visible.

L3 and R3 are not hidden from the game.

## Controller disconnection

In the world, the game checks every frame that the controllers of all players are connected. With the game setting
“Auto Log Out” (the “Game” tab, “Controller” section; key `auto_logout_on_controller_disconnect`) on, it returns to
the main menu at once. The check runs in the world update
before the library's step.

So if player 1's controller is disconnected while another one (not player 2's) is connected:

1. the disconnected controller is held (`held`): for the game it stays connected, with nothing pressed;
2. the step moves player 1 to the other controller;
3. the held controller is released (`release_held`), and the game is told it was disconnected.

If there is no other controller, the game sees the disconnection at once:

| Case | What the game does |
|---|---|
| setting on, one player or co-op | returns to the main menu |
| one player, setting off | switches to the mouse ([mode switching](input-mode.md#mode-switching)) |
| co-op, setting off | shows its waiting-for-controller window |

## Local co-op

The game supports two players at one computer, each with their own controller.

### Second player joining

On the character selection screen, every frame the game looks among the unassigned controllers for one with a button
pressed or a stick deflected (beyond 0.9) and assigns it to player 2 (`PADS`). The library does not do this: it only
has to show the other controllers to the game on that screen. In the world a second player cannot join: there the
game is shown only the players' controllers.

### Enabling step in co-op

With two players the world does not call `HANDLER_VT[10]`:

- every frame it calls `[13]`, the automatic assignment of player 1's controller (`PAD_AUTO`);
- `[10]` is called only if there is one player.

The `[13]` hook (`h_pad_auto`) calls the original function and, if the previous call from the world was not
accompanied by `[10]`, runs the enabling step itself (`pad_step`, shared with `h_to_pad`). The original `[10]` is not
called then: in co-op the game does not call it. The hook is in the core: without it, controller mode would not turn
on in the world in co-op.

### UI in co-op

The game adds the second player's UI elements to the already built world UI when that player joins, not when the UI is
built. A rebuilt UI loses them, and the game crashes on the first access to them.

So in co-op (a controller is assigned to player 2) the UI the game has already built in the controller scheme is taken
as is (`built_controller_ui`, log line “UI scheme: controller (already built)”).

> [!NOTE]
> With one player this is not possible: the UI the game builds by itself at world entry is incomplete without a
> rebuild, and opening the menu crashes.

### Disconnection in co-op

- If player 1's controller is disconnected, player 2's controller is not given to player 1. The game shows its
  waiting-for-controller window (or returns to the menu if `auto_logout_on_controller_disconnect` is on), and after
  reconnection player 1 gets the controller again.
- The game does the same when the second player's controller is disconnected.
- In co-op the library does not switch to the mouse even if all controllers are disconnected: with two players the game
  allows no other input mode, and the players wait for their controllers in its windows.

### Swapping controllers

The players' controllers can be swapped:

- with the PoE2Pad menu item “Swap Players' Controllers” (in co-op it replaces “Switch Controller”);
- by holding L3 + R3 for two seconds on player 1's controller.

The library swaps the physical controllers behind the players' device IDs (`swap_now`); the assignments in the game do
not change. Only player 1 can swap: after the swap, the combination on the controller that went to player 2 does
nothing.
