// SPDX-License-Identifier: BSD-2-Clause-Patent
// Run the staged production product() with integer lane tags in place
// of NIR SSA. Check every multiply-add operand, not just the final sum.
#include <array>
#include <bit>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <deque>
#include <vector>

constexpr unsigned NIR_MAX_VEC_COMPONENTS = 16, simdgroupThreads = 32;
struct nir_def {
    unsigned num_components;
    unsigned data[32][NIR_MAX_VEC_COMPONENTS];
};
struct nir_builder {
    std::deque<nir_def> arena;
    template <class F> nir_def *make(unsigned count, F f) {
        assert(count && count <= NIR_MAX_VEC_COMPONENTS);
        auto &x = arena.emplace_back();
        x.num_components = count;
        for (unsigned lane = 0; lane < 32; lane++)
            for (unsigned i = 0; i < count; i++) x.data[lane][i] = f(lane, i);
        return &x;
    }
};
unsigned nir_component_mask(unsigned width) { return (1u << width) - 1; }
unsigned util_logbase2(unsigned n) { return std::countr_zero(n); }
namespace shader {
enum class Stage { Compute, Fragment };
}
struct Call {
    nir_builder *builder;
    nir_builder *b() const { return builder; }
    struct {
        struct {
            shader::Stage stage;
        } entry;
        struct {
            mutable unsigned threadExecutionWidth;
        } stage;
        bool tile;
        bool groupMatrixRows = false;
        mutable bool hasMatrixRows = false;
        bool isTile() const { return tile; }
    } t;
};
using B = nir_builder *;
using D = nir_def *;
D nir_load_subgroup_invocation(B b) {
    return b->make(1, [](auto lane, auto) { return lane; });
}
D nir_ishl_imm(B b, D v, unsigned s) {
    return b->make(1, [&](auto l, auto) { return v->data[l][0] << s; });
}
D nir_ushr_imm(B b, D v, unsigned s) {
    return b->make(1, [&](auto l, auto) { return v->data[l][0] >> s; });
}
D nir_iand_imm(B b, D v, unsigned s) {
    return b->make(1, [&](auto l, auto) { return v->data[l][0] & s; });
}
D nir_test_mask(B b, D v, unsigned s) { return nir_iand_imm(b, v, s); }
D nir_ixor(B b, D x, D y) {
    return b->make(1, [&](auto l, auto) { return x->data[l][0] ^ y->data[l][0]; });
}
D nir_ior(B b, D x, D y) {
    return b->make(1, [&](auto l, auto) { return x->data[l][0] | y->data[l][0]; });
}
D nir_imm_int(B b, unsigned n) {
    return b->make(1, [&](auto, auto) { return n; });
}
D nir_shader_peer(B b, D v, unsigned d) {
    return b->make(v->num_components, [&](auto l, auto i) { return v->data[l ^ d][i]; });
}
D nir_quad_swap_horizontal(B b, D v) { return nir_shader_peer(b, v, 1); }
D nir_shuffle_xor(B b, D v, D d) { return nir_shader_peer(b, v, d->data[0][0]); }
D nir_channel(B b, D v, unsigned i) {
    assert(i < v->num_components);
    return b->make(1, [&](auto l, auto) { return v->data[l][i]; });
}
D nir_channels(B b, D v, unsigned mask) {
    return b->make(std::popcount(mask), [&](auto l, auto j) { return v->data[l][std::countr_zero(mask) + j]; });
}
D nir_vec(B b, D *lanes, unsigned n) {
    return b->make(n, [&](auto l, auto i) { return lanes[i]->data[l][0]; });
}
D nir_swizzle(B b, D v, unsigned *src, unsigned n) {
    return b->make(n, [&](auto l, auto i) {
        assert(src[i] < v->num_components);
        return v->data[l][src[i]];
    });
}
D nir_bcsel(B b, D c, D x, D y) {
    return b->make(x->num_components, [&](auto l, auto i) { return (c->data[l][0] ? x : y)->data[l][i]; });
}
#include "matrix.inc"
int main() {
    for (bool grouped : {false, true})
        for (unsigned size : {4, 8, 16})
            for (unsigned mode : {0, 1, 2, 3}) {
                bool packed = mode == 3;
                if (packed && size != 16)
                    continue;
                nir_builder b;
                Call c{&b, {{mode == 2 ? shader::Stage::Fragment : shader::Stage::Compute}, {}, mode == 1}};
                c.t.groupMatrixRows = grouped;
                const unsigned rows = size == 16 ? 2 : 1, width = 2 * rows, pairs = size / width, threads = size / rows;
                auto row = [](unsigned l) { return ((l >> 1) & 3) | ((l >> 2) & 4); };
                auto pair = [](unsigned l) { return (l & 1) | ((l >> 2) & 2); };
                auto id = [](unsigned l, unsigned i) { return 16 * l + i; };
                auto *x = b.make(packed ? 2 : rows * width, id);
                auto *sum = b.make(rows * width, [](auto, auto) { return 0; });
                unsigned opens[2]{}, ops = 0;
                auto unpack = [&](D v, int side) {
                    opens[side]++;
                    if (!packed)
                        return v;
                    assert(v->num_components == 2);
                    return b.make(8, [&](auto l, auto i) { return id(v->data[l][i / 4] / 16, i); });
                };
                auto *result = product(c, pairs, width, x, x, sum, unpack, [&](D acc, D a, D d) {
                    unsigned k = ops / (rows * rows), h = (ops / rows) % rows, r = ops % rows;
                    ++ops;
                    return b.make(width, [&](unsigned l, unsigned col) {
                        const auto term = (row(l) ^ k) % (threads) + h * threads;
                        const auto logical = (pair(l) % pairs) ^ (term / width);
                        const auto srcL = l ^ (logical & 1) ^ ((logical & 2) << 2);
                        const auto srcR = l ^ ((k & 3) << 1) ^ ((k & 4) << 2);
                        assert(a->data[l][0] == id(srcL, r * width + term % width));
                        assert(d->data[l][col] == id(srcR, h * width + col));
                        assert(acc->data[l][col] == k * rows + h);
                        return acc->data[l][col] + 1;
                    });
                });
                assert(result->num_components == rows * width && ops == rows * size && c.t.stage.threadExecutionWidth == 32);
                bool local = !mode;
                assert(c.t.hasMatrixRows == (local && pairs > 2));
                assert(opens[0] == (local ? 1 : pairs) && opens[1] == (local ? 1 : threads));
                for (unsigned lane = 0; lane < 32; lane++)
                    for (unsigned i = 0; i < rows * width; i++) assert(result->data[lane][i] == size);
                printf("PASS grouped=%u size=%u mode=%u validated_terms=%u\n", unsigned(grouped), size, mode,
                       32 * rows * width * size);
            }
}
