"""Reference for Engine/Panorama360.swift: 360 photos (equirectangular or dual-fisheye) -> perspective views + masks."""
import numpy as np, re
from PIL import Image

def insta360_calibration(data):
    """Mei (unified omnidirectional) lens models from an Insta360 file trailer, per lens:
    xi, fx, fy, cx, cy, yaw, pitch, roll, tx, ty, tz, k1, k2, k3, p1, p2, W, H, type; and the circle radii."""
    mei, circ = None, None
    for m in re.finditer(rb'2(?:_-?[0-9]+(?:\.[0-9]+)?){20,}', data):
        t = m.group().decode().split('_')[1:]
        if len(t) >= 38 and t[18] in ('71',) and t[37] in ('71',):
            mei = [list(map(float, t[0:19])), list(map(float, t[19:38]))]
            break
    for m in re.finditer(rb'2(?:_-?[0-9]+(?:\.[0-9]+)?){14,}', data):
        t = m.group().decode().split('_')[1:]
        if len(t) >= 14:
            v = list(map(float, t[:14]))
            if v[12] > 1000 and v[13] > 1000 and 0.2 < v[0] / v[13] < 0.7:   # R, cx, cy, y, p, r x2, W, H
                circ = v
                break
    return mei, circ

def rot_y(a):
    c, s = np.cos(a), np.sin(a); return np.array([[c, 0, s], [0, 1, 0], [-s, 0, c]])
def rot_x(a):
    c, s = np.cos(a), np.sin(a); return np.array([[1, 0, 0], [0, c, -s], [0, s, c]])

def view_rotation(yaw_deg, pitch_deg):
    """rig_from_view. Rig frame = camera frame of the front lens / panorama centre: x right, y down, z forward.
    Positive pitch looks up (towards -y)."""
    return rot_y(np.radians(yaw_deg)) @ rot_x(np.radians(pitch_deg))

LAYOUT = [(22.5 + 45 * k, 0) for k in range(8)] + [(45 + 90 * k, 40) for k in range(4)] + [(45 + 90 * k, -40) for k in range(4)]

def view_rays(size, fov_deg):
    f = (size / 2) / np.tan(np.radians(fov_deg) / 2)
    u, v = np.meshgrid(np.arange(size) + 0.5, np.arange(size) + 0.5)
    d = np.stack([(u - size / 2) / f, (v - size / 2) / f, np.ones_like(u)], -1)
    return d / np.linalg.norm(d, axis=-1, keepdims=True), f

def project_mei(d, L, lens, s, W):
    xi, fx, fy, cx, cy = L[0:5]; k1, k2, k3, p1, p2 = L[11:16]
    den = d[..., 2] + xi
    ok = den > 1e-6
    x = d[..., 0] / np.where(ok, den, 1); y = d[..., 1] / np.where(ok, den, 1)
    r2 = x * x + y * y; rad = 1 + k1 * r2 + k2 * r2 ** 2 + k3 * r2 ** 3
    xd = x * rad + 2 * p1 * x * y + p2 * (r2 + 2 * x * x); yd = y * rad + p1 * (r2 + 2 * y * y) + 2 * p2 * x * y
    ur = fx * xd + cx; vr = fy * yd + cy
    half_raw = L[16] / 2                                   # raw sensor half width (8000)
    crop = (half_raw - L[17]) / 2                          # square crop of the raw half (1000)
    u = (ur - half_raw * lens - crop) * s + lens * W / 2
    v = vr * s
    return u, v, ok

def bilinear(img, u, v):
    H, W = img.shape[:2]
    u = np.clip(u - 0.5, 0, W - 1.001); v = np.clip(v - 0.5, 0, H - 1.001)
    x0 = u.astype(int); y0 = v.astype(int); fx = (u - x0)[..., None]; fy = (v - y0)[..., None]
    a = img[y0, x0]; b = img[y0, x0 + 1]; c = img[y0 + 1, x0]; e = img[y0 + 1, x0 + 1]
    return (a * (1 - fx) * (1 - fy) + b * fx * (1 - fy) + c * (1 - fx) * fy + e * fx * fy)

LENS_FROM_RIG = [np.eye(3), np.diag([-1.0, 1.0, -1.0])]

def render_dual(img, mei, circ, yaw, pitch, size=1536, fov=90, nadir=30, lens=None, edge=0.985):
    H, W = img.shape[:2]; s = H / mei[0][17]
    d, f = view_rays(size, fov)
    R = view_rotation(yaw, pitch)
    drig = d @ R.T
    axis = R[:, 2]
    if lens is None: lens = 0 if axis[2] >= 0 else 1
    dl = drig @ LENS_FROM_RIG[lens].T
    u, v, ok = project_mei(dl, mei[lens], lens, s, W)
    Rr, cxr, cyr = circ[0 + 7 * lens], circ[1 + 7 * lens], circ[2 + 7 * lens]
    cxj = (cxr - mei[lens][16] / 2 * lens - (mei[lens][16] / 2 - mei[lens][17]) / 2) * s + lens * W / 2
    cyj = cyr * s
    inside = ok & (np.hypot(u - cxj, v - cyj) < Rr * s * edge) & (u >= 0) & (u < W) & (v >= 0) & (v < H)
    out = bilinear(img.astype(float), u, v)
    nad = np.degrees(np.arccos(np.clip(drig[..., 1], -1, 1))) < nadir      # angle to straight down (+y)
    valid = inside & ~nad
    out[~valid] = 0
    return out.astype(np.uint8), (valid * 255).astype(np.uint8), f

def render_equirect(img, yaw, pitch, size=1536, fov=90, nadir=30):
    H, W = img.shape[:2]
    d, f = view_rays(size, fov)
    drig = d @ view_rotation(yaw, pitch).T
    lon = np.arctan2(drig[..., 0], drig[..., 2]); lat = np.arcsin(np.clip(-drig[..., 1], -1, 1))
    u = (lon / (2 * np.pi) + 0.5) * W; v = (0.5 - lat / np.pi) * H
    out = bilinear(np.concatenate([img, img[:, :1]], 1).astype(float), u, v)
    nad = np.degrees(np.arccos(np.clip(drig[..., 1], -1, 1))) < nadir
    out[nad] = 0
    return out.astype(np.uint8), ((~nad) * 255).astype(np.uint8), f
