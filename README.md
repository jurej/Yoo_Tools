# Yoo Tools (SketchUp Extension)

Repository root folder: **`Yoo_Tools`**.

## Features

- **Slope overlay**: Shows the slope of the face under your mouse cursor:
  - **Angle (°)** relative to horizontal (0° = flat, 90° = vertical)
  - **Grade (%)** where \(grade = \tan(angle) \times 100\)
- **Align to Axis (Coplanar)**: Moves vertices from selected faces/edges onto a plane through a picked anchor vertex, perpendicular to a chosen axis (world, current model axes, or local group axes). Optional colinear loop simplification and soft-edge dissolve between coplanar faces.
- **Draw Line at Slope**: Draw connected line segments at a fixed slope, entered in VCB as percent or degrees.
- **Round Corner**: Round or bevel selected edges between two faces. **Auto-caps the offset per edge** based on adjacent face geometry, preventing overlapping/self-intersecting faces in tight corners (the main improvement over Fredo6 RoundCorner). **Cube-style corners** where three mutually perpendicular selected edges meet get one **shared vertex blend** (spherical patch in round mode, faceted cap in bevel) instead of three conflicting corner caps.

## Requirements

- SketchUp **2019+**

## Install (manual)

1. Close SketchUp.
2. From the **`Yoo_Tools`** repo folder, copy `yoo_tools.rb` and the `yoo_tools/` folder into your SketchUp Plugins directory:
   - Windows (typical): `%AppData%\SketchUp\SketchUp 20XX\SketchUp\Plugins`
3. Start SketchUp.

## Use

### Slope overlay

- **Plugins → Slope Overlay** (or **Yoo_Tools** context submenu) toggles the overlay tool on/off.
- Hover over a face or edge to see slope.

### Align to axis

1. Select one or more **faces** and/or **edges**.
2. **Plugins → Align to Axis (Coplanar)** or **Yoo_Tools → Align to Axis (Coplanar)**.
3. Adjust options (see overlay near cursor):
   - **Frame**: **World** or **Current axes** (model axes). Use **[** / **]** or arrow keys to cycle.
   - **Axis**: **X**, **Y**, **Z**, or **A** for **Closest** (pick axis most aligned with average face normals). Keys **X Y Z A**.
   - **1**: toggle **Colinear cleanup** (default on): simplifies outer/inner loops with tolerance `1e-4` model units; rebuilds faces when possible.
   - **2**: toggle **Stray edges**.
4. **Click** a vertex to use as the **anchor** (plane passes through it). One undo step for the whole operation.

If colinear rebuild fails for a face, the operation **aborts** and the model rolls back (nothing partially applied).

### Draw line at slope

1. Start **Plugins → Draw Line at Slope** or **Yoo_Tools → Draw Line at Slope**.
2. In VCB, enter slope as:
   - **Percent**: `12%`, `-8.5%`
   - **Degrees**: `7deg`, `-12.5deg` (or shorthand `7d`)
3. Click first point.
4. Click next point(s). The tool keeps clicked XY direction and auto-solves Z so each segment keeps exact slope.
5. Positive values slope up, negative values slope down.

### Round Corner

1. Select one or more edges that have **exactly two adjacent faces**.
2. Start **Plugins → Round Corner** or **Yoo_Tools → Round Corner**.
3. In the VCB enter either:
   - A **length** for the offset (e.g. `0.5"`, `12mm`, `1.25`).
   - A **segment count** ending with `s` for round mode (e.g. `8s`, `16s`, range `1..60`).
4. Keys (avoids single-letter tool shortcuts):
   - **Tab** = cycle **Round** ↔ **Bevel**.
   - **Ctrl+Tab** (**Option+Tab** on Mac — SketchUp “copy” modifier) = toggle soft/smooth on round arcs.
   - **F6** = toggle auto-cap on/off (default ON).
5. **Click** in the viewport or press **Enter** to apply.

Edge preview colors:
- **Green**: will round at requested offset.
- **Orange**: was auto-capped to a smaller safe offset (tight corner).
- **Red**: would overlap and cap is OFF (will fail or self-intersect).
- **Cyan/teal**: shares a vertex with another selected edge (included in the batch; leaf edges are processed first).

The auto-cap improvement: for every selected edge, both adjacent faces are inspected at each endpoint. The offset is clamped so the new offset edge cannot cross the neighbouring face boundaries, keeping geometry valid even when offsets approach the face's available space.

Adjacent edges in one selection are applied one at a time (leaf-first), except when **three orthogonal edges share one vertex** (typical box corner): those are processed **together** with a single equal-radius blend at that vertex. Other multi-edge joints still round by picking the **two primary faces** (largest angle between normals). Queue entries are re-resolved by **persistent ID** each step after mesh updates. Very tight non-orthogonal corners may still need a smaller offset or a second pass.

### Limitations

- Locked or mixed nested contexts: geometry is skipped or **Local group** may be unavailable (warning in overlay).
- Complex holes, non-planar results, or invalid loops after move can cause rebuild failure (undo restores).
- **Round Corner**: very tight multi-edge corners may fail some edges in one go; reduce offset or run again after geometry settles.

## Development

- Run RuboCop (optional but recommended):
  - `gem install rubocop rubocop-sketchup`
  - `rubocop`
