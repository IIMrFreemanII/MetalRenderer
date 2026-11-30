"""Ray geometry against scene tokens, computed by hand (no parameters): the inputs of the decoder's geometry bias and
of its hit features.

Every function takes tokens' geometry from `token_geometry` and works in float32 outside autocast. Tokens are oriented
boxes, spheres or capped cylinders (axis local v); flat ones (walls, rect lights) are 1 cm boxes.
"""
import torch
import torch.nn.functional as F

BOX, SPHERE, CYLINDER = 0, 1, 2
GEOMETRY_FEATURES = 6          # ray_token_features
LIGHT_FEATURES = 6             # per ray and light: n.l, r.l, visible, clearance, log1p distance, log angular size
MAX_LIGHTS = 3
MIRROR_TOKEN_FEATURES = 4      # per ray and token along the mirror ray: hit, first hit, edge distance, log1p entry
MIRROR_RAY_FEATURES = 4        # per ray: the mirror ray hits, log1p distance, its first hit is a light, nearest light
# `hit_features` sizes by version: 1 is the first hit and the lights, 2 adds the mirror ray
HIT_TOKEN_FEATURES = {1: 1 + LIGHT_FEATURES, 2: 1 + LIGHT_FEATURES + MIRROR_TOKEN_FEATURES}
HIT_RAY_FEATURES = {1: 11 + 6 * 4 * 2 + 2 * LIGHT_FEATURES, 2: 11 + 6 * 4 * 2 + 2 * LIGHT_FEATURES + MIRROR_RAY_FEATURES}


def token_geometry(tokens):
    """Tokens [B,T,32] -> (centre [B,T,3], R [B,T,3,3] local-to-camera with columns u, v, u x v, half extents
    [B,T,3], shape [B,T] long: BOX for walls, boxes and rect lights, SPHERE for spheres and sphere lights, CYLINDER
    for cylinders, their axis local v). Sizes as in tokens.py: spheres (r,r,r), boxes half extents, cylinders
    (r, half height, r), walls (half u, half v, 0), sphere lights (r,0,0), rect lights (width, height, 0). Flat ones
    get 1 cm of thickness."""
    tokens = tokens.float()
    c, a, b, s = tokens[..., 6:9], tokens[..., 9:12], tokens[..., 12:15], tokens[..., 15:18]
    R = torch.stack([a, b, torch.cross(a, b, dim=-1)], dim=-1)
    kind = tokens[..., 0:6]
    h = torch.where(kind[..., 4:5] > 0.5, s[..., :1].expand_as(s), s)
    h = torch.where(kind[..., 5:6] > 0.5, 0.5 * s, h)
    shape = torch.full(kind.shape[:-1], BOX, dtype=torch.long, device=tokens.device)
    shape = torch.where((kind[..., 1] > 0.5) | (kind[..., 4] > 0.5), SPHERE, shape)
    shape = torch.where(kind[..., 3] > 0.5, CYLINDER, shape)
    return c, R, h.clamp_min(0.01), shape


def _signed_root(x):
    return torch.sign(x) * x.abs().sqrt()


def intervals(origins, dirs, centre, R, half, shape=None):
    """Rays (origins [B,N,3] or None for the camera at the origin, unit dirs [B,N,3]) against tokens -> (t_near,
    t_far, tc) [B,N,T]: the entry and exit distances of each token's exact shape (`shape` None: every token its
    oriented box) and the along-ray distance of its centre. A hit is t_far >= t_near and t_far > 0. On a miss of a
    sphere or a cylinder's side, t_near > t_far by twice the signed root of the discriminant, so t_far - t_near is
    continuous across the silhouette."""
    d = dirs.float()
    rel = centre[:, None] if origins is None else centre[:, None] - origins.float()[:, :, None]   # [B,1|N,T,3]
    ol = -torch.einsum("btij,bnti->bntj", R, rel)                    # the origin in the token's frame
    dl = torch.einsum("btij,bni->bntj", R, d)                        # [B,N,T,3], unit
    ol = ol.expand_as(dl)
    dls = torch.where(dl.abs() < 1e-6, torch.full_like(dl, 1e-6), dl)
    inv = 1.0 / dls
    t1, t2 = (-half[:, None] - ol) * inv, (half[:, None] - ol) * inv
    lo, hi = torch.minimum(t1, t2), torch.maximum(t1, t2)
    tn, tf = lo.amax(-1), hi.amin(-1)
    tc = (rel * d[:, :, None]).sum(-1)
    if shape is not None:
        c2 = (rel * rel).sum(-1)
        r = half[..., 0][:, None]
        hw = _signed_root(r * r - (c2 - tc * tc))                    # sphere: the signed half chord
        sph_n, sph_f = tc - hw, tc + hw
        a = (dl[..., 0] ** 2 + dl[..., 2] ** 2).clamp_min(1e-8)      # cylinder: side in local x-z, caps the v slab
        b = ol[..., 0] * dl[..., 0] + ol[..., 2] * dl[..., 2]
        k = ol[..., 0] ** 2 + ol[..., 2] ** 2 - r * r
        mid, hw = -b / a, (_signed_root(b * b - a * k) / a).clamp(-1e4, 1e4)
        cyl_n, cyl_f = torch.maximum(mid - hw, lo[..., 1]), torch.minimum(mid + hw, hi[..., 1])
        sh = shape[:, None]
        tn = torch.where(sh == SPHERE, sph_n, torch.where(sh == CYLINDER, cyl_n, tn))
        tf = torch.where(sh == SPHERE, sph_f, torch.where(sh == CYLINDER, cyl_f, tf))
    return tn, tf, tc


def ray_token_features(rays, centre, R, half, shape=None):
    """Camera rays [B,N,3] (unit, from the origin) against tokens -> [B,N,T,6] float32:
    hit; log1p of the entry distance on a hit; the overlap (t_far - t_near), signed, over the distance (an angular
    edge distance, negative on a miss); the angular gaps to the bounding sphere (|half|) and to the inner sphere
    (min half); log1p of the along-ray distance of the centre. `shape` None treats every token as its oriented box
    (the first geometry bias, kept so its checkpoints still load)."""
    with torch.autocast(rays.device.type, enabled=False):
        tn, tf, tc = intervals(None, rays, centre, R, half, shape)
        hit = ((tf >= tn) & (tf > 0)).float()
        c2 = (centre * centre).sum(-1)[:, None]
        dist = torch.where(tc > 0, (c2 - tc * tc).clamp_min(0).sqrt(), c2.sqrt())
        scale = torch.maximum(tn.clamp_min(0), tc.abs()).clamp_min(0.1)
        rb, ri = half.norm(dim=-1)[:, None], half.amin(-1)[:, None]
        return torch.stack([
            hit,
            hit * torch.log1p(tn.clamp_min(0)),
            ((tf - tn) / scale).clamp(-4, 4),
            ((dist - rb) / scale).clamp(-4, 4),
            ((dist - ri) / scale).clamp(-4, 4),
            torch.log1p(tc.clamp_min(0)),
        ], dim=-1)


def _gather(x, idx):
    """x [B,T,...], idx [B,N] -> [B,N,...]."""
    flat = idx.reshape(idx.shape[0], -1)
    out = torch.gather(x, 1, flat.reshape(*flat.shape, *([1] * (x.dim() - 2))).expand(*flat.shape, *x.shape[2:]))
    return out.reshape(*idx.shape, *x.shape[2:])


def _normals(p, c, R, h, shape):
    """Outward unit normals [B,N,3] at points p [B,N,3] on tokens with centre c, R, half h, shape (each [B,N,...])."""
    q = torch.einsum("bnij,bni->bnj", R, p - c)                      # local
    ratio = q.abs() / h
    axis = F.one_hot(ratio.argmax(-1), 3).float()
    box = axis * torch.sign(q)
    sphere = F.normalize(q, dim=-1, eps=1e-8)
    radial = torch.stack([q[..., 0], torch.zeros_like(q[..., 0]), q[..., 2]], -1)
    rlen = radial.norm(dim=-1, keepdim=True)
    cap = (q[..., 1:2].abs() / h[..., 1:2]) > (rlen / h[..., 0:1])
    cyl = torch.where(cap, torch.stack([torch.zeros_like(q[..., 0]), torch.sign(q[..., 1]),
                                        torch.zeros_like(q[..., 0])], -1), radial / rlen.clamp_min(1e-8))
    sh = shape[..., None]
    nl = torch.where(sh == SPHERE, sphere, torch.where(sh == CYLINDER, cyl, box))
    return torch.einsum("bnij,bnj->bni", R, nl)


def _fourier(x, freqs: int):
    parts = []
    for k in range(freqs):
        a = (2.0 ** k) * torch.pi * x
        parts += [torch.sin(a), torch.cos(a)]
    return torch.cat(parts, -1)


def hit_features(rays, tokens, valid, version: int = 1):
    """What a one-bounce tracer knows about each camera ray, from the tokens alone -> (per ray [B,N,HIT_RAY_FEATURES],
    per ray and token [B,N,T,HIT_TOKEN_FEATURES]), float32.

    The first hit is the nearest valid token the ray enters in front of the camera (lights included). At its point p
    with outward normal n (facing the camera) and mirror direction r, each light (up to MAX_LIGHTS, in token order)
    gives: n.l and r.l with l the unit direction to its centre; visible, 1 when the segment from p to the centre
    misses every other object and wall; clearance, the largest signed overlap of a blocker over its distance (as in
    `ray_token_features`, so negative when the nearest blocker misses by a margin; -4 with none); log1p of the
    distance; log of the light's radius over the distance.

    Per ray: has_hit, log1p(t), p / 4, n, r, Fourier features of n and r (4 frequencies), then the sum and the
    maximum over the lights of their six (order-free, so the model stays independent of token order). Per ray and
    token: 1 at the first-hit token, then each light's six at that light's token, zeros elsewhere.

    Version 2 also traces the mirror ray r from just off p against every valid token (lights included). Per ray and
    token: it enters the token; it's the nearest such; the signed overlap over the distance as in
    `ray_token_features` (-4 for tokens behind), / 4; log1p of the entry distance on a hit. Per ray: it hits
    anything; log1p of the nearest distance; the nearest is a light; the largest edge distance of a light, / 4 (-1
    without lights). A glint is where the mirror ray lands on a light's real shape; metal shows what it lands on."""
    with torch.autocast(rays.device.type, enabled=False):
        d = rays.float()
        B, N, _ = d.shape
        T0 = tokens.shape[1]
        if tokens.shape[1] < MAX_LIGHTS:              # room for the light slots: pad with invalid tokens
            extra = MAX_LIGHTS - tokens.shape[1]
            tokens = F.pad(tokens, (0, 0, 0, extra))
            valid = F.pad(valid, (0, extra))
        c, R, h, shape = token_geometry(tokens)
        T = c.shape[1]
        tn, tf, _ = intervals(None, d, c, R, h, shape)
        enter = (tf >= tn) & (tn > 1e-4) & valid[:, None]
        t_all = torch.where(enter, tn, torch.full_like(tn, float("inf")))
        t, k = t_all.min(-1)                                         # [B,N]
        has = torch.isfinite(t)
        t = torch.where(has, t, torch.zeros_like(t))
        p = d * t[..., None]
        n = _normals(p, _gather(c, k), _gather(R, k), _gather(h, k), _gather(shape, k))
        n = torch.where(((n * d).sum(-1, keepdim=True) > 0), -n, n)
        n = n * has[..., None]
        r = d - 2.0 * (d * n).sum(-1, keepdim=True) * n

        kind = tokens[..., 0:6].float()
        is_light = ((kind[..., 4] > 0.5) | (kind[..., 5] > 0.5)) & valid
        lv, li = torch.topk(is_light.float() + 1e-3 * torch.arange(T, 0, -1, device=d.device), MAX_LIGHTS, dim=1)
        lvalid = lv > 0.5                                            # [B,L], lights first, in token order
        hl = _gather(h, li)
        lsphere = _gather(shape, li) == SPHERE
        size = torch.where(lsphere, hl[..., 0], hl[..., :2].norm(dim=-1))
        # a rect light hangs 1 mm under the ceiling, inside the ceiling's 1 cm slab: aim at 2 cm in front of its face
        cl = _gather(c, li) + torch.where(lsphere[..., None], 0.0, 0.02) * _gather(R, li)[..., 2]   # [B,L,3]
        L = cl[:, None] - p[:, :, None]                              # [B,N,L,3]
        dist = L.norm(dim=-1).clamp_min(1e-4)
        ld = L / dist[..., None]
        ndl = (n[:, :, None] * ld).sum(-1)
        rdl = (r[:, :, None] * ld).sum(-1)
        # shadow rays: from just off the surface toward each light's centre, against every valid non-light token
        o = (p + 2e-3 * n)[:, :, None].expand(-1, -1, MAX_LIGHTS, -1).reshape(B, N * MAX_LIGHTS, 3)
        sn, sf, sc = intervals(o, ld.reshape(B, N * MAX_LIGHTS, 3), c, R, h, shape)
        sn, sf, sc = (x.reshape(B, N, MAX_LIGHTS, T) for x in (sn, sf, sc))
        blocker = (valid & ~is_light)[:, None, None]
        seg = dist[..., None]
        blocked = ((sf >= sn) & (sf > 0) & (sn < seg) & blocker).any(-1)
        near = blocker & (sc > 0) & (sc < seg)
        clear = ((sf - sn) / sn.abs().clamp_min(0.1)).clamp(-4, 4)
        clear = torch.where(near, clear, torch.full_like(clear, -4.0)).amax(-1)
        per_light = torch.stack([ndl, rdl, (~blocked).float(), clear / 4, torch.log1p(dist),
                                 torch.log(size[:, None] / dist)], -1)
        per_light = per_light * (lvalid[:, None, :, None] & has[:, :, None, None])     # [B,N,L,6]

        ray = torch.cat([has[..., None].float(), torch.log1p(t)[..., None], p / 4, n, r,
                         _fourier(torch.cat([n, r], -1), 4), per_light.sum(2),
                         torch.where(lvalid[:, None, :, None], per_light, torch.full_like(per_light, -4.0)).amax(2)
                         * lvalid.any(1)[:, None, None]], -1)
        tok = torch.zeros(B, N, T, LIGHT_FEATURES, device=d.device)
        tok = tok.scatter_add(2, li[:, None, :, None].expand(B, N, MAX_LIGHTS, LIGHT_FEATURES), per_light)
        first = F.one_hot(k, T).float() * has[..., None]
        tok = torch.cat([first[..., None], tok], -1)
        if version >= 2:
            mn, mf, _ = intervals(p + 2e-3 * n, r, c, R, h, shape)
            mhit = (mf >= mn) & (mn > 1e-4) & valid[:, None] & has[..., None]
            t2, k2 = torch.where(mhit, mn, torch.full_like(mn, float("inf"))).min(-1)
            mhas = torch.isfinite(t2)
            t2 = torch.where(mhas, t2, torch.zeros_like(t2))
            edge = ((mf - mn) / mn.abs().clamp_min(0.1)).clamp(-4, 4)
            edge = torch.where((mf > 0) & valid[:, None] & has[..., None], edge, torch.full_like(edge, -4.0)) / 4
            light_edge = torch.where(is_light[:, None], edge, torch.full_like(edge, -1.0)).amax(-1)
            first2 = F.one_hot(k2, T).float() * mhas[..., None]
            tok = torch.cat([tok, torch.stack([mhit.float(), first2, edge,
                                               mhit * torch.log1p(mn.clamp_min(0))], -1)], -1)
            ray = torch.cat([ray, torch.stack([mhas.float(), torch.log1p(t2),
                                               (is_light.float().gather(1, k2) * mhas), light_edge], -1)], -1)
        return ray, tok[:, :, :T0]
