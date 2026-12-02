# Custom Controls JSON Format

pziOS stores touch and virtual gamepad layouts as JSON (`TouchLayout`). You can export your current layout, ask an AI (Claude, Gemini, etc.) to design custom button themes, shapes, radial pie wheels, toggles, macros, or swipe buttons, and import it back in **Settings → Controls → Edit touch layout (or Edit gamepad layout) → Saved → Import JSON / Export JSON**.

## Top-level structure

```json
{
  "opacity": 0.9,
  "theme": {
    "shape": "circle",
    "fill": "#1A1A1A73",
    "activeFill": "#E64D33BF",
    "border": "#FFFFFF99",
    "borderWidth": 2,
    "textColor": "#FFFFFF",
    "blur": false
  },
  "items": [ ... ]
}
```

- `opacity`: `0.2` to `1.0` (global translucency).
- `theme` *(optional)*: default `ControlStyle` inherited by every item unless overridden by its own `style`.
- `items`: array of `TouchItem` objects.

## `TouchItem` fields

| Field | Type | Description |
|---|---|---|
| `id` | string | Unique identifier (e.g. `"atk"`, `"wheel"`). |
| `kind` | string | Control type (see below). |
| `label` | string | Short text on the control (up to 8 chars; `""` for sticks). |
| `code` | int | Action code depending on `kind`. |
| `x`, `y` | number | Normalized screen center (`0.03`..`0.97`). |
| `size` | number | Base diameter in points (`24`..`200`; buttons typically `44`..`62`, sticks `130`). |
| `children` | array *(optional)* | Nested `TouchItem` buttons for `kind: "radial"`. Child `x`/`y` are `0`. |
| `style` | object *(optional)* | Per-control `ControlStyle` overriding `theme`. |
| `menu` | object *(optional)* | Menu geometry & trigger config for `kind: "radial"`. |
| `behavior` | object *(optional)* | Latching toggle, multi-key macro, repeat, or directional swipe actions. |

### Control `kind` values

- `"key"` — Keyboard key. `code` is the GLFW key code (`A`–`Z` = `65`–`90`, `0`–`9` = `48`–`57`, `Space` = `32`, `Left Shift` = `340`, `Left Ctrl` = `341`, `Left Alt` = `342`, `Tab` = `258`, `Esc` = `256`, `Enter` = `257`, `Backspace` = `259`, `F1`–`F12` = `290`–`301`, `=` = `61`, `-` = `45`).
- `"mouse"` — Mouse button (`0` = Left, `1` = Right, `2` = Middle).
- `"scroll"` — Zoom / mouse wheel (`1` = Zoom In, `-1` = Zoom Out). Auto-repeats while held.
- `"radial"` — Expandable menu containing `children` (`key`, `mouse`, `scroll`, `padbtn`, `padtrig`). Configure via `menu` (below).
- `"stick"` — Movement joystick (WASD).
- `"aimstick"` — Aiming joystick (holds RMB and aims cursor around the player).
- `"keyboard"` — Toggles the iOS on-screen keyboard.
- `"padstick"` — Virtual gamepad stick (`0` = Left, `1` = Right).
- `"padbtn"` — Virtual gamepad button (`0` A, `1` B, `2` X, `3` Y, `4` LB, `5` RB, `6` Back, `7` Start, `9` L3, `10` R3, `11` D-pad Up, `12` Right, `13` Down, `14` Left).
- `"padtrig"` — Virtual gamepad trigger (`0` LT, `1` RT).
- `"hide"`, `"mode"` — Built-in HIDE and PAD/TCH buttons (automatically preserved on import if omitted).

## Custom Design Language (`theme` / `style`)

All fields are optional; colors accept `#RGB`, `#RRGGBB`, or `#RRGGBBAA` hex strings.

| Field | Type | Values / Range |
|---|---|---|
| `shape` | string | `"circle"` (default), `"capsule"`, `"rounded"` / `"roundedRect"`, `"diamond"` |
| `cornerRadius` | number | `0`..`100` (used for `"rounded"` / `"roundedRect"`) |
| `width`, `height` | number | `24`..`240` (non-square sizes for pills or wide bars) |
| `fill`, `activeFill` | string | Normal and pressed/active background hex color |
| `border`, `activeBorder` | string | Normal and pressed/active stroke hex color |
| `borderWidth` | number | `0`..`8` pt |
| `textColor` | string | Label & SF Symbol tint hex color |
| `fontSize` | number | `8`..`36` pt |
| `icon` | string | Any iOS SF Symbol name (e.g. `"crosshair"`, `"map.fill"`, `"magnifyingglass.circle"`) |
| `blur` | boolean | `true` adds an iOS frosted-glass (`ultraThinMaterial`) backdrop |

## Custom Radial / Menu Geometry (`menu` on `kind: "radial"`)

| Field | Type | Description |
|---|---|---|
| `layout` | string | `"ring"` (circle of buttons), `"pie"` (true pie-slice wheel), `"arc"` (corner fan), `"list"` (vertical stack), `"grid"` (multi-column grid) |
| `trigger` | string | `"tap"` (tap to toggle open) or `"hold"` (press & hold, drag onto slice/button, release to trigger) |
| `radius` | number | `40`..`220` pt outer radius (for `"ring"`, `"pie"`, `"arc"`) |
| `innerRadius` | number | `12`..`140` pt inner hole radius (for `"pie"`) |
| `startAngle` | number | Starting angle in degrees (`-90` is top, `0` is right, `180` is left) |
| `sweepAngle` | number | Total angle span in degrees (`360` for full circle, `90`–`180` for `"arc"` / partial `"pie"`) |
| `columns` | int | `1`..`6` columns (for `"grid"`) |
| `gap` | number | `0`..`40` pt spacing (for `"list"` / `"grid"`) |
| `autoClose` | boolean | When `trigger: "tap"`, close menu automatically after tapping a child |

## Custom Behaviors (`behavior`)

| Field | Type | Description |
|---|---|---|
| `toggle` | boolean | `true` turns the button into a latching on/off toggle (great for Crouch, Sprint, or Aim) |
| `codes` | int[] | Multi-key chord pressed together (e.g. `[340, 69]` for `Shift + E`) |
| `repeatMs` | int | `30`..`2000` ms auto-repeat interval while held |
| `swipeUp`, `swipeDown`, `swipeLeft`, `swipeRight` | action object | Directional flick action `{ "kind": "key", "code": 82, "label": "R" }` (supports `"key"`, `"mouse"`, `"scroll"`, `"padbtn"`, `"padtrig"`, or `"codes"`) |

---

## Example 1: Frosted-Glass Hold Pie Wheel + Corner Arc + Toggle/Swipe

```json
{
  "opacity": 0.95,
  "theme": {
    "shape": "rounded",
    "cornerRadius": 14,
    "fill": "#14182099",
    "activeFill": "#F59E0BCC",
    "border": "#FFFFFF55",
    "borderWidth": 1.5,
    "textColor": "#F8FAFC",
    "blur": true
  },
  "items": [
    { "id": "stick", "kind": "stick", "label": "", "code": 0, "x": 0.10, "y": 0.78, "size": 130 },
    {
      "id": "crouch",
      "kind": "key",
      "label": "SNEAK",
      "code": 67,
      "x": 0.80,
      "y": 0.84,
      "size": 58,
      "style": { "shape": "capsule", "width": 76, "height": 46, "icon": "figure.walk" },
      "behavior": { "toggle": true }
    },
    {
      "id": "interact",
      "kind": "key",
      "label": "E / R",
      "code": 69,
      "x": 0.89,
      "y": 0.72,
      "size": 64,
      "style": { "shape": "diamond" },
      "behavior": {
        "swipeUp": { "kind": "key", "code": 82, "label": "R" },
        "swipeDown": { "kind": "key", "code": 70, "label": "F" }
      }
    },
    {
      "id": "wheel",
      "kind": "radial",
      "label": "WHEEL",
      "code": 0,
      "x": 0.50,
      "y": 0.76,
      "size": 58,
      "style": { "shape": "circle", "icon": "circle.grid.cross" },
      "menu": { "layout": "pie", "trigger": "hold", "radius": 120, "innerRadius": 38, "startAngle": -90, "sweepAngle": 360 },
      "children": [
        { "id": "w_zin",  "kind": "scroll", "label": "Z+",  "code": 1,  "x": 0, "y": 0, "size": 48, "style": { "icon": "plus.magnifyingglass" } },
        { "id": "w_map",  "kind": "key",    "label": "MAP", "code": 77, "x": 0, "y": 0, "size": 48, "style": { "icon": "map" } },
        { "id": "w_zout", "kind": "scroll", "label": "Z-",  "code": -1, "x": 0, "y": 0, "size": 48, "style": { "icon": "minus.magnifyingglass" } },
        { "id": "w_q",    "kind": "key",    "label": "HEY", "code": 81, "x": 0, "y": 0, "size": 48, "style": { "icon": "speaker.wave.2" } },
        { "id": "w_inv",  "kind": "key",    "label": "INV", "code": 73, "x": 0, "y": 0, "size": 48, "style": { "icon": "backpack" } }
      ]
    }
  ]
}
```

## Example 2: Bottom-Right Corner Arc Fan + Grid Utility Menu

```json
{
  "opacity": 0.9,
  "items": [
    {
      "id": "arc_actions",
      "kind": "radial",
      "label": "ACT",
      "code": 0,
      "x": 0.90,
      "y": 0.85,
      "size": 56,
      "menu": { "layout": "arc", "trigger": "tap", "radius": 105, "startAngle": -180, "sweepAngle": 90, "autoClose": true },
      "children": [
        { "id": "a_e", "kind": "key", "label": "USE", "code": 69, "x": 0, "y": 0, "size": 48 },
        { "id": "a_r", "kind": "key", "label": "RLD", "code": 82, "x": 0, "y": 0, "size": 48 },
        { "id": "a_f", "kind": "key", "label": "LGT", "code": 70, "x": 0, "y": 0, "size": 48 }
      ]
    },
    {
      "id": "grid_fn",
      "kind": "radial",
      "label": "UI",
      "code": 0,
      "x": 0.14,
      "y": 0.18,
      "size": 46,
      "menu": { "layout": "grid", "trigger": "tap", "columns": 2, "gap": 8, "autoClose": true },
      "children": [
        { "id": "g_h", "kind": "key", "label": "HLTH", "code": 72, "x": 0, "y": 0, "size": 44 },
        { "id": "g_c", "kind": "key", "label": "CRFT", "code": 66, "x": 0, "y": 0, "size": 44 },
        { "id": "g_m", "kind": "key", "label": "MAP",  "code": 77, "x": 0, "y": 0, "size": 44 },
        { "id": "g_f1", "kind": "key", "label": "HELP", "code": 290, "x": 0, "y": 0, "size": 44 }
      ]
    }
  ]
}
```

## Example prompt for Claude or Gemini

> Using the pziOS `TouchLayout` JSON schema (`theme`, `style`, `menu`, `behavior`), create a frosted-glass amber/slate control layout. Give me a hold-to-open pie radial wheel (`layout: "pie", trigger: "hold"`) on the right with Zoom In (`scroll` `1`), Zoom Out (`scroll` `-1`), Map (`M`), Reload (`R`), and Shout (`Q`), a latching capsule Sprint button (`toggle: true`), and keep `hide` and `mode` in the top-right. Return only valid JSON.
