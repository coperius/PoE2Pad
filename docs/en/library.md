# Library

[← Contents](README.md) · [Русский](../ru/library.md)

How the library gets into the game, which parts it is split into, which rules its code follows, how it keeps the game
from terminating on packets the client could not parse, how it works around the endless reloading of build plans,
and what goes into the log.

## Loading

### How the game loads the library

- The game refers to Steam API as `@rpath/libsteam_api.dylib`. `@rpath` is the library search folders recorded in the
  game itself (`LC_RPATH`); for the game it is `@executable_path/../Frameworks`, that is, `Contents/Frameworks` of its
  app bundle. The PoE2Pad library sits there instead of the real one.
- It exports no functions of its own. It is linked with a re-export of the real library, moved next to it into
  `steam_api_orig/libsteam_api.dylib` (referenced as `@loader_path/steam_api_orig/libsteam_api.dylib`, where
  `@loader_path` is the folder of the PoE2Pad library itself), so the macOS loader (dyld) resolves every Steam API
  function there.
- The real library is moved into a separate folder rather than renamed: in a process with the hardened runtime, dyld
  loads a library only under the file name recorded in its install name (`libsteam_api.dylib`).
- The game loads a library with a foreign signature because its own signature carries the
  `com.apple.security.cs.disable-library-validation` entitlement.

### What the constructor does

The `start` function is marked as a library constructor and runs when the library is loaded, before the game's `main`:

1. `read_pref` reads the PoE2Pad preferences (logging, button icons, cursor, language, the controller switch counter)
   and, once, the mode at game start: `startGamepad`;
   if it is missing, `gamepadMode` from earlier versions; if both are missing, controller. This mode is written to
   `gamepadMode` at once.
2. `resolve_all` finds the targets by signature and checks the field offsets
   ([target search](game-update.md#how-targets-are-found), [offsets](game-update.md#field-offsets)).
3. `matches` checks that every slot to be hooked holds the expected game function. If any slot holds a different
   function, the library hooks nothing (possible causes are in the [log](#log)). Otherwise `write_slots` writes the
   slots: `mprotect` makes the memory page writable for the write and then restores the protection.

   If the core is not found, the slots do not match or a slot write fails, `inactive` writes mouse to `gamepadMode` and
   deletes the players file: otherwise the app would show the start mode and the players of the previous launch while
   no hooks are installed.
4. The library subscribes to controller connect and disconnect notifications and starts the HID fallback, the mouse
   event filter, the cursor timer and the thread that writes the players' controller models for the app.

### Crash handler

`crash_hook_once` installs the signal handler on the first game frame (the login screen). Installing it earlier is
pointless: the game installs its own handlers at startup and would replace it.

On a crash it writes the signal, the fault address, `pc`, `lr` and the backtrace to the log, then passes the signal to
the previous handler.

## Parts

The hooks are split into two parts. The full list of hooks is in the [reference](reference.md#hooks).

| Part | What it provides | If any target is not found |
|---|---|---|
| **core** | the controller, skills, mode switching, the world UI, the session, the screen stack, co-op, the “Controller” item and the controller settings in the game options | the library hooks nothing |
| **network** | catching packet parse errors | only this part is disabled |

An offset that is not confirmed counts as a target of its part that is not found.

The core holds everything without which the controller is unplayable or the game would be left half-switched. For
example, without the “Controller” item the input method cannot be chosen in the game, and without `CFG_SET` and
`OPT_ACCEPT_SITE` the “Save” button in the options would switch the game to the mouse. Only these are enabled
separately:

- the input mode message (`TOAST_VT`): without it, the game's message names the mouse when the controller turns on;
- the number of an unparsed packet in the log (`PKT_HANDLER_VT`): parse errors are caught without it.

## Constraints

Rules that all library code follows, and new code must follow too.

- **The game executable is not modified.** It is signed by the game developer: after a change the signature becomes
  invalid, and macOS will not run the file. The library writes only to vtable slots (which are data), and only if
  every slot holds the expected game function.
- **Game state is changed only on the main thread**, from calls made by the game itself (`h_to_pad`,
  `h_ingame_update`, `h_setting` and the other hooks). The controller manager methods touch only the library's own
  data.
- **The input mode and the UI scheme are changed with the game's functions** (`SET_MODE`, `SET_UI_SCHEME`), one step
  per frame, and not while a screen is open above the world or the game forbids the switch.
- **Two UI builds never run at the same time.**
- **The library writes the game setting only when it differs**, and only with the `switching` flag set.
- **New code writes no files and no macOS preferences from a game frame.** A separate thread writes the players'
  controller models for the app ([details](app.md#preferences-and-the-players-file)). The current exceptions are the
  log (`say`) and `gamepadMode` on a choice in the game options (`write_pref` from `h_setting`).
- **The code contains no game addresses.** `resolver.h` finds the addresses, and the field offsets are `OFF_*` from
  `sigs_gen.h`; the few exceptions are listed below.

The only numbers written literally in `gamepad.m` are:

- the slot numbers of the hooked vtables (they are also in `spec.py`; change both);
- the label string numbers `LABEL_PAD` and `LABEL_WASD`;
- the memory allocator tag;
- the engine's controller state format and standard C++ layouts (`shared_ptr`, `std::exception`, `type_info`);
- the world panel's "nothing selected" number `PANEL_SEL_NONE` (125): the instruction holding it is part of the
  `PANEL_RESET` signature, so with another number the panel fix turns itself off
  ([world panel](input-mode.md#world-panel));
- the header of the listener lists (`list[0]`, `list[1]`, the record at `list + 8`);
- the size of a dropdown item (16 bytes);
- the assignment flag in the result of `PAD_OF` and in the argument of `PAD_ASSIGN` (bit 32).

If anything in the last three items changes in a new build, it has to be found in a disassembler and fixed in the code.

## Packet parse errors

This part is not related to the controller: it keeps the game from crashing on a packet the Mac client could not
parse.

When the client meets such a packet, it throws an exception; nothing catches it, and the game terminates. How this is
worked around:

- `guarded` calls the in-game update inside an exception handler.
- `net_catch` writes the error text (which contains the packet number and name) and the first bytes to the log and
  discards the buffered input, and the game keeps running.
- Exceptions of other types are also logged and swallowed.
- `h_pkt_handle` logs the number of the unparsed packet before the exception is thrown.
- Each kind is caught at most 30 times per run. After that the exception is passed on and the game terminates, as it
  would without PoE2Pad.

The handler works only if the targets of the network part are found: `PKT_HANDLE` and the receive stream fields. The
number of an unparsed packet is logged if the `PKT_HANDLER_VT` vtable is found as well.

> [!IMPORTANT]
> The handler does not remove the cause. Use the packet number from the log to work out the packet format and fix the
> parsing.

## Build plans

This part is not related to the controller either. The game watches its build plan folder (`Preferences/BuildPlanner`)
and every plan file in it with `kqueue`: `EVFILT_VNODE` with `NOTE_DELETE`, `NOTE_WRITE`, `NOTE_EXTEND` and
`NOTE_ATTRIB`. On any event it loads all plans again.

On the Mac `NOTE_ATTRIB` events keep arriving on the plan files; the cause is not known. The game reloads the plans many
times a second (about a thousand `[BuildPlanner] Successfully loaded build` lines a minute in the game's `Client.txt`).
The plan list in the skills window stays empty, the selection in the gem panels jumps back to the first skill, and the
plan icon in the skill tree flickers. Without plan files this does not happen. Without PoE2Pad the behavior is the same,
and on Windows a plan is loaded once.

`h_kevent` interposes `kevent` (the `__DATA,__interpose` section) and, in calls from the game's code, removes
`NOTE_ATTRIB` from `EVFILT_VNODE` registrations, for all of the game's file watches, not only the plans. Only the
reaction to attribute changes is lost: write, extend and delete events still reach the game. Calls from other libraries
pass unchanged. The interposer uses no addresses found by signatures: it recognizes a call from the game's code by the
bounds of the game's `__text` section. So it works even when the core is not found. The log line is `build plans: the
game's file watch registered without NOTE_ATTRIB`.

## Log

The log is `~/Library/Logs/PoE2Pad/gamepad.log`. It contains the result of the search and of the hooking, mode and UI
scheme switches, controller connections and network errors.

- **When it is written.** While the `logging` preference is on (the “Keep Log” menu item); it is off by default. A
  crash record is written even when the preference is off.
- **How long it is kept.** The records of game launches of the last 7 days (`LOG_DAYS`), counted by date. Before the
  first record of each launch the library writes a line with the launch date and time (`=== 2026-12-16 10:33:05 ===`).
  At load `log_trim` removes from the file everything before the first such line of the last 7 days.
- **Language.** The one selected in the PoE2Pad menu “Language”; with “System”, the system language if there is a
  translation for it (currently Russian and Traditional Chinese), otherwise English. The library re-reads the preference every 60 frames (about once a
  second), so the language changes at once.
- **Translations.** Log messages in the code are English and double as keys (`tr("…")`). The translations are in
  `lang/<code>.lproj/Localizable.strings`, next to the app's strings; `build.sh` embeds each file into the library as
  section `__TEXT,__l10n_<code>`.
- **Identifier keys.** Where other languages translate the same English word differently, it gets separate keys
  (`core_found`, `network_found`) whose English values are in `lang/en.lproj/Localizable.strings`.

### Log lines

The lines are quoted in English.

#### Normal startup

| Line | Meaning |
|---|---|
| `search: core found, network found` | the targets of the core and the network part are found |
| `input method in game settings: dropdown vtables N` | the dropdown vtables are found |
| `game settings: added "Controller" to the input method list (item N)` | the item is added; logged when the game options are opened |
| `hooks installed (N)` | all slots matched and are hooked |
| `world panel: unset object pointer cleared (…)` | a new world panel held leftover memory instead of a pointer, and the library set it to 0 ([world panel](input-mode.md#world-panel)) |
| `build plans: the game's file watch registered without NOTE_ATTRIB` | the `kevent` interposer took effect ([build plans](#build-plans)) |

#### Update needed for a new build

The update procedure is in [new game version](game-update.md#update-procedure).

| Line | Meaning | What to do |
|---|---|---|
| `address search took N ms, functions not found: N` | search summary | if not 0, update |
| `search: <name> — address … (reference build …)`, `search: vtable <name> — address …`, `search: call site <name> — address …` | the target is found at a new address | the address goes into `spec.py` |
| `search: MGR_STUBS — …` | the new values of slots 3–12 of `MGR_VT`, in order | for `MGR_STUBS` in `spec.py` |
| `search: <name> — N matches, not found` | the function changed, or the signature is not unique | update |
| `search: <name> — N of M signature instructions match` | the function is found but has changed after its first instructions | [in-game check](game-update.md#in-game-check); update the header with the next update |
| `search: vtable <name> — N candidates, not found` | with 0: the functions or the slot numbers changed; with N > 1: several vtables satisfy the same conditions | update; check the slot numbers in `spec.py` and `gamepad.m` |
| `search: <name> — anchor … not found`<br>`… no branch at the offset in anchor …`<br>`… branch target does not match the signature`<br>`… vtable not found`<br>`… slot target code does not match`<br>`search: call site … — function not found`<br>`search: could not parse the image` | the target is not found | update |
| `search: call site <name> — not found in function …, any call from the function counts` | the function is found but has changed near the call | find the call site in a disassembler, then update |
| `search: manager stubs — N candidates, not found` | the manager vtable changed | update |
| `search: offset <name> — instruction at <function>+0x… (reference build +0x…)` | the instruction, together with the ones before it, is found at a new place in the function | update the header with the next update |
| `search: offset <name> (…) — no instruction in <function> (reference build +0x…), disabling …` | the object layout may have changed | update; the generator gives the new value or position |
| `core targets not found …` | no core; no hooks installed (only the `kevent` interposer works) | update |
| `network disabled…`, `network: numbers of unparsed packets are not logged…`, `input mode change message disabled…` | the targets of the network part or of a separately enabled hook are not found | update |

#### Other failures

| Line | Meaning | What to do |
|---|---|---|
| `<what>: slot N = …, expected … — a different function in the slot, installing no hooks` | the slot does not hold the function the search found (for example, another library has already changed the slot) | find out what changed the slot, or check the slot numbers in `spec.py` and `gamepad.m` |
| `hook installation aborted at step N` | a slot could not be written; some slots are already hooked | investigate the `mprotect` error in the preceding line |
| `CRASH: signal …` and the lines after it | a crash; game addresses are unslid | [targets found, but support does not work](game-update.md#targets-found-but-support-does-not-work) |
| `network: packet parse error caught …`, `incoming packet not parsed: pid N` | the client could not parse a packet | work out the packet format |
| `network: foreign exception …` | an exception of another type was swallowed | find its source |
