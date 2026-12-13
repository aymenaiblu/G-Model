# 360° photos → perspective views (G-Model 1.4)

Python reference for `Engine/Panorama360.swift`, written for Insta360 dual-fisheye photos (`.insp`, 5888 × 2944) and usable with any such photo.

| File | What it does |
| --- | --- |
| `pano360.py` | Reads the Insta360 factory calibration from the file trailer (unified omnidirectional model per lens: ξ, fx, fy, cx, cy, k1–k3, p1, p2, lens offsets, and the lens circles); renders the 16 views (8 at the horizon, 4 up 40°, 4 down 40°, 90°) with the 30° nadir mask; renders equirectangular views |
| `geomcheck.py` | SIFT matches between views: within one lens (agreement with the rig poses) and across the two lenses (agreement at the seam) |
| `selfcal.py` | Refines a common radial scale and the back lens's rotation from the overlap of the two lenses |
| `test_rig_grouping.py` | Checks that COLMAP (pycolmap 4.2) groups the views of each shot into one rig frame by the `vNN_` name prefix when each view direction is extracted as its own camera, and reads the rig configuration back (quaternions in w, x, y, z order) |

What to look for:

- **Straight lines** (door frames, building edges, posts) stay straight in every view.
- **Rig poses:** matches between neighbouring views of the same lens agree with the rig rotations to well under a pixel.
- **The two lenses:** the overlap refinement reduces the disagreement at the seam. It cannot separate a small radial error from the parallax of the lens separation, which COLMAP's rig models through the lens offset, so a small residual near the seam is expected.
- **COLMAP rig:** each shot's views form one frame.

Results on a 360° capture of a heritage site will be added here.

Run with a photo named `sample.insp` in this folder: `python3 geomcheck.py`, `python3 test_rig_grouping.py sample.insp` (needs numpy, pillow, opencv-python-headless, pycolmap).
