"""COLMAP groups the 360 views of each shot into one rig frame by the name prefix vNN_ (flat folder), when each view
direction is extracted as its own camera (as G-Model does). Needs pycolmap and views rendered by pano360.py."""
import json, sys, numpy as np, pycolmap
from PIL import Image
from pano360 import insta360_calibration, render_dual, view_rotation, LAYOUT
import os, shutil
path = sys.argv[1] if len(sys.argv) > 1 else 'sample.insp'
img = np.asarray(Image.open(path).convert('RGB')); mei, circ = insta360_calibration(open(path, 'rb').read())
shutil.rmtree('rigtest', ignore_errors=True); os.makedirs('rigtest/images')
N = 512
for k, (y, p) in enumerate(LAYOUT[:4]):
    o, m, f = render_dual(img, mei, circ, y, p, size=N)
    for shot in ('A', 'B'):
        Image.fromarray(o).save(f'rigtest/images/v{k:02d}_{shot}.jpg')
db = 'rigtest/db.db'
for k in range(4):
    r = pycolmap.ImageReaderOptions(); r.camera_model = 'PINHOLE'; r.camera_params = f'{f},{f},{N/2},{N/2}'
    pycolmap.extract_features(db, 'rigtest/images', image_names=[f'v{k:02d}_A.jpg', f'v{k:02d}_B.jpg'],
                              camera_mode=pycolmap.CameraMode.SINGLE, reader_options=r)
R0 = view_rotation(*LAYOUT[0]); cams = []
for k, (y, p) in enumerate(LAYOUT[:4]):
    e = {"image_prefix": f"v{k:02d}_"}
    if k == 0: e["ref_sensor"] = True
    else:
        q = pycolmap.Rotation3d(view_rotation(y, p).T @ R0).quat
        e["cam_from_rig_rotation"] = [q[3], q[0], q[1], q[2]]; e["cam_from_rig_translation"] = [0, 0, 0]
    cams.append(e)
json.dump([{"cameras": cams}], open('rigtest/rig.json', 'w'))
d = pycolmap.Database.open(db)
pycolmap.apply_rig_config(pycolmap.read_rig_config('rigtest/rig.json'), d)
frames = d.read_all_frames()
names = {im.image_id: im.name for im in d.read_all_images()}
for fr in frames:
    print('frame', fr.frame_id, sorted(names[x.id] for x in fr.data_ids))
assert len(frames) == 2 and all(len(fr.data_ids) == 4 for fr in frames)
print('OK: 2 frames of 4 views, grouped by shot')
