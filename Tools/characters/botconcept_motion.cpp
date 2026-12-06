// Offline narrow phase for check_botconcept_motion.py. Coordinates and returned distances are millimetres.
#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <vector>

namespace {
struct V {
    double x, y, z;
    double at(int i) const { return i == 0 ? x : i == 1 ? y : z; }
};
V operator+(V a, V b) { return {a.x + b.x, a.y + b.y, a.z + b.z}; }
V operator-(V a, V b) { return {a.x - b.x, a.y - b.y, a.z - b.z}; }
V operator*(V a, double s) { return {a.x * s, a.y * s, a.z * s}; }
double dot(V a, V b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
V cross(V a, V b) { return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}; }
double norm2(V a) { return dot(a, a); }
double clamp01(double t) { return std::clamp(t, 0., 1.); }
struct Tri {
    V p[3];
};
struct Box {
    V lo{INFINITY, INFINITY, INFINITY}, hi{-INFINITY, -INFINITY, -INFINITY};
    void add(V p) {
        lo = {std::min(lo.x, p.x), std::min(lo.y, p.y), std::min(lo.z, p.z)};
        hi = {std::max(hi.x, p.x), std::max(hi.y, p.y), std::max(hi.z, p.z)};
    }
    double distance2(const Box &b) const {
        double d = 0;
        for (int i = 0; i < 3; i++) {
            double s = std::max({0., lo.at(i) - b.hi.at(i), b.lo.at(i) - hi.at(i)});
            d += s * s;
        }
        return d;
    }
    bool contains(V p) const {
        for (int i = 0; i < 3; i++)
            if (p.at(i) < lo.at(i) || p.at(i) > hi.at(i))
                return false;
        return true;
    }
};
double segmentGap2(V a, V b, V c, V d) {
    V u = b - a, v = d - c, w = a - c;
    double uu = dot(u, u), vv = dot(v, v), uv = dot(u, v), uw = dot(u, w), vw = dot(v, w);
    if (uu == 0)
        return norm2(w - v * (vv ? clamp01(vw / vv) : 0.));
    if (vv == 0)
        return norm2(w + u * clamp01(-uw / uu));
    double det = uu * vv - uv * uv;
    double s = det > 1e-15 * uu * vv ? clamp01((uv * vw - vv * uw) / det) : 0.;
    double t = (uv * s + vw) / vv;
    if (t < 0) {
        t = 0;
        s = clamp01(-uw / uu);
    } else if (t > 1) {
        t = 1;
        s = clamp01((uv - uw) / uu);
    }
    return norm2(w + u * s - v * t);
}
// An interior projected vertex contributes a face feature. Boundaries are handled by edge pairs.
double faceGap2(V p, const Tri &t) {
    V u = t.p[1] - t.p[0], v = t.p[2] - t.p[0], w = p - t.p[0], n = cross(u, v);
    double nn = norm2(n);
    if (nn == 0)
        return INFINITY;
    double a = dot(cross(w, v), n), b = dot(cross(u, w), n);
    if (a < 0 || b < 0 || a + b > nn)
        return INFINITY;
    double h = dot(w, n);
    return h * h / nn;
}
bool pierces(V a, V b, const Tri &t) {
    V e = t.p[1] - t.p[0], f = t.p[2] - t.p[0], s = a - t.p[0], d = b - a;
    V p = cross(d, f);
    double det = dot(e, p);
    if (std::abs(det) < 1e-14)
        return false;
    double u = dot(s, p) / det;
    if (u < 0 || u > 1)
        return false;
    V q = cross(s, e);
    double v = dot(d, q) / det;
    if (v < 0 || u + v > 1)
        return false;
    double hit = dot(f, q) / det;
    return hit >= 0 && hit <= 1;
}
double triGap2(const Tri &a, const Tri &b, double best) {
    for (int i = 0; i < 3; i++)
        if (pierces(a.p[i], a.p[(i + 1) % 3], b) || pierces(b.p[i], b.p[(i + 1) % 3], a))
            return 0.;
    for (int i = 0; i < 3; i++) {
        best = std::min({best, faceGap2(a.p[i], b), faceGap2(b.p[i], a)});
        for (int j = 0; j < 3; j++)
            best = std::min(best, segmentGap2(a.p[i], a.p[(i + 1) % 3], b.p[j], b.p[(j + 1) % 3]));
    }
    return best;
}
struct Tree {
    struct Node {
        Box box;
        int start, end, left = -1, right = -1;
    };
    std::vector<Tri> tris;
    std::vector<Node> nodes;
    std::vector<V> probes;
    Tree(const double *data, int count, const double *representatives, int components) {
        for (int i = 0; i < components; i++) {
            probes.push_back({representatives[0], representatives[1], representatives[2]});
            representatives += 3;
        }
        for (int i = 0; i < count; i++) {
            Tri t;
            for (auto &p : t.p) {
                p = {data[0], data[1], data[2]};
                data += 3;
            }
            tris.push_back(t);
        }
        build(0, count);
    }
    int build(int start, int end) {
        Box box;
        for (int i = start; i < end; i++)
            for (V p : tris[i].p)
                box.add(p);
        int id = int(nodes.size());
        nodes.push_back({box, start, end});
        if (end - start <= 4)
            return id;
        V extent = box.hi - box.lo;
        int axis = extent.y > extent.x ? 1 : 0;
        if (extent.z > extent.at(axis))
            axis = 2;
        int mid = (start + end) / 2;
        std::nth_element(tris.begin() + start, tris.begin() + mid, tris.begin() + end,
                         [axis](const Tri &a, const Tri &b) {
                             return (a.p[0] + a.p[1] + a.p[2]).at(axis) < (b.p[0] + b.p[1] + b.p[2]).at(axis);
                         });
        int left = build(start, mid), right = build(mid, end);
        nodes[id].left = left;
        nodes[id].right = right;
        return id;
    }
    bool inside(V p) const {
        if (!nodes.front().box.contains(p))
            return false;
        // Generalized winding number for a closed, consistently oriented housing.
        double sum = 0;
        for (const auto &t : tris) {
            V a = t.p[0] - p, b = t.p[1] - p, c = t.p[2] - p;
            double la = std::sqrt(norm2(a)), lb = std::sqrt(norm2(b)), lc = std::sqrt(norm2(c));
            sum += 2 * std::atan2(dot(a, cross(b, c)),
                                  la * lb * lc + dot(a, b) * lc + dot(b, c) * la + dot(c, a) * lb);
        }
        return std::abs(sum) > 2 * std::acos(-1.);
    }
};
void visit(const Tree &a, int i, const Tree &b, int j, double &best) {
    const auto &x = a.nodes[i];
    const auto &y = b.nodes[j];
    if (x.box.distance2(y.box) >= best)
        return;
    if (x.left < 0 && y.left < 0) {
        for (int u = x.start; u < x.end && best > 0; u++)
            for (int v = y.start; v < y.end && best > 0; v++)
                best = triGap2(a.tris[u], b.tris[v], best);
        return;
    }
    bool splitA = y.left < 0 || (x.left >= 0 && x.end - x.start >= y.end - y.start);
    std::array<std::array<int, 2>, 2> pairs =
        splitA ? std::array<std::array<int, 2>, 2>{{{x.left, j}, {x.right, j}}}
               : std::array<std::array<int, 2>, 2>{{{i, y.left}, {i, y.right}}};
    auto lower = [&](const auto &pair) { return a.nodes[pair[0]].box.distance2(b.nodes[pair[1]].box); };
    if (lower(pairs[1]) < lower(pairs[0]))
        std::swap(pairs[0], pairs[1]);
    for (auto pair : pairs)
        visit(a, pair[0], b, pair[1], best);
}
} // namespace
extern "C" void *motion_tree(const double *triangles, int count, const double *probes, int components) {
    return new Tree(triangles, count, probes, components);
}
extern "C" void motion_free(void *ptr) { delete static_cast<Tree *>(ptr); }
extern "C" double motion_gap(void *pa, void *pb) {
    auto &a = *static_cast<Tree *>(pa);
    auto &b = *static_cast<Tree *>(pb);
    double best = std::numeric_limits<double>::infinity();
    visit(a, 0, b, 0, best);
    if (best > 0) {
        // Once surfaces are known disjoint, one winding test per connected component suffices.
        for (V p : b.probes)
            if (a.inside(p))
                return 0;
        for (V p : a.probes)
            if (b.inside(p))
                return 0;
    }
    return std::sqrt(best);
}
