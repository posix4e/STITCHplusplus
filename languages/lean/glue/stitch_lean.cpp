// Lean glue: the functions `Stitch/FFI.lean` declares, on top of the C interface of the C/C++
// runtime (cstitch.h, implemented by languages/swift/bridge/bridge.cpp).
//
// stitch-build compiles this file for each project, against the lean.h of the project's Lean
// toolchain. STITCH_LEAN_WORLD=1 is for toolchains whose IO functions take a world token as
// their last argument (stitch-build reads which from the generated C).
//
// The runtime calls stubs and decoders by index through `stitch_lean_invoke` and
// `stitch_lean_decode`, which Lean exports (Stitch/Run.lean). Objects are Lean `IO.Ref`s: the
// runtime holds one reference to each object in the pool, released when the object leaves.
#include <lean/lean.h>

#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <string>
#include <unordered_map>
#include <vector>

#include "cstitch.h"

#if STITCH_LEAN_WORLD
#define WORLD , lean_object* /* world */
#else
#define WORLD
#endif

extern "C" {
uint32_t stitch_lean_invoke(uint32_t ep, size_t ctx);
uint32_t stitch_lean_decode(uint32_t dt, size_t src, size_t out);
uint32_t stitch_lean_start(uint32_t unused);
}

namespace {

lean_object* ok(lean_object* v) { return lean_io_result_mk_ok(v); }
lean_object* unit() { return ok(lean_box(0)); }
lean_object* boolean(bool b) { return ok(lean_box(b ? 1 : 0)); }

lean_object* bytes(const uint8_t* p, size_t n) {
    lean_object* a = lean_alloc_sarray(1, n, n);
    if (n) memcpy(lean_sarray_cptr(a), p, n);
    return a;
}

size_t len(b_lean_obj_arg s) { return lean_string_size(s) - 1; }
const char* str(b_lean_obj_arg s) { return lean_string_cstr(s); }
// a data type's name, or NULL for none
const char* datatype(b_lean_obj_arg s) { return len(s) ? str(s) : nullptr; }

int32_t invoke(int32_t ep, void* ctx) { return (int32_t)stitch_lean_invoke((uint32_t)ep, (size_t)ctx); }
void decode(int32_t dt, void* src, void* out) { stitch_lean_decode((uint32_t)dt, (size_t)src, (size_t)out); }
void release(void* obj) { lean_dec((lean_object*)obj); }
void start() {
    if (stitch_lean_start(0) != 0) abort();
}

// Standalone reproducer attribute store (used under `reproMain`, where `g_pool` is empty)
bool g_repro_mode = false;
struct ReproAttrVal {
    int kind;  // 0 int, 1 str
    int64_t i;
    std::string s;
};
std::unordered_map<const void*, std::unordered_map<std::string, ReproAttrVal>> g_repro_attrs;

// An object with attributes stays alive (its address is the key, and must not be reused).
std::unordered_map<std::string, ReproAttrVal>& repro_attrs(b_lean_obj_arg ref) {
    auto it = g_repro_attrs.find(ref);
    if (it == g_repro_attrs.end()) {
        lean_inc(ref);
        it = g_repro_attrs.emplace(ref, std::unordered_map<std::string, ReproAttrVal>{}).first;
    }
    return it->second;
}

// the stub being registered (ep_begin ... ep_end)
struct Pending {
    std::string name, file;
    std::vector<uint8_t> is_obj;
    std::vector<int32_t> in_types, in_take, out_types, out_opt;
    std::vector<stitch_c_param> params;
    std::vector<std::string> arg_names;
} g_ep;

}  // namespace

extern "C" {

lean_object* stitch_lean_setup(lean_object* WORLD) {
    stitch_c_callbacks(&invoke, &decode, &release);
    stitch_c_init(&start);
    return unit();
}

lean_object* stitch_lean_main(b_lean_obj_arg argv WORLD) {
    size_t n = lean_array_size(argv);
    std::vector<char*> args;
    for (size_t i = 0; i < n; i++) args.push_back(strdup(str(lean_array_get_core(argv, i))));
    args.push_back(nullptr);
    return ok(lean_box_uint32((uint32_t)stitch_c_main((int)n, args.data())));
}

// ---- registration ---------------------------------------------------------------------------

lean_object* stitch_lean_object(b_lean_obj_arg name WORLD) { return ok(lean_box_uint32((uint32_t)stitch_c_object(str(name)))); }

lean_object* stitch_lean_datatype(b_lean_obj_arg name, uint8_t has_decoder WORLD) {
    return ok(lean_box_uint32((uint32_t)stitch_c_datatype(str(name), has_decoder)));
}

lean_object* stitch_lean_ep_begin(b_lean_obj_arg name, b_lean_obj_arg file WORLD) {
    g_ep = Pending{};
    g_ep.name = str(name);
    g_ep.file = str(file);
    return unit();
}

lean_object* stitch_lean_ep_object(b_lean_obj_arg arg_name, uint32_t type, uint8_t take WORLD) {
    g_ep.is_obj.push_back(1);
    g_ep.in_types.push_back((int32_t)type);
    g_ep.in_take.push_back(take);
    g_ep.arg_names.push_back(str(arg_name));
    return unit();
}

lean_object* stitch_lean_ep_param(b_lean_obj_arg arg_name, uint32_t kind, uint32_t size, uint8_t is_signed, uint64_t lo,
                                  uint64_t hi, b_lean_obj_arg values, b_lean_obj_arg dt, b_lean_obj_arg ctype WORLD) {
    stitch_c_param p{};
    p.kind = (int32_t)kind;
    p.size = size;
    p.is_signed = is_signed;
    p.lo = (int64_t)lo;
    p.hi = (int64_t)hi;
    p.n_values = (int32_t)(lean_sarray_size(values) / 8);
    int64_t* vals = (int64_t*)malloc(sizeof(int64_t) * (size_t)(p.n_values ? p.n_values : 1));
    for (int32_t i = 0; i < p.n_values; i++) {
        uint64_t v = 0;
        for (int b = 0; b < 8; b++) v |= (uint64_t)lean_sarray_cptr(values)[8 * i + b] << (8 * b);
        vals[i] = (int64_t)v;
    }
    p.values = vals;  // the bridge copies what it needs; these live as long as the process
    p.datatype = datatype(dt) ? strdup(str(dt)) : nullptr;
    p.ctype = strdup(str(ctype));
    g_ep.is_obj.push_back(0);
    g_ep.params.push_back(p);
    g_ep.arg_names.push_back(str(arg_name));
    return unit();
}

lean_object* stitch_lean_ep_out(uint32_t type, uint8_t optional WORLD) {
    g_ep.out_types.push_back((int32_t)type);
    g_ep.out_opt.push_back(optional);
    return unit();
}

lean_object* stitch_lean_ep_end(lean_object* WORLD) {
    std::vector<const char*> names;
    bool named = !g_ep.arg_names.empty();
    for (const std::string& s : g_ep.arg_names) {
        names.push_back(s.c_str());
        named = named && !s.empty();
    }
    int32_t idx = stitch_c_endpoint(g_ep.name.c_str(), g_ep.file.c_str(), (int32_t)g_ep.is_obj.size(), g_ep.is_obj.data(),
                                    g_ep.in_types.data(), g_ep.in_take.data(), (int32_t)g_ep.out_types.size(),
                                    g_ep.out_types.data(), g_ep.out_opt.data(), g_ep.params.data(),
                                    named ? names.data() : nullptr);
    for (auto& p : g_ep.params) {
        free(const_cast<int64_t*>(p.values));
        free(const_cast<char*>(p.datatype));
        free(const_cast<char*>(p.ctype));
    }
    g_ep = Pending{};
    return ok(lean_box_uint32((uint32_t)idx));
}

// ---- during a call --------------------------------------------------------------------------

lean_object* stitch_lean_in(size_t ctx, uint32_t k WORLD) {
    lean_object* ref = (lean_object*)stitch_c_in((void*)ctx, (int32_t)k);
    lean_inc(ref);
    return ok(ref);
}

lean_object* stitch_lean_raw(size_t ctx, uint32_t k WORLD) {
    size_t n = 0;
    const uint8_t* p = stitch_c_raw((void*)ctx, (int32_t)k, &n);
    return ok(bytes(p, n));
}

lean_object* stitch_lean_decoded(size_t ctx, uint32_t k, b_lean_obj_arg dt, size_t max WORLD) {
    size_t n = 0;
    const uint8_t* p = stitch_c_decoded((void*)ctx, (int32_t)k, datatype(dt), max, &n);
    return ok(bytes(p, n));
}

lean_object* stitch_lean_file(size_t ctx, uint32_t k, b_lean_obj_arg dt, size_t max WORLD) {
    return ok(lean_mk_string(stitch_c_file((void*)ctx, (int32_t)k, datatype(dt), max)));
}

lean_object* stitch_lean_source(size_t ctx, uint32_t k, size_t max WORLD) {
    return ok(lean_box_usize((size_t)stitch_c_source((void*)ctx, (int32_t)k, max)));
}

lean_object* stitch_lean_value_source(size_t ctx, uint32_t k, size_t max WORLD) {
    return ok(lean_box_usize((size_t)stitch_c_value_source((void*)ctx, (int32_t)k, max)));
}

// takes the reference: the pool holds it until the object leaves
lean_object* stitch_lean_out(size_t ctx, uint32_t k, lean_obj_arg ref WORLD) {
    stitch_c_out((void*)ctx, (int32_t)k, ref);
    return unit();
}

lean_object* stitch_lean_consume(b_lean_obj_arg ref WORLD) {
    stitch_c_consume(ref);
    return unit();
}

lean_object* stitch_lean_reason(b_lean_obj_arg s WORLD) {
    stitch_c_reason(str(s));
    return unit();
}

lean_object* stitch_lean_log(b_lean_obj_arg s WORLD) {
    stitch_c_log(str(s));
    return unit();
}

lean_object* stitch_lean_tracing(lean_object* WORLD) { return boolean(stitch_c_tracing() != 0); }

double stitch_lean_float_of_bits(uint64_t bits) {
    double d;
    memcpy(&d, &bits, sizeof d);
    return d;
}

// the argument was computed to get here: that is all `use` is for
lean_object* stitch_lean_use(b_lean_obj_arg WORLD) { return unit(); }

// ---- attributes and globals -----------------------------------------------------------------

lean_object* stitch_lean_repro_mode(lean_object* WORLD) {
    g_repro_mode = true;
    return unit();
}

lean_object* stitch_lean_attr_set_int(b_lean_obj_arg ref, b_lean_obj_arg key, uint64_t v WORLD) {
    if (g_repro_mode) {
        repro_attrs(ref)[str(key)] = ReproAttrVal{0, (int64_t)v, {}};
        return unit();
    }
    stitch_c_attr_set_int(ref, str(key), (int64_t)v);
    return unit();
}

lean_object* stitch_lean_attr_set_str(b_lean_obj_arg ref, b_lean_obj_arg key, b_lean_obj_arg v WORLD) {
    if (g_repro_mode) {
        repro_attrs(ref)[str(key)] = ReproAttrVal{1, 0, std::string(str(v), len(v))};
        return unit();
    }
    stitch_c_attr_set_str(ref, str(key), str(v), len(v));
    return unit();
}

lean_object* stitch_lean_attr_has(b_lean_obj_arg ref, b_lean_obj_arg key WORLD) {
    if (g_repro_mode) {
        auto it = g_repro_attrs.find(ref);
        return boolean(it != g_repro_attrs.end() && it->second.count(str(key)) > 0);
    }
    return boolean(stitch_c_attr_has(ref, str(key)) != 0);
}

lean_object* stitch_lean_attr_is_int(b_lean_obj_arg ref, b_lean_obj_arg key WORLD) {
    if (g_repro_mode) {
        auto it = g_repro_attrs.find(ref);
        if (it == g_repro_attrs.end()) return boolean(false);
        auto vit = it->second.find(str(key));
        return boolean(vit != it->second.end() && vit->second.kind == 0);
    }
    int64_t v = 0;
    return boolean(stitch_c_attr_get_int(ref, str(key), &v) != 0);
}

lean_object* stitch_lean_attr_int(b_lean_obj_arg ref, b_lean_obj_arg key WORLD) {
    if (g_repro_mode) {
        int64_t v = 0;
        auto it = g_repro_attrs.find(ref);
        if (it != g_repro_attrs.end()) {
            auto vit = it->second.find(str(key));
            if (vit != it->second.end() && vit->second.kind == 0) v = vit->second.i;
        }
        return ok(lean_box_uint64((uint64_t)v));
    }
    int64_t v = 0;
    stitch_c_attr_get_int(ref, str(key), &v);
    return ok(lean_box_uint64((uint64_t)v));
}

lean_object* stitch_lean_attr_is_str(b_lean_obj_arg ref, b_lean_obj_arg key WORLD) {
    if (g_repro_mode) {
        auto it = g_repro_attrs.find(ref);
        if (it == g_repro_attrs.end()) return boolean(false);
        auto vit = it->second.find(str(key));
        return boolean(vit != it->second.end() && vit->second.kind == 1);
    }
    size_t n = 0;
    return boolean(stitch_c_attr_get_str(ref, str(key), &n) != nullptr);
}

lean_object* stitch_lean_attr_str(b_lean_obj_arg ref, b_lean_obj_arg key WORLD) {
    if (g_repro_mode) {
        auto it = g_repro_attrs.find(ref);
        if (it != g_repro_attrs.end()) {
            auto vit = it->second.find(str(key));
            if (vit != it->second.end() && vit->second.kind == 1)
                return ok(lean_mk_string_from_bytes(vit->second.s.data(), vit->second.s.size()));
        }
        return ok(lean_mk_string(""));
    }
    size_t n = 0;
    const char* p = stitch_c_attr_get_str(ref, str(key), &n);
    return ok(p ? lean_mk_string_from_bytes(p, n) : lean_mk_string(""));
}

lean_object* stitch_lean_attr_del(b_lean_obj_arg ref, b_lean_obj_arg key WORLD) {
    if (g_repro_mode) {
        auto it = g_repro_attrs.find(ref);
        if (it != g_repro_attrs.end()) it->second.erase(str(key));
        return unit();
    }
    stitch_c_attr_del(ref, str(key));
    return unit();
}

lean_object* stitch_lean_global_set(b_lean_obj_arg key, uint64_t v WORLD) {
    stitch_c_global_set_int(str(key), (int64_t)v);
    return unit();
}

lean_object* stitch_lean_global_has(b_lean_obj_arg key WORLD) {
    int64_t v = 0;
    return boolean(stitch_c_global_get_int(str(key), &v) != 0);
}

lean_object* stitch_lean_global_get(b_lean_obj_arg key WORLD) {
    int64_t v = 0;
    stitch_c_global_get_int(str(key), &v);
    return ok(lean_box_uint64((uint64_t)v));
}

lean_object* stitch_lean_note_missing(b_lean_obj_arg key WORLD) {
    stitch_c_note_missing(str(key));
    return unit();
}

// ---- Source ---------------------------------------------------------------------------------

lean_object* stitch_lean_src_uint(size_t s, uint32_t n WORLD) { return ok(lean_box_uint64(stitch_c_src_uint((void*)s, (int32_t)n))); }

lean_object* stitch_lean_src_range(size_t s, uint64_t lo, uint64_t hi WORLD) {
    return ok(lean_box_uint64((uint64_t)stitch_c_src_range((void*)s, (int64_t)lo, (int64_t)hi)));
}

lean_object* stitch_lean_src_coin(size_t s, double p WORLD) { return boolean(stitch_c_src_coin((void*)s, p) != 0); }

// the loop's site, and an address in this frame: nested and recursive loops differ in depth
lean_object* stitch_lean_src_more(size_t s, uint32_t site WORLD) {
    return boolean(stitch_c_src_more_at((void*)s, site, (uintptr_t)__builtin_frame_address(0)) != 0);
}

lean_object* stitch_lean_src_bytes(size_t s, size_t max WORLD) {
    size_t n = 0;
    const uint8_t* p = stitch_c_src_bytes((void*)s, max, &n);
    return ok(bytes(p, n));
}

lean_object* stitch_lean_src_str(size_t s, size_t max WORLD) {
    size_t n = 0;
    const uint8_t* p = stitch_c_src_str((void*)s, max, &n);
    return ok(bytes(p, n));
}

lean_object* stitch_lean_src_token(size_t s WORLD) {
    size_t n = 0;
    const uint8_t* p = stitch_c_src_token((void*)s, &n);
    return ok(bytes(p, n));
}

lean_object* stitch_lean_src_f64(size_t s WORLD) { return ok(lean_box_float(stitch_c_src_f64((void*)s))); }

lean_object* stitch_lean_src_f64_in(size_t s, double lo, double hi WORLD) {
    return ok(lean_box_float(stitch_c_src_f64_in((void*)s, lo, hi)));
}

lean_object* stitch_lean_src_fixed(size_t s, size_t count WORLD) {
    size_t n = 0;
    const uint8_t* p = stitch_c_src_fixed((void*)s, count, &n);
    return ok(bytes(p, n));
}

lean_object* stitch_lean_src_rest(size_t s WORLD) {
    size_t n = 0;
    const uint8_t* p = stitch_c_src_rest((void*)s, &n);
    return ok(bytes(p, n));
}

lean_object* stitch_lean_src_position(size_t s WORLD) { return ok(lean_box_usize(stitch_c_src_position((void*)s))); }
lean_object* stitch_lean_src_remaining(size_t s WORLD) { return ok(lean_box_usize(stitch_c_src_remaining((void*)s))); }
lean_object* stitch_lean_src_exhausted(size_t s WORLD) { return boolean(stitch_c_src_exhausted((void*)s) != 0); }

lean_object* stitch_lean_source_new(b_lean_obj_arg choices, size_t cap WORLD) {
    return ok(lean_box_usize((size_t)stitch_c_source_new(lean_sarray_cptr(choices), lean_sarray_size(choices), cap)));
}

lean_object* stitch_lean_source_free(size_t s WORLD) {
    stitch_c_source_free((void*)s);
    return unit();
}

lean_object* stitch_lean_append(size_t out, b_lean_obj_arg b WORLD) {
    stitch_c_append((void*)out, lean_sarray_cptr(b), lean_sarray_size(b));
    return unit();
}

// The task manager is never started: the generated `main` calls these instead (stitch-build
// renames the calls). Without it a Lean task runs where it is spawned, so the fuzzer's forked
// children have no worker threads to lose.
void stitch_lean_no_task_manager(void) {}

}  // extern "C"
