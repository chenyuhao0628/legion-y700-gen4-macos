// SPDX-License-Identifier: BSD-2-Clause-Patent
// Evaluate the actual copyTile lowering one active lane at a time. Trace addresses,
// including guarded loads, instead of assuming disjoint input and output buffers.
#include <algorithm>
#include <bit>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <vector>
using U = uint32_t;
struct nir_def {
    U x = 0, y = 0, bit_size = 32;
};
using D = nir_def *;
namespace llvm {
struct Constant {
    nir_def def;
    bool isNullValue() const { return !def.x && !def.y; }
};
struct ArrayType {
    static int *get(int, int) { return nullptr; }
};
struct IntegerType {
    static int get(int, int) { return 0; }
};
} // namespace llvm
template <class T> const T *dyn_cast(const T *v) { return v; }
struct Value {
    D def;
};
struct Event {
    bool read;
    U index;
    bool operator==(const Event &) const = default;
};
struct Builder {
    nir_def tmp[192], value;
    unsigned size = 0, impl = 0, lane = 0, mask = 0;
    std::vector<Event> trace;
    D v(U x, U y = 0) {
        assert(size < 192);
        auto p = &tmp[size++];
        *p = {x, y};
        return p;
    }
};
using B = Builder *;
D nir_u2u32(B, D a) { return a; }
D nir_u2uN(B, D a, U) { return a; }
D nir_channel(B b, D a, U i) { return b->v(i ? a->y : a->x); }
D nir_ballot(B b, U, U, bool) { return b->v(b->mask); }
bool nir_imm_true(B) { return true; }
D nir_bit_count(B b, D a) { return b->v(std::popcount(a->x)); }
D lane(B b) { return b->v(b->lane); }
D lowBits(B b, D a, U) { return b->v((1u << a->x) - 1); }
D nir_iand(B b, D a, D c) { return b->v(a->x & c->x); }
D nir_ine_imm(B b, D a, U k) { return b->v(a->x != k, a->y != k); }
D nir_ult(B b, D a, D c) { return b->v(a->x < c->x, a->y < c->y); }
D nir_ball(B b, D a) { return b->v(a->x && a->y); }
D nir_imul(B b, D a, D c) { return b->v(a->x * c->x); }
D nir_iadd(B b, D a, D c) { return b->v(a->x + c->x, a->y + c->y); }
D nir_isub(B b, D a, D c) { return b->v(a->x - c->x); }
D nir_udiv(B b, D a, D c) { return b->v(a->x / c->x); }
D nir_umin(B b, D a, D c) { return b->v(std::min(a->x, c->x), std::min(a->y, c->y)); }
D nir_iadd_imm(B b, D a, U k) { return b->v(a->x + k, a->y + k); }
D nir_imax_imm(B b, D a, int k) { return b->v(std::max(int(a->x), k), std::max(int(a->y), k)); }
D nir_uadd_sat(B b, D a, D c) { return b->v(std::min<uint64_t>(UINT32_MAX, uint64_t(a->x) + c->x)); }
D nir_vec2(B b, D x, D y) { return b->v(x->x, y->x); }
int glsl_uint_type() { return 0; }
int *nir_local_variable_create(int, int, const char *) { return nullptr; }
void nir_store_var(B b, int *, D x, int) { b->value = *x; }
D nir_load_var(B b, int *) { return b->v(b->value.x); }
struct Address {
    nir_def def;
};
D nir_build_deref_ptr_as_array(B, Address *, D i) { return i; }
struct Translator {
    Builder b;
    Address first;
    Address *deref(llvm::Constant *, int *, U) { return &first; }
    Value load(D index, int *, int) {
        b.trace.push_back({true, index->x});
        return {index};
    }
    void store(D index, int *, Value, int) { b.trace.push_back({false, index->x}); }
    Value zero(int *) { return {b.v(0)}; }
    Value choose(D cond, int *, auto yes, Value no) { return cond->x ? yes() : no; }
    void repeatWhile(auto cond, auto body) {
        auto s = b.size;
        while (cond()->x) {
            body();
            b.size = s;
            assert(b.trace.size() < 200000);
        }
    }
};
struct Call {
    Translator &t;
    struct {
        int getContext() const { return 0; }
        int *getType() const { return nullptr; }
    } call;
    llvm::Constant *args;
    bool whole;
    B b() const { return &t.b; }
    D def(U i) const { return &operand(i)->def; }
    U immediate(U i) const { return def(i)->x; }
    llvm::Constant *operand(U i) const { return &args[(whole && i == 9) ? 5 : i]; }
    [[noreturn]] void refuse(const char *) const { std::abort(); }
};
#include "tile.inc"

int main() {
    std::mt19937 rng(19413);
    Translator t{};
    size_t cases = 0, lanes = 0, events = 0;
    auto test = [&](U w, U h, U sw, U sh, U dx, U dy, U dst, U src, bool clamp, U mask, bool same) {
        llvm::Constant args[12]{};
        args[0].def = args[1].def = {4};
        args[4].def = args[8].def = {1};
        args[3].def = {dst};
        args[5].def = {w, h};
        args[7].def = {src};
        args[9].def = {sw, sh};
        args[10].def = {dx, dy};
        args[11].def = {clamp};
        Call c{t, {}, args, same};
        U rank = 0, step = std::popcount(mask);
        for (U lane = 0; lane < 32; lane++) {
            if (!(mask & (1u << lane)))
                continue;
            auto &b = t.b;
            b.size = 0;
            b.lane = lane;
            b.mask = mask;
            b.trace.clear();
            assert(copyTile(c).def->x == 1);
            std::vector<Event> expected;
            for (U i = rank; i < w * h; i += step) {
                U col = i % w, row = i / w, x = col + dx, y = row + dy;
                if (clamp) {
                    x = std::clamp(U(std::max(int(x), 0)), 0u, sw - 1);
                    y = std::clamp(U(std::max(int(y), 0)), 0u, sh - 1);
                }
                if (x < sw && y < sh)
                    expected.push_back({true, y * src + x});
                expected.push_back({false, row * dst + col});
            }
            assert(b.trace == expected);
            events += b.trace.size();
            lanes++;
            rank++;
        }
        assert(rank == step);
        cases++;
    };
    for (U mask : {1u, 0x80000000u, 0x84200011u, 0xaaaaaaaau, 0xffffffffu})
        for (bool clamp : {false, true})
            for (U w : {0u, 1u, 7u, 17u, 32u, 128u})
                for (U h : {0u, 1u, 5u, 33u}) {
                    test(w, h, w, h, 0, 0, w, w, clamp, mask, true);
                    test(w, h, 4, 6, -2, -1, w + 1, 9, clamp, mask, false);
                    test(w, h, 0, 3, 0, 0, w, 1, clamp, mask, false);
                    test(w, h, 3, 0, 2, 3, w, 3, clamp, mask, false);
                }
    for (int i = 0; i < 12000; i++) {
        U w = rng() % 69, h = rng() % 17;
        bool same = i % 4 == 0;
        U sw = same ? w : rng() % 80, sh = same ? h : rng() % 35;
        U dx = i % 3 == 0 ? 0 : rng() % 140 - 70, dy = i % 3 == 0 ? 0 : rng() % 60 - 30;
        if (i % 7 == 0) {
            dx = rng();
            dy = rng();
        }
        U mask = rng() | 1, src = rng(), dst = rng();
        test(w, h, sw, sh, dx, dy, dst, src, i % 5 < 2, mask, same);
    }
    printf("PASS cases=%zu active_lanes=%zu ordered_memory_events=%zu\n", cases, lanes, events);
}
