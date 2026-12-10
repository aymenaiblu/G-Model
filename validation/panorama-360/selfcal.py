"""Self-calibration of the radial scale (alpha) and lens-1 yaw/pitch offsets from the overlap of the two lenses:
render the same virtual views from both lenses and maximise their normalised cross-correlation."""
import numpy as np, pano360
from pano360 import *

def rot_z(a):
    c, s = np.cos(a), np.sin(a); return np.array([[c, -s, 0], [s, c, 0], [0, 0, 1]])

def render_lens(img, mei, circ, yaw, pitch, lens, alpha, R1, size=320, fov=40):
    H, W = img.shape[:2]; s = H / mei[0][17]
    d, f = view_rays(size, fov)
    drig = d @ view_rotation(yaw, pitch).T
    Lf = LENS_FROM_RIG[lens] @ (R1 if lens == 1 else np.eye(3))
    dl = drig @ Lf.T
    L = list(mei[lens]); L[1] *= alpha; L[2] *= alpha
    u, v, ok = project_mei(dl, L, lens, s, W)
    Rr, cxr, cyr = circ[7 * lens], circ[1 + 7 * lens], circ[2 + 7 * lens]
    cxj = (cxr - mei[lens][16] / 2 * lens - (mei[lens][16] / 2 - mei[lens][17]) / 2) * s + lens * W / 2
    inside = ok & (np.hypot(u - cxj, v - cyr * s) < Rr * s * 0.985)
    g = bilinear(img.astype(float).mean(-1)[..., None], u, v)[..., 0]
    return g, inside

SEAMS = [(90, 0), (-90, 0), (90, 35), (-90, 35), (90, -35), (-90, -35)]

def score(img, mei, circ, alpha, R1):
    tot = 0
    for yaw, pitch in SEAMS:
        a, ma = render_lens(img, mei, circ, yaw, pitch, 0, alpha, R1)
        b, mb = render_lens(img, mei, circ, yaw, pitch, 1, alpha, R1)
        m = ma & mb
        if m.sum() < 500: continue
        # gradients (robust to exposure differences between the lenses)
        ga = np.hypot(*np.gradient(a)); gb = np.hypot(*np.gradient(b))
        x = ga[m] - ga[m].mean(); y = gb[m] - gb[m].mean()
        tot += 1 - (x * y).sum() / np.sqrt((x * x).sum() * (y * y).sum() + 1e-9)
    return tot

def calibrate(img, mei, circ):
    alpha, yaw1, pitch1, roll1 = 1.0, 0.0, 0.0, 0.0
    R = lambda y, p, r: rot_y(np.radians(y)) @ rot_x(np.radians(p)) @ rot_z(np.radians(r))
    best = score(img, mei, circ, alpha, R(yaw1, pitch1, roll1))
    for step in [0.02, 0.01, 0.005, 0.0025, 0.00125]:
        for _ in range(6):
            moved = False
            for which in range(4):
                for sgn in (1, -1):
                    a2, y2, p2, r2 = alpha, yaw1, pitch1, roll1
                    if which == 0: a2 += sgn * step
                    elif which == 1: y2 += sgn * step * 40
                    elif which == 2: p2 += sgn * step * 40
                    else: r2 += sgn * step * 40
                    sc = score(img, mei, circ, a2, R(y2, p2, r2))
                    if sc < best - 1e-6:
                        best, alpha, yaw1, pitch1, roll1, moved = sc, a2, y2, p2, r2, True
            if not moved: break
    return alpha, yaw1, pitch1, roll1, best
