# Input mode

[← Contents](README.md) · [Русский](../ru/input-mode.md)

How the library moves the game to the controller and back: why the setting reads as mouse and how the library corrects
the read, how the switch runs, how the world UI is built, what happens on entering the world, and how skills and the
cursor work.

## The “Controller” setting reads as mouse

### Where the input mode is stored

The game settings live in a single object returned by `SETTINGS`. At `OFF_SETTINGS_CONFIG` it holds a pointer to the
configuration: sections and keys with string values, as in an ini file. The game saves the configuration to disk.

- `CFG_GET` and `CFG_SET` read and write a value by section and key.
- A write that changes a value notifies the configuration listeners, including method 0 of the input handler.

The input mode is stored in the `GENERAL` section under two keys:

| Key | Contents |
|---|---|
| `user_input_mode` | the selected mode: `mouse_and_keyboard`, `wasd` or `gamepad` (this is how “Controller” is stored) |
| `last_selected_KBM_input_mode` | the last selected mode without a controller: mouse or WASD |

`SET_PREF` writes `user_input_mode` and, for mouse and WASD, also `last_selected_KBM_input_mode`. `SAVE_PREV` writes
only the second key.

### The bug

Writing the value “Controller” works correctly. The bug is on the read side: one game function, `MODE_READ` (below it is
called the mode reader), reads the input mode from the setting, and in the Mac client it does not recognize `gamepad`.
Such a value goes to the branch for unknown values: a call whose result is dropped (`MODE_READ_ELSE`), after which the
function returns 1, mouse. The game calls the reader directly, not through a vtable, from many places, so it cannot be
hooked.

### Correcting the read

Code pages cannot be written, so once the hooks are installed `mrb_install` sets a hardware breakpoint on the
`MODE_READ_ELSE` call ([hardware breakpoint](concepts.md#hardware-breakpoint)):

- The breakpoint is set on every thread of the game, and new threads inherit it. If the system refuses this, the
  library's 2-second timer sets it on new threads.
- A thread that reaches the call stops, and the library's exception thread (`mrb_server`) passes its registers to the
  handler `mrb_handle`. For `gamepad`, while the game is on the controller (`GET_MODE` returns 2), the handler makes the
  reader return 2, as on Windows; otherwise the thread makes the call itself, and the reader returns 1 as before.
- The handler reads the setting string from the reader's frame. It only reads memory and takes no lock: the game thread
  waits for its answer.
- A stop costs the thread a few microseconds. In tests the game stopped up to 138 times a minute; `mouse_and_keyboard`
  and `wasd` do not reach the call.

While the game is on the mouse, `gamepad` still reads as 1: the setting can hold `gamepad` then (the game was started in
controller mode with no controller connected, or “Controller” is chosen and the switch is postponed), and with 2 the
world would rebuild its UI for the controller.

The breakpoint is not set, and only the workarounds below remain, if `MODE_READ` or `MODE_READ_ELSE` is not found, if
the instructions around the call differ from those of the reference build (`mrb_install` checks six of them), or if the
system refuses the breakpoint. Besides, every 2 seconds the timer checks that the breakpoint's exceptions still come to
the library: if another handler has taken them, each stop would go to it and crash the game, so the library removes the
breakpoint and goes back to the workarounds. Each case has its own line in the [log](library.md#log-lines).

### Workarounds

The read is corrected only while the game is on the controller. The library works around each place where the result 1
breaks something; this is needed when the setting changes before the switch, in the options while the game is on the
mouse and the setting holds `gamepad`, and everywhere while the breakpoint is not set:

| Reader | Effect | Workaround |
|---|---|---|
| the input handler's reaction to a setting change | puts the game back on mouse | `h_setting` ([game options](game-options.md#the-players-choice)) |
| the UI scheme check in the world | the UI is rebuilt continuously | `h_ingame_update` ([world UI](#world-ui)) |
| the player action dispatcher | skills are not executed | without the breakpoint: `h_slot20`, `h_slot25` ([skills](#skills)) |
| the “Input Method” list | mouse is selected | `h_set_sel` ([game options](game-options.md#selection-in-the-list)) |
| accepting the options (“Save”) | writes mouse | `h_setting` ([game options](game-options.md#save-and-cancel)) |
| the “Input” options tab | mouse items are shown, controller settings are hidden | `h_page_update` ([game options](game-options.md#the-input-tab)) |
| the input mode message | names mouse | `h_toast` ([game options](game-options.md#the-input-mode-message)) |

`h_ingame_update` stays on with the breakpoint too: besides the check, it orders the UI builds ([world UI](#world-ui)).

The library itself reads the setting as stored: `setting_mode` calls `CFG_GET`, a core target.

## Mode switching

### Library modes

- `pad_mode` starts with the launch preference. The game options and automatic switching can change it.
  The library writes the current mode to `gamepadMode` for the app.
- `kb_mode` is the input mode the game returns to when controller mode is disabled: 1 or 4.

### Input handler

In the game, input switching is done by the input handler, an object with the `HANDLER_VT` vtable:

| Method | When the game calls it | Hook |
|---|---|---|
| 0 | when any setting changes | `h_setting` |
| 10 “switch to controller” | every frame on the main thread, except in the world with two players | `h_to_pad` (calls from other threads go straight to the original) |
| 11 “switch to mouse” | on mouse or keyboard input | `h_to_kb`: while the game is on the controller, mouse and keyboard input does not switch it |
| 13 automatic assignment of player 1's controller | in the world, every frame before method 10 | `h_pad_auto`: with two players, runs the enabling step instead of method 10 ([co-op](controllers.md#enabling-step-in-co-op)) |

The game never switches to the controller by itself: method 10 first asks whether the mode is supported, and on the
Mac only 1 and 4 are.

### Enabling steps

The switch is done by `pad_step`, from `h_to_pad`, or in co-op from `h_pad_auto`. It performs one step per call, so that
the game can process the previous one:

1. **Show the controller to the game:** notify the manager's “connected” listeners; the game creates its controller
   objects.
2. **Assign the controller to the player** (`PAD_ASSIGN`): the game accepts input only from an assigned device.
3. **Change the input mode** (`set_mode` → `SET_MODE(2)`): the listeners rebuild the open panels, and the world session
   tells the server the new mode ([entering the world](#entering-the-world-and-changing-areas)).
4. **Set the player's input mode** (`player_mode`): the client uses it to choose the format of skill packets.

Disabling the mode runs in reverse: input mode `kb_mode`, wait for the mouse scheme to be built
([world UI](#world-ui)), remove the assignment, notify “disconnected”.

With one player, no other controller and the game setting `auto_logout_on_controller_disconnect` off, physically
disconnecting the controller disables the mode in the same order, and reconnecting enables it again; `pad_mode` does
not change in either case. The other cases are in [controller disconnection](controllers.md#controller-disconnection).

### Switching conditions

- **Only from three known call sites.** The mode is enabled when the call comes from the login screen, character
  selection or the world. `h_to_pad` identifies the call site by its return address.
- **No sooner than one second after entering the world** (`SETTLE_S`), so as not to overlap the first UI build.
  Entering the world with controller mode already enabled is described
  [below](#entering-the-world-and-changing-areas).
- **Not while screens or windows are open.** In the world (except on the first frame) the switch is postponed while
  another screen is open above the world or while the world screen does not allow it. The game keeps a screen stack:
  the world and the screens above it (the Start menu, windows; the Esc menu in mouse mode is not a screen but a panel
  of the world UI).
  - `overlay_open` checks that the top screen is not the world;
  - `game_allows_switch` calls a method of the world screen itself: switching is forbidden while a menu or the chat is
    open, during text input, and while an item is being dragged.

> [!WARNING]
> Changing the mode rebuilds the UI. Panels that are open at that moment dereference the root element without a check,
> and the game crashes.

### Writing the setting

- If the switch was not started from the game options (at game start, or when the controller is reconnected),
  `set_mode` writes the mode to the setting the same way the game does (`SAVE_PREV`, `SET_PREF`).
- If the setting already holds the target mode, the write is skipped. Otherwise the options panel would see a
  difference from its snapshot and show the “Save” and “Cancel” buttons.
- The library's own writes to the setting (`set_mode`, `set_scheme`, `cfg_write`) are made with the `switching` flag
  set: `h_setting` uses the flag to tell them from the player's choice.

## World UI

The in-game state update (`INGAME_UPDATE`, method 2 of the `INGAME_VT` vtable) is called every frame. On a timer
(`OFF_WORLD_UI_TIMER`) it compares the scheme of the built UI with the scheme derived from the setting and rebuilds the
UI if they differ. With the controller, scheme 1 is built, but without the corrected read the setting yields 0, so the
UI would be rebuilt continuously.

`h_ingame_update` hooks this update:

- while the game is not on the controller and the controller scheme is not built, it calls the original function
  unchanged;
- otherwise it counts down the check delay, runs the check by its own rules, calls the UI build scheduler
  (`PLANNER_GET`, `PLANNER_TICK`) and passes control to the rest of the update (`INGAME_UPDATE_REST`).

The rules of the check:

- in controller mode it builds scheme 1 once and then skips the check;
- after the mode is disabled it builds scheme 0 once; until that build finishes, `h_to_pad` does not remove the
  assignment;
- any build starts only when no other screen is above the world;
- after the mode is enabled in the world, the controller scheme is built only when the previous build has finished
  (`OFF_WORLD_UI_READY`): two concurrent builds crash the game;
- on disabling, the input mode changes first (the panels rebuild while the controller scheme is still built), and the
  mouse scheme is built afterwards.

> [!WARNING]
> If disabling runs in the opposite order, the panels are notified while the UI has no root, and the game crashes.

The calls to the original update are wrapped in an exception handler
([packet parse errors](library.md#packet-parse-errors)).

### World panel

The in-game state has a panel (`OFF_WORLD_PANEL`) that the game makes anew on entering the world and on every area
change. The panel holds an atomic pointer to its current object (`OFF_PANEL_SEL`) and that object's number
(`OFF_PANEL_SEL_ID`). The game writes both together, under the panel's mutex (`OFF_PANEL_LOCK`). Number 125 means
"nothing selected", and the pointer is 0 with it.

The panel's constructor does not set the pointer, so it keeps whatever the memory held before. When the inventory
opens, the game reads that as a pointer and crashes. This does not happen every time, only when the memory given to the
new panel held other data.

`panel_init` is called from `h_ingame_update` twice: at the start of the update and right after the planner tick
(`PLANNER_TICK`). If a task run in that tick makes the new panel, the panel is handled in the same frame. When a new
panel first appears, `panel_init` takes the panel's mutex and, if the number is still 125, sets the pointer to 0, as the
game's own reset (`PANEL_RESET`) does. If the mutex is held, the check is repeated on the next call. The pointer does
not own the object (the panel's cache holds the objects), so clearing it frees nothing. The log line is `world panel:
unset object pointer cleared (…)`.

## Entering the world and changing areas

### World session

A world session is the connection to an area server. It is created on entering an area and destroyed on leaving it;
it holds the player object, which has its own input mode byte.

When a session is created, it:

- sets the player's input mode to the current one;
- adds its record (`SESS_LISTENER_VT`) to the `SET_MODE` listener list. On every mode change this record sends packet
  539 with the new mode to the server.

The hooks on the record's methods remember the session (`h_sess_notify`) and forget it when the record is destroyed
(`h_sess_dtor`, `h_sess_ddtor`), setting the `zone_reset` flag. The flag makes `h_to_pad` treat the next frame as the
first frame of a new world. The session is needed for skills and for the player's input mode.

### Entering already on the controller

When the world is entered with controller mode already enabled, the mode does not change: the server is not told
about the controller, and the library does not learn the session. So on the first frame of the world `h_to_pad` calls
`sess_announce`:

1. it finds the session record in the `SET_MODE` listener list (the list address is taken from the code of
   `SET_MODE`);
2. it calls the record's notify method with the old mode `kb_mode` and the new mode 2; the input mode itself does not
   change.

If the list has no session record, the input mode goes back to mouse on the first frame, the UI is built with the
mouse scheme, and controller mode is enabled the normal way ([enabling steps](#enabling-steps)).

### First UI build

The first UI build is started by the check in the in-game update, which runs before `h_to_pad` in every frame. So
`h_ingame_update` waits for the decision of `h_to_pad` for this world and then builds the UI once, directly with the
controller scheme. If no decision arrives within 2 seconds, the mouse scheme is built first and the controller scheme
after it.

### Changing areas

When the area changes, the session is created anew and the same steps run for the new world.

## Skills

### Why skills are not executed

The player controller handler (`PLAYER_VT[20]`) passes button presses to the action dispatcher, which rejects them if
the scheme of the built UI differs from the scheme derived from the setting. With the controller, scheme 1 is built.
With the [corrected read](#correcting-the-read) the setting yields 1 too, and the dispatcher passes controller skills by
itself. Without it the setting yields 0, so controller skills are not executed, and the game gives no indication of it.

The built scheme is stored in the scheme object (its address is in the in-game state at `OFF_WORLD_HUD`) as a scheme
byte and a “scheme is set” byte.

### Scheme substitution

Only while the breakpoint is not set:

- For the duration of the handler call, `h_slot20` writes “scheme is set, scheme 0” there, which makes the
  dispatcher's check pass, and restores the real values right after the call.
- Action execution (`PLAYER_VT[25]`) calls UI panels that read the same scheme. So `h_slot25` restores the real scheme
  for the duration of the execution and then puts 0 back.

> [!WARNING]
> The handler also calls UI panels directly, and they see the substituted scheme 0 as well. With the “Overlay Map”
> action on the “Secondary Skill Set” (LT), the game crashes this way
> ([#2](https://github.com/coperius/PoE2Pad/issues/2)). With the corrected read nothing is substituted.

### When the scheme is not substituted

- **While the D-pad, Start, Back, L3 or R3 is pressed** (byte 0 of the state). The handler processes these buttons
  itself, without the dispatcher, and calls UI panels directly. A panel that sees the substituted scheme 0 takes the
  mouse branch and accesses an element that does not exist in the controller UI, through a null pointer.
- **If the handler's `OFF_PLAYER_INPUT_IDLE` byte is non-zero:** in this state the handler returns immediately without
  processing the buttons.
- **While there is no session** and **while the controller scheme is not built.**

> [!NOTE]
> Without the breakpoint, a skill pressed at the same time as one of the byte 0 buttons is not executed: these buttons
> do not need the dispatcher's check, and the scheme is not substituted while they are held.

## Cursor and mouse

In controller mode the game does not hide the system cursor and highlights the elements under it. While the game is on
the controller and the game app is active, the cursor and the mouse behave as chosen in the PoE2Pad menu, “Cursor in
Controller Mode” (the `cursorMode` preference, [preferences](app.md#preferences-and-the-players-file)):

| Item | Cursor | Mouse and trackpad events |
|---|---|---|
| “Hide” (default) | hidden | dropped |
| “Hide When the Mouse Is Idle for 5 Seconds” | shown while less than 5 seconds have passed since the last mouse event | reach the game |
| “Show” | shown | reach the game |

A timer (`cursor_tick`, every 0.1 seconds) hides and shows the cursor; an AppKit event filter drops the events. An event
that reaches the game shows the cursor at once. A change of the item takes effect without restarting the game.
