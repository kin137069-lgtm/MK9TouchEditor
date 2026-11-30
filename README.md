# MK9TouchEditor

An injected dylib that adds a per-button move + resize editor to the
touch controls of the MK9 iOS port (the `MK9TouchOverlay` class).

## What it does

The game's touch overlay is one native ObjC class. Its `-controlLayout`
returns a 120-byte struct (14 float points + one shared `size` + one
shared `pitch`), and there are no per-button size or position values in
the game code — so moving or resizing one button alone needs a runtime
tweak, which is what this is.

- **Gear button** (44×44, top-left corner of the game screen) toggles
  edit mode.
- **Default layout** (phone-like, MK Mobile style): the stock layout
  spreads all 10 buttons across the screen like a physical
  controller. This dylib's built-in default instead puts the joystick
  bottom-left, the four face buttons as one big 2×2 cluster
  bottom-right, the four shoulder buttons small in a row along the
  top-right, and Back/Start small top-left next to the gear button.
  This default applies whenever a control has no saved override.
- **In edit mode:** tap a button (or the joystick base) to select it —
  a yellow ring shows the selection. Drag it to move it. A panel at the
  top-center has a slider (0.5×–2.0×) to resize the selected control,
  plus **Reset** (this control) and **Reset all** — both restore the
  phone-like default layout, not the stock one. The panel also has a
  **Fade** slider (10–100%) that fades all the controls in or out, and
  a **Free joystick** switch: when on, the joystick appears wherever
  your thumb lands in the lower-left instead of sitting in one fixed
  spot.
- **Button art (v6):** the stock letters are replaced by icon drawings —
  each of the four attack buttons has its own picture (generated white
  silhouettes): a front-facing fist for Front Punch, a side-profile fist
  for Back Punch, a foot-forward leg for Front Kick, and a roundhouse leg
  for Back Kick. The other buttons keep the v5 drawings cropped from the
  user's MK-mobile layout image — a blue fist for Block, a throwing
  figure for Throw, a tag for Tag, a chevron for Flip Stance, pause bars
  for Start, and a chevron drawn in code for Back. No text on the buttons. The buttons are dark
  metal with a glow ring in each button's colour. There is no separate
  X-Ray button: the overlay only has 10 buttons and a combined LT+RT
  press cannot be injected from here, so X-Ray stays as stock — hold
  Block + Flip Stance together.
- **Persistence:** overrides are saved in `NSUserDefaults` under
  `MK9TouchEditorLayoutV1` (per control: `dx`, `dy`, `scale` in points,
  relative to the stock layout) on drag end, slider change, and Done.
  The free-joystick flag (`MK9TouchEditorFreeStickV1`) and fade level
  (`MK9TouchEditorFadeV1`) are saved when changed. Edit mode itself is
  never persisted — the game starts in normal mode.
- **Outside edit mode** the game behaves exactly as stock: every
  swizzled method calls the original implementation unchanged.

## How it hooks

From a dylib constructor, using only public ObjC runtime APIs
(`method_setImplementation` — never raw method-list writes, because
the game binary uses relative method lists with ptrauth-signed IMPs):

- `-controlLayout` — calls the original, then applies stored per-control
  offsets. The joystick moves by translating points 0–3 together; its
  size follows `pitch`, which the stick's scale multiplies.
- `-controlFrame:` — returns a per-button frame (the shared `size`
  field cannot express per-button sizes).
- `-hitTest:withEvent:` — lets the gear button and panel (subviews of
  the overlay) receive touches; claims every touch for the overlay
  while edit mode is on.
- Touch handlers — in edit mode a touch is editor input and the game
  never sees it.
- `-drawRect:` — paints the selection highlight ring.
- `-layoutSubviews:` — installs and positions the editor UI.

## Build

Xcode dynamic-library target (MH_DYLIB, arm64, iOS 18 SDK, deployment
target iOS 17). Links only Foundation and UIKit. Built unsigned — the
sideload tool signs it at install time.

```sh
xcodebuild -project MK9TouchEditor.xcodeproj \
  -target MK9TouchEditor -configuration Release -sdk iphoneos \
  CODE_SIGNING_ALLOWED=NO
```

Output: `MK9TouchEditor.dylib`.

## Injection

1. Copy the dylib to `Payload/com.mtk9.ios.app/Frameworks/MK9TouchEditor.dylib`.
2. Add an `LC_LOAD_DYLIB` command to the MK9 binary pointing at
   `@executable_path/Frameworks/MK9TouchEditor.dylib` (there is slack
   after the load commands, so no file offsets need to move).
3. Re-zip the IPA. The sideload tool signs the app and the dylib at
   install time.

## Known limitations

- Hit-testing still uses the game's shared hit radius (0.7 × size):
  a button enlarged past ~1.4× responds only inside the stock radius
  around its center. Moving a button works fully — the hit test follows
  the moved center.
- Rebinding what a button *does* is out of scope: the button-bit →
  game-action mapping lives in the game core, not in the overlay.
- Editing requires no physical controller connected (the game's
  0.5 s controller poll resets overlay state on controller changes).
