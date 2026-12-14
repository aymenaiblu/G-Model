<p align="center">
  <img src="Resources/AppIcon.png" width="180" alt="G-Model logo">
</p>

# G-Model

[![DOI](https://zenodo.org/badge/DOI/10.5281/zenodo.25172603.svg)](https://doi.org/10.5281/zenodo.25172603)

**Photogrammetric reconstruction, engine comparison and plan/section drafting for heritage documentation.** Developed by **Aymen Aiblu** ([ORCID 0009-0007-5737-7430](https://orcid.org/0009-0007-5737-7430)).

G-Model is a native macOS app (SwiftUI, Apple Silicon) that turns a [G-Frames](https://github.com/aymenaiblu/G-Frames) image set, or any folder of photos, into a 3D model. It produces a coloured point cloud, a textured mesh, plans and sections, and a methodological report (PDF and HTML, with figures). In the Model tab you can level, rotate, cut, measure and georeference the result, then export it for the web (GLB), Blender, ArchiCAD and AutoCAD. It drives two proven photogrammetry engines and can run both on the same images for comparison:

- **COLMAP + OpenMVS:** your own open-source builds. Every step, parameter and measurement is recorded.
- **Apple Object Capture:** RealityKit's photogrammetry on the Mac's GPU. Fast, but closed source.

It was built for remote documentation of the Old Town of Ghadames (Libya), a UNESCO World Heritage Site, as part of doctoral research at Carleton University's School of Architecture and Urbanism.

> **Status (v1.4.3):** the drawing geometry, section rendering, mesh simplification, file writers, geodesy, control-point fitting, measurement maths, camera handling, photo placement (PnP), the COLMAP model reader, control-point registration and tie-point injection are checked against synthetic data or reference libraries (including an E57 reader checked against libE57 and a COLMAP reader checked against pycolmap) (see [`validation/`](validation/)). The reconstruction pipelines are wrappers around COLMAP, OpenMVS and Object Capture. Their results on real heritage data are being evaluated as part of the research.

## Install (no Terminal)

Requires macOS 14 or later.

**With Xcode** (free in the Mac App Store):

1. Double-click **GModel.xcodeproj**.
2. Choose **Product › Archive**.
3. In the Organizer, right-click the archive and choose **Show in Finder**.
4. Right-click the `.xcarchive` and choose **Show Package Contents**, then open **Products › Applications**.
5. Drag **G-Model.app** to Applications (replace the older version).

**Without Xcode:** double-click **Install G-Model.command**. If macOS blocks it, open **System Settings › Privacy & Security**, click **Open Anyway**, then double-click the file again.

## First launch: tools

Open **G-Model › Settings**. G-Model looks for `colmap`, `InterfaceCOLMAP`, `DensifyPointCloud`, `ReconstructMesh`, `RefineMesh` (optional) and `TextureMesh`. It searches, in order:

1. your login-shell PATH,
2. the usual Homebrew and build folders,
3. Spotlight.

If a tool shows as not found, click **Choose…** and select the executable in your build folder. Object Capture needs nothing extra.

## Point clouds: no fixed limits

**G-Model › Settings › Point clouds** sets every point count; raise them for large models when the Mac has the memory (roughly 40 bytes per point while G-Model works on a cloud, so 50 million points need about 2 GB):

- **Cloud sampled from an Object Capture mesh:** by quality (1 / 3 / 6 million) or 1 to 100 million. Also in the Reconstruct tab.
- **Largest cloud to load when a file is opened:** 12 million (default) to 100 million, or every point in the file.
- **Points drawn in the 3D views:** 2 to 30 million (5 million by default). Only the display is thinned; measurements, edits and exports keep every loaded point.
- **Points used for plans and sections:** 4 to 32 million (8 million by default).

## The four tabs

1. **Reconstruct.** Choose a G-Frames output folder, any folder of photos, or a folder of 360° photos (or drop it on the window). Pick the engine (or **Both**), the quality and the outputs, and click **Build 3D Model**. Each run goes to `<set>_gmodel/run_<date>/`.
2. **Model.** Open the result, or any mesh (OBJ, PLY, USDZ, USD, STL, DAE) or point cloud (PLY, E57, PTS, XYZ, TXT, CSV), to view, orient, cut, measure, georeference and export it.
3. **Alignment.** A cameras workspace in two or three panes: the photo list (with the 3D points each photo gave), the model with the cameras floating around it, and the view through any camera. Calibrate cameras, place photos with control points, and re-run COLMAP: without bad images, with relaxed settings, with added photos, with manual tie points or with control points.
4. **Plans & Sections.** Cut plans and draw section lines A–A′ on them; what lies below or beyond the cut is shown faded. Zoom, fit, dimension, add levels and notes in mm, cm or m, and export a PDF at scale, PNG, DXF or SVG.

## 360° photos

G-Model recognises 360° photos in the folder you choose: **equirectangular** panoramas (2:1, stitched) and **dual-fisheye** photos straight from the camera (two lens circles side by side, e.g. Insta360 `.insp`). The Reconstruct tab shows how many 360 shots it found; with **Convert to perspective views** on (the default), each shot becomes 16 ordinary 90° views before reconstruction:

- 8 around the horizon (every 45°), 4 looking up 40° and 4 looking down 40°;
- the area within 30° of straight down (hand, stick, tripod, camera body) is masked, so it is not matched or reconstructed;
- dual-fisheye: each view is taken from **one lens only** (no stitching, so no stitch seams). Insta360 files carry the factory lens calibration (a unified omnidirectional model with distortion), which G-Model reads; it then refines a common radial scale and the back lens's orientation so the two lenses agree where they overlap. Other dual-fisheye cameras use an estimated 200° equidistant model with the same refinement;
- with **COLMAP**, each view direction is its own exact, fixed PINHOLE camera and the 16 views of a shot are one **rig** (COLMAP 3.12 or later) with fixed relative poses, including the lens separation from the factory calibration; if the rig reconstruction fails, the views are reconstructed as separate photos. Up to 25 shots are matched exhaustively, more sequentially (in file-name order, so name the shots in capture order). COLMAP is recommended for 360 photos;
- with **Object Capture**, the views are used as unordered photos with the masks.

The views, masks and `views360.json` (layout, lens model, rig poses) are kept in `run_<date>/views360/`, and the method report records the conversion. In the Alignment tab, **One per 360 shot** shows one camera per shot instead of 16.

Shooting: move 1–2 m between shots at a steady height, use the camera's highest-resolution photo mode, and keep people out of the shots. 360 cameras give much less detail per direction than an ordinary camera: use them for the whole space, and ordinary photos for detail.

## Model tab

**Opening files.** Meshes: OBJ (with its MTL and textures), PLY, USDZ, USD, STL, DAE. Point clouds: PLY, **E57** (every scan in the file with its pose; Cartesian or spherical coordinates; floating-point, integer and scaled-integer fields; invalid points skipped; RGB colour or intensity) and PTS, XYZ, TXT or CSV text clouds. Clouds larger than the loading limit (12 million points by default; **G-Model › Settings › Point clouds**, up to every point in the file) are thinned evenly on loading. **RCS / RCP** (Autodesk ReCap) are closed formats that only Autodesk software reads: in ReCap Pro choose **Export › E57** (or PTS) and open that file. Files are turned upright by convention: OBJ, USD and other scene files are Y-up, COLMAP / OpenMVS results use COLMAP's frame, PLY, E57 and text clouds are Z-up; **Orient › Rotate X ±90°** corrects any file that lies on its side.

The original file is never changed. Orientation, scale and deletions are kept separately, so every step can be undone (**Edit › Undo Model Edit**, or Command-Z on the keyboard). **File › Save Model Edits** (Command-S) stores them in `<model>.gmodel.json` next to the model; they come back when you open the model again.

**Background and units.** **Background** in the toolbar sets the 3D view to Dark, Grey, White or a Custom colour (the grid switches to dark lines on light backgrounds; the choice is remembered). Once the model is in metres, **Measure › Scale › Show lengths in** shows lengths in mm, cm or m (areas in m², or mm²/cm² when small). **Plans & Sections** in the toolbar sends the levelled, scaled and cleaned model to the Plans & Sections tab.

**Views.** Top, Bottom, Front, Back, Left, Right and 3D buttons in the toolbar (also in the **View** menu, Command-1 to Command-7 on the keyboard). **Perspective / Orthographic** switches the projection; orthographic keeps sizes true to scale, as in a drawing. **Axes** shows red X, green Y and blue Z at the origin; **Grid** shows a ground grid at Z = 0 with its spacing labelled.

**Orient** panel:

- **Auto-level**: finds the largest plane within 45° of horizontal (the floor or ground; any plane if there is none), puts it at Z = 0 with up along +Z.
- **Level from 3 points**: click three points on the floor.
- **Square to the main walls**: turns the main wall direction onto X.
- **Align a wall with X**: click two points along a wall.
- **Rotate**: ±1°, ±5° and ±90° about X, Y or Z, or any angle you type. The model turns about its centre; the axes stay fixed.
- **Set origin**, **Centre on origin with base at Z = 0**, and **Reset**.
- Display: point size (clouds), **Shaded** (shows surface relief on textured meshes), and **Flip texture vertically** (only if a texture looks scrambled).

**Edit** panel:

- **Lasso**: drag around unwanted parts (trees, people, neighbouring buildings) and choose **Delete** or **Keep** for the inside. The lasso cuts through the whole depth, so use the Top, Front or side views.
- **Crop box**: six sliders in model coordinates, then **Keep inside** or **Delete inside**.
- **Restore all** brings back everything deleted.

**Measure** panel:

- **Point**: coordinates (and latitude, longitude, height and UTM once georeferenced).
- **Distance**: length, horizontal length, ΔX ΔY ΔZ, height difference, slope, and direction from +Y (bearing from north once georeferenced).
- **Path**: length and plan length. **Area**: true area of the outlined polygon, its plan area and perimeter.
- **Model**: size along X, Y and Z, height range, plan box area, surface area (meshes), vertex/face or point counts.
- Measurements are drawn on the model with labels and follow every rotation and scale change. Type a measurement's **Real length** and click **Set scale** to make the model metric.

**Geo** panel (georeference):

- **Map pin**: an Apple Maps map (search a place, click to place the pin). The pin is the model origin; enter its height and the **heading** of the model's +Y axis (clockwise from north). The model must already be in metres.
- **Control points**: click a point on the model, then enter its latitude, longitude and height (or click it on the map). With 3 or more points G-Model fits scale, rotation and position (Horn's method); with **Keep level**, 2 or more points fit plan position, rotation and scale only. Each point's residual and the RMS are shown. **Apply to model** folds the fit into the model, so its coordinates become metres east, north and up from the first control point.
- Heights are treated as ellipsoidal (WGS84). Heights above sea level differ by the local geoid height.

**Export** panel: choose formats, then **Export…**. G-Model writes `<model>_export/` with a README that says which file goes where.

| Format | For | Notes |
| --- | --- | --- |
| GLB | Web pages, GitHub, CesiumJS, Blender | Fits a size target (default 20 MB; GitHub's browser upload limit is 25 MB). Textures are compressed to JPEG first (4096, then 2048, then 1024 px); the mesh is simplified only if it still does not fit. Clouds become glTF points. Y up. |
| OBJ + MTL + textures | Blender, most 3D tools | Y up (Blender's default import). |
| PLY | Blender, CloudCompare, MeshLab | Z up; double precision when exported in UTM. |
| STL | ArchiCAD (mesh import), 3D printing | Z up, binary. |
| E57, XYZ | ArchiCAD (**File › Interoperability › Point Cloud**), Revit, ReCap | For meshes, points are sampled evenly over the surface (1 to 50 million) and coloured from the texture. |
| DXF | AutoCAD, ArchiCAD, Rhino | 3D faces (meshes) or points (clouds) on their own layer, measurements on a MEASUREMENTS layer. |
| USDZ | Blender, Apple Quick Look | Y up. |

PLY, E57, XYZ and DXF can be written in model coordinates, UTM (easting, northing, height), local east-north-up, or the **original file coordinates** (useful for scanner or survey files: deletions apply, rotation and scale do not). When the model is georeferenced, the export also contains `georeference.json`, `cesium-snippet.html` (places the GLB on the globe in CesiumJS) and a KML placemark. Measurements are saved as `measurements.csv`. Every export also contains a method report (`<model>_report.pdf` and `.html`, see Reports).

**Mesh simplification** (GLB only, when needed): quadric-error edge collapse (Garland & Heckbert) onto existing vertices, so texture coordinates stay exact; texture seams and open edges are locked, the surface is kept manifold, and collapses that would flip a face are refused. Tested on a doubly curved, noisy textured facade reduced to 10% of its faces: mean error 0.05% of the model size, texture colour unchanged (95th percentile error 0.001), 2 of 1,050 faces flipped.

## Alignment tab

**What it opens.** The tab opens the latest reconstruction by itself. **Open…** takes a run folder or any file inside a run (for example `object_capture/model_obj/baked_mesh_….obj`): G-Model finds the run, its photos (from the run's report) and its cameras. Object Capture runs made with G-Model 1.3 save their cameras (`object_capture/poses.json`). For older Object Capture runs G-Model computes the cameras once: a new Object Capture session estimates them with its point cloud, which is fitted onto the run's model (scale, rotation, translation); if the fit is not close enough (over 2.5% of the model's size), G-Model rebuilds the run with Object Capture so the model and its cameras come from one session. A model made elsewhere (PLY, OBJ, E57, USDZ…) opens with a folder of photos, placed by control points.

**Re-run.** Every button can be clicked; when something is missing, the click says what to do. For COLMAP runs the six re-runs work as described below. For Object Capture runs, 1–3 run Object Capture again (without the unticked photos; all photos unordered with the most sensitive features; with added photos), **Rebuild with Object Capture** repeats the run with its cameras, and **Align these photos with COLMAP** makes a COLMAP run of the same photos (needs COLMAP on the Mac) for tie points, control-point registration and calibration. Each re-run writes a new `align_<date>` run and opens it when it finishes.

**Appearance.** Light, dark or match the system: the button at the top right of the window, or **View › Appearance**.

**Panes.** Choose 1, 2 or 3 panes in the toolbar and what each shows: **Images** (thumbnails, registered status, 3D points per photo, reprojection error; sort and filter), **Model** (dense cloud, mesh, sparse points or another file, with the cameras as small photo frames around it; click one to select it), **Photo** (the selected photo, for clicking control points), a second **Photo**, or **Calibration** (each camera's model, focal length in pixels and 35 mm equivalent, principal point, distortion, and how many photos share it). **Look through** puts the 3D view at the selected camera, and the **Model ↔ Photo** slider blends the photo over the model to check how well it fits.

**Control points (RealityScan-style).** In **Control points** mode, click a point on the model, then the same point in one or more photos. With 6 or more control points in a photo that COLMAP could not register, **Place photo** computes its camera from them (PnP, with the focal length from the COLMAP camera or EXIF when known) and shows the residual of each point, so a wrong click stands out. **Register with control points** writes the clicks into the COLMAP database as tracks of the existing 3D points and lets COLMAP's mapper register the photos into the existing model (a new `align_<date>` folder). **Refine calibration** re-runs bundle adjustment with focal length, principal point and distortion refined.

Open a COLMAP + OpenMVS run (**Open Run…** or **Use Last Run**). The list shows each image as registered in the main model (✓), in a separate smaller model (◐) or not registered (✕), with its number of 3D points and mean reprojection error. Every re-run writes a new `align_<date>` folder next to the original run, with its own report; the original is not changed.

1. **Review and re-run**: untick bad images (blurred, wrong building, people in front) and run without them.
2. **Automatic re-alignment**: exhaustive matching with guided matching, then registration with relaxed thresholds.
3. **Add photos**: new photos are matched against the existing images and registered into the existing model, which keeps its cameras.
4. **Manual tie points** (experimental): choose two images, click the same feature in both (a window corner, a crack, a beam end), and repeat. A tie point can be marked in more than two images. The marks are written into the COLMAP database as verified matches, then the model is rebuilt with relaxed thresholds. On a synthetic scene split into two groups with no automatic matches, 6 or more tie points joined the groups into one model; 4 did not. Mark 6–8 well-spread points for each image that did not join.

Images are shown as COLMAP reads them (EXIF rotation is not applied), so a phone photo may appear on its side; this keeps the clicked positions exact.

## Reports

G-Model writes a methodological report as a PDF, as a **Word document** (`.docx`, with the same headings, tables and embedded figures, styled and page-numbered, ready to edit in Word or Pages) and as an HTML page with its figures as PNG files, ready to quote in a dissertation. **Word Report** next to **Open Report** opens the Word version:

- **After every reconstruction** (`report.pdf` and `report.docx` in the run folder, also **Open Report** in the Reconstruct tab): summary and engine comparison, input data (folder, image sizes and cameras, masks) with a contact sheet of the images, the method of each engine in words with every recorded setting and step time, results with a 3D view and a plan view of each output, notes and errors, the software version, the tools used, and what to cite.
- **After every alignment re-run** (`report.pdf` and `report.docx` in the `align_<date>` folder): the same, plus a before/after table against the run it was based on (registered images, sparse points, reprojection error, dense points, mesh faces).
- **With every export** (`<model>_report.pdf` and `<model>_report.docx` in the export folder): the source model and the reconstruction it came from, the dated history of every change made in the Model tab (levelling, rotations, scale, deletions, georeferencing, exports), the resulting transform, 3D, plan and elevation views with the measurements drawn, dimensions and the measurement table, the georeference with control-point residuals, and the list of exported files.

The text reports (`report.txt`, `report.json`) are still written as before.

## COLMAP + OpenMVS steps

1. `feature_extractor`, with `--ImageReader.mask_path` when masks exist. **Cameras:** one shared camera (OPENCV, or exact PINHOLE for G-Frames 360° views) only when every image has the same size and comes from the same camera, as in a G-Frames video set. Mixed photo sets (several phones and cameras, portrait and landscape) get one SIMPLE_RADIAL camera per image. G-Model then checks how many images COLMAP actually read and reports any it skipped.
2. Matching: `exhaustive_matcher` for 400 images or fewer, or for footage with cuts (up to 1,500 images); `sequential_matcher` (overlap 15) otherwise. You can override this.
3. `mapper`. The largest model is kept, and `model_analyzer` gives the registered images, reprojection error and track length.
4. `model_orientation_aligner` (levelling; optional), then `model_converter` exports a sparse PLY.
5. `image_undistorter`, with the maximum size set by quality (1600 / 2400 / 3600 px).
6. OpenMVS:
   - `InterfaceCOLMAP`,
   - `DensifyPointCloud` (resolution level 2 / 1 / 0),
   - `ReconstructMesh`,
   - optional `RefineMesh`,
   - `TextureMesh` exporting OBJ.

   If a newer option is not accepted, the older command form is retried automatically.
7. **Masks in the dense step:** masked pixels are blacked out in temporary copies of the undistorted images before `DensifyPointCloud`, then the originals are restored for texturing. The mask is resized to the undistorted frame, which is approximate where lens distortion is strong.

## Object Capture

Images are read in sequential order, with feature sensitivity high at High quality and object masking off (whole scene). G-Frames masks are passed as per-image masks. The OBJ and USDZ meshes come straight from Object Capture.

Its own `.pointCloud` output is sparse, so G-Model samples the coloured cloud from the textured mesh instead (uniformly by area, coloured from the texture). Its size is 1, 3 or 6 million points by quality, or any count from 1 to 100 million chosen in the Reconstruct tab (**Object Capture cloud**) or in **G-Model › Settings › Point clouds**. More points make a denser cloud, not more detail than the mesh holds; for a native dense cloud use COLMAP + OpenMVS, whose dense cloud has no fixed size. The report labels this as a sampled cloud, not a native dense cloud.

## Plans and sections

Open a point cloud or mesh in the tab, or send the model from the Model tab (recommended: it is then levelled, scaled and cleaned, and its coordinates are kept). Meshes are sampled into a coloured cloud of 8 million points, and larger clouds are thinned to 8 million (both set in **G-Model › Settings › Point clouds**, 4 to 32 million).

- **Plan cuts:** a horizontal cut at a height (slider). The points within the cut thickness are drawn solid (orange on dark paper, black on white) with their traced outline; everything below the cut, down to the **Depth**, is drawn faded, lighter with distance, so you see the floor, steps and furniture under the cut.
- **Sections:** with the **Section line** tool, click A then A′ on a plan. The section looks to the left of A→A′ (**Flip direction** reverses it); on the plan the line is drawn with its letters, viewing arrows and the depth as a dashed rectangle. The section shows the cut and what lies beyond it, with a ruler of distance from A, heights on the left and a key plan in the corner. Double-click a section line on a plan to open it.
- **View:** zoom with the scroll wheel or a pinch, pan by dragging (or two-finger scroll on a trackpad), **Fit** to see the whole drawing, plus and minus buttons. Zoomed views are re-rendered sharply. Colour of what lies beyond: grey, photo colour, by depth or by height; opacity; point size; dark or white paper; grid; scale bar.
- **Notes and dimensions:** aligned, horizontal and vertical dimensions, levels and text notes, snapped to the cut. Drag them to move them; Delete on the keyboard removes the selected one. Values in mm, cm or m, with the number of decimals you choose. If the model is not in metres, **Set scale** takes two points and a known length.
- **Export:** PDF on A4 to A1 or Letter/Tabloid at 1:10 to 1:1000 (or fitted) with a title block, PNG, DXF in the chosen unit (layers CUT, BEYOND, SECTION_LINES, DIMENSIONS, LEVELS, NOTES), and SVG. Cuts and notes are saved next to the source file and come back when you open it again.

## Plans and sections: method

1. **Levelling:** RANSAC on up to 200,000 points finds the dominant plane, refined by least squares; that plane is set to height 0 with up along +Z.
2. **Squaring:** a yaw rotation aligns the principal horizontal direction with +X.
3. **Cut:** keep the points within half the thickness of the cut plane, and project them to 2D. For a section A→A′ the drawing coordinates are u = distance from A along the line, v = height, and the depth s is the distance across the line in the viewing direction.
3a. **Below / beyond:** points with half the thickness < s ≤ depth are drawn with a depth buffer (the nearest point wins each pixel), their opacity and lightness falling with distance.
4. **Outline:** rasterise the points, apply a morphological closing (3 cells), trace the boundaries with marching squares, join them into polylines, and simplify with Douglas–Peucker (1.5 cells).
5. **Export:** DXF R12 in mm, cm or m ($INSUNITS set), PDF at a true scale, PNG and SVG.

This was tested on a synthetic room (6.3 × 4.3 m, 0.15 m walls, a 1 m door) given an unknown orientation and scale. Levelling recovered "up" exactly. The traced outline measured 6.39 × 4.41 m against the true 6.30 × 4.30 m: about 0.1 m (1.4% and 2.6%) too large, because the outline traces the outer edge of the noisy wall points plus one raster cell. The door opening was preserved. Treat exported outlines as a measured draft to trace and verify in CAD.

**Scale:** photogrammetry from images alone has no real-world size. Until you set a real length or fit control points, measurements and drawings are in model units.

## Report

Each run (and each alignment re-run) writes `report.txt` and `report.json`. They contain:

- the input, quality, matcher and each engine's settings (including the camera model and how many images COLMAP read),
- registered images, sparse points, reprojection error, track length, dense points, mesh vertices and faces, and time — side by side when both engines run,
- every step with its duration and status, and the tool paths used.

## Validation

[`validation/`](validation/) holds the Python reference implementations each Swift part was ported from, and their tests. This release contains `panorama-360/` and `word-report/`; the folders of versions 1.0–1.3 (the rest of the list) are being restored to the repository.

- `drawings/`: levelling and plan/section outlines (synthetic room).
- `cameras/`: mixed photo sizes. With one shared camera COLMAP read 3 of 7 images; with G-Model 1.1's rule, 7 of 7.
- `decimation/`: mesh simplification error, texture integrity and flipped faces.
- `exporters/`: GLB (validated with pygltflib and trimesh, round trip within 1e-7), STL (watertight in trimesh), DXF (3D faces) and E57 (read back exactly with pye57, including the streaming page writer used in the app).
- `georeference/`: WGS84 ↔ ECEF ↔ ENU against PROJ (exact), UTM against PROJ (within 0.05 mm), Horn's similarity fit against SVD (1e-14) and the level-keeping plan fit.
- `measure/`: distance components, tilted-polygon area, plan area and perimeter.
- `alignment/`: tie-point injection into a COLMAP 4 database, tested with pycolmap.
- `e57-import/`: the E57 reader against libE57 (pye57) on posed scaled-integer scans, a spherical scan, invalid points and a libE57-written file.
- `cameras-and-control-points/`: photo placement from control points (PnP) on 300 random cameras; the COLMAP 4 binary reader against pycolmap; registering an unregistered photo in COLMAP from control points (0.14–0.46% of the scene size).
- `sections/`: the plan and section renderer (cut band, faded depth, section frame).
- `registration/`: fitting a new Object Capture session's points onto an existing model, for cameras on older runs.
- `word-report/`: the Word report writer (same XML parts and stored ZIP in Python), opened with python-docx and converted with LibreOffice: styles, bullets, tables with header rows, embedded figures and the page-numbered footer come through.
- `panorama-360/`: the 360° conversion (Insta360 factory calibration read from the file, 16 views with the nadir mask, overlap self-calibration, COLMAP rig grouping by name prefix with pycolmap 4.2), with scripts that check any dual-fisheye photo: straight lines stay straight, views from the same lens agree with the rig poses, the two lenses agree at the seam, and COLMAP groups each shot's views into one rig frame.

## Limitations

- COLMAP in your build runs on the CPU, and OpenMVS densification is slow at High quality.
- Object Capture is closed source. Its registered-image count is inferred from rejected and skipped samples.
- Dense-step masking is approximate where lens distortion is strong.
- Outlines come from a single slice. Clutter, furniture or vegetation inside the slice appears in the drawing.
- The lasso and crop box delete whole vertices; mesh faces touching a deleted vertex are removed.
- Manual tie points are experimental: they help only when the marked features are precise and well spread.
- The camera view (**Look through**) uses the focal length but ignores lens distortion and the principal point offset, so the photo and model can differ slightly near the edges.
- Object Capture cameras use a focal length estimated from EXIF (Object Capture does not report intrinsics). Cameras for Object Capture runs made before 1.3 are computed in a new session and fitted onto the model (or the run is rebuilt), which takes several minutes.
- Registering photos with control points needs COLMAP; on a model without a COLMAP run (any PLY, OBJ, E57) photos can be placed (PnP) but not added to a reconstruction.
- 360° photos: the overlap refinement of dual-fisheye lenses cannot separate a small radial error from the parallax of the lens separation, so a small error may remain in views near the seam between the lenses. Equirectangular panoramas carry the camera's own stitching errors.
- Map-pin georeferencing is as accurate as the pin, the height and the heading you give it; control points from a survey are much better.

## Field application

G-Model's first complete field application recorded St. Theresa Roman Catholic Church (95 Somerset Street West, Ottawa; W. E. Noffke, 1929–1930) from iPhone 15 Pro Max imagery in fall 2026. With Object Capture it registered all 143 video frames selected by G-Frames and 259 of 260 photographs; the models were levelled, squared, cropped and georeferenced (not yet scaled), and Plans & Sections produced a plan and sections through the front block and bell tower. Data and run reports: Borealis, https://doi.org/10.5683/SP4/ZVPLYS.

## Citing G-Model

If you use G-Model in research, please cite it. GitHub's **Cite this repository** button (from `CITATION.cff`) gives APA and BibTeX.

> Aiblu, A. (2026). *G-Model: photogrammetric reconstruction, engine comparison and plan/section drafting for heritage documentation* (Version 1.4.3) [Computer software]. Zenodo. https://doi.org/10.5281/zenodo.25172604

To cite G-Model without a specific version, use the DOI for all versions, which always resolves to the latest release: https://doi.org/10.5281/zenodo.25172603. Every release is archived on Zenodo with its own DOI, and in [Software Heritage](https://www.softwareheritage.org) (`swh:1:dir:f47c9eb06036f6e7cc8c252e14c8c225e86d9635` for 1.4.3).

If you also use G-Frames to prepare the images, cite it as well: https://doi.org/10.5281/zenodo.23674119

Please also cite the engines you used: COLMAP (Schönberger & Frahm, 2016; Schönberger et al., 2016), OpenMVS (Cernea, *OpenMVS: Multi-View Stereo Reconstruction Library*, https://github.com/cdcseacave/openMVS) and Apple Object Capture.

## Development

G-Model was designed and specified by Aymen Aiblu, who set its requirements, engine strategy, outputs and drawing features, and who tests and validates it. The code was written with AI-assisted programming (Claude, Anthropic). The geometry, file writers, geodesy and alignment code were checked against synthetic ground truth or reference libraries (see `validation/`) before use on real data.

## Licence

MIT. See [LICENSE](LICENSE). © 2026 Aymen Aiblu. COLMAP, OpenMVS and Apple's frameworks are separate software under their own licences; they are not included in this repository.
