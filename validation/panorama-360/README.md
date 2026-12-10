# 360° photos → perspective views (G-Model 1.4)

Python reference for `Engine/Panorama360.swift`, tested on an Insta360 X4 dual-fisheye photo (`.insp`, 5888 × 2944).

| File | What it checks |
| --- | --- |
| `pano360.py` | Reading the Insta360 factory calibration from the file trailer (unified omnidirectional model per lens: ξ, fx, fy, cx, cy, k1–k3, p1, p2, lens offsets, and the lens circles); rendering the 16 views (8 at the horizon, 4 up 40°, 4 down 40°, 90°) with the 30° nadir mask; equirectangular rendering |
| `geomcheck.py` | SIFT matches between views: within one lens and across the two lenses |
| `selfcal.py` | Refining a common radial scale and the back lens's rotation from the overlap of the two lenses |
| `test_rig_grouping.py` | COLMAP (pycolmap 4.2.1) groups the views of each shot into one rig frame by the `vNN_` name prefix when each view direction is extracted as its own camera |

Results on the sample photo:

- **Straight lines:** door frames, building edges and lamp posts stay straight in the views (`straight_lines.jpg`).
- **Rig poses:** matches between neighbouring views of the same lens agree with the rig rotations to 0.20–0.31 px median (0.6–1.1 px at the 90th percentile), rotation differences 0.01–0.05°. This confirms the view layout and the COLMAP quaternion order (w, x, y, z in `rig_config.json`, checked by reading a config back with pycolmap).
- **The two lenses:** with the factory model as read, the two lenses disagreed by 6.3° at the seam (a radial error: the difference was along the seam's horizontal direction only). Refining a common radial scale (1.029) and a back-lens rotation (−0.10°, 0.60°, 0.35°) brought it to 0.76–0.86° at four seam positions. The remainder is consistent with the parallax of the 3.2 cm lens separation for surfaces 2–3 m away, which COLMAP's rig models through the lens offset; the refinement cannot separate the two, so a small error near the seam may remain.
- **COLMAP rig:** two shots × four views gave two frames of four images each, grouped by shot.

Run: `python3 geomcheck.py`, `python3 test_rig_grouping.py <photo.insp>` (needs numpy, pillow, opencv-python-headless, pycolmap).
