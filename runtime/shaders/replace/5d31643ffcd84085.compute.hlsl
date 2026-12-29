// 5d31643ffcd84085, compute: classified volumetric fog, local fog volumes & cloud ray-march gather ([8,4,1]).
//
// Console-exact SM 6.6 replacement compiled with `-HV 2021 -O3 -Gis`:
// - Branchless IEEE-754 / console math (`mul_legacy`, `mz`, `max0`, `max_sz`, `min_sz`, `rdn_frac`).
// - Split indirect dispatch safe: `group_x = gid.x + ud[1].w` (`USER_GROUP_BASE`, Other(260)).
// - Cross-vendor Wave32/Wave64 safe: no `[WaveSize]` lock; `WaveActiveBitOr`/`WaveReadLaneFirst` in the
//   local fog volume cluster loop operate over the single 32-active-lane group on both Wave32 and Wave64.
// - 100% promoted bindings (63 / 64 root DWORDs; zero t252/t253/ResourceDescriptorHeap):
//     * b0 space0 (8 dw): ud[1].z = packed raw SRV shifts (`shift 6`), ud[1].w = USER_GROUP_BASE.
//     * b128..131 space1 (8 dw): 4 hot root ByteAddressBuffer SRVs (shift bits 0..7).
//     * b128..132 space1 (10 dw): 5 root CBVs (t0:101, t1:19, t0:99, t1:20, t0:100).
//     * t0..1 space2 (2 dw): 2 cold raw ByteAddressBuffer table SRVs (shift bits 30..31, 28..29).
//     * t2..35 space2 (34 dw): 34 table texture/buffer SRVs (incl. cluster grid t0:58 & volume buf t0:5).
//     * u0..9 space2 (1 dw): 10 bundled RWTexture3D/RWTexture2D UAVs (incl. RMW targets t1:13, t1:18).
//     * s0..6 space0: static SamplerState; s7 space0: static SamplerComparisonState.
// - Register-pressure optimizations (0 bit differences vs translated DXIL):
//     * Constant-buffer and raw-SRV loads sunk directly to point of use inside march & shadow loops.
//     * Cloud sun-shadow loop scheduled before atmosphere/sky gather to disjoint live ranges.
//     * 4x duplicated cloud density and cloud sun-shadow layer evaluators factored into helpers.

cbuffer UserData : register(b0, space0) { uint4 ud[2]; };
cbuffer Cb_0_101 : register(b128, space1) { uint4 cb0_101[214]; };
cbuffer Cb_1_19 : register(b129, space1) { uint4 cb1_19[36]; };
cbuffer Cb_0_99 : register(b130, space1) { uint4 cb0_99[15]; };
cbuffer Cb_1_20 : register(b131, space1) { uint4 cb1_20[30]; };
cbuffer Cb_0_100 : register(b132, space1) { uint4 cb0_100[4096]; };

ByteAddressBuffer raw0_9 : register(t128, space1);
ByteAddressBuffer raw0_8 : register(t129, space1);
ByteAddressBuffer raw0_6 : register(t130, space1);
ByteAddressBuffer raw1_2 : register(t131, space1);

ByteAddressBuffer raw0_11 : register(t0, space2);
ByteAddressBuffer raw1_0 : register(t1, space2);
Buffer<float4> buf_0_5 : register(t2, space2);
Texture2D<float4> tex_0_19 : register(t3, space2);
Texture2D<float4> tex_0_20 : register(t4, space2);
Texture3D<float4> tex_0_24 : register(t5, space2);
Texture2D<float4> tex_0_25 : register(t6, space2);
Texture3D<float4> tex_0_26 : register(t7, space2);
Texture2DArray<float4> tex_0_31 : register(t8, space2);
Texture2D<float4> tex_0_34 : register(t9, space2);
Texture3D<float4> tex_0_35 : register(t10, space2);
Texture2DArray<float4> tex_0_36 : register(t11, space2);
Texture3D<float4> tex_0_40 : register(t12, space2);
Texture2D<float4> tex_0_42 : register(t13, space2);
Texture3D<float4> tex_0_43 : register(t14, space2);
Texture2D<float4> tex_0_50 : register(t15, space2);
Texture3D<float4> tex_0_53 : register(t16, space2);
Texture2D<float4> tex_0_54 : register(t17, space2);
Texture3D<uint4> tex_0_58 : register(t18, space2);
Texture2D<float4> tex_0_64 : register(t19, space2);
Texture2D<float4> tex_0_66 : register(t20, space2);
Texture2D<float4> tex_0_67 : register(t21, space2);
Texture2D<uint4> tex_0_71 : register(t22, space2);
Texture2DArray<float4> tex_0_75 : register(t23, space2);
Texture3D<float4> tex_0_79 : register(t24, space2);
Texture3D<float4> tex_0_80 : register(t25, space2);
Texture3D<float4> tex_0_83 : register(t26, space2);
Texture3D<float4> tex_0_87 : register(t27, space2);
Texture1D<float4> tex_0_89 : register(t28, space2);
Texture3D<float4> tex_0_92 : register(t29, space2);
Texture3D<float4> tex_0_97 : register(t30, space2);
Buffer<float4> buf_1_1 : register(t31, space2);
Texture2D<float4> tex_1_4 : register(t32, space2);
Texture2D<float4> tex_1_5 : register(t33, space2);
Texture2D<float4> tex_1_6 : register(t34, space2);
Texture2D<float4> tex_1_8 : register(t35, space2);

RWTexture3D<float4> uav_froxel_a : register(u0, space2);
RWTexture3D<float4> uav_froxel_b : register(u1, space2);
RWTexture2D<float4> uav_rmw_a : register(u2, space2);
RWTexture2D<float4> uav_rmw_b : register(u3, space2);
RWTexture2D<float4> uav_out_9 : register(u4, space2);
RWTexture2D<float4> uav_out_10 : register(u5, space2);
RWTexture2D<float4> uav_out_14 : register(u6, space2);
RWTexture2D<float4> uav_out_15 : register(u7, space2);
RWTexture2D<float4> uav_out_16 : register(u8, space2);
RWTexture2D<float4> uav_out_17 : register(u9, space2);

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);
SamplerState s2 : register(s2, space0);
SamplerState s3 : register(s3, space0);
SamplerState s4 : register(s4, space0);
SamplerState s5 : register(s5, space0);
SamplerState s6 : register(s6, space0);
SamplerComparisonState s7 : register(s7, space0);

static const uint CODE_TBL[67] = { 0u, 2u, 1u, 3u, 0u, 0u, 0u, 1056964608u, 0u, 0u, 0u, 1056964608u, 0u, 0u, 0u, 1056964608u, 1056964608u, 1056964608u, 0u, 1056964608u, 0u, 1056964608u, 0u, 1056964608u, 1056964608u, 1056964608u, 1056964608u, 1056964608u, 0u, 0u, 0u, 3212902400u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u, 3214868480u };

uint srv_bias(uint idx) { return ((ud[1].z >> (idx << 1u)) & 3u) << 2u; }
uint tsrv_bias(uint idx) { return ((ud[1].z >> (30u - (idx << 1u))) & 3u) << 2u; }
bool bool_or(bool a, bool b) { return ((uint(a) | uint(b)) != 0u); }
bool bool_and(bool a, bool b) { return ((uint(a) & uint(b)) != 0u); }
float mul_legacy(float a, float b) { return select(bool_or(a == 0.0f, b == 0.0f), 0.0f, a * b); }
float mz(float a, float b) { return select(a == 0.0f, 0.0f, a * b); }
float max0(float x) { return select((asuint(x) & 0x7fffffffu) == 0u, 0.0f, max(0.0f, x)); }
float max_sz(float a, float b) { uint ua = asuint(a), ub = asuint(b); return select(((ua | ub) & 0x7fffffffu) == 0u, asfloat(ua & ub), max(a, b)); }
float min_sz(float a, float b) { uint ua = asuint(a), ub = asuint(b); return select(((ua | ub) & 0x7fffffffu) == 0u, asfloat(ua | ub), min(a, b)); }
float rdn_frac(float x) { float f = frac(x); return select(f >= 1.0f, asfloat(0x3f7fffffu), f); }
uint dxil_clz(uint x) { return select(x == 0u, 0xffffffffu, 31u - firstbithigh(x)); }

// Evaluates one of the 4 volumetric cloud density layers (cb0_101 rows base_row..base_row+4).
float eval_cloud_density_layer(
    uint base_row, float cov_sample, float height_frac,
    float n0, float n1, float n2, float n3, float n4, float n5)
{
    const float h = saturate(mad(height_frac, asfloat(cb0_101[base_row + 2u].w), asfloat(cb0_101[base_row + 2u].z)));
    const float a0 = mad(asfloat(cb0_101[base_row + 4u].y), n4, mul_legacy(n1, asfloat(cb0_101[base_row + 3u].y)));
    const float a1 = mad(asfloat(cb0_101[base_row + 4u].x), n3, mul_legacy(n0, asfloat(cb0_101[base_row + 3u].x)));
    const float a2 = mad(asfloat(cb0_101[base_row + 4u].z), n5, mul_legacy(n2, asfloat(cb0_101[base_row + 3u].z)));
    const float w0 = mad((asfloat(cb0_101[base_row + 1u].y) - asfloat(cb0_101[base_row].y)), h, asfloat(cb0_101[base_row].y));
    const float w1 = mad((asfloat(cb0_101[base_row + 1u].x) - asfloat(cb0_101[base_row].x)), h, asfloat(cb0_101[base_row].x));
    const float w2 = mad((asfloat(cb0_101[base_row + 1u].z) - asfloat(cb0_101[base_row].z)), h, asfloat(cb0_101[base_row].z));
    const float w3 = mad((asfloat(cb0_101[base_row + 1u].w) - asfloat(cb0_101[base_row].w)), h, asfloat(cb0_101[base_row].w));
    const float bias = mad((asfloat(cb0_101[base_row + 4u].w) - asfloat(cb0_101[base_row + 3u].w)), cov_sample, asfloat(cb0_101[base_row + 3u].w));
    const float shape = bias + mad(a2, w2, mad(a1, w1, mul_legacy(a0, w0)));
    const float gain = mul_legacy(saturate(mul_legacy(cov_sample, asfloat(cb0_101[base_row + 2u].x))), w3);
    const float base_d = max0(mul_legacy(shape, gain));
    const float edge = saturate(mad(abs(cov_sample - base_d), asfloat(cb0_101[149u].y), asfloat(cb0_101[149u].x)));
    const float edge_scale = mad((asfloat(cb0_101[149u].w) - asfloat(cb0_101[149u].z)), edge, asfloat(cb0_101[149u].z));
    return mul_legacy(edge_scale, base_d);
}

// Evaluates one of the 4 cloud sun-shadow extinction layers (cb0_101 rows base_row..base_row+6).
float eval_cloud_shadow_layer(
    uint base_row, float cov_sample, float height_frac,
    float n0, float n1, float n2, float n3)
{
    const float h = saturate(mad(height_frac, asfloat(cb0_101[base_row + 2u].w), asfloat(cb0_101[base_row + 2u].z)));
    const float a0 = mad(asfloat(cb0_101[base_row + 4u].y), n3, mul_legacy(n1, asfloat(cb0_101[base_row + 3u].y)));
    const float a1 = mad(asfloat(cb0_101[base_row + 4u].x), n2, mul_legacy(n0, asfloat(cb0_101[base_row + 3u].x)));
    const float w0 = mad((asfloat(cb0_101[base_row + 1u].y) - asfloat(cb0_101[base_row].y)), h, asfloat(cb0_101[base_row].y));
    const float w1 = mad((asfloat(cb0_101[base_row + 1u].x) - asfloat(cb0_101[base_row].x)), h, asfloat(cb0_101[base_row].x));
    const float w3 = mad((asfloat(cb0_101[base_row + 1u].w) - asfloat(cb0_101[base_row].w)), h, asfloat(cb0_101[base_row].w));
    const float bias = mad((asfloat(cb0_101[base_row + 4u].w) - asfloat(cb0_101[base_row + 3u].w)), cov_sample, asfloat(cb0_101[base_row + 3u].w));
    const float shape = mad(a1, w1, mad(a0, w0, bias));
    const float gain = mul_legacy(w3, saturate(mul_legacy(cov_sample, asfloat(cb0_101[base_row + 2u].x))));
    const float base_d = max0(mul_legacy(gain, shape));
    const float ext_scale = asfloat(cb0_101[base_row + 6u].x);
    const float edge = saturate(mad(abs(mad(-base_d, ext_scale, cov_sample)), asfloat(cb0_101[149u].y), asfloat(cb0_101[149u].x)));
    const float edge_scale = mad((asfloat(cb0_101[149u].w) - asfloat(cb0_101[149u].z)), edge, asfloat(cb0_101[149u].z));
    return mul_legacy(edge_scale, mul_legacy(ext_scale, base_d));
}

[numthreads(8, 4, 1)]
void main(uint3 gid : SV_GroupID, uint3 tid : SV_GroupThreadID)
{
    uint v_128 = 0u;
    uint v_138 = 0u;
    float v_168 = 0.0f;
    float v_186 = 0.0f;
    bool v_238 = false;
    float v_239 = 0.0f;
    float v_240 = 0.0f;
    float v_241 = 0.0f;
    uint v_76 = 0u;
    uint v_77 = 0u;
    float v_83 = 0.0f;
    uint v_89 = 0u;
    uint v_93 = 0u;
    float v_373 = 0.0f;
    uint v_395 = 0u;
    float v_398 = 0.0f;
    float v_469 = 0.0f;
    float v_475 = 0.0f;
    float v_534 = 0.0f;
    float v_537 = 0.0f;
    bool v_541 = false;
    float v_564 = 0.0f;
    uint v_565 = 0u;
    float v_621 = 0.0f;
    uint v_623 = 0u;
    uint v_624 = 0u;
    float v_628 = 0.0f;
    float v_645 = 0.0f;
    float v_654 = 0.0f;
    uint v_655 = 0u;
    float v_670 = 0.0f;
    float v_674 = 0.0f;
    float v_678 = 0.0f;
    float v_756 = 0.0f;
    float v_803 = 0.0f;
    float v_892 = 0.0f;
    float v_896 = 0.0f;
    float v_897 = 0.0f;
    float v_919 = 0.0f;
    float v_920 = 0.0f;
    float v_926 = 0.0f;
    float v_930 = 0.0f;
    float v_934 = 0.0f;
    float v_1004 = 0.0f;
    float v_1006 = 0.0f;
    float v_1007 = 0.0f;
    float v_1016 = 0.0f;
    uint v_936 = 0u;
    uint v_937 = 0u;
    uint v_938 = 0u;
    uint v_939 = 0u;
    float v_940 = 0.0f;
    float v_941 = 0.0f;
    float v_942 = 0.0f;
    uint v_943 = 0u;
    float v_944 = 0.0f;
    float v_945 = 0.0f;
    float v_946 = 0.0f;
    float v_947 = 0.0f;
    float v_948 = 0.0f;
    float v_949 = 0.0f;
    uint v_950 = 0u;
    uint v_951 = 0u;
    uint v_952 = 0u;
    uint v_953 = 0u;
    uint v_954 = 0u;
    uint v_955 = 0u;
    uint v_956 = 0u;
    uint v_957 = 0u;
    uint v_958 = 0u;
    uint v_959 = 0u;
    float v_960 = 0.0f;
    uint v_961 = 0u;
    float v_962 = 0.0f;
    uint v_963 = 0u;
    uint v_964 = 0u;
    bool v_965 = false;
    float v_976 = 0.0f;
    float v_977 = 0.0f;
    float v_984 = 0.0f;
    float v_985 = 0.0f;
    float v_986 = 0.0f;
    float v_987 = 0.0f;
    float v_990 = 0.0f;
    float v_993 = 0.0f;
    float v_995 = 0.0f;
    float v_1066 = 0.0f;
    float v_1067 = 0.0f;
    float v_1068 = 0.0f;
    float v_1257 = 0.0f;
    float v_1262 = 0.0f;
    float v_1267 = 0.0f;
    float v_1272 = 0.0f;
    float v_1276 = 0.0f;
    float v_1280 = 0.0f;
    float v_1284 = 0.0f;
    float v_1299 = 0.0f;
    float v_1303 = 0.0f;
    float v_1307 = 0.0f;
    float v_1313 = 0.0f;
    float v_1325 = 0.0f;
    float v_1326 = 0.0f;
    float v_1327 = 0.0f;
    float v_1328 = 0.0f;
    float v_1348 = 0.0f;
    float v_1355 = 0.0f;
    float v_1359 = 0.0f;
    float v_1363 = 0.0f;
    float v_1367 = 0.0f;
    float v_1371 = 0.0f;
    bool v_1373 = false;
    uint v_1432 = 0u;
    uint v_1433 = 0u;
    float v_1437 = 0.0f;
    float v_1439 = 0.0f;
    float v_1440 = 0.0f;
    float v_1469 = 0.0f;
    float v_1470 = 0.0f;
    float v_1472 = 0.0f;
    float v_1473 = 0.0f;
    uint v_1496 = 0u;
    uint v_1497 = 0u;
    float v_1498 = 0.0f;
    float v_1499 = 0.0f;
    float v_1501 = 0.0f;
    float v_1502 = 0.0f;
    float v_1503 = 0.0f;
    float v_1505 = 0.0f;
    uint v_1638 = 0u;
    uint v_1775 = 0u;
    uint v_1912 = 0u;
    uint v_2049 = 0u;
    float v_2163 = 0.0f;
    float v_2164 = 0.0f;
    float v_2165 = 0.0f;
    float v_2166 = 0.0f;
    float v_2167 = 0.0f;
    uint v_2168 = 0u;
    float v_2169 = 0.0f;
    uint v_2170 = 0u;
    uint v_2171 = 0u;
    uint v_2172 = 0u;
    float v_2173 = 0.0f;
    float v_2174 = 0.0f;
    float v_2175 = 0.0f;
    float v_2176 = 0.0f;
    uint v_2177 = 0u;
    float v_2197 = 0.0f;
    float v_2227 = 0.0f;
    float v_2228 = 0.0f;
    uint v_2276 = 0u;
    float v_2282 = 0.0f;
    uint v_2283 = 0u;
    uint v_2355 = 0u;
    float v_2356 = 0.0f;
    float v_2357 = 0.0f;
    float v_2358 = 0.0f;
    float v_2359 = 0.0f;
    uint v_2360 = 0u;
    float v_2361 = 0.0f;
    float v_2362 = 0.0f;
    float v_2363 = 0.0f;
    float v_2364 = 0.0f;
    float v_2365 = 0.0f;
    float v_2366 = 0.0f;
    float v_2367 = 0.0f;
    float v_2368 = 0.0f;
    float v_2464 = 0.0f;
    float v_2466 = 0.0f;
    float v_2468 = 0.0f;
    float v_2471 = 0.0f;
    float v_2488 = 0.0f;
    float v_2490 = 0.0f;
    float v_2493 = 0.0f;
    float v_2495 = 0.0f;
    float v_2497 = 0.0f;
    float v_2499 = 0.0f;
    float v_2500 = 0.0f;
    float v_2503 = 0.0f;
    float v_2509 = 0.0f;
    float v_2511 = 0.0f;
    float v_2517 = 0.0f;
    float v_2518 = 0.0f;
    float v_2519 = 0.0f;
    float v_2520 = 0.0f;
    uint v_2529 = 0u;
    uint v_2533 = 0u;
    uint v_2538 = 0u;
    uint v_2541 = 0u;
    float v_2542 = 0.0f;
    float v_2543 = 0.0f;
    float v_2544 = 0.0f;
    float v_2545 = 0.0f;
    float v_2546 = 0.0f;
    uint v_2547 = 0u;
    uint v_2548 = 0u;
    uint v_2549 = 0u;
    uint v_2550 = 0u;
    uint v_2551 = 0u;
    uint v_2552 = 0u;
    uint v_2553 = 0u;
    float v_2554 = 0.0f;
    float v_2555 = 0.0f;
    float v_2556 = 0.0f;
    float v_2557 = 0.0f;
    float v_2558 = 0.0f;
    float v_2559 = 0.0f;
    float v_2560 = 0.0f;
    float v_2561 = 0.0f;
    float v_2562 = 0.0f;
    uint v_2563 = 0u;
    uint v_2564 = 0u;
    bool v_2565 = false;
    uint v_2566 = 0u;
    uint v_2573 = 0u;
    float v_2574 = 0.0f;
    float v_2575 = 0.0f;
    float v_2576 = 0.0f;
    float v_2577 = 0.0f;
    float v_2578 = 0.0f;
    uint v_2579 = 0u;
    uint v_2580 = 0u;
    uint v_2581 = 0u;
    uint v_2582 = 0u;
    uint v_2583 = 0u;
    uint v_2584 = 0u;
    uint v_2585 = 0u;
    float v_2586 = 0.0f;
    float v_2587 = 0.0f;
    float v_2588 = 0.0f;
    float v_2589 = 0.0f;
    float v_2590 = 0.0f;
    float v_2591 = 0.0f;
    float v_2592 = 0.0f;
    float v_2593 = 0.0f;
    float v_2594 = 0.0f;
    uint v_2595 = 0u;
    uint v_2596 = 0u;
    bool v_2597 = false;
    uint v_2598 = 0u;
    uint v_2604 = 0u;
    uint v_2610 = 0u;
    float v_2613 = 0.0f;
    float v_2614 = 0.0f;
    float v_2615 = 0.0f;
    float v_2618 = 0.0f;
    float v_2619 = 0.0f;
    float v_2620 = 0.0f;
    uint v_2626 = 0u;
    uint v_2630 = 0u;
    uint v_2631 = 0u;
    uint v_2632 = 0u;
    uint v_2633 = 0u;
    uint v_2639 = 0u;
    uint v_2646 = 0u;
    uint v_2653 = 0u;
    float v_2720 = 0.0f;
    float v_2730 = 0.0f;
    float v_2739 = 0.0f;
    uint v_2752 = 0u;
    uint v_2753 = 0u;
    uint v_2754 = 0u;
    uint v_2755 = 0u;
    float v_2807 = 0.0f;
    float v_2813 = 0.0f;
    float v_2833 = 0.0f;
    uint v_2834 = 0u;
    float v_2878 = 0.0f;
    float v_2886 = 0.0f;
    float v_2892 = 0.0f;
    float v_2897 = 0.0f;
    float v_2902 = 0.0f;
    float v_2907 = 0.0f;
    float v_2912 = 0.0f;
    float v_2928 = 0.0f;
    float v_2955 = 0.0f;
    float v_2957 = 0.0f;
    float v_2961 = 0.0f;
    float v_2963 = 0.0f;
    float v_2967 = 0.0f;
    float v_2972 = 0.0f;
    float v_2985 = 0.0f;
    float v_2990 = 0.0f;
    float v_2995 = 0.0f;
    float v__pre_phi18 = 0.0f;
    float v__pre_phi20 = 0.0f;
    float v__pre_phi22 = 0.0f;
    float v__pre_phi24 = 0.0f;
    float v_3124 = 0.0f;
    float v_3125 = 0.0f;
    uint v_3126 = 0u;
    uint v_3127 = 0u;
    uint v_3128 = 0u;
    uint v_3129 = 0u;
    float v_3130 = 0.0f;
    uint v_3131 = 0u;
    uint v_3132 = 0u;
    uint v_3133 = 0u;
    uint v_3134 = 0u;
    float v_3135 = 0.0f;
    float v_3136 = 0.0f;
    uint v_3137 = 0u;
    uint v_3138 = 0u;
    uint v_3139 = 0u;
    uint v_3140 = 0u;
    uint v_3141 = 0u;
    uint v_3142 = 0u;
    uint v_3143 = 0u;
    uint v_3144 = 0u;
    float v_3145 = 0.0f;
    float v_3147 = 0.0f;
    float v_3152 = 0.0f;
    float v_3155 = 0.0f;
    float v_3157 = 0.0f;
    float v_3159 = 0.0f;
    float v_3162 = 0.0f;
    float v_3164 = 0.0f;
    float v_3166 = 0.0f;
    float v_3169 = 0.0f;
    float v_3171 = 0.0f;
    float v_3173 = 0.0f;
    float v_3175 = 0.0f;
    float v_3177 = 0.0f;
    float v_3178 = 0.0f;
    bool v_3181 = false;
    float v_3186 = 0.0f;
    float v_3187 = 0.0f;
    float v_3188 = 0.0f;
    float v_3189 = 0.0f;
    float v_3190 = 0.0f;
    uint v_3191 = 0u;
    uint v_3192 = 0u;
    uint v_3193 = 0u;
    uint v_3194 = 0u;
    uint v_3195 = 0u;
    uint v_3196 = 0u;
    uint v_3197 = 0u;
    float v_3198 = 0.0f;
    float v_3199 = 0.0f;
    float v_3200 = 0.0f;
    float v_3201 = 0.0f;
    float v_3202 = 0.0f;
    float v_3203 = 0.0f;
    float v_3204 = 0.0f;
    float v_3205 = 0.0f;
    float v_3206 = 0.0f;
    uint v_3207 = 0u;
    bool v_3208 = false;
    uint v_3209 = 0u;
    float v_3217 = 0.0f;
    float v_3218 = 0.0f;
    float v_3219 = 0.0f;
    float v_3220 = 0.0f;
    float v_3221 = 0.0f;
    uint v_3222 = 0u;
    uint v_3223 = 0u;
    uint v_3224 = 0u;
    uint v_3225 = 0u;
    uint v_3226 = 0u;
    uint v_3227 = 0u;
    uint v_3228 = 0u;
    float v_3229 = 0.0f;
    float v_3230 = 0.0f;
    float v_3231 = 0.0f;
    float v_3232 = 0.0f;
    float v_3233 = 0.0f;
    float v_3234 = 0.0f;
    float v_3235 = 0.0f;
    float v_3236 = 0.0f;
    float v_3237 = 0.0f;
    uint v_3238 = 0u;
    bool v_3239 = false;
    float v_3247 = 0.0f;
    float v_3253 = 0.0f;
    float v_3259 = 0.0f;
    float v_3264 = 0.0f;
    float v_3269 = 0.0f;
    float v_3274 = 0.0f;
    float v_3279 = 0.0f;
    float v_3284 = 0.0f;
    float v_3288 = 0.0f;
    float v_3498 = 0.0f;
    float v_3499 = 0.0f;
    float v_3500 = 0.0f;
    uint v_3501 = 0u;
    uint v_3502 = 0u;
    uint v_3503 = 0u;
    float v_3548 = 0.0f;
    float v_3550 = 0.0f;
    float v_3552 = 0.0f;
    uint v_3561 = 0u;
    uint v_3562 = 0u;
    float v_3584 = 0.0f;
    float v_3585 = 0.0f;
    float v_3586 = 0.0f;
    uint v_3587 = 0u;
    float v_3622 = 0.0f;
    float v_3629 = 0.0f;
    float v_3637 = 0.0f;
    float v_3638 = 0.0f;
    float v_3753 = 0.0f;
    float v_3755 = 0.0f;
    float v_3757 = 0.0f;
    float v_3760 = 0.0f;
    float v_3764 = 0.0f;
    float v_3768 = 0.0f;
    float v_3772 = 0.0f;
    float v_3784 = 0.0f;
    uint v_3808 = 0u;
    uint v_3819 = 0u;
    float v_3822 = 0.0f;
    float v_3826 = 0.0f;
    float v_3830 = 0.0f;
    float v_3842 = 0.0f;
    uint v_3866 = 0u;
    uint v_3870 = 0u;
    float v_3873 = 0.0f;
    float v_3877 = 0.0f;
    float v_3881 = 0.0f;
    float v_3893 = 0.0f;
    uint v_3917 = 0u;
    uint v_3921 = 0u;
    float v_3924 = 0.0f;
    float v_3928 = 0.0f;
    float v_3932 = 0.0f;
    float v_3944 = 0.0f;
    uint v_3968 = 0u;
    bool v_3970 = false;
    bool v_3971 = false;
    bool v_3972 = false;
    uint v_3983 = 0u;
    float v_3987 = 0.0f;
    float v_3991 = 0.0f;
    bool v_3993 = false;
    float v_3999 = 0.0f;
    float v_4047 = 0.0f;
    float v_4049 = 0.0f;
    float v_4051 = 0.0f;
    float v_4053 = 0.0f;
    float v_4054 = 0.0f;
    float v_4056 = 0.0f;
    float v_4061 = 0.0f;
    float v_4062 = 0.0f;
    float v_4064 = 0.0f;
    float v_4066 = 0.0f;
    float v_4067 = 0.0f;
    float v_4068 = 0.0f;
    float v_4069 = 0.0f;
    float v_4081 = 0.0f;
    uint v_4105 = 0u;
    uint v_4116 = 0u;
    float v_4117 = 0.0f;
    float v_4119 = 0.0f;
    float v_4121 = 0.0f;
    float v_4133 = 0.0f;
    uint v_4157 = 0u;
    uint v_4161 = 0u;
    float v_4162 = 0.0f;
    float v_4164 = 0.0f;
    float v_4166 = 0.0f;
    float v_4178 = 0.0f;
    uint v_4202 = 0u;
    uint v_4206 = 0u;
    float v_4207 = 0.0f;
    float v_4209 = 0.0f;
    float v_4211 = 0.0f;
    float v_4223 = 0.0f;
    uint v_4247 = 0u;
    uint v_4248 = 0u;
    bool v_4249 = false;
    bool v_4250 = false;
    bool v_4251 = false;
    float v_4262 = 0.0f;
    float v_4264 = 0.0f;
    float v_4267 = 0.0f;
    uint v_4268 = 0u;
    float v_4269 = 0.0f;
    float v_4272 = 0.0f;
    float v_4283 = 0.0f;
    float v_4287 = 0.0f;
    float v_4309 = 0.0f;
    uint v_4319 = 0u;
    float v_4320 = 0.0f;
    float v_4322 = 0.0f;
    float v_4324 = 0.0f;
    float v_4336 = 0.0f;
    float v_4359 = 0.0f;
    uint v_4362 = 0u;
    float v_4363 = 0.0f;
    float v_4365 = 0.0f;
    float v_4367 = 0.0f;
    float v_4379 = 0.0f;
    uint v_4403 = 0u;
    uint v_4411 = 0u;
    float v_4432 = 0.0f;
    uint v_4433 = 0u;
    float v_4435 = 0.0f;
    float v_4438 = 0.0f;
    float v_4464 = 0.0f;
    float v_4465 = 0.0f;
    float v_4466 = 0.0f;
    float v_4467 = 0.0f;
    bool v_4469 = false;
    float v_4473 = 0.0f;
    bool v_4475 = false;
    uint v_4477 = 0u;
    float v_4478 = 0.0f;
    float v_4479 = 0.0f;
    bool v_4480 = false;
    float v_4495 = 0.0f;
    float v_4504 = 0.0f;
    bool v_4508 = false;
    float v__pre_phi16 = 0.0f;
    uint v_4513 = 0u;
    uint v_4514 = 0u;
    uint v_4515 = 0u;
    uint v_4516 = 0u;
    uint v_4517 = 0u;
    bool v_4518 = false;
    uint v_4525 = 0u;
    uint v_4526 = 0u;
    uint v_4527 = 0u;
    uint v_4528 = 0u;
    uint v_4529 = 0u;
    uint v_4530 = 0u;
    bool v_4531 = false;
    uint v_4534 = 0u;
    uint v_4535 = 0u;
    float v_4536 = 0.0f;
    bool v_4537 = false;
    float v_4564 = 0.0f;
    float v_4565 = 0.0f;
    float v_4566 = 0.0f;
    float v_4568 = 0.0f;
    float v_4571 = 0.0f;
    float v_4574 = 0.0f;
    float v_4586 = 0.0f;
    float v_4609 = 0.0f;
    uint v_4619 = 0u;
    float v_4620 = 0.0f;
    float v_4622 = 0.0f;
    float v_4624 = 0.0f;
    float v_4636 = 0.0f;
    float v_4659 = 0.0f;
    uint v_4662 = 0u;
    float v_4663 = 0.0f;
    float v_4665 = 0.0f;
    float v_4667 = 0.0f;
    float v_4679 = 0.0f;
    uint v_4703 = 0u;
    float v_4708 = 0.0f;
    float v_4742 = 0.0f;
    bool v_4746 = false;
    uint v_4751 = 0u;
    uint v_4752 = 0u;
    bool v_4753 = false;
    uint v_4761 = 0u;
    uint v_4762 = 0u;
    uint v_4763 = 0u;
    bool v_4764 = false;
    uint v_4787 = 0u;
    uint v_4788 = 0u;
    uint v_4789 = 0u;
    uint v_4790 = 0u;
    uint v_4791 = 0u;
    uint v_4792 = 0u;
    uint v_4793 = 0u;
    uint v_4794 = 0u;
    uint v_4795 = 0u;
    uint v_4796 = 0u;
    uint v_4797 = 0u;
    uint v_4798 = 0u;
    bool v_4799 = false;
    float v_4822 = 0.0f;
    uint v_4838 = 0u;
    uint v_4839 = 0u;
    uint v_4840 = 0u;
    uint v_4867 = 0u;
    uint v_4868 = 0u;
    uint v_4869 = 0u;
    uint v_4870 = 0u;
    uint v_4871 = 0u;
    uint v_4872 = 0u;
    bool v_4873 = false;
    float v_4885 = 0.0f;
    float v_4942 = 0.0f;
    float v_4943 = 0.0f;
    float v_4989 = 0.0f;
    float v_4998 = 0.0f;
    float v_4999 = 0.0f;
    float v_5005 = 0.0f;
    float v_5042 = 0.0f;
    float v_5047 = 0.0f;
    float v_5053 = 0.0f;
    float v_5058 = 0.0f;
    float v_5059 = 0.0f;
    float v_5060 = 0.0f;
    float v_5061 = 0.0f;
    float v_5066 = 0.0f;
    float v_5070 = 0.0f;
    float v_5074 = 0.0f;
    float v_5157 = 0.0f;
    float v_5158 = 0.0f;
    float v_5159 = 0.0f;
    bool v_5161 = false;
    float v_5175 = 0.0f;
    float v_5179 = 0.0f;
    float v_5183 = 0.0f;
    float v_5189 = 0.0f;
    float v_5193 = 0.0f;
    float v_5197 = 0.0f;
    uint v_5226 = 0u;
    uint v_5227 = 0u;
    uint v_5228 = 0u;
    float v_5278 = 0.0f;
    float v_5298 = 0.0f;
    float v_5299 = 0.0f;
    float v_5300 = 0.0f;
    float v_5349 = 0.0f;
    float v_5364 = 0.0f;
    float v_5368 = 0.0f;
    float v_5378 = 0.0f;
    float v_5405 = 0.0f;
    float v_5432 = 0.0f;
    float v_5442 = 0.0f;
    float v_5447 = 0.0f;
    float v_5452 = 0.0f;
    float v_5457 = 0.0f;
    float v_5461 = 0.0f;
    float v_5465 = 0.0f;
    uint v_5501 = 0u;
    uint v_5517 = 0u;
    uint v_5518 = 0u;
    float v_5519 = 0.0f;
    float v_5520 = 0.0f;
    float v_5521 = 0.0f;
    float v_5522 = 0.0f;
    bool v_5523 = false;
    float v_5534 = 0.0f;
    float v_5536 = 0.0f;
    float v_5538 = 0.0f;
    float v_5543 = 0.0f;
    float v_5554 = 0.0f;
    float v_5568 = 0.0f;
    float v_5569 = 0.0f;
    float v_5570 = 0.0f;
    float v_5571 = 0.0f;
    float v_5619 = 0.0f;
    float v_5623 = 0.0f;
    float v_5627 = 0.0f;
    float v_5631 = 0.0f;
    float v_5632 = 0.0f;
    float v_5633 = 0.0f;
    float v_5634 = 0.0f;
    float v_5635 = 0.0f;
    uint v_5753 = 0u;
    uint v_5875 = 0u;
    uint v_5997 = 0u;
    uint v_6119 = 0u;
    uint v_6146 = 0u;
    uint v_6147 = 0u;
    uint v_6148 = 0u;
    float v_6176 = 0.0f;
    float v_6181 = 0.0f;
    float v_6187 = 0.0f;
    bool v_6193 = false;
    uint v_6196 = 0u;
    float v_6201 = 0.0f;
    float v_6202 = 0.0f;
    float v_6203 = 0.0f;
    bool v_6204 = false;
    uint v_6407 = 0u;
    uint v_6408 = 0u;
    uint v_6409 = 0u;
    bool v_6410 = false;
    float v_6520 = 0.0f;
    float v_6524 = 0.0f;
    float v_6528 = 0.0f;
    float v_6552 = 0.0f;
    float v_6692 = 0.0f;
    float v_6707 = 0.0f;
    float v_6708 = 0.0f;
    float v_6709 = 0.0f;
    float v_6724 = 0.0f;
    float v_6726 = 0.0f;
    float v_6727 = 0.0f;
    float v_6728 = 0.0f;
    float v__pre_phi = 0.0f;
    float v__pre_phi10 = 0.0f;
    float v__pre_phi12 = 0.0f;
    float v__pre_phi14 = 0.0f;
    float v__pre_phi6 = 0.0f;
    float v__pre_phi8 = 0.0f;
    uint v_6814 = 0u;
    uint v_6815 = 0u;
    uint v_6816 = 0u;
    uint v_6817 = 0u;
    float v_6818 = 0.0f;
    uint v_6819 = 0u;
    float v_6820 = 0.0f;
    uint v_6857 = 0u;
    float v_6891 = 0.0f;
    float v_6897 = 0.0f;
    float v_6914 = 0.0f;
    float v_6931 = 0.0f;
    float v_6938 = 0.0f;
    float v_6945 = 0.0f;
    float v_6951 = 0.0f;
    float v_6954 = 0.0f;
    float v_6956 = 0.0f;
    float v_6958 = 0.0f;
    float v_6960 = 0.0f;
    float v_6962 = 0.0f;
    float v_6963 = 0.0f;
    float v_6965 = 0.0f;
    uint v_7140 = 0u;
    float v_7141 = 0.0f;
    float v_7142 = 0.0f;
    uint v_7181 = 0u;
    uint v_7183 = 0u;
    uint v_7184 = 0u;
    bool v_7185 = false;
    uint v_7186 = 0u;
    bool v_7189 = false;
    bool v_7194 = false;
    uint v_7208 = 0u;
    uint v_7215 = 0u;
    bool v_7223 = false;
    uint v_7230 = 0u;
    uint v_7231 = 0u;
    uint v_7232 = 0u;
    uint v_7233 = 0u;
    float v_7234 = 0.0f;
    float v_7235 = 0.0f;
    float v_7236 = 0.0f;
    uint v_7237 = 0u;
    float v_7238 = 0.0f;
    float v_7239 = 0.0f;
    uint v_7240 = 0u;
    uint v_7241 = 0u;
    uint v_7242 = 0u;
    uint v_7243 = 0u;
    uint v_7244 = 0u;
    float v_7245 = 0.0f;
    uint v_7246 = 0u;
    uint v_7247 = 0u;
    uint v_7248 = 0u;
    float v_7249 = 0.0f;
    uint v_7250 = 0u;
    float v_7251 = 0.0f;
    uint v_7252 = 0u;
    uint v_7253 = 0u;
    float v_7254 = 0.0f;
    uint v_7280 = 0u;
    uint v_7294 = 0u;
    uint v_7296 = 0u;
    uint v_7297 = 0u;
    uint v_7306 = 0u;
    float v_7339 = 0.0f;
    float v_7345 = 0.0f;
    float v_7351 = 0.0f;
    float v_7357 = 0.0f;
    float v_7363 = 0.0f;
    float v_7369 = 0.0f;
    uint v_7467 = 0u;
    uint v_7468 = 0u;
    uint v_7469 = 0u;
    uint v_7470 = 0u;
    uint v_7471 = 0u;
    float v_7472 = 0.0f;
    uint v_7473 = 0u;
    uint v_7474 = 0u;
    uint v_7475 = 0u;
    uint v_7481 = 0u;
    uint v_7482 = 0u;
    uint v_7483 = 0u;
    uint v_7484 = 0u;
    uint v_7493 = 0u;
    uint v_7494 = 0u;
    uint v_7496 = 0u;
    uint v_7523 = 0u;
    uint v_7524 = 0u;
    uint v_7525 = 0u;
    // -------------------------------------------------------------------------
    // Stage 1: Tile Decode, Depth Linearization, and Primary Ray Setup
    // -------------------------------------------------------------------------
    const uint v_6 = gid.x + ud[1].w;
    const uint v_12 = tid.x;
    const uint v_14 = tid.y;
    const uint v_64 = (v_6 + ((cb0_101[151u].y * 27u) * cb0_101[151u].x));
    const uint v_68 = min(v_64, 134217727u);
    const float4 v_69 = buf_1_1.Load(v_68);
    const float v_70 = v_69.x;
    const uint v_72 = (asuint(v_70) << 3u);
    const uint v_73 = ((asuint(v_70) >> 8u) & 255u);
    const uint v_74 = (v_72 & 2040u);
    const uint v_75 = (v_73 << 2u);
    v_76 = (v_75 + v_14);
    v_77 = (v_74 + v_12);
    const uint v_78 = (v_76 << 1u);
    const float4 v_81 = tex_1_5.Load(int3(asint(v_77), asint(v_76), asint(0u)));
    const float v_82 = v_81.x;
    v_83 = v_81.y;
    const uint v_85 = (v_77 << 1u);
    const uint64_t v_86 = uint64_t(v_77);
    const uint64_t v_87 = (v_86 * uint64_t(0xaaaaaaabull));
    const uint64_t v_88 = (v_87 >> uint64_t(0x20ull));
    v_89 = uint(v_88);
    const uint64_t v_90 = uint64_t(v_76);
    const uint64_t v_91 = (v_90 * uint64_t(0xaaaaaaabull));
    const uint64_t v_92 = (v_91 >> uint64_t(0x20ull));
    v_93 = uint(v_92);
    const uint v_94 = (v_78 | 1u);
    const uint v_95 = (v_85 | 1u);
    const uint v_98 = ((v_89 >> 1u) << 1u);
    const uint v_99 = (v_98 + (v_89 >> 1u));
    const uint v_100 = ((v_93 >> 1u) << 1u);
    const uint v_101 = (v_100 + (v_93 >> 1u));
    const uint v_102 = (v_99 + 1u);
    const float4 v_103 = tex_1_5.Load(int3(asint(v_99), asint(v_101), asint(0u)));
    const float v_104 = v_103.y;
    const uint v_106 = (v_99 + 2u);
    const uint v_107 = (v_101 + 1u);
    const uint v_108 = (v_101 + 2u);
    const float4 v_109 = tex_1_5.Load(int3(asint(v_102), asint(v_101), asint(0u)));
    const float v_110 = v_109.y;
    const float4 v_112 = tex_1_5.Load(int3(asint(v_106), asint(v_101), asint(0u)));
    const float v_113 = v_112.y;
    const float4 v_115 = tex_1_5.Load(int3(asint(v_99), asint(v_107), asint(0u)));
    const float v_116 = v_115.y;
    const float4 v_118 = tex_1_5.Load(int3(asint(v_102), asint(v_107), asint(0u)));
    const float v_119 = v_118.y;
    const uint v_121 = uint(v_82);
    const bool v_122 = (1u == v_121);
    const bool v_123 = (2u == v_121);
    const bool v_124 = (3u == v_121);
    const bool v_125 = bool_or(v_123, v_122);
    const uint v_126 = select(v_125, v_95, v_85);
    const bool v_127 = bool_or(v_124, v_123);
    v_128 = select(v_127, v_94, v_78);
    const float4 v_129 = tex_1_5.Load(int3(asint(v_99), asint(v_108), asint(0u)));
    const float v_130 = v_129.y;
    const float4 v_132 = tex_1_5.Load(int3(asint(v_106), asint(v_107), asint(0u)));
    const float v_133 = v_132.y;
    const float4 v_135 = tex_1_5.Load(int3(asint(v_102), asint(v_108), asint(0u)));
    const float v_136 = v_135.y;
    v_138 = select(v_124, v_85, v_126);
    const float v_139 = float(v_128);
    const float4 v_140 = tex_1_5.Load(int3(asint(v_106), asint(v_108), asint(0u)));
    const float v_141 = v_140.y;
    const float v_146 = max0(v_104);
    const float v_148 = float(v_138);
    const float v_149 = (v_139 + 0.5f);
    const float v_156 = max_sz(v_146, v_110);
    const float v_164 = max_sz(v_156, v_113);
    const float v_166 = (v_148 + 0.5f);
    v_168 = (asfloat(cb0_101[27u].y) * v_149);
    const float v_175 = max_sz(v_164, v_116);
    const float v_183 = max_sz(v_175, v_119);
    v_186 = (asfloat(cb0_101[27u].x) * v_166);
    const float v_187 = (asfloat(raw1_2.Load(srv_bias(3u) + 72u)) * v_168);
    const float v_188 = (asfloat(raw1_2.Load(srv_bias(3u) + 68u)) * v_186);
    const uint v_189 = uint(v_187);
    const float v_190 = mad(v_186, 2.0f, -1.0f);
    const uint v_191 = uint(v_188);
    const uint v_192 = (v_189 >> 4u);
    const uint v_193 = (v_189 & 15u);
    const bool v_194 = ((raw0_9.Load(srv_bias(0u) + 900u) + 4294967295u) < v_191);
    const uint v_195 = select(v_194, (raw0_9.Load(srv_bias(0u) + 900u) + 4294967295u), v_191);
    const bool v_196 = ((raw0_9.Load(srv_bias(0u) + 904u) + 4294967295u) < v_192);
    const uint v_197 = select(v_196, (raw0_9.Load(srv_bias(0u) + 904u) + 4294967295u), v_192);
    const uint4 v_200 = tex_0_71.Load(int3(asint(v_195), asint(v_197), asint(0u)));
    const uint v_201 = v_200.x;
    const float v_208 = max_sz(v_183, v_133);
    const float v_216 = max_sz(v_208, v_130);
    const float v_218 = mad(v_168, -2.0f, 1.0f);
    const float v_225 = max_sz(v_216, v_136);
    const float v_233 = max_sz(v_225, v_141);
    const float v_234 = mad(v_218, asfloat(raw1_2.Load(srv_bias(3u) + 20u)), asfloat(raw1_2.Load(srv_bias(3u) + 24u)));
    const float v_235 = mad(v_218, asfloat(raw1_2.Load(srv_bias(3u) + 32u)), asfloat(raw1_2.Load(srv_bias(3u) + 36u)));
    const float v_236 = mad(v_218, asfloat(raw1_2.Load(srv_bias(3u) + 44u)), asfloat(raw1_2.Load(srv_bias(3u) + 48u)));
    const uint v_237 = (1u << v_193);
    v_238 = (v_83 == v_233);
    v_239 = mad(asfloat(raw1_2.Load(srv_bias(3u) + 16u)), v_190, v_234);
    v_240 = mad(asfloat(raw1_2.Load(srv_bias(3u) + 28u)), v_190, v_235);
    v_241 = mad(asfloat(raw1_2.Load(srv_bias(3u) + 40u)), v_190, v_236);
    const uint v_242 = (v_201 & v_237);
    const bool v_243 = (0u != v_242);
    if (v_243)
    {
        const float4 v_345 = tex_1_4.Gather(s0, float2(v_186, v_168));
        const float v_346 = v_345.x;
        const float v_348 = v_345.y;
        const float v_350 = v_345.z;
        const float v_352 = v_345.w;
        const float v_359 = min_sz(v_346, v_348);
        const float v_366 = min_sz(v_359, v_350);
        v_373 = min_sz(v_366, v_352);
        const bool v_374 = (0.0f < v_373);
        if (v_374)
        {
            const float v_381 = ((asfloat(raw1_2.Load(srv_bias(3u) + 12u)) + 1.0f) - v_373);
            const float v_382 = rcp(v_381);
            const float v_387 = mul_legacy(asfloat(raw1_2.Load(srv_bias(3u) + 8u)), v_382);
            const float v_392 = max0(v_387);
            v_395 = asuint(v_392);
        }
        else
        {
            v_395 = 0u;
        }
    }
    else
    {
        v_395 = 0u;
    }
    const float v_396 = (v_240 * v_240);
    const float v_397 = mad(v_239, v_239, v_396);
    v_398 = mad(v_241, v_241, v_397);
    const float v_401 = mz(v_398, 4.0f);
    const float v_439 = mul_legacy(v_240, ((-(asfloat(cb1_20[12u].y))) - asfloat(raw0_8.Load(srv_bias(1u) + 604u))));
    const float v_442 = ((((-(asfloat(cb1_20[12u].y))) - asfloat(raw0_8.Load(srv_bias(1u) + 604u))) * ((-(asfloat(cb1_20[12u].y))) - asfloat(raw0_8.Load(srv_bias(1u) + 604u)))) + (((-(asfloat(cb1_20[12u].x))) - asfloat(raw0_8.Load(srv_bias(1u) + 600u))) * ((-(asfloat(cb1_20[12u].x))) - asfloat(raw0_8.Load(srv_bias(1u) + 600u)))));
    const float v_444 = mad(((-(asfloat(cb1_20[12u].x))) - asfloat(raw0_8.Load(srv_bias(1u) + 600u))), v_239, v_439);
    const float v_445 = (v_442 + (((-(asfloat(cb1_20[12u].z))) + asfloat(cb0_101[145u].z)) * ((-(asfloat(cb1_20[12u].z))) + asfloat(cb0_101[145u].z))));
    const float v_446 = mad(((-(asfloat(cb1_20[12u].z))) + asfloat(cb0_101[145u].z)), v_241, v_444);
    const float v_447 = (v_446 * 2.0f);
    const float v_448 = (v_445 - ((asfloat(cb0_101[62u].y) + asfloat(cb0_101[145u].z)) * (asfloat(cb0_101[62u].y) + asfloat(cb0_101[145u].z))));
    const float v_453 = mul_legacy(v_401, v_448);
    const float v_455 = mad(v_447, v_447, (-(v_453)));
    const bool v_456 = (0.0f > v_455);
    const bool v_457 = bool_or((v_398 == 0.0f), v_456);
    const float v_458 = sqrt(v_455);
    const float v_459 = (v_398 + v_398);
    const float v_460 = rcp(v_459);
    const float v_462 = ((-(v_447)) - v_458);
    const float v_463 = (v_458 - v_447);
    const float v_468 = mul_legacy(v_462, v_460);
    v_469 = select(v_457, -1.0f, v_468);
    const float v_474 = mul_legacy(v_463, v_460);
    v_475 = select(v_457, -1.0f, v_474);
    const float v_504 = mul_legacy(v_240, (mz((0.0f - asfloat(cb1_20[12u].y)), asfloat(0x3a83126fu)) - asfloat(cb0_99[2u].z)));
    const float v_505 = ((asfloat(cb0_99[2u].x) + (mz((0.0f - asfloat(cb1_20[12u].z)), asfloat(0x3a83126fu)) - asfloat(cb0_99[2u].w))) * (asfloat(cb0_99[2u].x) + (mz((0.0f - asfloat(cb1_20[12u].z)), asfloat(0x3a83126fu)) - asfloat(cb0_99[2u].w))));
    const float v_506 = (((mz((0.0f - asfloat(cb1_20[12u].y)), asfloat(0x3a83126fu)) - asfloat(cb0_99[2u].z)) * (mz((0.0f - asfloat(cb1_20[12u].y)), asfloat(0x3a83126fu)) - asfloat(cb0_99[2u].z))) + ((mz((0.0f - asfloat(cb1_20[12u].x)), asfloat(0x3a83126fu)) - asfloat(cb0_99[2u].y)) * (mz((0.0f - asfloat(cb1_20[12u].x)), asfloat(0x3a83126fu)) - asfloat(cb0_99[2u].y))));
    const float v_508 = mad((mz((0.0f - asfloat(cb1_20[12u].x)), asfloat(0x3a83126fu)) - asfloat(cb0_99[2u].y)), v_239, v_504);
    const float v_509 = (v_505 + v_506);
    const float v_510 = mad((asfloat(cb0_99[2u].x) + (mz((0.0f - asfloat(cb1_20[12u].z)), asfloat(0x3a83126fu)) - asfloat(cb0_99[2u].w))), v_241, v_508);
    const float v_511 = (v_510 * 2.0f);
    const float v_512 = (v_509 - (asfloat(cb0_99[2u].x) * asfloat(cb0_99[2u].x)));
    const float v_516 = mul_legacy(v_401, v_512);
    const float v_518 = mad(v_511, v_511, (-(v_516)));
    const bool v_519 = (0.0f > v_518);
    const bool v_520 = bool_or((v_398 == 0.0f), v_519);
    const float v_521 = sqrt(v_518);
    const float v_523 = ((-(v_511)) - v_521);
    const float v_524 = (v_521 - v_511);
    const float v_528 = mul_legacy(v_460, v_524);
    const float v_532 = mul_legacy(v_460, v_523);
    const float v_533 = (v_528 * asfloat(0x447a0000u));
    v_534 = select(v_520, asfloat(0xc47a0000u), v_533);
    const float v_536 = (v_532 * asfloat(0x447a0000u));
    v_537 = select(v_520, asfloat(0xc47a0000u), v_536);
    const bool v_539 = (0.0f < v_537);
    const bool v_540 = (0.0f < v_534);
    v_541 = bool_and(v_540, v_539);
    if ((!(v_541)))
    {
        v_564 = v_534;
        v_565 = asuint(v_537);
    }
    else
    {
        const bool v_547 = (asfloat(raw1_2.Load(srv_bias(3u) + 56u)) < v_83);
        const float v_553 = min_sz(v_83, v_537);
        const float v_560 = min_sz(v_553, v_534);
        const float v_561 = select(v_547, v_560, v_534);
        const uint v_562 = select(v_547, 0u, 1u);
        v_564 = v_561;
        v_565 = v_562;
    }
    const uint v_566 = select(v_541, v_565, 1u);
    const bool v_567 = (0u != v_566);
    const float v_574 = max_sz(v_469, v_475);
    const float v_575 = select(v_567, v_574, v_564);
    const bool v_577 = (0.0f < v_475);
    const bool v_578 = (0.0f < v_469);
    const float v_584 = min_sz(v_83, v_575);
    const bool v_586 = select(v_578, v_567, v_577);
    const uint v_587 = select(v_586, asuint(v_584), 0u);
    const uint v_588 = select(v_567, v_587, asuint(v_575));
    const uint v_589 = (v_128 & 63u);
    const uint v_590 = (v_138 & 63u);
    const float4 v_591 = tex_0_75.Load(int4(asint(v_590), asint(v_589), asint(0u), asint(0u)));
    const float v_592 = v_591.x;
    const float v_607 = mul_legacy(v_186, asfloat(cb0_100[0u].z));
    const float v_613 = mul_legacy(v_168, asfloat(cb0_100[0u].w));
    v_621 = min_sz(asfloat(cb0_101[128u].z), asfloat(v_588));
    v_623 = uint(v_607);
    v_624 = uint(v_613);
    const float4 v_627 = tex_1_6.Load(int3(asint(v_623), asint(v_624), asint(0u)));
    v_628 = v_627.x;
    const bool v_633 = ((uint((uint64_t(asuint(int(asfloat(cb0_101[75u].x)))) << uint64_t(0x2ull))) >> 2u) > 66u);
    const uint v_634 = select(v_633, 66u, (uint((uint64_t(asuint(int(asfloat(cb0_101[75u].x)))) << uint64_t(0x2ull))) >> 2u));
    const uint v_636 = CODE_TBL[v_634];
    const float v_638 = float(asint(v_636));
    const float v_641 = (v_638 * 0.25f);
    const float v_642 = (v_592 + v_641);
    v_645 = rdn_frac(v_642);
    if (((cb0_101[150u].w & 512u) == 0u))
    {
        v_654 = asfloat(0xffffffffu);
        v_655 = ((cb0_101[150u].w >> 9u) & 1u);
    }
    else
    {
        const float4 v_647 = tex_1_8.Load(int3(asint(v_77), asint(v_76), asint(0u)));
        const float v_648 = v_647.x;
        const bool v_650 = (4294967295u != asuint(v_648));
        const uint v_651 = select(v_650, 1u, 0u);
        const uint v_652 = (v_651 & ((cb0_101[150u].w >> 9u) & 1u));
        v_654 = v_648;
        v_655 = v_652;
    }
    const bool v_657 = (asfloat(v_395) <= v_621);
    const bool v_663 = bool_and(v_657, (asfloat(cb0_101[65u].z) < 1.0f));
    if ((!(v_663)))
    {
        v_7230 = 0u;
        v_7231 = 0u;
        v_7232 = 0u;
        v_7233 = 0u;
        v_7234 = 0.0f;
        v_7235 = 0.0f;
        v_7236 = 0.0f;
        v_7237 = 0u;
        v_7238 = 0.0f;
        v_7239 = 0.0f;
        v_7240 = v_395;
        v_7241 = 0u;
        v_7242 = 0u;
        v_7243 = 0u;
        v_7244 = 0u;
        v_7245 = 1.0f;
        v_7246 = 1065353216u;
        v_7247 = 1065353216u;
        v_7248 = 0u;
        v_7249 = 1.0f;
        v_7250 = 1065353216u;
        v_7251 = 1.0f;
        v_7252 = v_395;
        v_7253 = 0u;
        v_7254 = 0.0f;
    }
    else
    {
        const float v_666 = rsqrt(v_398);
        v_670 = mul_legacy(v_240, v_666);
        v_674 = mul_legacy(v_239, v_666);
        v_678 = mul_legacy(v_241, v_666);
        const float4 v_688 = tex_0_54.Load(int3(asint(v_623), asint(v_624), asint(0u)));
        const float v_689 = v_688.y;
        const float v_713 = mul_legacy(asfloat(cb0_101[73u].y), v_670);
        const float v_720 = mad(asfloat(cb0_101[73u].x), v_674, v_713);
        const float v_725 = mad(asfloat(cb0_101[73u].z), v_678, v_720);
        const float v_731 = max(-1.0f, v_725);
        const float v_732 = min(1.0f, v_731);
        const float v_739 = abs(v_732);
        const float v_740 = mad(v_739, asfloat(0xbc996e30u), asfloat(0x3d981627u));
        const float v_741 = (1.0f - v_739);
        const bool v_742 = (!(v_739 >= 0.0f));
        const bool v_743 = (0.0f < v_732);
        const float v_745 = mad(v_739, v_740, asfloat(0xbe593484u));
        const float v_746 = sqrt(v_741);
        const uint v_750 = select(v_743, 1054867456u, 1058013184u);
        const float v_754 = mad(v_739, v_745, asfloat(0x3fc90da4u));
        const float v_755 = exp2((asfloat(0xbf1e6b0du) - mz(rcp((asfloat(cb0_101[126u].w) + asfloat(0x407a4231u))), asfloat(0x404bc226u))));
        v_756 = (v_732 + v_732);
        const float v_762 = (v_746 * v_754);
        const float v_765 = mad((-(v_746)), v_754, asfloat(0x40490fdbu));
        const float v_769 = mad(asfloat(cb0_101[160u].x), (-(v_756)), ((asfloat(cb0_101[160u].x) * asfloat(cb0_101[160u].x)) + 1.0f));
        const float v_770 = mad(asfloat(cb0_99[6u].w), (-(v_756)), ((asfloat(cb0_99[6u].w) * asfloat(cb0_99[6u].w)) + 1.0f));
        const float v_771 = (v_755 * v_755);
        const uint v_772 = select(v_742, asuint(v_765), asuint(v_762));
        const float v_781 = (v_771 + 1.0f);
        const float v_785 = mz(asfloat(v_772), asfloat(0x403758b4u));
        const float v_786 = saturate(v_785);
        const float v_787 = (exp2(mz(rcp((asfloat(cb0_101[126u].w) + asfloat(0xbfd5f506u))), asfloat(0xbe1256a2u))) * exp2(mz(rcp((asfloat(cb0_101[126u].w) + asfloat(0xbfd5f506u))), asfloat(0xbe1256a2u))));
        const float v_789 = mad(v_732, v_732, 1.0f);
        const float v_790 = mad((-(v_756)), v_755, v_781);
        const float4 v_794 = tex_0_34.SampleLevel(s0, float2(asfloat(v_750), v_786), 0.0f);
        const float v_795 = v_794.x;
        const float v_796 = v_794.y;
        const float v_797 = v_794.z;
        const float v_798 = (v_787 + 1.0f);
        const float v_802 = log2(v_769);
        v_803 = (v_789 * asfloat(0x3d747645u));
        const uint v_804 = select(v_743, cb0_101[71u].x, cb0_101[71u].y);
        const float v_805 = mad((-(v_756)), exp2(mz(rcp((asfloat(cb0_101[126u].w) + asfloat(0xbfd5f506u))), asfloat(0xbe1256a2u))), v_798);
        const float v_810 = mul_legacy(mz((1.0f - (asfloat(cb0_99[6u].w) * asfloat(cb0_99[6u].w))), asfloat(0x3df47645u)), rcp(((asfloat(cb0_99[6u].w) * asfloat(cb0_99[6u].w)) + 2.0f)));
        const float v_811 = log2(v_790);
        const float v_812 = (v_771 + v_771);
        const float v_814 = (v_732 * v_732);
        const float v_817 = mz(v_810, v_789);
        const float v_818 = exp2((asfloat(0x40a758f9u) - mz(rcp((asfloat(cb0_101[126u].w) + asfloat(0x40b0e76du))), asfloat(0x413f6cf1u))));
        const float v_821 = mz(v_802, asfloat(0x3fc00000u));
        const float v_822 = (v_812 + 1.0f);
        const float v_823 = (1.0f - v_771);
        const bool v_824 = (!(asfloat(0x80000000u) >= v_732));
        const float v_825 = log2(v_805);
        const float v_828 = mz(v_811, asfloat(0x3fc00000u));
        const float v_831 = mz(v_823, asfloat(0x3da2f983u));
        const uint v_832 = select(v_824, asuint(v_765), asuint(v_762));
        const float v_833 = exp2((asfloat(0xbf75eeb0u) - mz(rcp((asfloat(cb0_101[126u].w) + asfloat(0xbf243ec9u))), asfloat(0x3f5d4290u))));
        const float v_836 = mz(v_818, asfloat(0x3eaaaaabu));
        const float v_837 = mad(v_814, v_818, 1.0f);
        const float v_839 = (asfloat(v_832) + asfloat(0xbf060a92u));
        const float v_840 = log2(v_770);
        const float v_843 = mz(v_836, v_822);
        const float v_846 = mz(v_825, asfloat(0x3fc00000u));
        const float v_847 = exp2(v_828);
        const float v_848 = (1.0f - v_787);
        const float v_849 = (v_843 + 1.0f);
        const float v_850 = exp2(v_821);
        const float v_853 = mz(v_840, asfloat(0x3fc00000u));
        const float v_856 = mz(v_848, asfloat(0x3da2f983u));
        const float v_857 = exp2(v_846);
        const float v_858 = rcp(v_850);
        const float v_859 = rcp(v_847);
        const float v_860 = exp2(v_853);
        const float v_865 = mul_legacy((1.0f - (asfloat(cb0_101[160u].x) * asfloat(cb0_101[160u].x))), v_858);
        const float v_866 = rcp(v_857);
        const float v_867 = rcp(v_849);
        const float v_872 = mul_legacy(v_831, v_859);
        const float v_873 = rcp(v_860);
        const float v_876 = mz(v_872, v_837);
        const float v_881 = mul_legacy(v_856, v_866);
        const float v_884 = mz(v_865, asfloat(0x3da2f983u));
        const float v_886 = mad(v_876, v_867, (-(v_881)));
        v_892 = mul_legacy(asfloat(cb0_101[160u].y), v_884);
        const float v_895 = mz(v_839, asfloat(0x3ff47645u));
        v_896 = saturate(v_895);
        v_897 = mad(v_833, v_886, v_881);
        const float v_899 = min(v_689, asfloat(raw1_2.Load(srv_bias(3u) + 52u)));
        const float v_900 = max(v_689, asfloat(raw1_2.Load(srv_bias(3u) + 52u)));
        const float v_901 = min(v_900, asfloat(cb0_100[1u].y));
        const float v_902 = max(v_899, v_901);
        const float v_903 = min(v_899, asfloat(cb0_100[1u].y));
        const uint v_904 = (asuint(v_689) & 2147483647u);
        const bool v_905 = (v_904 > 2139095040u);
        const bool v_910 = bool_or(v_905, ((raw1_2.Load(srv_bias(3u) + 52u) & 2147483647u) > 2139095040u));
        const bool v_911 = bool_or(((cb0_100[1u].y & 2147483647u) > 2139095040u), v_910);
        const float v_912 = select(v_911, v_903, v_902);
        const float v_914 = (v_912 - asfloat(cb0_100[1u].x));
        v_919 = mul_legacy(v_817, v_873);
        v_920 = rcp(v_914);
        v_926 = mul_legacy(asfloat(v_804), v_795);
        v_930 = mul_legacy(asfloat(v_804), v_796);
        v_934 = mul_legacy(asfloat(v_804), v_797);
        v_936 = 0u;
        v_937 = 0u;
        v_938 = 0u;
        v_939 = 0u;
        v_940 = 0.0f;
        v_941 = 0.0f;
        v_942 = 0.0f;
        v_943 = v_395;
        v_944 = 0.0f;
        v_945 = 0.0f;
        v_946 = 0.0f;
        v_947 = 0.0f;
        v_948 = 0.0f;
        v_949 = 0.0f;
        v_950 = v_395;
        v_951 = 0u;
        v_952 = 0u;
        v_953 = 0u;
        v_954 = 0u;
        v_955 = 1065353216u;
        v_956 = 1065353216u;
        v_957 = 1065353216u;
        v_958 = 0u;
        v_959 = 0u;
        v_960 = 1.0f;
        v_961 = 1065353216u;
        v_962 = 1.0f;
        v_963 = cb0_101[145u].y;
        v_964 = 1036831949u;
        v_965 = false;
        // -------------------------------------------------------------------------
        // Stage 2: Primary Volumetric Ray-March Loop
        // -------------------------------------------------------------------------
        [loop]
        for (;;)
        {
            const float v_967 = (v_621 - asfloat(v_943));
            const float v_968 = max(asfloat(0x3c23d70au), v_967);
            v_976 = min_sz(asfloat(v_964), v_968);
            v_977 = mad(v_976, v_645, asfloat(v_943));
            v_984 = min_sz(v_977, v_621);
            v_985 = mad(v_984, v_240, (0.0f - asfloat(cb1_20[12u].y)));
            v_986 = mad(v_984, v_239, (0.0f - asfloat(cb1_20[12u].x)));
            v_987 = mad(v_984, v_241, (0.0f - asfloat(cb1_20[12u].z)));
            v_990 = mz(v_985, asfloat(0x3a83126fu));
            v_993 = mz(v_986, asfloat(0x3a83126fu));
            const float v_994 = (asfloat(cb0_101[145u].z) + v_987);
            v_995 = mad(asfloat(0x3a83126fu), v_987, asfloat(cb0_99[2u].x));
            const float v_996 = (v_985 - asfloat(raw0_8.Load(srv_bias(1u) + 604u)));
            const float v_997 = (v_986 - asfloat(raw0_8.Load(srv_bias(1u) + 600u)));
            const float v_998 = (v_996 * v_996);
            const float v_999 = mad(v_997, v_997, v_998);
            const float v_1000 = (v_990 * v_990);
            const float v_1001 = mad(v_994, v_994, v_999);
            const float v_1002 = mad(v_993, v_993, v_1000);
            v_1004 = sqrt(v_1001);
            const float v_1005 = mad(v_995, v_995, v_1002);
            v_1006 = sqrt(v_1005);
            v_1007 = (v_1004 - asfloat(cb0_101[145u].z));
            const float v_1009 = (v_1007 - asfloat(cb0_101[62u].x));
            const float v_1015 = mul_legacy(asfloat(cb0_101[62u].z), v_1009);
            v_1016 = saturate(v_1015);
            const bool v_1017 = ((asfloat(cb0_99[2u].x) + asfloat(0x3d4ccccdu)) >= v_1006);
            if (v_1017)
            {
                const float v_1019 = (v_1006 - asfloat(cb0_99[2u].x));
                const float v_1021 = rcp(v_1006);
                const float v_1026 = mul_legacy(v_990, v_1021);
                const float v_1032 = min(v_1019, asfloat(0x3d4ccccdu));
                const float v_1033 = max(v_1019, asfloat(0x3d4ccccdu));
                const float v_1034 = min(v_1033, (asfloat(cb0_99[5u].x) - asfloat(cb0_99[2u].x)));
                const float v_1035 = max(v_1032, v_1034);
                const float v_1036 = min(v_1032, (asfloat(cb0_99[5u].x) - asfloat(cb0_99[2u].x)));
                const uint v_1037 = (asuint(v_1019) & 2147483647u);
                const bool v_1038 = (v_1037 > 2139095040u);
                const bool v_1041 = bool_or(v_1038, ((asuint((asfloat(cb0_99[5u].x) - asfloat(cb0_99[2u].x))) & 2147483647u) > 2139095040u));
                const float v_1042 = select(v_1041, v_1036, v_1035);
                const float v_1046 = mul_legacy(v_993, v_1021);
                const float v_1050 = mul_legacy(v_995, v_1021);
                const float v_1051 = (asfloat(cb0_99[2u].x) + v_1042);
                const float v_1056 = mul_legacy(v_1046, v_1051);
                const float v_1060 = mul_legacy(v_1026, v_1051);
                const float v_1064 = mul_legacy(v_1050, v_1051);
                v_1066 = v_1064;
                v_1067 = v_1056;
                v_1068 = v_1060;
            }
            else
            {
                v_1066 = v_995;
                v_1067 = v_993;
                v_1068 = v_990;
            }
            const float v_1074 = mul_legacy(asfloat(cb0_101[128u].w), v_984);
            const float v_1075 = sqrt(v_1074);
            const float v_1079 = mul_legacy(asfloat(cb0_101[73u].y), v_1068);
            const float v_1080 = mad(asfloat(cb0_101[73u].x), v_1067, v_1079);
            const float4 v_1083 = tex_0_87.SampleLevel(s1, float3(v_186, v_168, v_1075), 0.0f);
            const float v_1084 = v_1083.x;
            const float v_1085 = v_1083.y;
            const float v_1086 = v_1083.z;
            const float4 v_1087 = tex_0_40.SampleLevel(s1, float3(v_186, v_168, v_1075), 0.0f);
            const float v_1088 = v_1087.x;
            const float v_1089 = v_1087.y;
            const float v_1090 = v_1087.z;
            const float v_1091 = mad(asfloat(cb0_101[73u].z), v_1066, v_1080);
            const float4 v_1092 = tex_0_80.SampleLevel(s1, float3(v_186, v_168, v_1075), 0.0f);
            const float v_1093 = v_1092.x;
            const float v_1094 = v_1092.y;
            const float v_1095 = v_1092.z;
            const float4 v_1096 = tex_0_92.SampleLevel(s1, float3(v_186, v_168, v_1075), 0.0f);
            const float v_1097 = v_1096.x;
            const float v_1098 = v_1096.y;
            const float v_1099 = v_1096.z;
            const float4 v_1100 = tex_0_83.SampleLevel(s1, float3(v_186, v_168, v_1075), 0.0f);
            const float v_1101 = v_1100.x;
            const float v_1102 = v_1100.y;
            const float v_1103 = v_1100.z;
            const float v_1105 = mad((-(v_1091)), asfloat(cb0_101[73u].y), v_1068);
            const float v_1106 = mad((-(v_1091)), asfloat(cb0_101[73u].x), v_1067);
            const float v_1107 = mad((-(v_1091)), asfloat(cb0_101[73u].z), v_1066);
            const bool v_1108 = (0.0f < v_1091);
            const float v_1109 = (v_1105 * v_1105);
            const float v_1110 = mad(v_1106, v_1106, v_1109);
            const float v_1111 = mad(v_1107, v_1107, v_1110);
            const float v_1123 = sqrt(v_1111);
            const uint v_1124 = select(v_1108, 1065353216u, 0u);
            const float v_1125 = ((1.0f - asfloat(cb0_99[2u].x)) + v_1123);
            const float v_1126 = saturate(v_1125);
            const float v_1135 = max_sz(asfloat(v_1124), v_1126);
            const float v_1140 = mul_legacy(v_984, asfloat(cb0_99[14u].x));
            const float v_1141 = saturate(v_1140);
            const float v_1143 = (asfloat(cb0_99[11u].z) - v_1141);
            const float v_1149 = mul_legacy(asfloat(cb0_99[11u].w), v_1143);
            const float v_1152 = mz(v_1084, v_803);
            const float v_1155 = mz(v_1085, v_803);
            const float v_1158 = mz(v_1086, v_803);
            const float v_1163 = mul_legacy(v_919, v_1088);
            const float v_1167 = mul_legacy(v_919, v_1089);
            const float v_1171 = mul_legacy(v_919, v_1090);
            const bool v_1172 = (asfloat(cb0_99[11u].z) > v_1141);
            const float v_1173 = (v_1141 + v_1149);
            const float v_1178 = mul_legacy(asfloat(cb0_99[11u].z), v_1141);
            const float v_1179 = rcp(v_1173);
            const float v_1184 = mul_legacy(v_1179, v_1178);
            const float v_1185 = (asfloat(0x3f800008u) - v_1141);
            const float v_1187 = (v_1141 + -1.0f);
            const float v_1188 = (v_1185 - v_1149);
            const float v_1193 = mul_legacy((1.0f - asfloat(cb0_99[11u].z)), v_1187);
            const float v_1194 = rcp(v_1188);
            const float v_1195 = mad(v_1193, v_1194, 1.0f);
            const float v_1196 = select(v_1172, v_1184, v_1195);
            const float v_1197 = (v_1152 + v_1163);
            const float v_1198 = (v_1158 + v_1171);
            const float v_1199 = (v_1155 + v_1167);
            const float v_1200 = saturate(v_1196);
            const float v_1205 = mad(v_1004, asfloat(cb0_99[14u].y), asfloat(cb0_99[14u].z));
            const float v_1206 = saturate(v_1205);
            const float v_1207 = mad(v_1197, v_1135, v_1101);
            const float v_1208 = mad(v_1199, v_1135, v_1102);
            const float v_1209 = mad(v_1198, v_1135, v_1103);
            const float v_1210 = mad((asfloat(cb0_99[11u].y) + -1.0f), v_1200, 1.0f);
            const bool v_1211 = (0.0f < v_1016);
            const bool v_1213 = (asfloat(cb0_101[178u].x) > v_1016);
            const float v_1216 = mz(v_1210, asfloat(0x38d1b717u));
            const float v_1234 = mul_legacy(v_1207, asfloat(cb0_101[162u].x));
            const float v_1240 = mul_legacy(v_1208, asfloat(cb0_101[162u].y));
            const float v_1246 = mul_legacy(v_1209, asfloat(cb0_101[162u].z));
            const float v_1247 = mad((asfloat(cb0_99[12u].y) - asfloat(cb0_99[12u].x)), v_1206, asfloat(cb0_99[12u].x));
            const float v_1252 = mul_legacy(v_1216, v_1247);
            v_1257 = mul_legacy(v_1093, v_1252);
            v_1262 = mul_legacy(v_1094, v_1252);
            v_1267 = mul_legacy(v_1095, v_1252);
            v_1272 = mul_legacy(v_1097, v_1252);
            v_1276 = mul_legacy(v_1098, v_1252);
            v_1280 = mul_legacy(v_1099, v_1252);
            v_1284 = mul_legacy(v_1246, v_1252);
            const float v_1291 = max_sz(v_1257, v_1262);
            v_1299 = max_sz(v_1291, v_1267);
            v_1303 = mul_legacy(v_1234, v_1252);
            v_1307 = mul_legacy(v_1240, v_1252);
            v_1313 = mul_legacy(asfloat(cb0_101[72u].x), v_1299);
            const bool v_1314 = bool_and(v_1213, v_1211);
            if ((!(v_1314)))
            {
                v_2163 = v_1272;
                v_2164 = v_1276;
                v_2165 = v_1280;
                v_2166 = 0.0f;
                v_2167 = 0.0f;
                v_2168 = 0u;
                v_2169 = 0.0f;
                v_2170 = 0u;
                v_2171 = 0u;
                v_2172 = 0u;
                v_2173 = v_1299;
                v_2174 = 0.0f;
                v_2175 = 0.0f;
                v_2176 = 0.0f;
                v_2177 = 0u;
            }
            else
            {
                // -------------------------------------------------------------------------
                // Stage 3: 4-Layer Procedural Cloud Density Evaluation
                // -------------------------------------------------------------------------
                const float v_1320 = mad(asfloat(cb0_101[63u].x), v_986, 0.5f);
                const float v_1321 = mad(asfloat(cb0_101[63u].x), v_985, 0.5f);
                const float4 v_1324 = tex_0_26.SampleLevel(s2, float3(v_1320, v_1321, v_1016), 0.0f);
                v_1325 = v_1324.x;
                v_1326 = v_1324.y;
                v_1327 = v_1324.z;
                v_1328 = v_1324.w;
                const bool v_1329 = (0.0f < v_1326);
                const bool v_1330 = (0.0f < v_1325);
                const bool v_1331 = (0.0f < v_1327);
                const bool v_1332 = (0.0f < v_1328);
                const bool v_1333 = bool_or(v_1330, v_1329);
                const bool v_1334 = bool_or(v_1331, v_1333);
                const bool v_1335 = bool_or(v_1332, v_1334);
                if ((!(v_1335)))
                {
                    v_2049 = 0u;
                }
                else
                {
                    const float v_1338 = (asfloat(cb1_20[12u].y) + v_985);
                    const float v_1339 = (asfloat(cb1_20[12u].x) + v_986);
                    const float v_1340 = (asfloat(cb1_20[12u].z) + v_987);
                    const float v_1341 = (v_1338 * v_1338);
                    const float v_1342 = mad(v_1339, v_1339, v_1341);
                    const float v_1343 = mad(v_1340, v_1340, v_1342);
                    v_1348 = sqrt(v_1343);
                    const float v_1349 = (v_1016 * 32.0f);
                    const float v_1350 = saturate(v_1349);
                    v_1355 = mul_legacy(v_1325, v_1350);
                    v_1359 = mul_legacy(v_1326, v_1350);
                    v_1363 = mul_legacy(v_1327, v_1350);
                    v_1367 = mul_legacy(v_1328, v_1350);
                    const float v_1370 = mad(v_1348, asfloat(cb0_101[164u].x), asfloat(cb0_101[164u].y));
                    v_1371 = saturate(v_1370);
                    const bool v_1372 = (0.0f < v_1371);
                    v_1373 = (!(v_1372));
                    if (v_1373)
                    {
                        v_1432 = 0u;
                        v_1433 = 0u;
                    }
                    else
                    {
                        const float v_1377 = mad(asfloat(cb0_101[164u].z), v_986, asfloat(cb0_101[126u].x));
                        const float v_1379 = mad(asfloat(cb0_101[164u].z), v_985, asfloat(cb0_101[126u].y));
                        const float v_1381 = mad(asfloat(cb0_101[164u].z), v_987, asfloat(cb0_101[126u].z));
                        const float v_1382 = (v_1363 + v_1367);
                        const float4 v_1385 = tex_0_24.SampleLevel(s3, float3(v_1377, v_1379, v_1381), 0.0f);
                        const float v_1386 = v_1385.x;
                        const float v_1387 = v_1385.y;
                        const float v_1388 = (v_1355 + v_1359);
                        const float v_1389 = (v_1388 + v_1382);
                        const float v_1390 = rcp(v_1389);
                        const float v_1401 = mul_legacy(v_1359, asfloat(cb0_101[163u].y));
                        const float v_1403 = mad(asfloat(cb0_101[163u].x), v_1355, v_1401);
                        const float v_1405 = mad(asfloat(cb0_101[163u].w), v_1367, v_1403);
                        const float v_1407 = mad(asfloat(cb0_101[163u].z), v_1363, v_1405);
                        const float v_1412 = mul_legacy(v_1390, v_1407);
                        const float v_1417 = mul_legacy(v_1371, v_1412);
                        const float v_1418 = (v_1386 + -0.5f);
                        const float v_1419 = (v_1387 + -0.5f);
                        const float v_1424 = mul_legacy(v_1418, v_1417);
                        const float v_1429 = mul_legacy(v_1419, v_1417);
                        v_1432 = asuint(v_1429);
                        v_1433 = asuint(v_1424);
                    }
                    const uint v_1434 = select(v_1373, 0u, v_1432);
                    const uint v_1435 = select(v_1373, 0u, v_1433);
                    v_1437 = (v_987 + asfloat(v_1435));
                    v_1439 = (v_985 + asfloat(v_1434));
                    v_1440 = (v_986 + asfloat(v_1435));
                    const float v_1454 = mad(asfloat(cb0_101[150u].y), v_1439, asfloat(cb0_101[124u].y));
                    const float v_1456 = mad(asfloat(cb0_101[150u].y), v_1440, asfloat(cb0_101[124u].x));
                    const float v_1459 = mad(asfloat(cb0_101[150u].x), v_1440, asfloat(cb0_101[123u].x));
                    const float v_1461 = mad(asfloat(cb0_101[150u].x), v_1439, asfloat(cb0_101[123u].y));
                    const float v_1463 = mad(asfloat(cb0_101[150u].x), v_1437, asfloat(cb0_101[123u].z));
                    const float v_1465 = mad(asfloat(cb0_101[150u].y), v_1437, asfloat(cb0_101[124u].z));
                    const float4 v_1468 = tex_0_24.SampleLevel(s4, float3(v_1456, v_1454, v_1465), 0.0f);
                    v_1469 = v_1468.x;
                    v_1470 = v_1468.y;
                    const float4 v_1471 = tex_0_24.SampleLevel(s4, float3(v_1459, v_1461, v_1463), 0.0f);
                    v_1472 = v_1471.x;
                    v_1473 = v_1471.y;
                    const bool v_1476 = (v_1348 < abs(asfloat(cb0_101[128u].y)));
                    const bool v_1477 = (!(v_1476));
                    if (v_1477)
                    {
                        v_1496 = 1056964608u;
                        v_1497 = 1056964608u;
                    }
                    else
                    {
                        const float v_1485 = mad(asfloat(cb0_101[150u].z), v_1440, asfloat(cb0_101[125u].x));
                        const float v_1487 = mad(asfloat(cb0_101[150u].z), v_1439, asfloat(cb0_101[125u].y));
                        const float v_1489 = mad(asfloat(cb0_101[150u].z), v_1437, asfloat(cb0_101[125u].z));
                        const float4 v_1490 = tex_0_24.SampleLevel(s4, float3(v_1485, v_1487, v_1489), 0.0f);
                        const float v_1491 = v_1490.x;
                        const float v_1493 = v_1490.y;
                        v_1496 = asuint(v_1491);
                        v_1497 = asuint(v_1493);
                    }
                    v_1498 = mad(v_1472, 2.0f, -1.0f);
                    v_1499 = mad(v_1469, 2.0f, -1.0f);
                    v_1501 = mad(asfloat(v_1496), 2.0f, -1.0f);
                    v_1502 = mad(v_1473, 2.0f, -1.0f);
                    v_1503 = mad(v_1470, 2.0f, -1.0f);
                    v_1505 = mad(asfloat(v_1497), 2.0f, -1.0f);
                    const bool v_1506 = (0.0f < v_1355);
                    const bool v_1507 = (!(v_1506));
                    if (v_1507)
                    {
                        v_1638 = 0u;
                    }
                    else
                    {
                        v_1638 = asuint(max0(eval_cloud_density_layer(186u, v_1355, v_1016, v_1498, v_1499, v_1501, v_1502, v_1503, v_1505)));
                    }
                    const bool v_1639 = (0.0f < v_1359);
                    const bool v_1640 = (!(v_1639));
                    if (v_1640)
                    {
                        v_1775 = v_1638;
                    }
                    else
                    {
                        v_1775 = asuint(max_sz(asfloat(v_1638), eval_cloud_density_layer(193u, v_1359, v_1016, v_1498, v_1499, v_1501, v_1502, v_1503, v_1505)));
                    }
                    const bool v_1776 = (0.0f < v_1363);
                    const bool v_1777 = (!(v_1776));
                    if (v_1777)
                    {
                        v_1912 = v_1775;
                    }
                    else
                    {
                        v_1912 = asuint(max_sz(asfloat(v_1775), eval_cloud_density_layer(200u, v_1363, v_1016, v_1498, v_1499, v_1501, v_1502, v_1503, v_1505)));
                    }
                    const bool v_1913 = (0.0f < v_1367);
                    const bool v_1914 = (!(v_1913));
                    if (v_1914)
                    {
                        v_2049 = v_1912;
                    }
                    else
                    {
                        v_2049 = asuint(max_sz(asfloat(v_1912), eval_cloud_density_layer(207u, v_1367, v_1016, v_1498, v_1499, v_1501, v_1502, v_1503, v_1505)));
                    }
                }
                const float v_2051 = saturate(asfloat(v_2049));
                const float v_2074 = mul_legacy(v_2051, asfloat(cb0_101[53u].x));
                const float v_2080 = mul_legacy(v_2051, asfloat(cb0_101[53u].y));
                const float v_2086 = mul_legacy(v_2051, asfloat(cb0_101[53u].z));
                const float v_2089 = mad(asfloat(cb0_101[59u].x), v_2051, v_1272);
                const float v_2091 = mad(asfloat(cb0_101[59u].y), v_2051, v_1276);
                const float v_2093 = mad(asfloat(cb0_101[59u].z), v_2051, v_1280);
                const float v_2100 = max_sz(v_2074, v_2080);
                const float v_2108 = max_sz(v_2100, v_2086);
                const float v_2113 = mul_legacy(asfloat(cb0_101[59u].y), v_2108);
                const float v_2117 = mul_legacy(asfloat(cb0_101[59u].x), v_2108);
                const float v_2121 = mul_legacy(asfloat(cb0_101[59u].z), v_2108);
                const float v_2126 = mul_legacy(asfloat(cb0_101[41u].x), v_2108);
                const float v_2131 = mul_legacy(asfloat(cb0_101[41u].y), v_2108);
                const float v_2132 = (v_2113 * v_2113);
                const float v_2137 = mul_legacy(asfloat(cb0_101[41u].z), v_2108);
                const float v_2138 = (v_1299 + v_2108);
                const float v_2139 = mad(v_2117, v_2117, v_2132);
                const float v_2140 = mad(v_2121, v_2121, v_2139);
                const float v_2141 = sqrt(v_2140);
                const float v_2148 = mul_legacy((-(asfloat(cb0_101[122u].x))), v_2141);
                const float v_2154 = mul_legacy((-(asfloat(cb0_101[122u].y))), v_2141);
                const float v_2161 = mul_legacy((-(asfloat(cb0_101[122u].z))), v_2141);
                v_2163 = v_2089;
                v_2164 = v_2091;
                v_2165 = v_2093;
                v_2166 = v_2161;
                v_2167 = v_2141;
                v_2168 = asuint(v_2154);
                v_2169 = v_2148;
                v_2170 = asuint(v_2086);
                v_2171 = asuint(v_2080);
                v_2172 = asuint(v_2074);
                v_2173 = v_2138;
                v_2174 = v_2137;
                v_2175 = v_2126;
                v_2176 = v_2131;
                v_2177 = asuint(v_2051);
            }
            const bool v_2181 = (asfloat(raw0_9.Load(srv_bias(0u) + 1756u)) > v_987);
            if (v_2181)
            {
                const float v_2190 = mad(v_984, asfloat(cb0_101[164u].x), asfloat(cb0_101[164u].y));
                const float v_2191 = saturate(v_2190);
                v_2197 = mul_legacy(asfloat(cb0_101[123u].w), v_2191);
                const bool v_2198 = (0.0f < v_2197);
                if (v_2198)
                {
                    const float v_2208 = mad(asfloat(cb0_101[165u].z), v_986, asfloat(cb0_101[127u].x));
                    const float v_2210 = mad(asfloat(cb0_101[165u].z), v_985, asfloat(cb0_101[127u].y));
                    const float v_2212 = mad(asfloat(cb0_101[165u].z), v_987, asfloat(cb0_101[127u].z));
                    const float4 v_2215 = tex_0_24.SampleLevel(s3, float3(v_2208, v_2210, v_2212), 0.0f);
                    const float v_2216 = v_2215.x;
                    const float v_2217 = v_2215.y;
                    const float v_2218 = (v_2216 + -0.5f);
                    const float v_2219 = (v_2217 + -0.5f);
                    const float v_2222 = mz(v_2218, v_2197);
                    const float v_2225 = mz(v_2219, v_2197);
                    v_2227 = v_2222;
                    v_2228 = v_2225;
                }
                else
                {
                    v_2227 = 0.0f;
                    v_2228 = 0.0f;
                }
                const float v_2229 = (v_986 + v_2227);
                const float v_2230 = (v_985 + v_2228);
                const float v_2231 = (v_987 + v_2227);
                const float v_2249 = mad(asfloat(cb0_101[33u].x), v_2229, asfloat(cb0_101[34u].x));
                const float v_2254 = mad(v_2230, (-(asfloat(cb0_101[33u].y))), (1.0f - asfloat(cb0_101[34u].y)));
                const float4 v_2258 = tex_0_25.SampleLevel(s5, float2(v_2249, v_2254), 0.0f);
                const float v_2259 = v_2258.x;
                const float v_2260 = v_2258.y;
                const float v_2261 = v_2258.z;
                const bool v_2262 = (0.0f < v_2260);
                const bool v_2263 = (v_2231 < v_2260);
                const float v_2265 = (v_2260 - asfloat(cb0_101[179u].x));
                const float v_2266 = (v_2259 - v_2231);
                const bool v_2267 = (v_987 < v_2265);
                const float v_2272 = mul_legacy(rcp((asfloat(cb0_101[167u].w) + asfloat(0x33d6bf95u))), v_2266);
                const float v_2273 = saturate(v_2272);
                const bool v_2274 = bool_and(v_2263, v_2262);
                const uint v_2275 = select(v_2274, 1065353216u, 0u);
                v_2276 = select(v_2267, 0u, 1065353216u);
                const bool v_2277 = (asfloat(raw1_2.Load(srv_bias(3u) + 56u)) < asfloat(v_943));
                v_2282 = mul_legacy(v_2273, v_2261);
                v_2283 = select(v_2277, v_2275, v_959);
                const bool v_2284 = (0.0f < v_2282);
                if (v_2284)
                {
                    const float v_2304 = mz(asfloat(cb0_101[51u].x), v_2282);
                    const float v_2309 = mz(asfloat(cb0_101[51u].y), v_2282);
                    const float v_2314 = mz(asfloat(cb0_101[51u].z), v_2282);
                    const float v_2317 = mad(asfloat(cb0_101[57u].x), v_2282, v_2163);
                    const float v_2319 = mad(asfloat(cb0_101[57u].y), v_2282, v_2164);
                    const float v_2321 = mad(asfloat(cb0_101[57u].z), v_2282, v_2165);
                    const float v_2328 = max_sz(v_2304, v_2309);
                    const float v_2336 = max_sz(v_2328, v_2314);
                    const float v_2338 = mad(asfloat(cb0_101[39u].x), v_2336, v_2175);
                    const float v_2340 = mad(asfloat(cb0_101[39u].y), v_2336, v_2176);
                    const float v_2342 = mad(asfloat(cb0_101[39u].z), v_2336, v_2174);
                    const float v_2348 = mul_legacy(asfloat(cb0_101[45u].x), v_2336);
                    const float v_2353 = mul_legacy(asfloat(cb0_101[45u].y), v_2336);
                    v_2355 = v_2283;
                    v_2356 = v_2317;
                    v_2357 = v_2319;
                    v_2358 = v_2321;
                    v_2359 = v_2314;
                    v_2360 = v_2276;
                    v_2361 = v_2309;
                    v_2362 = v_2304;
                    v_2363 = v_2342;
                    v_2364 = v_2336;
                    v_2365 = v_2338;
                    v_2366 = v_2340;
                    v_2367 = v_2353;
                    v_2368 = v_2348;
                }
                else
                {
                    v_2355 = v_2283;
                    v_2356 = v_2163;
                    v_2357 = v_2164;
                    v_2358 = v_2165;
                    v_2359 = 0.0f;
                    v_2360 = v_2276;
                    v_2361 = 0.0f;
                    v_2362 = 0.0f;
                    v_2363 = v_2174;
                    v_2364 = 0.0f;
                    v_2365 = v_2175;
                    v_2366 = v_2176;
                    v_2367 = 0.0f;
                    v_2368 = 0.0f;
                }
            }
            else
            {
                v_2355 = v_959;
                v_2356 = v_2163;
                v_2357 = v_2164;
                v_2358 = v_2165;
                v_2359 = 0.0f;
                v_2360 = 1065353216u;
                v_2361 = 0.0f;
                v_2362 = 0.0f;
                v_2363 = v_2174;
                v_2364 = 0.0f;
                v_2365 = v_2175;
                v_2366 = v_2176;
                v_2367 = 0.0f;
                v_2368 = 0.0f;
            }
            const float v_2369 = (v_984 - asfloat(cb0_100[1u].x));
            const float v_2400 = (v_1007 - asfloat(cb0_101[66u].x));
            const float v_2402 = (v_1007 - asfloat(cb0_101[67u].x));
            const float v_2409 = mul_legacy(asfloat(cb0_101[66u].y), (-(v_2400)));
            const float v_2410 = (v_2409 + 1.0f);
            const float v_2411 = saturate(v_2410);
            const float v_2418 = mul_legacy(asfloat(cb0_101[67u].y), (-(v_2402)));
            const float v_2419 = (v_2418 + 1.0f);
            const float v_2420 = saturate(v_2419);
            const float v_2421 = (v_2411 * v_2411);
            const float v_2422 = (v_2420 * v_2420);
            const float v_2427 = mul_legacy(v_2411, v_2421);
            const float v_2432 = mul_legacy(v_2420, v_2422);
            const float v_2438 = mul_legacy(asfloat(cb0_101[66u].z), v_2427);
            const float v_2444 = mad(asfloat(cb0_101[67u].z), v_2432, v_2438);
            const float v_2450 = mul_legacy(asfloat(cb0_101[50u].x), v_2444);
            const float v_2456 = mul_legacy(asfloat(cb0_101[50u].y), v_2444);
            const float v_2462 = mul_legacy(asfloat(cb0_101[50u].z), v_2444);
            v_2464 = mad(asfloat(cb0_101[50u].x), v_2444, v_2362);
            v_2466 = mad(asfloat(cb0_101[50u].y), v_2444, v_2361);
            v_2468 = mad(asfloat(cb0_101[50u].z), v_2444, v_2359);
            v_2471 = mad(asfloat(cb0_101[56u].x), v_2444, v_2356);
            const float v_2478 = max_sz(v_2450, v_2456);
            const float v_2486 = max_sz(v_2478, v_2462);
            v_2488 = mad(asfloat(cb0_101[56u].y), v_2444, v_2357);
            v_2490 = mad(asfloat(cb0_101[56u].z), v_2444, v_2358);
            const float v_2491 = (v_2364 + v_2486);
            v_2493 = mad(asfloat(cb0_101[38u].x), v_2486, v_2365);
            v_2495 = mad(asfloat(cb0_101[38u].y), v_2486, v_2366);
            v_2497 = mad(asfloat(cb0_101[38u].z), v_2486, v_2363);
            v_2499 = mad(asfloat(cb0_101[44u].x), v_2486, v_2368);
            v_2500 = (v_2173 + v_2491);
            v_2503 = mad(asfloat(cb0_101[44u].y), v_2486, v_2367);
            const float v_2508 = mul_legacy(v_920, v_2369);
            v_2509 = saturate(v_2508);
            v_2511 = mad(asfloat(cb0_101[72u].y), v_2491, v_1313);
            v_2517 = mul_legacy(asfloat(cb0_101[32u].w), v_2491);
            v_2518 = (asfloat(cb1_20[12u].x) + v_986);
            v_2519 = (asfloat(cb1_20[12u].y) + v_985);
            v_2520 = (asfloat(cb1_20[12u].z) + v_987);
            const bool v_2521 = (asfloat(0x3f800001u) > v_2509);
            if (v_2521)
            {
                // -------------------------------------------------------------------------
                // Stage 4: Clustered Local Fog Volume Loop (Wave32/Wave64 Safe)
                // -------------------------------------------------------------------------
                const float v_2525 = mz(v_2509, 32.0f);
                const uint v_2526 = uint(v_2525);
                const uint v_2527 = (v_2526 << 1u);
                const uint v_2528 = (v_2526 << 2u);
                v_2529 = (v_2528 + v_2527);
                const uint v_2530 = (v_2529 + 5u);
                const uint4 v_2531 = tex_0_58.Load(int4(asint(v_623), asint(v_624), asint(v_2530), asint(0u)));
                const uint v_2532 = v_2531.x;
                v_2533 = WaveActiveBitOr(v_2532);
                const bool v_2534 = (v_2533 == 0u);
                if (v_2534)
                {
                    v_3217 = v_2471;
                    v_3218 = v_2488;
                    v_3219 = v_2490;
                    v_3220 = v_1267;
                    v_3221 = v_1262;
                    v_3222 = asuint(v_1257);
                    v_3223 = v_2170;
                    v_3224 = v_2171;
                    v_3225 = v_2172;
                    v_3226 = asuint(v_2468);
                    v_3227 = asuint(v_2466);
                    v_3228 = asuint(v_2464);
                    v_3229 = v_2511;
                    v_3230 = v_2497;
                    v_3231 = v_2493;
                    v_3232 = v_2495;
                    v_3233 = v_2503;
                    v_3234 = v_2499;
                    v_3235 = v_2517;
                    v_3236 = 0.0f;
                    v_3237 = v_2500;
                    v_3238 = asuint(v_2500);
                    v_3239 = v_965;
                }
                else
                {
                    const uint v_2536 = dxil_clz(v_2533);
                    const uint v_2537 = firstbitlow(v_2533);
                    v_2538 = (31u - v_2536);
                    const bool v_2539 = (v_2537 > v_2538);
                    if (v_2539)
                    {
                        v_3217 = v_2471;
                        v_3218 = v_2488;
                        v_3219 = v_2490;
                        v_3220 = v_1267;
                        v_3221 = v_1262;
                        v_3222 = asuint(v_1257);
                        v_3223 = v_2170;
                        v_3224 = v_2171;
                        v_3225 = v_2172;
                        v_3226 = asuint(v_2468);
                        v_3227 = asuint(v_2466);
                        v_3228 = asuint(v_2464);
                        v_3229 = v_2511;
                        v_3230 = v_2497;
                        v_3231 = v_2493;
                        v_3232 = v_2495;
                        v_3233 = v_2503;
                        v_3234 = v_2499;
                        v_3235 = v_2517;
                        v_3236 = 0.0f;
                        v_3237 = v_2500;
                        v_3238 = asuint(v_2500);
                        v_3239 = v_965;
                    }
                    else
                    {
                        v_2541 = 0u;
                        v_2542 = v_2471;
                        v_2543 = v_2488;
                        v_2544 = v_2490;
                        v_2545 = v_1267;
                        v_2546 = v_1262;
                        v_2547 = asuint(v_1257);
                        v_2548 = v_2170;
                        v_2549 = v_2171;
                        v_2550 = v_2172;
                        v_2551 = asuint(v_2468);
                        v_2552 = asuint(v_2466);
                        v_2553 = asuint(v_2464);
                        v_2554 = v_2511;
                        v_2555 = v_2497;
                        v_2556 = v_2493;
                        v_2557 = v_2495;
                        v_2558 = v_2503;
                        v_2559 = v_2499;
                        v_2560 = v_2517;
                        v_2561 = 0.0f;
                        v_2562 = v_2500;
                        v_2563 = asuint(v_2500);
                        v_2564 = v_2537;
                        v_2565 = v_965;
                        [loop]
                        for (;;)
                        {
                            v_2566 = WaveReadLaneFirst(v_2564);
                            const uint v_2567 = (v_2566 + v_2529);
                            const uint4 v_2568 = tex_0_58.Load(int4(asint(v_623), asint(v_624), asint(v_2567), asint(0u)));
                            const uint v_2569 = v_2568.x;
                            const uint v_2570 = WaveActiveBitOr(v_2569);
                            const bool v_2571 = (v_2570 == 0u);
                            if (v_2571)
                            {
                                v_3186 = v_2542;
                                v_3187 = v_2543;
                                v_3188 = v_2544;
                                v_3189 = v_2545;
                                v_3190 = v_2546;
                                v_3191 = v_2547;
                                v_3192 = v_2548;
                                v_3193 = v_2549;
                                v_3194 = v_2550;
                                v_3195 = v_2551;
                                v_3196 = v_2552;
                                v_3197 = v_2553;
                                v_3198 = v_2554;
                                v_3199 = v_2555;
                                v_3200 = v_2556;
                                v_3201 = v_2557;
                                v_3202 = v_2558;
                                v_3203 = v_2559;
                                v_3204 = v_2560;
                                v_3205 = v_2561;
                                v_3206 = v_2562;
                                v_3207 = v_2563;
                                v_3208 = v_2565;
                            }
                            else
                            {
                                v_2573 = 0u;
                                v_2574 = v_2542;
                                v_2575 = v_2543;
                                v_2576 = v_2544;
                                v_2577 = v_2545;
                                v_2578 = v_2546;
                                v_2579 = v_2547;
                                v_2580 = v_2548;
                                v_2581 = v_2549;
                                v_2582 = v_2550;
                                v_2583 = v_2551;
                                v_2584 = v_2552;
                                v_2585 = v_2553;
                                v_2586 = v_2554;
                                v_2587 = v_2555;
                                v_2588 = v_2556;
                                v_2589 = v_2557;
                                v_2590 = v_2558;
                                v_2591 = v_2559;
                                v_2592 = v_2560;
                                v_2593 = v_2561;
                                v_2594 = v_2562;
                                v_2595 = v_2563;
                                v_2596 = v_2570;
                                v_2597 = v_2565;
                                [loop]
                                for (;;)
                                {
                                    v_2598 = WaveReadLaneFirst(v_2596);
                                    const uint v_2599 = (v_2566 << 5u);
                                    const uint v_2600 = firstbitlow(v_2598);
                                    const uint v_2601 = (v_2600 + v_2599);
                                    const uint v_2602 = (v_2600 & 31u);
                                    const uint v_2603 = (v_2601 << 1u);
                                    v_2604 = (v_2601 * 9u);
                                    const uint v_2605 = (v_2603 | 1u);
                                    const uint v_2606 = (v_2604 + 2u);
                                    const uint v_2607 = (v_2604 + 7u);
                                    const uint v_2608 = (v_2606 << 4u);
                                    const uint v_2609 = (v_2607 << 4u);
                                    v_2610 = (1u << v_2602);
                                    const uint v_2611 = min(v_2603, 134217727u);
                                    const float4 v_2612 = buf_0_5.Load(v_2611);
                                    v_2613 = v_2612.x;
                                    v_2614 = v_2612.y;
                                    v_2615 = v_2612.z;
                                    const uint v_2616 = min(v_2605, 134217727u);
                                    const float4 v_2617 = buf_0_5.Load(v_2616);
                                    v_2618 = v_2617.x;
                                    v_2619 = v_2617.y;
                                    v_2620 = v_2617.z;
                                    const uint v_2621 = (v_2608 >> 4u);
                                    const uint4 v_2622 = cb0_100[v_2621];
                                    const uint v_2623 = v_2622.x;
                                    const uint v_2624 = v_2622.y;
                                    const uint v_2625 = v_2622.z;
                                    v_2626 = v_2622.w;
                                    const uint v_2627 = (v_2608 + 16u);
                                    const uint v_2628 = (v_2627 >> 4u);
                                    const uint4 v_2629 = cb0_100[v_2628];
                                    v_2630 = v_2629.x;
                                    v_2631 = v_2629.y;
                                    v_2632 = v_2629.z;
                                    v_2633 = v_2629.w;
                                    const uint v_2634 = (v_2609 >> 4u);
                                    const uint4 v_2635 = cb0_100[v_2634];
                                    const uint v_2636 = v_2635.x;
                                    const uint v_2637 = v_2635.y;
                                    const uint v_2638 = v_2635.z;
                                    v_2639 = v_2635.w;
                                    const uint v_2640 = (v_2609 + 16u);
                                    const uint v_2641 = (v_2640 >> 4u);
                                    const uint4 v_2642 = cb0_100[v_2641];
                                    const uint v_2643 = v_2642.x;
                                    const uint v_2644 = v_2642.y;
                                    const uint v_2645 = v_2642.z;
                                    v_2646 = v_2642.w;
                                    const uint v_2647 = (v_2609 + 32u);
                                    const uint v_2648 = (v_2647 >> 4u);
                                    const uint4 v_2649 = cb0_100[v_2648];
                                    const uint v_2650 = v_2649.x;
                                    const uint v_2651 = v_2649.y;
                                    const uint v_2652 = v_2649.z;
                                    v_2653 = v_2649.w;
                                    const uint v_2654 = (v_2609 + 48u);
                                    const uint v_2655 = (v_2654 >> 4u);
                                    const uint4 v_2656 = cb0_100[v_2655];
                                    const uint v_2657 = v_2656.x;
                                    const uint v_2658 = v_2656.y;
                                    const uint v_2659 = v_2656.z;
                                    const uint v_2660 = v_2656.w;
                                    const float v_2662 = (v_2518 - asfloat(v_2623));
                                    const float v_2664 = (v_2519 - asfloat(v_2624));
                                    const float v_2666 = (v_2520 - asfloat(v_2625));
                                    const bool v_2668 = (asfloat(v_2659) < 0.0f);
                                    const bool v_2669 = (asfloat(v_2659) > 0.0f);
                                    const bool v_2670 = bool_or(v_2668, v_2669);
                                    const float v_2676 = mul_legacy(v_2662, asfloat(v_2638));
                                    const float v_2681 = mul_legacy(v_2662, asfloat(v_2637));
                                    const float v_2686 = mul_legacy(v_2662, asfloat(v_2636));
                                    const uint v_2687 = ((v_2633 >> 2u) & 1u);
                                    const uint v_2688 = select(v_2670, v_2659, 953267991u);
                                    const float v_2690 = mad(asfloat(v_2645), v_2664, v_2676);
                                    const float v_2692 = mad(asfloat(v_2644), v_2664, v_2681);
                                    const float v_2694 = mad(asfloat(v_2643), v_2664, v_2686);
                                    const bool v_2695 = (v_2687 != 1u);
                                    const float v_2697 = (asfloat(v_2688) + asfloat(v_2688));
                                    const float v_2699 = mad(asfloat(v_2652), v_2666, v_2690);
                                    const float v_2701 = mad(asfloat(v_2651), v_2666, v_2692);
                                    const float v_2703 = mad(asfloat(v_2650), v_2666, v_2694);
                                    const float v_2704 = rcp(v_2697);
                                    const float v_2706 = mad(asfloat(v_2658), v_2699, 1.0f);
                                    const float v_2709 = mz(v_2701, 4.0f);
                                    const float v_2711 = mad((-(asfloat(v_2659))), v_2701, v_2706);
                                    const float v_2712 = (v_2711 * v_2711);
                                    const float v_2713 = mad(asfloat(v_2688), v_2709, v_2712);
                                    const float v_2714 = sqrt(v_2713);
                                    const float v_2715 = (v_2714 - v_2711);
                                    v_2720 = mul_legacy(v_2704, v_2715);
                                    const float v_2722 = mad(v_2720, asfloat(v_2659), 1.0f);
                                    const float v_2724 = mad(v_2720, asfloat(v_2660), 1.0f);
                                    const float v_2725 = rcp(v_2722);
                                    v_2730 = mul_legacy(v_2699, v_2725);
                                    const float v_2733 = mad(asfloat(v_2657), v_2730, v_2724);
                                    const float v_2734 = rcp(v_2733);
                                    v_2739 = mul_legacy(v_2703, v_2734);
                                    if (v_2695)
                                    {
                                        const float v_2746 = (v_2720 * v_2720);
                                        const float v_2747 = mad(v_2730, v_2730, v_2746);
                                        const float v_2748 = mad(v_2739, v_2739, v_2747);
                                        const float v_2749 = sqrt(v_2748);
                                        v_2752 = asuint(v_2749);
                                        v_2753 = asuint(v_2749);
                                        v_2754 = asuint(v_2749);
                                    }
                                    else
                                    {
                                        const uint v_2742 = (asuint(v_2739) & 2147483647u);
                                        const uint v_2743 = (asuint(v_2720) & 2147483647u);
                                        const uint v_2744 = (asuint(v_2730) & 2147483647u);
                                        v_2752 = v_2744;
                                        v_2753 = v_2743;
                                        v_2754 = v_2742;
                                    }
                                    v_2755 = (v_2610 ^ v_2598);
                                    const float v_2759 = mad(asfloat(v_2639), (-(asfloat(v_2754))), asfloat(v_2639));
                                    const float v_2760 = saturate(v_2759);
                                    const float v_2764 = mad(asfloat(v_2646), (-(asfloat(v_2753))), asfloat(v_2646));
                                    const float v_2765 = saturate(v_2764);
                                    const uint v_2766 = (v_2626 >> 16u);
                                    const float v_2770 = mad(asfloat(v_2653), (-(asfloat(v_2752))), asfloat(v_2653));
                                    const float v_2771 = saturate(v_2770);
                                    const float v_2772 = f16tof32(v_2766);
                                    const float v_2773 = log2(v_2760);
                                    const uint v_2774 = (v_2604 + 6u);
                                    const uint v_2775 = (v_2626 & 65535u);
                                    const float v_2776 = f16tof32(v_2775);
                                    const uint v_2777 = (v_2774 << 4u);
                                    const uint v_2778 = (v_2633 >> 16u);
                                    const float v_2779 = log2(v_2765);
                                    const uint v_2780 = (v_2777 | 12u);
                                    const float v_2781 = f16tof32(v_2778);
                                    const uint v_2782 = (v_2780 >> 4u);
                                    const uint4 v_2783 = cb0_100[v_2782];
                                    const uint v_2784 = v_2783.w;
                                    const uint v_2785 = (v_2631 >> 16u);
                                    const float v_2786 = log2(v_2771);
                                    const float v_2791 = mul_legacy(v_2772, v_2773);
                                    const float v_2796 = mul_legacy(v_2776, v_2779);
                                    const float v_2797 = exp2(v_2791);
                                    const float v_2798 = saturate(v_2797);
                                    const float v_2803 = mul_legacy(v_2781, v_2786);
                                    const float v_2804 = exp2(v_2796);
                                    const float v_2805 = saturate(v_2804);
                                    const uint v_2806 = (v_2631 & 65535u);
                                    v_2807 = f16tof32(v_2806);
                                    const float v_2810 = mz(v_2798, asfloat(0x3b808081u));
                                    const float v_2811 = exp2(v_2803);
                                    const float v_2812 = saturate(v_2811);
                                    v_2813 = f16tof32(v_2785);
                                    const uint v_2814 = (v_2784 & 255u);
                                    const float v_2815 = float(v_2814);
                                    const bool v_2816 = (0.0f == v_2807);
                                    const float v_2821 = mul_legacy(v_2810, v_2805);
                                    const bool v_2822 = (asfloat(0x461c4000u) <= v_2813);
                                    const float v_2827 = mul_legacy(v_2821, v_2812);
                                    const uint v_2828 = (v_2604 + 4u);
                                    v_2833 = mul_legacy(v_2815, v_2827);
                                    v_2834 = (v_2828 << 4u);
                                    const bool v_2835 = bool_or(v_2816, v_2822);
                                    if (v_2835)
                                    {
                                        v_2878 = v_2833;
                                    }
                                    else
                                    {
                                        const uint v_2837 = (v_2834 >> 4u);
                                        const uint4 v_2838 = cb0_100[v_2837];
                                        const uint v_2839 = v_2838.x;
                                        const uint v_2840 = v_2838.y;
                                        const uint v_2841 = v_2838.w;
                                        const uint v_2842 = (v_2840 >> 16u);
                                        const uint v_2843 = (v_2841 >> 16u);
                                        const uint v_2844 = (v_2839 >> 16u);
                                        const uint v_2845 = (v_2841 & 65535u);
                                        const float v_2846 = f16tof32(v_2845);
                                        const uint v_2847 = (v_2840 & 65535u);
                                        const float v_2848 = f16tof32(v_2847);
                                        const uint v_2849 = (v_2839 & 65535u);
                                        const float v_2850 = f16tof32(v_2849);
                                        const float v_2851 = f16tof32(v_2844);
                                        const float v_2852 = f16tof32(v_2842);
                                        const float v_2853 = f16tof32(v_2843);
                                        const float v_2854 = mad(v_2846, v_2730, v_2848);
                                        const float v_2855 = mad(v_2851, v_2739, v_2850);
                                        const float v_2856 = mad(v_2853, v_2720, v_2852);
                                        const float4 v_2859 = tex_0_43.SampleLevel(s4, float3(v_2855, v_2856, v_2854), 0.0f);
                                        const float v_2860 = v_2859.x;
                                        const float v_2861 = (v_2833 + -1.0f);
                                        const float v_2862 = mad(v_2860, v_2813, v_2807);
                                        const float v_2863 = saturate(v_2862);
                                        const float v_2864 = rcp(v_2863);
                                        const float v_2866 = (v_2861 + v_2863);
                                        const uint v_2867 = (asuint(v_2864) & 2147483647u);
                                        const bool v_2868 = (v_2867 == 2139095040u);
                                        const uint v_2869 = select(v_2868, v_2867, asuint(v_2864));
                                        const float v_2875 = mul_legacy(v_2866, asfloat(v_2869));
                                        const float v_2876 = saturate(v_2875);
                                        v_2878 = v_2876;
                                    }
                                    const uint v_2879 = (v_2604 + 5u);
                                    const uint v_2880 = (v_2834 + 8u);
                                    const uint v_2881 = (v_2879 << 4u);
                                    v_2886 = mul_legacy(v_2613, v_2878);
                                    const uint v_2888 = (v_2881 | 12u);
                                    v_2892 = mul_legacy(v_2614, v_2878);
                                    v_2897 = mul_legacy(v_2615, v_2878);
                                    v_2902 = mul_legacy(v_2618, v_2878);
                                    v_2907 = mul_legacy(v_2619, v_2878);
                                    v_2912 = mul_legacy(v_2620, v_2878);
                                    const float v_2920 = max_sz(v_2886, v_2892);
                                    v_2928 = max_sz(v_2920, v_2897);
                                    const uint v_2930 = (v_2630 & 65535u);
                                    const float v_2931 = f16tof32(v_2930);
                                    const uint v_2932 = (v_2880 >> 4u);
                                    const uint4 v_2933 = cb0_100[v_2932];
                                    const uint v_2934 = v_2933.z;
                                    const uint v_2935 = (v_2888 >> 4u);
                                    const uint4 v_2936 = cb0_100[v_2935];
                                    const uint v_2937 = v_2936.w;
                                    const uint v_2938 = (v_2632 >> 8u);
                                    const uint v_2939 = (v_2938 & 255u);
                                    const float v_2940 = float(v_2939);
                                    const uint v_2941 = (v_2632 & 255u);
                                    const float v_2942 = float(v_2941);
                                    const uint v_2943 = ((v_2633 >> 3u) & 31u);
                                    const uint v_2944 = (v_2632 >> 16u);
                                    const uint v_2945 = ((v_2633 >> 8u) & 31u);
                                    const float v_2946 = float(v_2943);
                                    const float v_2947 = f16tof32(v_2944);
                                    const float v_2948 = (v_2942 * asfloat(0x3b808081u));
                                    const float v_2949 = float(v_2945);
                                    const float v_2950 = (v_2940 * asfloat(0x3b808081u));
                                    v_2955 = mul_legacy(v_2931, v_2928);
                                    v_2957 = (v_2946 * asfloat(0x3d042108u));
                                    v_2961 = mul_legacy(v_2947, v_2928);
                                    v_2963 = (v_2949 * asfloat(0x3d042108u));
                                    v_2967 = mul_legacy(v_2950, v_2928);
                                    v_2972 = mul_legacy(v_2948, v_2928);
                                    const uint v_2974 = ((v_2633 >> 0u) & 3u);
                                    const uint v_2975 = (v_2934 & 65535u);
                                    const float v_2976 = f16tof32(v_2975);
                                    const uint v_2977 = (v_2937 >> 16u);
                                    const uint v_2978 = (v_2937 & 65535u);
                                    const float v_2979 = f16tof32(v_2978);
                                    const float v_2980 = f16tof32(v_2977);
                                    const bool v_2981 = (v_2974 == 0u);
                                    v_2985 = mul_legacy(v_2979, v_2928);
                                    v_2990 = mul_legacy(v_2980, v_2928);
                                    v_2995 = mul_legacy(v_2976, v_2928);
                                    if (v_2981)
                                    {
                                        v__pre_phi24 = asfloat(v_2595);
                                        v__pre_phi22 = asfloat(v_2585);
                                        v__pre_phi20 = asfloat(v_2584);
                                        v__pre_phi18 = asfloat(v_2583);
                                        v_3124 = v_2577;
                                        v_3125 = v_2578;
                                        v_3126 = v_2579;
                                        v_3127 = v_2580;
                                        v_3128 = v_2581;
                                        v_3129 = v_2582;
                                        v_3130 = v_2587;
                                        v_3131 = asuint(v_2902);
                                        v_3132 = asuint(v_2907);
                                        v_3133 = asuint(v_2912);
                                        v_3134 = asuint(v_2928);
                                        v_3135 = v_2892;
                                        v_3136 = v_2897;
                                        v_3137 = asuint(v_2886);
                                        v_3138 = asuint(v_2955);
                                        v_3139 = asuint(v_2961);
                                        v_3140 = asuint(v_2967);
                                        v_3141 = asuint(v_2972);
                                        v_3142 = asuint(v_2985);
                                        v_3143 = asuint(v_2990);
                                        v_3144 = asuint(v_2995);
                                    }
                                    else
                                    {
                                        const float v_2998 = (1.0f - v_2833);
                                        const float v_3000 = (v_2886 - asfloat(v_2585));
                                        const float v_3002 = (v_2892 - asfloat(v_2584));
                                        const float v_3004 = (v_2897 - asfloat(v_2583));
                                        const float v_3005 = (v_2902 - v_2574);
                                        const float v_3006 = (v_2907 - v_2575);
                                        const float v_3007 = (v_2912 - v_2576);
                                        const float v_3009 = (v_2955 - asfloat(v_2595));
                                        const float v_3010 = (v_2961 - v_2586);
                                        const float v_3011 = (v_2967 - v_2589);
                                        const float v_3012 = (v_2972 - v_2588);
                                        const float v_3013 = (v_2990 - v_2591);
                                        const float v_3014 = (v_2985 - v_2590);
                                        const float v_3015 = (v_2995 - v_2592);
                                        const float v_3016 = (v_2928 - v_2594);
                                        const float v_3021 = mul_legacy(v_2833, v_3000);
                                        const float v_3026 = mul_legacy(v_2833, v_3002);
                                        const float v_3030 = mul_legacy(v_2833, v_3004);
                                        const float v_3036 = mul_legacy(asfloat(v_2582), v_2998);
                                        const float v_3042 = mul_legacy(asfloat(v_2581), v_2998);
                                        const float v_3048 = mul_legacy(asfloat(v_2580), v_2998);
                                        const float v_3054 = mul_legacy(asfloat(v_2579), v_2998);
                                        const float v_3059 = mul_legacy(v_2578, v_2998);
                                        const float v_3063 = mul_legacy(v_2577, v_2998);
                                        const float v_3067 = mul_legacy(v_2587, v_2998);
                                        const float v_3071 = mul_legacy(v_2833, v_3005);
                                        const float v_3076 = mul_legacy(v_2833, v_3006);
                                        const float v_3081 = mul_legacy(v_2833, v_3007);
                                        const float v_3086 = mul_legacy(v_2833, v_3009);
                                        const float v_3091 = mul_legacy(v_2833, v_3010);
                                        const float v_3096 = mul_legacy(v_2833, v_3011);
                                        const float v_3101 = mul_legacy(v_2833, v_3012);
                                        const float v_3106 = mul_legacy(v_2833, v_3013);
                                        const float v_3111 = mul_legacy(v_2833, v_3014);
                                        const float v_3116 = mul_legacy(v_2833, v_3015);
                                        const float v_3121 = mul_legacy(v_2833, v_3016);
                                        v__pre_phi24 = asfloat(v_2595);
                                        v__pre_phi22 = asfloat(v_2585);
                                        v__pre_phi20 = asfloat(v_2584);
                                        v__pre_phi18 = asfloat(v_2583);
                                        v_3124 = v_3063;
                                        v_3125 = v_3059;
                                        v_3126 = asuint(v_3054);
                                        v_3127 = asuint(v_3048);
                                        v_3128 = asuint(v_3042);
                                        v_3129 = asuint(v_3036);
                                        v_3130 = v_3067;
                                        v_3131 = asuint(v_3071);
                                        v_3132 = asuint(v_3076);
                                        v_3133 = asuint(v_3081);
                                        v_3134 = asuint(v_3121);
                                        v_3135 = v_3026;
                                        v_3136 = v_3030;
                                        v_3137 = asuint(v_3021);
                                        v_3138 = asuint(v_3086);
                                        v_3139 = asuint(v_3091);
                                        v_3140 = asuint(v_3096);
                                        v_3141 = asuint(v_3101);
                                        v_3142 = asuint(v_3111);
                                        v_3143 = asuint(v_3106);
                                        v_3144 = asuint(v_3116);
                                    }
                                    v_3145 = (v__pre_phi18 + v_3136);
                                    v_3147 = (v__pre_phi20 + v_3135);
                                    const float v_3149 = (v_2593 - v_2957);
                                    const float v_3150 = (v_2957 - v_2593);
                                    v_3152 = (v__pre_phi22 + asfloat(v_3137));
                                    v_3155 = (v_2590 + asfloat(v_3142));
                                    v_3157 = (v_2591 + asfloat(v_3143));
                                    v_3159 = (v_2592 + asfloat(v_3144));
                                    const float v_3160 = mad(v_2963, v_3149, v_3150);
                                    v_3162 = (v_2589 + asfloat(v_3140));
                                    v_3164 = (v_2588 + asfloat(v_3141));
                                    v_3166 = (v__pre_phi24 + asfloat(v_3138));
                                    v_3169 = (v_2586 + asfloat(v_3139));
                                    v_3171 = (v_2576 + asfloat(v_3133));
                                    v_3173 = (v_2575 + asfloat(v_3132));
                                    v_3175 = (v_2574 + asfloat(v_3131));
                                    v_3177 = (v_2594 + asfloat(v_3134));
                                    v_3178 = mad(v_3160, v_2833, v_2593);
                                    const bool v_3179 = (v_2598 == v_2610);
                                    const bool v_3180 = (v_2573 >= 4095u);
                                    v_3181 = bool_or(v_3180, v_2597);
                                    const bool v_3182 = bool_or(v_3180, v_3179);
                                    if (v_3182)
                                    {
                                        v_3186 = v_3175;
                                        v_3187 = v_3173;
                                        v_3188 = v_3171;
                                        v_3189 = v_3124;
                                        v_3190 = v_3125;
                                        v_3191 = v_3126;
                                        v_3192 = v_3127;
                                        v_3193 = v_3128;
                                        v_3194 = v_3129;
                                        v_3195 = asuint(v_3145);
                                        v_3196 = asuint(v_3147);
                                        v_3197 = asuint(v_3152);
                                        v_3198 = v_3169;
                                        v_3199 = v_3130;
                                        v_3200 = v_3164;
                                        v_3201 = v_3162;
                                        v_3202 = v_3155;
                                        v_3203 = v_3157;
                                        v_3204 = v_3159;
                                        v_3205 = v_3178;
                                        v_3206 = v_3177;
                                        v_3207 = asuint(v_3166);
                                        v_3208 = v_3181;
                                        break;
                                    }
                                    else
                                    {
                                        const uint v_3184 = (v_2573 + 1u);
                                        v_2573 = v_3184;
                                        v_2574 = v_3175;
                                        v_2575 = v_3173;
                                        v_2576 = v_3171;
                                        v_2577 = v_3124;
                                        v_2578 = v_3125;
                                        v_2579 = v_3126;
                                        v_2580 = v_3127;
                                        v_2581 = v_3128;
                                        v_2582 = v_3129;
                                        v_2583 = asuint(v_3145);
                                        v_2584 = asuint(v_3147);
                                        v_2585 = asuint(v_3152);
                                        v_2586 = v_3169;
                                        v_2587 = v_3130;
                                        v_2588 = v_3164;
                                        v_2589 = v_3162;
                                        v_2590 = v_3155;
                                        v_2591 = v_3157;
                                        v_2592 = v_3159;
                                        v_2593 = v_3178;
                                        v_2594 = v_3177;
                                        v_2595 = asuint(v_3166);
                                        v_2596 = v_2755;
                                        v_2597 = v_3181;
                                        continue;
                                    }
                                }
                            }
                            v_3209 = (v_2566 + 1u);
                            const bool v_3210 = (v_3209 > v_2538);
                            const bool v_3211 = (v_2541 >= 4095u);
                            const bool v_3212 = bool_or(v_3211, v_3208);
                            const bool v_3213 = bool_or(v_3210, v_3212);
                            if (v_3213)
                            {
                                v_3217 = v_3186;
                                v_3218 = v_3187;
                                v_3219 = v_3188;
                                v_3220 = v_3189;
                                v_3221 = v_3190;
                                v_3222 = v_3191;
                                v_3223 = v_3192;
                                v_3224 = v_3193;
                                v_3225 = v_3194;
                                v_3226 = v_3195;
                                v_3227 = v_3196;
                                v_3228 = v_3197;
                                v_3229 = v_3198;
                                v_3230 = v_3199;
                                v_3231 = v_3200;
                                v_3232 = v_3201;
                                v_3233 = v_3202;
                                v_3234 = v_3203;
                                v_3235 = v_3204;
                                v_3236 = v_3205;
                                v_3237 = v_3206;
                                v_3238 = v_3207;
                                v_3239 = v_3212;
                                break;
                            }
                            else
                            {
                                const uint v_3215 = (v_2541 + 1u);
                                v_2541 = v_3215;
                                v_2542 = v_3186;
                                v_2543 = v_3187;
                                v_2544 = v_3188;
                                v_2545 = v_3189;
                                v_2546 = v_3190;
                                v_2547 = v_3191;
                                v_2548 = v_3192;
                                v_2549 = v_3193;
                                v_2550 = v_3194;
                                v_2551 = v_3195;
                                v_2552 = v_3196;
                                v_2553 = v_3197;
                                v_2554 = v_3198;
                                v_2555 = v_3199;
                                v_2556 = v_3200;
                                v_2557 = v_3201;
                                v_2558 = v_3202;
                                v_2559 = v_3203;
                                v_2560 = v_3204;
                                v_2561 = v_3205;
                                v_2562 = v_3206;
                                v_2563 = v_3207;
                                v_2564 = v_3209;
                                v_2565 = false;
                                continue;
                            }
                        }
                    }
                }
            }
            else
            {
                v_3217 = v_2471;
                v_3218 = v_2488;
                v_3219 = v_2490;
                v_3220 = v_1267;
                v_3221 = v_1262;
                v_3222 = asuint(v_1257);
                v_3223 = v_2170;
                v_3224 = v_2171;
                v_3225 = v_2172;
                v_3226 = asuint(v_2468);
                v_3227 = asuint(v_2466);
                v_3228 = asuint(v_2464);
                v_3229 = v_2511;
                v_3230 = v_2497;
                v_3231 = v_2493;
                v_3232 = v_2495;
                v_3233 = v_2503;
                v_3234 = v_2499;
                v_3235 = v_2517;
                v_3236 = 0.0f;
                v_3237 = v_2500;
                v_3238 = asuint(v_2500);
                v_3239 = v_965;
            }
            const bool v_3240 = (0.0f < v_3237);
            const float v_3241 = rcp(v_3237);
            const float v_3246 = mul_legacy(v_3229, v_3241);
            v_3247 = select(v_3240, v_3246, v_3229);
            const float v_3252 = mul_legacy(asfloat(v_3238), v_3241);
            v_3253 = select(v_3240, v_3252, 1.0f);
            const float v_3258 = mul_legacy(v_3235, v_3241);
            v_3259 = select(v_3240, v_3258, v_3235);
            const float v_3263 = mul_legacy(v_3234, v_3241);
            v_3264 = select(v_3240, v_3263, v_3234);
            const float v_3268 = mul_legacy(v_3233, v_3241);
            v_3269 = select(v_3240, v_3268, v_3233);
            const float v_3273 = mul_legacy(v_3231, v_3241);
            v_3274 = select(v_3240, v_3273, v_3231);
            const float v_3278 = mul_legacy(v_3232, v_3241);
            v_3279 = select(v_3240, v_3278, v_3232);
            const float v_3283 = mul_legacy(v_3230, v_3241);
            v_3284 = select(v_3240, v_3283, v_3230);
            const float v_3287 = mad(asfloat(cb0_101[31u].x), asfloat(v_943), asfloat(cb0_101[31u].y));
            v_3288 = saturate(v_3287);
            const bool v_3289 = (1.0f > v_3288);
            if (v_3289)
            {
                const bool v_3291 = (0.0f < v_3264);
                const bool v_3292 = (0.0f > v_3264);
                const bool v_3293 = bool_or(v_3291, v_3292);
                const bool v_3294 = (0.0f < v_3269);
                const bool v_3295 = (0.0f > v_3269);
                const bool v_3296 = bool_or(v_3294, v_3295);
                const bool v_3297 = bool_and(v_3296, v_3293);
                if ((!(v_3297)))
                {
                    v_3498 = v_3217;
                    v_3499 = v_3218;
                    v_3500 = v_3219;
                    v_3501 = v_3226;
                    v_3502 = v_3227;
                    v_3503 = v_3228;
                }
                else
                {
                    const float v_3300 = rcp(v_3269);
                    const float v_3308 = mul_legacy(v_986, asfloat(cb0_101[30u].z));
                    const float v_3312 = mul_legacy(v_985, asfloat(cb0_101[30u].z));
                    const float v_3318 = mul_legacy(v_987, asfloat(cb0_101[30u].w));
                    const float v_3327 = mul_legacy(asfloat(cb0_101[32u].x), v_3259);
                    const uint v_3329 = ((uint((uint64_t((cb0_101[31u].z * 3u)) << uint64_t(0x2ull))) + 16u) >> 2u);
                    const bool v_3330 = (v_3329 > 66u);
                    const uint v_3331 = select(v_3330, 66u, v_3329);
                    const uint v_3333 = CODE_TBL[v_3331];
                    const float v_3341 = mul_legacy(asfloat(cb0_101[32u].y), v_3259);
                    const float v_3349 = mul_legacy(asfloat(cb0_101[32u].z), v_3259);
                    const float v_3354 = mul_legacy((asfloat(cb0_101[31u].w) + -1.0f), v_3327);
                    const uint v_3355 = (uint((uint64_t(((cb0_101[31u].z * 3u) + 1u)) << uint64_t(0x2ull))) + 16u);
                    const uint v_3356 = (v_3355 >> 2u);
                    const bool v_3357 = (v_3356 > 66u);
                    const uint v_3358 = select(v_3357, 66u, v_3356);
                    const uint v_3360 = CODE_TBL[v_3358];
                    const float v_3365 = mul_legacy((asfloat(cb0_101[31u].w) + -1.0f), v_3341);
                    const float v_3367 = mad(v_3308, 4.0f, (-(v_3354)));
                    const float v_3374 = mul_legacy((asfloat(cb0_101[31u].w) + -1.0f), v_3349);
                    const float v_3378 = mul_legacy(asfloat(cb0_101[31u].w), v_3327);
                    const uint v_3379 = (uint((uint64_t(((cb0_101[31u].z * 3u) + 2u)) << uint64_t(0x2ull))) + 16u);
                    const uint v_3380 = (v_3379 >> 2u);
                    const bool v_3381 = (v_3380 > 66u);
                    const uint v_3382 = select(v_3381, 66u, v_3380);
                    const uint v_3384 = CODE_TBL[v_3382];
                    const float v_3388 = mul_legacy(asfloat(cb0_101[31u].w), v_3341);
                    const float v_3391 = mul_legacy(asfloat(cb0_101[31u].w), v_3349);
                    const float v_3396 = mad(v_3308, 4.0f, (-(v_3378)));
                    const float v_3398 = mad(v_3312, 4.0f, (-(v_3365)));
                    const uint v_3399 = (uint((uint64_t(((cb0_101[31u].z * 3u) + 3u)) << uint64_t(0x2ull))) + 16u);
                    const uint v_3400 = (v_3399 >> 2u);
                    const bool v_3401 = (v_3400 > 66u);
                    const uint v_3402 = select(v_3401, 66u, v_3400);
                    const uint v_3404 = CODE_TBL[v_3402];
                    const float v_3407 = mad(v_3312, 4.0f, (-(v_3388)));
                    const float v_3409 = mad(v_3318, 4.0f, (-(v_3374)));
                    const float v_3414 = mad(v_3318, 4.0f, (-(v_3391)));
                    const uint v_3416 = (uint((uint64_t(((cb0_101[31u].z * 3u) + 4u)) << uint64_t(0x2ull))) + 16u);
                    const uint v_3417 = (v_3416 >> 2u);
                    const bool v_3418 = (v_3417 > 66u);
                    const uint v_3419 = select(v_3418, 66u, v_3417);
                    const uint v_3421 = CODE_TBL[v_3419];
                    const float v_3423 = mad(asfloat(v_3333), v_3259, v_3396);
                    const float v_3428 = mad(asfloat(v_3360), v_3259, v_3407);
                    const float v_3430 = mad(asfloat(v_3384), v_3259, v_3414);
                    const uint v_3431 = (uint((uint64_t(((cb0_101[31u].z * 3u) + 5u)) << uint64_t(0x2ull))) + 16u);
                    const uint v_3432 = (v_3431 >> 2u);
                    const bool v_3433 = (v_3432 > 66u);
                    const uint v_3434 = select(v_3433, 66u, v_3432);
                    const uint v_3436 = CODE_TBL[v_3434];
                    const float v_3438 = mad(asfloat(v_3404), v_3259, v_3367);
                    const float v_3440 = mad(asfloat(v_3421), v_3259, v_3398);
                    const float v_3442 = mad(asfloat(v_3436), v_3259, v_3409);
                    const float4 v_3445 = tex_0_43.SampleLevel(s4, float3(v_3423, v_3428, v_3430), 0.0f);
                    const float v_3446 = v_3445.x;
                    const float4 v_3447 = tex_0_43.SampleLevel(s4, float3(v_3438, v_3440, v_3442), 0.0f);
                    const float v_3448 = v_3447.x;
                    const float v_3449 = (v_3446 - v_3264);
                    const float v_3450 = (v_3448 - v_3446);
                    const float v_3451 = mad(asfloat(cb0_101[31u].w), v_3450, v_3449);
                    const float v_3456 = mul_legacy(v_3300, v_3451);
                    const float v_3457 = saturate(v_3456);
                    const float v_3458 = (v_3457 * v_3457);
                    const float v_3459 = mad(-2.0f, v_3457, asfloat(0x40400000u));
                    const float v_3462 = mz(v_3458, v_3459);
                    const float v_3464 = mad((-(v_3458)), v_3459, 1.0f);
                    const float v_3465 = mad(v_3464, v_3288, v_3462);
                    const float v_3471 = mul_legacy(asfloat(v_3228), v_3465);
                    const float v_3477 = mul_legacy(asfloat(v_3227), v_3465);
                    const float v_3483 = mul_legacy(asfloat(v_3226), v_3465);
                    const float v_3488 = mul_legacy(v_3217, v_3465);
                    const float v_3492 = mul_legacy(v_3218, v_3465);
                    const float v_3496 = mul_legacy(v_3219, v_3465);
                    v_3498 = v_3488;
                    v_3499 = v_3492;
                    v_3500 = v_3496;
                    v_3501 = asuint(v_3483);
                    v_3502 = asuint(v_3477);
                    v_3503 = asuint(v_3471);
                }
            }
            else
            {
                v_3498 = v_3217;
                v_3499 = v_3218;
                v_3500 = v_3219;
                v_3501 = v_3226;
                v_3502 = v_3227;
                v_3503 = v_3228;
            }
            const float v_3524 = mul_legacy(v_2518, asfloat(cb1_19[33u].x));
            const float v_3529 = mul_legacy(v_2518, asfloat(cb1_19[34u].x));
            const float v_3534 = mul_legacy(v_2518, asfloat(cb1_19[35u].x));
            const float v_3536 = mad(asfloat(cb1_19[33u].y), v_2519, v_3524);
            const float v_3538 = mad(asfloat(cb1_19[34u].y), v_2519, v_3529);
            const float v_3540 = mad(asfloat(cb1_19[35u].y), v_2519, v_3534);
            const float v_3542 = mad(asfloat(cb1_19[33u].z), v_2520, v_3536);
            const float v_3544 = mad(asfloat(cb1_19[34u].z), v_2520, v_3538);
            const float v_3546 = mad(asfloat(cb1_19[35u].z), v_2520, v_3540);
            v_3548 = (asfloat(cb1_19[33u].w) + v_3542);
            v_3550 = (asfloat(cb1_19[34u].w) + v_3544);
            v_3552 = (asfloat(cb1_19[35u].w) + v_3546);
            const float v_3553 = mad(v_3548, 2.0f, -1.0f);
            const float v_3555 = mad(v_3550, 2.0f, -1.0f);
            const float v_3557 = abs(v_3553);
            const bool v_3558 = (v_3557 > 1.0f);
            const float v_3559 = abs(v_3555);
            const bool v_3560 = (v_3559 > 1.0f);
            v_3561 = (asuint(v_3553) & 2147483647u);
            v_3562 = (asuint(v_3555) & 2147483647u);
            const bool v_3563 = bool_or(v_3558, v_3560);
            if (v_3563)
            {
                v_3584 = 1.0f;
                v_3585 = 0.0f;
                v_3586 = 0.0f;
                v_3587 = 0u;
            }
            else
            {
                const float4 v_3565 = tex_0_64.SampleLevel(s0, float2(v_3548, v_3550), 1.0f);
                const float v_3566 = v_3565.x;
                const float v_3567 = v_3565.y;
                const float v_3568 = v_3565.z;
                const float v_3572 = max(asfloat(v_3561), asfloat(v_3562));
                const uint v_3573 = (v_3562 | v_3561);
                const bool v_3574 = (v_3573 == 0u);
                const uint v_3575 = (v_3562 & v_3561);
                const float v_3577 = select(v_3574, asfloat(v_3575), v_3572);
                const float v_3578 = (v_3577 + asfloat(0xbf666666u));
                const float v_3581 = mz(v_3578, asfloat(0x41200000u));
                const float v_3582 = saturate(v_3581);
                v_3584 = v_3582;
                v_3585 = v_3566;
                v_3586 = v_3567;
                v_3587 = asuint(v_3568);
            }
            const float v_3589 = mad(v_3586, v_3552, (-(v_3585)));
            const float v_3594 = max0(v_3589);
            const float v_3602 = min_sz(asfloat(v_3587), v_3594);
            const float v_3605 = mz(v_3602, asfloat(0xbfb8aa3bu));
            const float v_3612 = exp2(v_3605);
            const float v_3616 = (asfloat(cb0_101[68u].y) + v_3612);
            const float v_3619 = mad(asfloat(v_943), asfloat(cb0_101[185u].z), asfloat(cb0_101[185u].w));
            const float v_3620 = saturate(v_3619);
            v_3622 = saturate(v_3616);
            const float v_3623 = (1.0f - v_3616);
            const float v_3624 = saturate(v_3623);
            v_3629 = mul_legacy(v_3253, v_3620);
            const float v_3632 = (asfloat(cb0_101[68u].z) - v_3622);
            v_3637 = mul_legacy(v_3584, v_3624);
            v_3638 = mad(v_3632, v_3584, v_3622);
            if ((cb1_19[3u].w == 0u))
            {
                v_4867 = 1065353216u;
                v_4868 = 1065353216u;
                v_4869 = 1065353216u;
                v_4870 = asuint(v_3629);
                v_4871 = asuint(v_3629);
                v_4872 = asuint(v_3629);
                v_4873 = v_3239;
            }
            else
            {
                const bool v_3641 = (asfloat(cb0_101[160u].z) > v_977);
                if (v_3641)
                {
                    // -------------------------------------------------------------------------
                    // Stage 5: Cascaded Shadow Map Ray-March
                    // -------------------------------------------------------------------------
                    const float v_3643 = (asfloat(v_943) + asfloat(0xc1800000u));
                    const float v_3646 = mz(v_3643, asfloat(0x3d924925u));
                    const float v_3647 = saturate(v_3646);
                    const float v_3663 = mul_legacy(v_670, (-(asfloat(raw1_0.Load(tsrv_bias(1u) + 276u)))));
                    const float v_3668 = mad(v_674, (-(asfloat(raw1_0.Load(tsrv_bias(1u) + 272u)))), v_3663);
                    const float v_3672 = mad(v_678, (-(asfloat(raw1_0.Load(tsrv_bias(1u) + 280u)))), v_3668);
                    const float v_3685 = (v_3672 * v_3672);
                    const float v_3686 = mad(v_3685, asfloat(0xbf32b8b7u), asfloat(0xbf5f66e8u));
                    const float v_3687 = mad(v_3686, v_3672, asfloat(0x3fc90fdbu));
                    const float v_3693 = mz((-(v_3687)), asfloat(0x3ea2f983u));
                    const float v_3694 = (v_3693 + 1.0f);
                    const float v_3695 = saturate(v_3694);
                    const float v_3700 = mul_legacy(v_2518, asfloat(cb1_19[0u].x));
                    const float v_3705 = mul_legacy(v_2518, asfloat(cb1_19[0u].y));
                    const float v_3710 = mul_legacy(v_2518, asfloat(cb1_19[0u].z));
                    const float v_3711 = mad(v_3695, (asfloat(cb0_101[178u].y) + -2.0f), 2.0f);
                    const float v_3713 = mad(asfloat(cb1_19[1u].x), v_2519, v_3700);
                    const float v_3715 = mad(asfloat(cb1_19[1u].y), v_2519, v_3705);
                    const float v_3717 = mad(asfloat(cb1_19[1u].z), v_2519, v_3710);
                    const float v_3751 = mad((-(v_3695)), (asfloat(cb0_101[178u].y) + -2.0f), -1.0f);
                    v_3753 = mad(asfloat(cb1_19[2u].x), v_2520, v_3713);
                    v_3755 = mad(asfloat(cb1_19[2u].y), v_2520, v_3715);
                    v_3757 = mad(asfloat(cb1_19[2u].z), v_2520, v_3717);
                    const float v_3758 = mad(v_3751, v_3647, v_3711);
                    const float v_3759 = round(v_3758);
                    v_3760 = max(1.0f, v_3759);
                    v_3764 = mad(asfloat(cb1_19[9u].x), v_3753, asfloat(cb1_19[13u].x));
                    v_3768 = mad(asfloat(cb1_19[9u].y), v_3755, asfloat(cb1_19[13u].y));
                    v_3772 = mad(asfloat(cb1_19[9u].z), v_3757, asfloat(cb1_19[13u].z));
                    const float v_3774 = abs(v_3764);
                    const float v_3775 = abs(v_3768);
                    v_3784 = max_sz(v_3774, v_3775);
                    if ((cb1_19[28u].y == 0u))
                    {
                        v_3808 = asuint(v_3784);
                    }
                    else
                    {
                        const float v_3787 = (v_3772 + -0.5f);
                        const float v_3788 = abs(v_3787);
                        const float v_3789 = (v_3788 + asfloat(0xbecccccdu));
                        const float v_3794 = max0(v_3789);
                        const float v_3797 = mz(v_3794, asfloat(0x40a00001u));
                        const float v_3805 = max_sz(v_3797, v_3784);
                        v_3808 = asuint(v_3805);
                    }
                    const bool v_3810 = ((0.5f - (asfloat(cb1_19[23u].z) + asfloat(cb1_19[23u].z))) > asfloat(v_3808));
                    if (v_3810)
                    {
                        v_3819 = select((raw0_9.Load(srv_bias(0u) + 1324u) == 1065353216u), 9u, 8u);
                    }
                    else
                    {
                        v_3819 = 8u;
                    }
                    v_3822 = mad(asfloat(cb1_19[10u].x), v_3753, asfloat(cb1_19[14u].x));
                    v_3826 = mad(asfloat(cb1_19[10u].y), v_3755, asfloat(cb1_19[14u].y));
                    v_3830 = mad(asfloat(cb1_19[10u].z), v_3757, asfloat(cb1_19[14u].z));
                    const float v_3832 = abs(v_3822);
                    const float v_3833 = abs(v_3826);
                    v_3842 = max_sz(v_3832, v_3833);
                    if ((cb1_19[28u].y != 0u))
                    {
                        const float v_3845 = (v_3830 + -0.5f);
                        const float v_3846 = abs(v_3845);
                        const float v_3847 = (v_3846 + asfloat(0xbecccccdu));
                        const float v_3852 = max0(v_3847);
                        const float v_3855 = mz(v_3852, asfloat(0x40a00001u));
                        const float v_3863 = max_sz(v_3855, v_3842);
                        v_3866 = asuint(v_3863);
                    }
                    else
                    {
                        v_3866 = asuint(v_3842);
                    }
                    const uint v_3867 = (v_3819 | 2u);
                    const bool v_3869 = ((0.5f - (asfloat(cb1_19[23u].z) + asfloat(cb1_19[23u].z))) > asfloat(v_3866));
                    v_3870 = select(v_3869, v_3867, v_3819);
                    v_3873 = mad(asfloat(cb1_19[11u].x), v_3753, asfloat(cb1_19[15u].x));
                    v_3877 = mad(asfloat(cb1_19[11u].y), v_3755, asfloat(cb1_19[15u].y));
                    v_3881 = mad(asfloat(cb1_19[11u].z), v_3757, asfloat(cb1_19[15u].z));
                    const float v_3883 = abs(v_3873);
                    const float v_3884 = abs(v_3877);
                    v_3893 = max_sz(v_3883, v_3884);
                    if ((cb1_19[28u].y != 0u))
                    {
                        const float v_3896 = (v_3881 + -0.5f);
                        const float v_3897 = abs(v_3896);
                        const float v_3898 = (v_3897 + asfloat(0xbecccccdu));
                        const float v_3903 = max0(v_3898);
                        const float v_3906 = mz(v_3903, asfloat(0x40a00001u));
                        const float v_3914 = max_sz(v_3906, v_3893);
                        v_3917 = asuint(v_3914);
                    }
                    else
                    {
                        v_3917 = asuint(v_3893);
                    }
                    const uint v_3918 = (v_3870 | 4u);
                    const bool v_3920 = ((0.5f - (asfloat(cb1_19[23u].z) + asfloat(cb1_19[23u].z))) > asfloat(v_3917));
                    v_3921 = select(v_3920, v_3918, v_3870);
                    v_3924 = mad(asfloat(cb1_19[12u].y), v_3755, asfloat(cb1_19[16u].y));
                    v_3928 = mad(asfloat(cb1_19[12u].x), v_3753, asfloat(cb1_19[16u].x));
                    v_3932 = mad(asfloat(cb1_19[12u].z), v_3757, asfloat(cb1_19[16u].z));
                    const float v_3934 = abs(v_3928);
                    const float v_3935 = abs(v_3924);
                    v_3944 = max_sz(v_3934, v_3935);
                    if ((cb1_19[28u].y != 0u))
                    {
                        const float v_3947 = (v_3932 + -0.5f);
                        const float v_3948 = abs(v_3947);
                        const float v_3949 = (v_3948 + asfloat(0xbecccccdu));
                        const float v_3954 = max0(v_3949);
                        const float v_3957 = mz(v_3954, asfloat(0x40a00001u));
                        const float v_3965 = max_sz(v_3957, v_3944);
                        v_3968 = asuint(v_3965);
                    }
                    else
                    {
                        v_3968 = asuint(v_3944);
                    }
                    const uint v_3969 = firstbitlow(v_3921);
                    v_3970 = (1u == v_3969);
                    v_3971 = (2u == v_3969);
                    v_3972 = (3u == v_3969);
                    const float v_3973 = float(asint(v_3969));
                    const uint v_3974 = select(v_3970, asuint(v_3826), asuint(v_3768));
                    const uint v_3975 = select(v_3970, asuint(v_3822), asuint(v_3764));
                    const uint v_3976 = select(v_3970, asuint(v_3830), asuint(v_3772));
                    const float v_3977 = (v_3973 + 0.5f);
                    const uint v_3978 = select(v_3971, asuint(v_3877), v_3974);
                    const uint v_3979 = select(v_3971, asuint(v_3873), v_3975);
                    const uint v_3980 = select(v_3971, asuint(v_3881), v_3976);
                    const uint v_3981 = select(v_3972, asuint(v_3924), v_3978);
                    const uint v_3982 = select(v_3972, asuint(v_3928), v_3979);
                    v_3983 = select(v_3972, asuint(v_3932), v_3980);
                    const float v_3985 = (v_3977 + asfloat(v_3981));
                    v_3987 = (asfloat(v_3982) + 0.5f);
                    v_3991 = mz(v_3985, 0.25f);
                    v_3993 = (1.0f < v_3760);
                    if (v_3993)
                    {
                        const float v_3995 = (asfloat(v_943) + v_976);
                        const float v_3996 = mad(asfloat(v_943), v_239, (0.0f - asfloat(cb1_20[12u].x)));
                        const float v_3997 = mad(asfloat(v_943), v_240, (0.0f - asfloat(cb1_20[12u].y)));
                        const float v_3998 = mad(asfloat(v_943), v_241, (0.0f - asfloat(cb1_20[12u].z)));
                        v_3999 = rcp(v_3760);
                        const float v_4000 = mad(v_3995, v_239, (0.0f - asfloat(cb1_20[12u].x)));
                        const float v_4001 = mad(v_3995, v_240, (0.0f - asfloat(cb1_20[12u].y)));
                        const float v_4002 = (asfloat(cb1_20[12u].x) + v_3996);
                        const float v_4003 = mad(v_3995, v_241, (0.0f - asfloat(cb1_20[12u].z)));
                        const float v_4004 = (asfloat(cb1_20[12u].y) + v_3997);
                        const float v_4005 = (asfloat(cb1_20[12u].x) + v_4000);
                        const float v_4006 = (asfloat(cb1_20[12u].y) + v_4001);
                        const float v_4007 = (asfloat(cb1_20[12u].z) + v_4003);
                        const float v_4008 = (asfloat(cb1_20[12u].z) + v_3998);
                        const float v_4013 = mul_legacy(v_645, v_3999);
                        const float v_4017 = mul_legacy(asfloat(cb1_19[0u].x), v_4002);
                        const float v_4020 = mul_legacy(asfloat(cb1_19[0u].y), v_4002);
                        const float v_4023 = mul_legacy(asfloat(cb1_19[0u].z), v_4002);
                        const float v_4027 = mul_legacy(asfloat(cb1_19[0u].x), v_4005);
                        const float v_4030 = mul_legacy(asfloat(cb1_19[0u].y), v_4005);
                        const float v_4033 = mul_legacy(asfloat(cb1_19[0u].z), v_4005);
                        const float v_4034 = mad(asfloat(cb1_19[1u].x), v_4004, v_4017);
                        const float v_4035 = mad(asfloat(cb1_19[1u].y), v_4004, v_4020);
                        const float v_4036 = mad(asfloat(cb1_19[1u].x), v_4006, v_4027);
                        const float v_4037 = mad(asfloat(cb1_19[1u].y), v_4006, v_4030);
                        const float v_4038 = mad(asfloat(cb1_19[1u].z), v_4004, v_4023);
                        const float v_4039 = mad(asfloat(cb1_19[1u].z), v_4006, v_4033);
                        const float v_4040 = mad(asfloat(cb1_19[2u].x), v_4008, v_4034);
                        const float v_4041 = mad(asfloat(cb1_19[2u].x), v_4007, v_4036);
                        const float v_4042 = mad(asfloat(cb1_19[2u].y), v_4008, v_4035);
                        const float v_4043 = mad(asfloat(cb1_19[2u].y), v_4007, v_4037);
                        const float v_4044 = mad(asfloat(cb1_19[2u].z), v_4008, v_4038);
                        const float v_4045 = (v_645 + -1.0f);
                        const float v_4046 = mad(asfloat(cb1_19[2u].z), v_4007, v_4039);
                        v_4047 = (v_4041 - v_4040);
                        v_4049 = (v_4043 - v_4042);
                        v_4051 = (v_4045 + v_3760);
                        v_4053 = (v_4046 - v_4044);
                        v_4054 = mad(v_4013, v_4047, v_4040);
                        v_4056 = mad(v_4013, v_4049, v_4042);
                        const float v_4060 = mul_legacy(v_4051, v_3999);
                        v_4061 = mad(v_4013, v_4053, v_4044);
                        v_4062 = mad(asfloat(cb1_19[9u].x), v_4054, asfloat(cb1_19[13u].x));
                        v_4064 = mad(asfloat(cb1_19[9u].y), v_4056, asfloat(cb1_19[13u].y));
                        v_4066 = mad(v_4060, v_4047, v_4040);
                        v_4067 = mad(v_4060, v_4049, v_4042);
                        v_4068 = mad(v_4060, v_4053, v_4044);
                        v_4069 = mad(asfloat(cb1_19[9u].z), v_4061, asfloat(cb1_19[13u].z));
                        const float v_4071 = abs(v_4062);
                        const float v_4072 = abs(v_4064);
                        v_4081 = max_sz(v_4071, v_4072);
                        if ((cb1_19[28u].y != 0u))
                        {
                            const float v_4084 = (v_4069 + -0.5f);
                            const float v_4085 = abs(v_4084);
                            const float v_4086 = (v_4085 + asfloat(0xbecccccdu));
                            const float v_4091 = max0(v_4086);
                            const float v_4094 = mz(v_4091, asfloat(0x40a00001u));
                            const float v_4102 = max_sz(v_4094, v_4081);
                            v_4105 = asuint(v_4102);
                        }
                        else
                        {
                            v_4105 = asuint(v_4081);
                        }
                        const bool v_4107 = ((0.5f - (asfloat(cb1_19[23u].z) + asfloat(cb1_19[23u].z))) > asfloat(v_4105));
                        if (v_4107)
                        {
                            v_4116 = select((raw0_9.Load(srv_bias(0u) + 1324u) == 1065353216u), 9u, 8u);
                        }
                        else
                        {
                            v_4116 = 8u;
                        }
                        v_4117 = mad(asfloat(cb1_19[10u].x), v_4054, asfloat(cb1_19[14u].x));
                        v_4119 = mad(asfloat(cb1_19[10u].y), v_4056, asfloat(cb1_19[14u].y));
                        v_4121 = mad(asfloat(cb1_19[10u].z), v_4061, asfloat(cb1_19[14u].z));
                        const float v_4123 = abs(v_4117);
                        const float v_4124 = abs(v_4119);
                        v_4133 = max_sz(v_4123, v_4124);
                        if ((cb1_19[28u].y != 0u))
                        {
                            const float v_4136 = (v_4121 + -0.5f);
                            const float v_4137 = abs(v_4136);
                            const float v_4138 = (v_4137 + asfloat(0xbecccccdu));
                            const float v_4143 = max0(v_4138);
                            const float v_4146 = mz(v_4143, asfloat(0x40a00001u));
                            const float v_4154 = max_sz(v_4146, v_4133);
                            v_4157 = asuint(v_4154);
                        }
                        else
                        {
                            v_4157 = asuint(v_4133);
                        }
                        const uint v_4158 = (v_4116 | 2u);
                        const bool v_4160 = ((0.5f - (asfloat(cb1_19[23u].z) + asfloat(cb1_19[23u].z))) > asfloat(v_4157));
                        v_4161 = select(v_4160, v_4158, v_4116);
                        v_4162 = mad(asfloat(cb1_19[11u].x), v_4054, asfloat(cb1_19[15u].x));
                        v_4164 = mad(asfloat(cb1_19[11u].y), v_4056, asfloat(cb1_19[15u].y));
                        v_4166 = mad(asfloat(cb1_19[11u].z), v_4061, asfloat(cb1_19[15u].z));
                        const float v_4168 = abs(v_4162);
                        const float v_4169 = abs(v_4164);
                        v_4178 = max_sz(v_4168, v_4169);
                        if ((cb1_19[28u].y != 0u))
                        {
                            const float v_4181 = (v_4166 + -0.5f);
                            const float v_4182 = abs(v_4181);
                            const float v_4183 = (v_4182 + asfloat(0xbecccccdu));
                            const float v_4188 = max0(v_4183);
                            const float v_4191 = mz(v_4188, asfloat(0x40a00001u));
                            const float v_4199 = max_sz(v_4191, v_4178);
                            v_4202 = asuint(v_4199);
                        }
                        else
                        {
                            v_4202 = asuint(v_4178);
                        }
                        const uint v_4203 = (v_4161 | 4u);
                        const bool v_4205 = ((0.5f - (asfloat(cb1_19[23u].z) + asfloat(cb1_19[23u].z))) > asfloat(v_4202));
                        v_4206 = select(v_4205, v_4203, v_4161);
                        v_4207 = mad(asfloat(cb1_19[12u].x), v_4054, asfloat(cb1_19[16u].x));
                        v_4209 = mad(asfloat(cb1_19[12u].y), v_4056, asfloat(cb1_19[16u].y));
                        v_4211 = mad(asfloat(cb1_19[12u].z), v_4061, asfloat(cb1_19[16u].z));
                        const float v_4213 = abs(v_4207);
                        const float v_4214 = abs(v_4209);
                        v_4223 = max_sz(v_4213, v_4214);
                        if ((cb1_19[28u].y != 0u))
                        {
                            const float v_4226 = (v_4211 + -0.5f);
                            const float v_4227 = abs(v_4226);
                            const float v_4228 = (v_4227 + asfloat(0xbecccccdu));
                            const float v_4233 = max0(v_4228);
                            const float v_4236 = mz(v_4233, asfloat(0x40a00001u));
                            const float v_4244 = max_sz(v_4236, v_4223);
                            v_4247 = asuint(v_4244);
                        }
                        else
                        {
                            v_4247 = asuint(v_4223);
                        }
                        v_4248 = firstbitlow(v_4206);
                        v_4249 = (1u == v_4248);
                        v_4250 = (2u == v_4248);
                        v_4251 = (3u == v_4248);
                        const uint v_4252 = select(v_4249, asuint(v_4119), asuint(v_4064));
                        const uint v_4253 = select(v_4249, asuint(v_4117), asuint(v_4062));
                        const float v_4254 = float(asint(v_4248));
                        const uint v_4255 = select(v_4249, asuint(v_4121), asuint(v_4069));
                        const uint v_4256 = select(v_4250, asuint(v_4164), v_4252);
                        const uint v_4257 = select(v_4250, asuint(v_4162), v_4253);
                        const float v_4258 = (v_4254 + 0.5f);
                        const uint v_4259 = select(v_4250, asuint(v_4166), v_4255);
                        const uint v_4260 = select(v_4251, asuint(v_4209), v_4256);
                        const uint v_4261 = select(v_4251, asuint(v_4207), v_4257);
                        v_4262 = mad(asfloat(cb1_19[9u].x), v_4066, asfloat(cb1_19[13u].x));
                        v_4264 = mad(asfloat(cb1_19[9u].y), v_4067, asfloat(cb1_19[13u].y));
                        v_4267 = (v_4258 + asfloat(v_4260));
                        v_4268 = select(v_4251, asuint(v_4211), v_4259);
                        v_4269 = mad(asfloat(cb1_19[9u].z), v_4068, asfloat(cb1_19[13u].z));
                        v_4272 = (asfloat(v_4261) + 0.5f);
                        const float v_4273 = abs(v_4262);
                        const float v_4274 = abs(v_4264);
                        v_4283 = max_sz(v_4273, v_4274);
                        v_4287 = mz(v_4267, 0.25f);
                        if ((cb1_19[28u].y != 0u))
                        {
                            const float v_4289 = (v_4269 + -0.5f);
                            const float v_4290 = abs(v_4289);
                            const float v_4291 = (v_4290 + asfloat(0xbecccccdu));
                            const float v_4296 = max0(v_4291);
                            const float v_4299 = mz(v_4296, asfloat(0x40a00001u));
                            const float v_4307 = max_sz(v_4299, v_4283);
                            v_4309 = v_4307;
                        }
                        else
                        {
                            v_4309 = v_4283;
                        }
                        const bool v_4310 = ((0.5f - (asfloat(cb1_19[23u].z) + asfloat(cb1_19[23u].z))) > v_4309);
                        if (v_4310)
                        {
                            v_4319 = select((raw0_9.Load(srv_bias(0u) + 1324u) == 1065353216u), 9u, 8u);
                        }
                        else
                        {
                            v_4319 = 8u;
                        }
                        v_4320 = mad(asfloat(cb1_19[10u].x), v_4066, asfloat(cb1_19[14u].x));
                        v_4322 = mad(asfloat(cb1_19[10u].y), v_4067, asfloat(cb1_19[14u].y));
                        v_4324 = mad(asfloat(cb1_19[10u].z), v_4068, asfloat(cb1_19[14u].z));
                        const float v_4326 = abs(v_4320);
                        const float v_4327 = abs(v_4322);
                        v_4336 = max_sz(v_4326, v_4327);
                        if ((cb1_19[28u].y != 0u))
                        {
                            const float v_4339 = (v_4324 + -0.5f);
                            const float v_4340 = abs(v_4339);
                            const float v_4341 = (v_4340 + asfloat(0xbecccccdu));
                            const float v_4346 = max0(v_4341);
                            const float v_4349 = mz(v_4346, asfloat(0x40a00001u));
                            const float v_4357 = max_sz(v_4349, v_4336);
                            v_4359 = v_4357;
                        }
                        else
                        {
                            v_4359 = v_4336;
                        }
                        const bool v_4360 = ((0.5f - (asfloat(cb1_19[23u].z) + asfloat(cb1_19[23u].z))) > v_4359);
                        const uint v_4361 = (v_4319 | 2u);
                        v_4362 = select(v_4360, v_4361, v_4319);
                        v_4363 = mad(asfloat(cb1_19[11u].x), v_4066, asfloat(cb1_19[15u].x));
                        v_4365 = mad(asfloat(cb1_19[11u].y), v_4067, asfloat(cb1_19[15u].y));
                        v_4367 = mad(asfloat(cb1_19[11u].z), v_4068, asfloat(cb1_19[15u].z));
                        const float v_4369 = abs(v_4363);
                        const float v_4370 = abs(v_4365);
                        v_4379 = max_sz(v_4369, v_4370);
                        if ((cb1_19[28u].y != 0u))
                        {
                            const float v_4382 = (v_4367 + -0.5f);
                            const float v_4383 = abs(v_4382);
                            const float v_4384 = (v_4383 + asfloat(0xbecccccdu));
                            const float v_4389 = max0(v_4384);
                            const float v_4392 = mz(v_4389, asfloat(0x40a00001u));
                            const float v_4400 = max_sz(v_4392, v_4379);
                            v_4403 = asuint(v_4400);
                        }
                        else
                        {
                            v_4403 = asuint(v_4379);
                        }
                        const uint v_4404 = (v_4362 | 4u);
                        const bool v_4406 = ((0.5f - (asfloat(cb1_19[23u].z) + asfloat(cb1_19[23u].z))) > asfloat(v_4403));
                        const bool v_4408 = (1.0f < asfloat(v_4268));
                        const uint v_4409 = select(v_4406, v_4404, v_4362);
                        const bool v_4410 = (0.0f > asfloat(v_4268));
                        v_4411 = firstbitlow(v_4409);
                        const bool v_4412 = (1u == v_4411);
                        const bool v_4413 = (2u == v_4411);
                        const bool v_4414 = (3u == v_4411);
                        const uint v_4415 = select(v_4412, asuint(v_4322), asuint(v_4264));
                        const uint v_4416 = select(v_4412, asuint(v_4320), asuint(v_4262));
                        const float v_4417 = float(asint(v_4411));
                        const float v_4418 = mad(asfloat(cb1_19[12u].y), v_4067, asfloat(cb1_19[16u].y));
                        const uint v_4420 = select(v_4412, asuint(v_4324), asuint(v_4269));
                        const uint v_4421 = select(v_4413, asuint(v_4365), v_4415);
                        const float v_4422 = mad(asfloat(cb1_19[12u].x), v_4066, asfloat(cb1_19[16u].x));
                        const uint v_4424 = select(v_4413, asuint(v_4363), v_4416);
                        const float v_4425 = (v_4417 + 0.5f);
                        const uint v_4426 = select(v_4413, asuint(v_4367), v_4420);
                        const uint v_4427 = select(v_4414, asuint(v_4418), v_4421);
                        const float v_4428 = mad(asfloat(cb1_19[12u].z), v_4068, asfloat(cb1_19[16u].z));
                        const uint v_4430 = select(v_4414, asuint(v_4422), v_4424);
                        v_4432 = (v_4425 + asfloat(v_4427));
                        v_4433 = select(v_4414, asuint(v_4428), v_4426);
                        v_4435 = (asfloat(v_4430) + 0.5f);
                        v_4438 = mz(v_4432, 0.25f);
                        const bool v_4439 = bool_or(v_4410, v_4408);
                        const uint v_4441 = select(v_4249, v_4157, v_4105);
                        const uint v_4442 = select(v_4250, v_4202, v_4441);
                        const uint v_4443 = select(v_4251, v_4247, v_4442);
                        const uint v_4444 = select(v_4439, v_4430, v_4443);
                        const float v_4446 = abs(asfloat(v_4444));
                        const bool v_4447 = (v_4446 <= 0.5f);
                        const bool v_4448 = (!(v_4439));
                        const bool v_4449 = bool_and(v_4448, v_4447);
                        const bool v_4450 = bool_and((!(v_4439)), v_4449);
                        if (v_4450)
                        {
                            const float4 v_4454 = tex_0_50.SampleLevel(s6, float2(v_3987, v_3991), 0.0f);
                            const float v_4455 = v_4454.x;
                            const bool v_4457 = (v_4455 < asfloat(v_3983));
                            if (v_4457)
                            {
                                const float4 v_4459 = tex_0_42.SampleLevel(s0, float2(v_3987, v_3991), 0.0f);
                                const float v_4460 = v_4459.x;
                                const float v_4461 = v_4459.y;
                                const float v_4462 = v_4459.z;
                                v_4464 = v_4460;
                                v_4465 = v_4461;
                                v_4466 = v_4462;
                            }
                            else
                            {
                                v_4464 = 1.0f;
                                v_4465 = 1.0f;
                                v_4466 = 1.0f;
                            }
                            v_4467 = (v_3760 + -1.0f);
                            v_4469 = (1.0f < v_4467);
                            const float4 v_4472 = float4(tex_0_20.SampleCmpLevelZero(s7, float2(v_4272, v_4287), asfloat(v_4268)), 0.0f, 0.0f, 0.0f);
                            v_4473 = v_4472.x;
                            v_4475 = (v_4248 == v_4411);
                            if (v_4475)
                            {
                                if (v_4469)
                                {
                                    v_4477 = 0u;
                                    v_4478 = 1.0f;
                                    v_4479 = v_4473;
                                    v_4480 = v_3239;
                                    [loop]
                                    for (;;)
                                    {
                                        const float v_4481 = rcp(v_4467);
                                        const float v_4482 = (v_4432 - v_4267);
                                        const float v_4483 = (v_4435 - v_4272);
                                        const float v_4485 = (asfloat(v_4433) - asfloat(v_4268));
                                        const float v_4489 = mz(v_4482, 0.25f);
                                        const float v_4494 = mul_legacy(v_4478, v_4481);
                                        v_4495 = (v_4478 + 1.0f);
                                        const float v_4497 = mad(v_4494, v_4483, v_4272);
                                        const float v_4499 = mad(v_4489, v_4494, v_4287);
                                        const float v_4501 = mad(v_4494, v_4485, asfloat(v_4268));
                                        const float4 v_4502 = float4(tex_0_20.SampleCmpLevelZero(s7, float2(v_4497, v_4499), v_4501), 0.0f, 0.0f, 0.0f);
                                        const float v_4503 = v_4502.x;
                                        v_4504 = (v_4479 + v_4503);
                                        const bool v_4506 = (v_4495 >= v_4467);
                                        const bool v_4507 = (v_4477 >= 4095u);
                                        v_4508 = bool_or(v_4507, v_4480);
                                        const bool v_4509 = bool_or(v_4507, v_4506);
                                        if (v_4509)
                                        {
                                            v__pre_phi16 = asfloat(v_4433);
                                            v_4513 = asuint(v_4499);
                                            v_4514 = asuint(v_4497);
                                            v_4515 = asuint(v_4485);
                                            v_4516 = asuint(v_4495);
                                            v_4517 = asuint(v_4504);
                                            v_4518 = v_4508;
                                            break;
                                        }
                                        else
                                        {
                                            const uint v_4511 = (v_4477 + 1u);
                                            v_4477 = v_4511;
                                            v_4478 = v_4495;
                                            v_4479 = v_4504;
                                            v_4480 = v_4508;
                                            continue;
                                        }
                                    }
                                }
                                else
                                {
                                    v__pre_phi16 = asfloat(v_4433);
                                    v_4513 = cb1_19[13u].y;
                                    v_4514 = cb1_19[13u].z;
                                    v_4515 = asuint(v_4051);
                                    v_4516 = asuint(v_4047);
                                    v_4517 = asuint(v_4473);
                                    v_4518 = v_3239;
                                }
                                const float4 v_4519 = float4(tex_0_20.SampleCmpLevelZero(s7, float2(v_4435, v_4438), v__pre_phi16), 0.0f, 0.0f, 0.0f);
                                const float v_4520 = v_4519.x;
                                const float v_4522 = (asfloat(v_4517) + v_4520);
                                v_4525 = asuint(v_4522);
                                v_4526 = v_4513;
                                v_4527 = v_4514;
                                v_4528 = v_4515;
                                v_4529 = v_4516;
                                v_4530 = v_4517;
                                v_4531 = v_4518;
                            }
                            else
                            {
                                v_4525 = cb1_19[13u].x;
                                v_4526 = cb1_19[13u].y;
                                v_4527 = cb1_19[13u].z;
                                v_4528 = asuint(v_4051);
                                v_4529 = asuint(v_4047);
                                v_4530 = asuint(v_4473);
                                v_4531 = v_3239;
                            }
                            if (v_4475)
                            {
                                v_4761 = v_4525;
                                v_4762 = v_4530;
                                v_4763 = v_3983;
                                v_4764 = v_4531;
                            }
                            else
                            {
                                if (v_4469)
                                {
                                    v_4534 = 0u;
                                    v_4535 = v_4530;
                                    v_4536 = 1.0f;
                                    v_4537 = v_4531;
                                    [loop]
                                    for (;;)
                                    {
                                        const float v_4539 = (asfloat(v_4528) - v_645);
                                        const float v_4540 = rcp(v_4467);
                                        const float v_4544 = mul_legacy(v_3999, v_4539);
                                        const float v_4549 = mul_legacy(v_4536, v_4540);
                                        const float v_4555 = mul_legacy(asfloat(v_4529), v_4544);
                                        const float v_4559 = mul_legacy(v_4049, v_4544);
                                        const float v_4563 = mul_legacy(v_4053, v_4544);
                                        v_4564 = mad(v_4549, v_4555, v_4054);
                                        v_4565 = mad(v_4549, v_4559, v_4056);
                                        v_4566 = mad(v_4549, v_4563, v_4061);
                                        v_4568 = mad(asfloat(cb1_19[9u].x), v_4564, asfloat(v_4525));
                                        v_4571 = mad(asfloat(cb1_19[9u].y), v_4565, asfloat(v_4526));
                                        v_4574 = mad(asfloat(cb1_19[9u].z), v_4566, asfloat(v_4527));
                                        const float v_4576 = abs(v_4568);
                                        const float v_4577 = abs(v_4571);
                                        v_4586 = max_sz(v_4576, v_4577);
                                        if ((cb1_19[28u].y != 0u))
                                        {
                                            const float v_4589 = (v_4574 + -0.5f);
                                            const float v_4590 = abs(v_4589);
                                            const float v_4591 = (v_4590 + asfloat(0xbecccccdu));
                                            const float v_4596 = max0(v_4591);
                                            const float v_4599 = mz(v_4596, asfloat(0x40a00001u));
                                            const float v_4607 = max_sz(v_4599, v_4586);
                                            v_4609 = v_4607;
                                        }
                                        else
                                        {
                                            v_4609 = v_4586;
                                        }
                                        const bool v_4610 = ((0.5f - (asfloat(cb1_19[23u].z) + asfloat(cb1_19[23u].z))) > v_4609);
                                        if (v_4610)
                                        {
                                            v_4619 = select((raw0_9.Load(srv_bias(0u) + 1324u) == 1065353216u), 9u, 8u);
                                        }
                                        else
                                        {
                                            v_4619 = 8u;
                                        }
                                        v_4620 = mad(asfloat(cb1_19[10u].x), v_4564, asfloat(cb1_19[14u].x));
                                        v_4622 = mad(asfloat(cb1_19[10u].y), v_4565, asfloat(cb1_19[14u].y));
                                        v_4624 = mad(asfloat(cb1_19[10u].z), v_4566, asfloat(cb1_19[14u].z));
                                        const float v_4626 = abs(v_4620);
                                        const float v_4627 = abs(v_4622);
                                        v_4636 = max_sz(v_4626, v_4627);
                                        if ((cb1_19[28u].y != 0u))
                                        {
                                            const float v_4639 = (v_4624 + -0.5f);
                                            const float v_4640 = abs(v_4639);
                                            const float v_4641 = (v_4640 + asfloat(0xbecccccdu));
                                            const float v_4646 = max0(v_4641);
                                            const float v_4649 = mz(v_4646, asfloat(0x40a00001u));
                                            const float v_4657 = max_sz(v_4649, v_4636);
                                            v_4659 = v_4657;
                                        }
                                        else
                                        {
                                            v_4659 = v_4636;
                                        }
                                        const uint v_4660 = (v_4619 | 2u);
                                        const bool v_4661 = ((0.5f - (asfloat(cb1_19[23u].z) + asfloat(cb1_19[23u].z))) > v_4659);
                                        v_4662 = select(v_4661, v_4660, v_4619);
                                        v_4663 = mad(asfloat(cb1_19[11u].x), v_4564, asfloat(cb1_19[15u].x));
                                        v_4665 = mad(asfloat(cb1_19[11u].y), v_4565, asfloat(cb1_19[15u].y));
                                        v_4667 = mad(asfloat(cb1_19[11u].z), v_4566, asfloat(cb1_19[15u].z));
                                        const float v_4669 = abs(v_4663);
                                        const float v_4670 = abs(v_4665);
                                        v_4679 = max_sz(v_4669, v_4670);
                                        if ((cb1_19[28u].y != 0u))
                                        {
                                            const float v_4682 = (v_4667 + -0.5f);
                                            const float v_4683 = abs(v_4682);
                                            const float v_4684 = (v_4683 + asfloat(0xbecccccdu));
                                            const float v_4689 = max0(v_4684);
                                            const float v_4692 = mz(v_4689, asfloat(0x40a00001u));
                                            const float v_4700 = max_sz(v_4692, v_4679);
                                            v_4703 = asuint(v_4700);
                                        }
                                        else
                                        {
                                            v_4703 = asuint(v_4679);
                                        }
                                        const uint v_4704 = (v_4662 | 4u);
                                        const bool v_4706 = ((0.5f - (asfloat(cb1_19[23u].z) + asfloat(cb1_19[23u].z))) > asfloat(v_4703));
                                        const uint v_4707 = select(v_4706, v_4704, v_4662);
                                        v_4708 = (v_4536 + 1.0f);
                                        const uint v_4709 = firstbitlow(v_4707);
                                        const bool v_4710 = (1u == v_4709);
                                        const bool v_4711 = (2u == v_4709);
                                        const bool v_4712 = (3u == v_4709);
                                        const uint v_4713 = select(v_4710, asuint(v_4622), asuint(v_4571));
                                        const uint v_4714 = select(v_4710, asuint(v_4620), asuint(v_4568));
                                        const float v_4715 = float(asint(v_4709));
                                        const float v_4716 = mad(asfloat(cb1_19[12u].y), v_4565, asfloat(cb1_19[16u].y));
                                        const uint v_4718 = select(v_4710, asuint(v_4624), asuint(v_4574));
                                        const uint v_4719 = select(v_4711, asuint(v_4665), v_4713);
                                        const float v_4720 = mad(asfloat(cb1_19[12u].x), v_4564, asfloat(cb1_19[16u].x));
                                        const uint v_4722 = select(v_4711, asuint(v_4663), v_4714);
                                        const float v_4723 = (v_4715 + 0.5f);
                                        const uint v_4724 = select(v_4711, asuint(v_4667), v_4718);
                                        const uint v_4725 = select(v_4712, asuint(v_4716), v_4719);
                                        const float v_4726 = mad(asfloat(cb1_19[12u].z), v_4566, asfloat(cb1_19[16u].z));
                                        const uint v_4728 = select(v_4712, asuint(v_4720), v_4722);
                                        const float v_4730 = (v_4723 + asfloat(v_4725));
                                        const uint v_4731 = select(v_4712, asuint(v_4726), v_4724);
                                        const float v_4733 = (asfloat(v_4728) + 0.5f);
                                        const float v_4736 = mz(v_4730, 0.25f);
                                        const float4 v_4738 = float4(tex_0_20.SampleCmpLevelZero(s7, float2(v_4733, v_4736), asfloat(v_4731)), 0.0f, 0.0f, 0.0f);
                                        const float v_4739 = v_4738.x;
                                        v_4742 = (asfloat(v_4535) + v_4739);
                                        const bool v_4744 = (v_4708 >= v_4467);
                                        const bool v_4745 = (v_4534 >= 4095u);
                                        v_4746 = bool_or(v_4745, v_4537);
                                        const bool v_4747 = bool_or(v_4745, v_4744);
                                        if (v_4747)
                                        {
                                            v_4751 = asuint(v_4742);
                                            v_4752 = asuint(v_4739);
                                            v_4753 = v_4746;
                                            break;
                                        }
                                        else
                                        {
                                            const uint v_4749 = (v_4534 + 1u);
                                            v_4534 = v_4749;
                                            v_4535 = asuint(v_4742);
                                            v_4536 = v_4708;
                                            v_4537 = v_4746;
                                            continue;
                                        }
                                    }
                                }
                                else
                                {
                                    v_4751 = v_4530;
                                    v_4752 = v_3983;
                                    v_4753 = v_4531;
                                }
                                const float4 v_4755 = float4(tex_0_20.SampleCmpLevelZero(s7, float2(v_4435, v_4438), asfloat(v_4433)), 0.0f, 0.0f, 0.0f);
                                const float v_4756 = v_4755.x;
                                const float v_4758 = (asfloat(v_4751) + v_4756);
                                v_4761 = asuint(v_4758);
                                v_4762 = v_4751;
                                v_4763 = v_4752;
                                v_4764 = v_4753;
                            }
                            const float v_4769 = mul_legacy(v_3999, asfloat(v_4761));
                            const float v_4774 = mul_legacy(v_4464, v_4769);
                            const float v_4779 = mul_legacy(v_4465, v_4769);
                            const float v_4784 = mul_legacy(v_4466, v_4769);
                            v_4787 = asuint(v_4774);
                            v_4788 = asuint(v_4779);
                            v_4789 = asuint(v_4784);
                            v_4790 = asuint(v_4779);
                            v_4791 = asuint(v_4774);
                            v_4792 = asuint(v_4784);
                            v_4793 = v_4528;
                            v_4794 = asuint(v_4049);
                            v_4795 = asuint(v_4054);
                            v_4796 = v_4762;
                            v_4797 = asuint(v_4467);
                            v_4798 = v_4763;
                            v_4799 = v_4764;
                        }
                        else
                        {
                            v_4787 = asuint(v_3253);
                            v_4788 = asuint(v_3253);
                            v_4789 = asuint(v_3253);
                            v_4790 = asuint(v_3253);
                            v_4791 = asuint(v_3253);
                            v_4792 = asuint(v_3253);
                            v_4793 = asuint(v_4051);
                            v_4794 = asuint(v_4049);
                            v_4795 = asuint(v_4054);
                            v_4796 = asuint(v_3991);
                            v_4797 = asuint(v_3987);
                            v_4798 = v_3983;
                            v_4799 = v_3239;
                        }
                    }
                    else
                    {
                        v_4787 = v_3808;
                        v_4788 = v_3980;
                        v_4789 = v_3982;
                        v_4790 = asuint(v_3760);
                        v_4791 = cb1_19[13u].x;
                        v_4792 = cb1_19[13u].y;
                        v_4793 = v_3866;
                        v_4794 = v_3968;
                        v_4795 = v_3917;
                        v_4796 = asuint(v_3991);
                        v_4797 = asuint(v_3987);
                        v_4798 = v_3983;
                        v_4799 = v_3239;
                    }
                    if (v_3993)
                    {
                        v_4867 = v_4787;
                        v_4868 = v_4788;
                        v_4869 = v_4789;
                        v_4870 = v_4790;
                        v_4871 = v_4791;
                        v_4872 = v_4792;
                        v_4873 = v_4799;
                    }
                    else
                    {
                        const bool v_4802 = (0.0f > asfloat(v_4798));
                        const bool v_4803 = (1.0f < asfloat(v_4798));
                        const bool v_4804 = bool_or(v_4803, v_4802);
                        const uint v_4806 = select(v_3970, v_4793, v_4787);
                        const uint v_4807 = select(v_3971, v_4795, v_4806);
                        const uint v_4808 = select(v_3972, v_4794, v_4807);
                        const uint v_4809 = select(v_4804, v_4787, v_4808);
                        const float v_4811 = abs(asfloat(v_4809));
                        const bool v_4812 = (v_4811 <= 0.5f);
                        const bool v_4813 = (!(v_4804));
                        const bool v_4814 = bool_and(v_4813, v_4812);
                        const bool v_4815 = bool_and((!(v_4804)), v_4814);
                        if (v_4815)
                        {
                            const float4 v_4821 = tex_0_67.SampleLevel(s6, float2(asfloat(v_4797), asfloat(v_4796)), 0.0f);
                            v_4822 = v_4821.x;
                            const float v_4823 = v_4821.y;
                            const bool v_4824 = (asfloat(v_4798) <= v_4823);
                            if (v_4824)
                            {
                                const float4 v_4826 = tex_0_50.SampleLevel(s6, float2(asfloat(v_4797), asfloat(v_4796)), 0.0f);
                                const float v_4827 = v_4826.x;
                                const bool v_4828 = (v_4827 < asfloat(v_4798));
                                if (v_4828)
                                {
                                    const float4 v_4830 = tex_0_42.SampleLevel(s0, float2(asfloat(v_4797), asfloat(v_4796)), 0.0f);
                                    const float v_4831 = v_4830.x;
                                    const float v_4833 = v_4830.y;
                                    const float v_4835 = v_4830.z;
                                    v_4838 = asuint(v_4831);
                                    v_4839 = asuint(v_4833);
                                    v_4840 = asuint(v_4835);
                                }
                                else
                                {
                                    v_4838 = 1065353216u;
                                    v_4839 = 1065353216u;
                                    v_4840 = 1065353216u;
                                }
                                const bool v_4841 = (asfloat(v_4798) >= v_4822);
                                if (v_4841)
                                {
                                    const float4 v_4845 = float4(tex_0_20.SampleCmpLevelZero(s7, float2(asfloat(v_4797), asfloat(v_4796)), asfloat(v_4798)), 0.0f, 0.0f, 0.0f);
                                    const float v_4846 = v_4845.x;
                                    const float v_4852 = mul_legacy(asfloat(v_4838), v_4846);
                                    const float v_4858 = mul_legacy(asfloat(v_4839), v_4846);
                                    const float v_4864 = mul_legacy(asfloat(v_4840), v_4846);
                                    v_4867 = asuint(v_4852);
                                    v_4868 = asuint(v_4858);
                                    v_4869 = asuint(v_4864);
                                    v_4870 = asuint(v_4858);
                                    v_4871 = asuint(v_4852);
                                    v_4872 = asuint(v_4864);
                                    v_4873 = v_4799;
                                }
                                else
                                {
                                    v_4867 = v_4838;
                                    v_4868 = v_4839;
                                    v_4869 = v_4840;
                                    v_4870 = v_4839;
                                    v_4871 = v_4838;
                                    v_4872 = v_4840;
                                    v_4873 = v_4799;
                                }
                            }
                            else
                            {
                                v_4867 = 0u;
                                v_4868 = 0u;
                                v_4869 = 0u;
                                v_4870 = 0u;
                                v_4871 = 0u;
                                v_4872 = 0u;
                                v_4873 = v_4799;
                            }
                        }
                        else
                        {
                            v_4867 = asuint(v_3253);
                            v_4868 = asuint(v_3253);
                            v_4869 = asuint(v_3253);
                            v_4870 = asuint(v_3253);
                            v_4871 = asuint(v_3253);
                            v_4872 = asuint(v_3253);
                            v_4873 = v_4799;
                        }
                    }
                }
                else
                {
                    v_4867 = 1065353216u;
                    v_4868 = 1065353216u;
                    v_4869 = 1065353216u;
                    v_4870 = asuint(v_3253);
                    v_4871 = asuint(v_3253);
                    v_4872 = asuint(v_3253);
                    v_4873 = v_3239;
                }
            }
            // Cloud sun-shadow transmittance march (disjointed before atmosphere gather to minimize VGPR pressure)
            v_6201 = 1.0f;
            v_6202 = 1.0f;
            v_6203 = 1.0f;
            v_6204 = false;
            if (0.0f < asfloat(v_2177))
            {
                const float v_5476 = max_sz(asfloat(v_955), asfloat(v_956));
                const float v_5484 = max_sz(v_5476, asfloat(v_957));
                const float v_5488 = mz((-(v_977)), asfloat(0x3951b717u));
                const float v_5489 = (v_5488 + 1.0f);
                const float v_5490 = saturate(v_5489);
                const float v_5491 = sqrt(v_5484);
                const float v_5494 = mz(v_5490, asfloat(0x41000000u));
                const float v_5499 = mul_legacy(v_5491, v_5494);
                const float v_5500 = max(4.0f, v_5499);
                v_5501 = asuint(int(v_5500));
                const bool v_5502 = (asint(0u) < asint(v_5501));
                if (v_5502)
                {
                    v_5517 = 0u;
                    v_5518 = 0u;
                    v_5519 = 1.0f;
                    v_5520 = 1.0f;
                    v_5521 = 1.0f;
                    v_5522 = 0.0f;
                    v_5523 = v_4873;
                    [loop]
                    for (;;)
                    {
                        const float v_5524 = float(asint(v_5518));
                        const float v_5525 = (v_5524 + 0.5f);
                        const float v_5526 = float(asint(v_5501));
                        const float v_5527 = rcp(v_5526);
                        const float v_5530 = mz(v_5525, v_5527);
                        const float v_5531 = (v_5530 * v_5530);
                        v_5534 = mz(v_5531, asfloat(0x43fa0000u));
                        v_5536 = mad(asfloat(cb0_101[74u].y), v_5534, v_985);
                        v_5538 = mad(asfloat(cb0_101[74u].x), v_5534, v_986);
                        const float v_5539 = (v_5536 - asfloat(raw0_8.Load(srv_bias(1u) + 604u)));
                        const float v_5540 = (v_5538 - asfloat(raw0_8.Load(srv_bias(1u) + 600u)));
                        const float v_5541 = (v_5539 * v_5539);
                        v_5543 = mad(asfloat(cb0_101[74u].z), v_5534, v_987);
                        const float v_5544 = mad(v_5540, v_5540, v_5541);
                        const float v_5545 = (asfloat(cb0_101[145u].z) + v_5543);
                        const float v_5546 = mad(v_5545, v_5545, v_5544);
                        const float v_5547 = sqrt(v_5546);
                        const float v_5548 = (v_5547 - asfloat(cb0_101[145u].z));
                        const float v_5549 = (v_5548 - asfloat(cb0_101[62u].x));
                        const float v_5553 = mul_legacy(asfloat(cb0_101[62u].z), v_5549);
                        v_5554 = saturate(v_5553);
                        const bool v_5555 = (0.0f < v_5554);
                        const bool v_5556 = (1.0f > v_5554);
                        const bool v_5557 = bool_and(v_5556, v_5555);
                        if ((!(v_5557)))
                        {
                            v_6146 = 0u;
                            v_6147 = 0u;
                            v_6148 = 0u;
                        }
                        else
                        {
                            const float v_5563 = mad(asfloat(cb0_101[63u].x), v_5538, 0.5f);
                            const float v_5564 = mad(asfloat(cb0_101[63u].x), v_5536, 0.5f);
                            const float4 v_5567 = tex_0_26.SampleLevel(s2, float3(v_5563, v_5564, v_5554), 0.0f);
                            v_5568 = v_5567.x;
                            v_5569 = v_5567.y;
                            v_5570 = v_5567.z;
                            v_5571 = v_5567.w;
                            const bool v_5572 = (0.0f < v_5569);
                            const bool v_5573 = (0.0f < v_5568);
                            const bool v_5574 = (0.0f < v_5570);
                            const bool v_5575 = (0.0f < v_5571);
                            const bool v_5576 = bool_or(v_5573, v_5572);
                            const bool v_5577 = bool_or(v_5574, v_5576);
                            const bool v_5578 = bool_or(v_5575, v_5577);
                            if ((!(v_5578)))
                            {
                                v_6119 = 0u;
                            }
                            else
                            {
                                const float v_5593 = mad(asfloat(cb0_101[150u].x), v_5538, asfloat(cb0_101[123u].x));
                                const float v_5595 = mad(asfloat(cb0_101[150u].x), v_5536, asfloat(cb0_101[123u].y));
                                const float v_5598 = mad(asfloat(cb0_101[150u].y), v_5538, asfloat(cb0_101[124u].x));
                                const float v_5600 = mad(asfloat(cb0_101[150u].x), v_5543, asfloat(cb0_101[123u].z));
                                const float v_5602 = mad(asfloat(cb0_101[150u].y), v_5536, asfloat(cb0_101[124u].y));
                                const float v_5604 = mad(asfloat(cb0_101[150u].y), v_5543, asfloat(cb0_101[124u].z));
                                const float4 v_5607 = tex_0_24.SampleLevel(s4, float3(v_5593, v_5595, v_5600), 2.0f);
                                const float v_5608 = v_5607.x;
                                const float v_5609 = v_5607.y;
                                const float4 v_5610 = tex_0_24.SampleLevel(s4, float3(v_5598, v_5602, v_5604), 2.0f);
                                const float v_5611 = v_5610.x;
                                const float v_5612 = v_5610.y;
                                const float v_5613 = (v_5554 * 32.0f);
                                const float v_5614 = saturate(v_5613);
                                v_5619 = mul_legacy(v_5568, v_5614);
                                v_5623 = mul_legacy(v_5569, v_5614);
                                v_5627 = mul_legacy(v_5570, v_5614);
                                v_5631 = mul_legacy(v_5571, v_5614);
                                v_5632 = mad(v_5608, 2.0f, -1.0f);
                                v_5633 = mad(v_5609, 2.0f, -1.0f);
                                v_5634 = mad(v_5612, 2.0f, -1.0f);
                                v_5635 = mad(v_5611, 2.0f, -1.0f);
                                const bool v_5636 = (0.0f < v_5619);
                                const bool v_5637 = (!(v_5636));
                                if (v_5637)
                                {
                                    v_5753 = 0u;
                                }
                                else
                                {
                                    v_5753 = asuint(max0(eval_cloud_shadow_layer(186u, v_5619, v_5554, v_5632, v_5635, v_5633, v_5634)));
                                }
                                const bool v_5754 = (0.0f < v_5623);
                                const bool v_5755 = (!(v_5754));
                                if (v_5755)
                                {
                                    v_5875 = v_5753;
                                }
                                else
                                {
                                    v_5875 = asuint(max_sz(asfloat(v_5753), eval_cloud_shadow_layer(193u, v_5623, v_5554, v_5632, v_5635, v_5633, v_5634)));
                                }
                                const bool v_5876 = (0.0f < v_5627);
                                const bool v_5877 = (!(v_5876));
                                if (v_5877)
                                {
                                    v_5997 = v_5875;
                                }
                                else
                                {
                                    v_5997 = asuint(max_sz(asfloat(v_5875), eval_cloud_shadow_layer(200u, v_5627, v_5554, v_5632, v_5635, v_5633, v_5634)));
                                }
                                const bool v_5998 = (0.0f < v_5631);
                                const bool v_5999 = (!(v_5998));
                                if (v_5999)
                                {
                                    v_6119 = v_5997;
                                }
                                else
                                {
                                    v_6119 = asuint(max_sz(asfloat(v_5997), eval_cloud_shadow_layer(207u, v_5631, v_5554, v_5632, v_5635, v_5633, v_5634)));
                                }
                            }
                            const float v_6121 = saturate(asfloat(v_6119));
                            const float v_6131 = mul_legacy(v_6121, asfloat(cb0_101[59u].x));
                            const float v_6137 = mul_legacy(v_6121, asfloat(cb0_101[59u].y));
                            const float v_6143 = mul_legacy(v_6121, asfloat(cb0_101[59u].z));
                            v_6146 = asuint(v_6143);
                            v_6147 = asuint(v_6137);
                            v_6148 = asuint(v_6131);
                        }
                        const float v_6149 = (v_5534 - v_5522);
                        const float v_6152 = mz(v_6149, asfloat(0xbfb8aa3bu));
                        const float v_6158 = mul_legacy(v_6152, asfloat(v_6148));
                        const float v_6163 = mul_legacy(v_6152, asfloat(v_6147));
                        const float v_6168 = mul_legacy(v_6152, asfloat(v_6146));
                        const float v_6169 = exp2(v_6158);
                        const float v_6170 = exp2(v_6163);
                        const float v_6171 = exp2(v_6168);
                        v_6176 = mul_legacy(v_5521, v_6169);
                        v_6181 = mul_legacy(v_5520, v_6170);
                        const bool v_6182 = (0.0f == v_6176);
                        v_6187 = mul_legacy(v_5519, v_6171);
                        const bool v_6188 = (0.0f == v_6181);
                        const bool v_6189 = (0.0f == v_6187);
                        const bool v_6190 = bool_or(v_6182, v_6188);
                        const bool v_6191 = bool_or(v_6189, v_6190);
                        const bool v_6192 = (v_5517 >= 4095u);
                        v_6193 = bool_or(v_6192, v_5523);
                        const bool v_6194 = bool_or(v_6192, v_6191);
                        if (v_6194)
                        {
                            v_6201 = v_6187;
                            v_6202 = v_6181;
                            v_6203 = v_6176;
                            v_6204 = v_6193;
                            break;
                        }
                        else
                        {
                            v_6196 = (v_5518 + 1u);
                            const bool v_6197 = (asint(v_6196) >= asint(v_5501));
                            if (v_6197)
                            {
                                v_6201 = v_6187;
                                v_6202 = v_6181;
                                v_6203 = v_6176;
                                v_6204 = v_6193;
                                break;
                            }
                            else
                            {
                                const uint v_6199 = (v_5517 + 1u);
                                v_5517 = v_6199;
                                v_5518 = v_6196;
                                v_5519 = v_6187;
                                v_5520 = v_6181;
                                v_5521 = v_6176;
                                v_5522 = v_5534;
                                v_5523 = v_6193;
                                continue;
                            }
                        }
                    }
                }
                else
                {
                    v_6201 = 1.0f;
                    v_6202 = 1.0f;
                    v_6203 = 1.0f;
                    v_6204 = v_4873;
                }
            }
            // -------------------------------------------------------------------------
            // Stage 6: Atmosphere, Sky Probe, and In-Scattering Integration
            // -------------------------------------------------------------------------
            const float v_4876 = mz(v_987, asfloat(0x3903126fu));
            const float v_4878 = (asfloat(v_4870) - v_3629);
            const float v_4880 = (asfloat(v_4871) - v_3629);
            const float v_4882 = (asfloat(v_4872) - v_3629);
            const float v_4883 = log2(v_4876);
            v_4885 = mad(asfloat(cb0_101[160u].w), v_4878, v_3629);
            const float v_4902 = mz(v_4883, 0.25f);
            const float v_4903 = exp2(v_4902);
            const float v_4904 = mad(asfloat(raw0_8.Load(srv_bias(1u) + 2004u)), v_2518, asfloat(raw0_8.Load(srv_bias(1u) + 1996u)));
            const float v_4905 = mad(asfloat(raw0_8.Load(srv_bias(1u) + 2004u)), v_2519, asfloat(raw0_8.Load(srv_bias(1u) + 2000u)));
            const float4 v_4906 = tex_0_31.SampleLevel(s0, float3(v_4904, v_4905, 0.0f), 0.0f);
            const float v_4907 = v_4906.x;
            const float v_4908 = v_4906.y;
            const float v_4909 = v_4906.z;
            const float4 v_4910 = tex_0_36.SampleLevel(s0, float3(v_4904, v_4905, 0.0f), 0.0f);
            const float v_4911 = v_4910.x;
            const float v_4912 = v_4910.y;
            const float v_4913 = v_4910.z;
            const float4 v_4922 = tex_0_89.SampleLevel(s0, v_4903, 0.0f);
            const float v_4923 = v_4922.x;
            const float v_4924 = v_4922.y;
            const float v_4925 = v_4922.z;
            v_4942 = mad((asfloat(raw1_0.Load(tsrv_bias(1u) + 332u)) + -1.0f), v_3236, 1.0f);
            v_4943 = mad((asfloat(raw1_0.Load(tsrv_bias(1u) + 336u)) + -1.0f), v_3236, 1.0f);
            const float v_4944 = (v_4908 - v_4912);
            const float v_4945 = (v_4907 - v_4911);
            const float v_4948 = mz(v_4912, asfloat(0x3f62dfcfu));
            const float v_4949 = (v_4909 - v_4913);
            const float v_4954 = mul_legacy(v_987, asfloat(cb0_101[134u].w));
            const float v_4955 = saturate(v_4954);
            const float v_4958 = mz(v_4944, asfloat(0x3f62dfcfu));
            const float v_4961 = mz(v_4911, asfloat(0x3f62dfcfu));
            const float v_4966 = mul_legacy(asfloat(raw0_6.Load(srv_bias(2u) + 8u)), v_4948);
            const float v_4969 = mz(v_4945, asfloat(0x3f62dfcfu));
            const float v_4972 = mz(v_4949, asfloat(0x3f62dfcfu));
            const float v_4976 = mul_legacy(asfloat(raw0_6.Load(srv_bias(2u) + 8u)), v_4958);
            const float v_4980 = mul_legacy(asfloat(raw0_6.Load(srv_bias(2u) + 8u)), v_4961);
            const float v_4983 = mz(v_4913, asfloat(0x3f62dfcfu));
            const float v_4987 = mul_legacy(asfloat(raw0_6.Load(srv_bias(2u) + 8u)), v_4969);
            v_4989 = mad(v_4976, v_4955, v_4966);
            const float v_4993 = mul_legacy(asfloat(raw0_6.Load(srv_bias(2u) + 8u)), v_4972);
            const float v_4997 = mul_legacy(asfloat(raw0_6.Load(srv_bias(2u) + 8u)), v_4983);
            v_4998 = mad(v_4987, v_4955, v_4980);
            v_4999 = mad((asfloat(raw1_0.Load(tsrv_bias(1u) + 328u)) + -1.0f), v_3236, 1.0f);
            const float v_5003 = mul_legacy(v_3253, v_4989);
            const float v_5004 = mad(asfloat(raw0_8.Load(srv_bias(1u) + 1028u)), v_977, 1.0f);
            v_5005 = mad(v_4993, v_4955, v_4997);
            const float v_5009 = mul_legacy(v_3253, v_4998);
            const float v_5013 = (v_5003 * v_5003);
            const float v_5014 = log2(v_5004);
            const float v_5018 = mul_legacy(v_3253, v_5005);
            const float v_5024 = mul_legacy(asfloat(cb0_101[69u].x), v_4999);
            const float v_5030 = mul_legacy(asfloat(cb0_101[69u].z), v_4943);
            const float v_5031 = mad(v_5009, v_5009, v_5013);
            const float v_5037 = mul_legacy(asfloat(cb0_101[69u].y), v_4942);
            v_5042 = mul_legacy(v_4923, v_5024);
            v_5047 = mul_legacy(v_4925, v_5030);
            const float v_5048 = mad(v_5018, v_5018, v_5031);
            v_5053 = mul_legacy(v_4924, v_5037);
            v_5058 = mul_legacy(asfloat(raw0_8.Load(srv_bias(1u) + 1024u)), v_5014);
            v_5059 = mad(asfloat(cb0_101[160u].w), v_4882, v_3629);
            v_5060 = mad(asfloat(cb0_101[160u].w), v_4880, v_3629);
            v_5061 = sqrt(v_5048);
            v_5066 = mul_legacy(asfloat(raw0_11.Load(tsrv_bias(0u) + 156u)), v_5047);
            v_5070 = mul_legacy(asfloat(raw0_11.Load(tsrv_bias(0u) + 156u)), v_5053);
            v_5074 = mul_legacy(asfloat(raw0_11.Load(tsrv_bias(0u) + 156u)), v_5042);
            const bool v_5075 = (1.0f > v_5058);
            if (v_5075)
            {
                const float v_5085 = (v_5058 - rcp(float(raw0_8.Load(srv_bias(1u) + 1012u))));
                const float v_5087 = (v_5058 + asfloat(0xbf733333u));
                const float v_5091 = max0(v_5085);
                const float v_5094 = mz(v_5087, asfloat(0x419ffffeu));
                const float v_5095 = saturate(v_5094);
                const float4 v_5096 = tex_0_79.SampleLevel(s0, float3(v_186, v_168, v_5091), 0.0f);
                const float v_5097 = v_5096.x;
                const float v_5098 = v_5096.y;
                const float v_5099 = v_5096.z;
                const float v_5102 = mz(v_5099, asfloat(0x3f62dfcfu));
                const float v_5106 = mz(v_5098, asfloat(0x3f62dfcfu));
                const float v_5110 = mz(v_5097, asfloat(0x3f62dfcfu));
                const float v_5115 = max0(v_5102);
                const float v_5119 = max0(v_5106);
                const float v_5123 = max0(v_5110);
                const float v_5125 = mad((-(asfloat(raw0_6.Load(srv_bias(2u))))), v_5115, v_5005);
                const float v_5130 = mul_legacy(asfloat(raw0_6.Load(srv_bias(2u))), v_5115);
                const float v_5131 = mad((-(asfloat(raw0_6.Load(srv_bias(2u))))), v_5119, v_4989);
                const float v_5135 = mul_legacy(asfloat(raw0_6.Load(srv_bias(2u))), v_5119);
                const float v_5136 = mad((-(asfloat(raw0_6.Load(srv_bias(2u))))), v_5123, v_4998);
                const float v_5140 = mul_legacy(asfloat(raw0_6.Load(srv_bias(2u))), v_5123);
                const float v_5141 = mad(v_5125, v_5095, v_5130);
                const float v_5142 = mad(v_5131, v_5095, v_5135);
                const float v_5143 = mad(v_5136, v_5095, v_5140);
                const float v_5147 = mul_legacy(v_3253, v_5141);
                const float v_5151 = mul_legacy(v_3253, v_5142);
                const float v_5155 = mul_legacy(v_3253, v_5143);
                v_5157 = v_5151;
                v_5158 = v_5155;
                v_5159 = v_5147;
            }
            else
            {
                v_5157 = v_5003;
                v_5158 = v_5009;
                v_5159 = v_5018;
            }
            v_5161 = (0.0f < asfloat(v_2177));
            const float v_5170 = mul_legacy(asfloat(v_2360), asfloat(cb0_101[161u].z));
            v_5175 = mul_legacy(v_5157, v_5170);
            v_5179 = mul_legacy(v_5158, v_5170);
            v_5183 = mul_legacy(v_5159, v_5170);
            v_5189 = mul_legacy(asfloat(cb0_101[162u].w), v_5175);
            v_5193 = mul_legacy(asfloat(cb0_101[162u].w), v_5179);
            v_5197 = mul_legacy(asfloat(cb0_101[162u].w), v_5183);
            if (v_5161)
            {
                const float v_5202 = mad(asfloat(cb0_101[63u].x), v_986, 0.5f);
                const float v_5203 = mad(asfloat(cb0_101[63u].x), v_985, 0.5f);
                const float4 v_5206 = tex_0_97.SampleLevel(s2, float3(v_5202, v_5203, v_1016), 0.0f);
                const float v_5207 = v_5206.x;
                const float v_5208 = v_5206.y;
                const float v_5209 = v_5206.z;
                const float v_5213 = mul_legacy(asfloat(raw0_6.Load(srv_bias(2u) + 8u)), v_5207);
                const float v_5218 = mul_legacy(asfloat(raw0_6.Load(srv_bias(2u) + 8u)), v_5208);
                const float v_5223 = mul_legacy(asfloat(raw0_6.Load(srv_bias(2u) + 8u)), v_5209);
                v_5226 = asuint(v_5223);
                v_5227 = asuint(v_5218);
                v_5228 = asuint(v_5213);
            }
            else
            {
                v_5226 = 0u;
                v_5227 = 0u;
                v_5228 = 0u;
            }
            const float v_5238 = max_sz(asfloat(v_3503), asfloat(v_3502));
            const float v_5246 = max_sz(v_5238, asfloat(v_3501));
            const float v_5251 = mad(asfloat(cb0_101[148u].z), v_5246, -1.0f);
            const float v_5254 = mz(v_5251, -2.0f);
            const float v_5255 = saturate(v_5254);
            const float v_5260 = mul_legacy(v_3247, v_5255);
            const float v_5261 = mad(v_5260, v_5260, 1.0f);
            const float v_5262 = mad((-(v_756)), v_5260, v_5261);
            const float v_5264 = mad((-(v_5260)), v_5260, 1.0f);
            const float v_5265 = log2(v_5262);
            const float v_5268 = mz(v_5265, asfloat(0x3fc00000u));
            const float v_5269 = exp2(v_5268);
            const float v_5270 = rcp(v_5269);
            const float v_5275 = mul_legacy(v_5264, v_5270);
            v_5278 = mz(v_5275, asfloat(0x3da2f983u));
            const bool v_5279 = (0.0f < v_3274);
            if (v_5279)
            {
                const float v_5283 = mz(v_3279, asfloat(0x3ea00000u));
                const float4 v_5284 = tex_0_34.SampleLevel(s0, float2(v_5283, v_896), 0.0f);
                const float v_5285 = v_5284.x;
                const float v_5286 = v_5284.y;
                const float v_5287 = v_5284.z;
                const float v_5290 = mz(v_5285, v_3274);
                const float v_5293 = mz(v_5286, v_3274);
                const float v_5296 = mz(v_5287, v_3274);
                v_5298 = v_5296;
                v_5299 = v_5293;
                v_5300 = v_5290;
            }
            else
            {
                v_5298 = 0.0f;
                v_5299 = 0.0f;
                v_5300 = 0.0f;
            }
            const bool v_5301 = (0.0f < v_3284);
            const float v_5304 = mz(v_1016, asfloat(0x3fa00000u));
            const float v_5305 = saturate(v_5304);
            const float v_5310 = mul_legacy(v_926, v_3284);
            const float v_5314 = mul_legacy(v_930, v_3284);
            const float v_5318 = mul_legacy(v_934, v_3284);
            const float v_5319 = mad(v_5310, v_5305, v_5300);
            const float v_5320 = select(v_5301, v_5319, v_5300);
            const float v_5321 = mad(v_5314, v_5305, v_5299);
            const float v_5322 = select(v_5301, v_5321, v_5299);
            const float v_5323 = mad(v_5318, v_5305, v_5298);
            const float v_5324 = select(v_5301, v_5323, v_5298);
            const float v_5329 = mul_legacy(v_3638, v_5060);
            const float v_5330 = (v_3638 + -0.5f);
            const float v_5331 = (v_5330 * 2.0f);
            const float v_5332 = saturate(v_5331);
            const float v_5336 = mul_legacy(v_3638, v_4885);
            const float v_5340 = mul_legacy(v_892, asfloat(v_2360));
            const float v_5344 = mul_legacy(v_5042, v_5329);
            v_5349 = mul_legacy(v_5320, v_5332);
            const float v_5353 = mul_legacy(v_5336, v_5053);
            const float v_5354 = mad(v_5332, v_5320, v_5278);
            const float v_5355 = mad(v_5332, v_5322, v_5278);
            const float v_5360 = mul_legacy(asfloat(raw0_11.Load(tsrv_bias(0u) + 240u)), v_5344);
            v_5364 = mul_legacy(v_5322, v_5332);
            v_5368 = mul_legacy(v_5332, v_5324);
            const float v_5369 = mad(v_5332, v_5324, v_5278);
            const float v_5373 = mul_legacy(v_5340, v_5060);
            v_5378 = mul_legacy(v_5360, v_5354);
            const float v_5381 = mul_legacy(v_5340, v_4885);
            const float v_5385 = mul_legacy(asfloat(raw0_11.Load(tsrv_bias(0u) + 240u)), v_5353);
            const float v_5389 = mul_legacy(v_5340, v_5059);
            const float v_5393 = mul_legacy(v_4999, v_5373);
            const float v_5396 = mul_legacy(v_3638, v_5059);
            const float v_5400 = mul_legacy(v_5381, v_4942);
            v_5405 = mul_legacy(v_5385, v_5355);
            const float v_5409 = mul_legacy(v_4943, v_5389);
            const float v_5414 = mul_legacy(v_5061, v_5393);
            const float v_5418 = mul_legacy(v_5047, v_5396);
            const float v_5419 = (1.0f - v_3638);
            const float v_5423 = mul_legacy(v_5400, v_5061);
            const float v_5427 = mul_legacy(v_5061, v_5409);
            v_5432 = mul_legacy(asfloat(raw0_11.Load(tsrv_bias(0u) + 144u)), v_5414);
            const float v_5433 = mad(0.5f, v_5419, v_3638);
            const float v_5437 = mul_legacy(asfloat(raw0_11.Load(tsrv_bias(0u) + 240u)), v_5418);
            v_5442 = mul_legacy(asfloat(raw0_11.Load(tsrv_bias(0u) + 148u)), v_5423);
            v_5447 = mul_legacy(asfloat(raw0_11.Load(tsrv_bias(0u) + 152u)), v_5427);
            v_5452 = mul_legacy(v_5432, v_5433);
            v_5457 = mul_legacy(v_5437, v_5369);
            v_5461 = mul_legacy(v_5442, v_5433);
            v_5465 = mul_legacy(v_5447, v_5433);
            if (v_5161)
            {
                const float v_6205 = (v_3622 + asfloat(0xbdcccccdu));
                const float v_6206 = (v_6203 + asfloat(0xbc23d70au));
                const float v_6207 = (v_6202 + asfloat(0xbc23d70au));
                const float v_6208 = (v_6201 + asfloat(0xbc23d70au));
                const float v_6209 = (v_6205 + v_3637);
                const float v_6212 = mz(v_6206, asfloat(0x3f814afdu));
                const float v_6213 = saturate(v_6212);
                const float v_6217 = mz((-(v_6206)), asfloat(0x3f814afdu));
                const float v_6218 = (v_6217 + 1.0f);
                const float v_6219 = saturate(v_6218);
                const float v_6222 = mz(v_6208, asfloat(0x3f814afdu));
                const float v_6223 = saturate(v_6222);
                const float v_6227 = mz((-(v_6208)), asfloat(0x3f814afdu));
                const float v_6228 = (v_6227 + 1.0f);
                const float v_6229 = saturate(v_6228);
                const float v_6232 = mz(v_6207, asfloat(0x3f814afdu));
                const float v_6233 = saturate(v_6232);
                const float v_6237 = mz((-(v_6207)), asfloat(0x3f814afdu));
                const float v_6238 = (v_6237 + 1.0f);
                const float v_6239 = saturate(v_6238);
                const float v_6242 = mz(v_6209, asfloat(0x3f8e38e4u));
                const float v_6243 = saturate(v_6242);
                const float v_6253 = max_sz(asfloat(v_3225), asfloat(v_3224));
                const float v_6261 = max_sz(v_6253, asfloat(v_3223));
                const float v_6262 = mad(0.5f, v_6229, v_6223);
                const float v_6263 = mad(0.5f, v_6219, v_6213);
                const float v_6264 = mad(0.5f, v_6239, v_6233);
                const float v_6270 = mul_legacy(asfloat(v_4867), v_6243);
                const float v_6271 = mad(v_6243, asfloat(v_4867), -1.0f);
                const float v_6283 = mul_legacy(v_5432, v_6263);
                const float v_6287 = mul_legacy(v_5442, v_6264);
                const float v_6291 = mul_legacy(v_5447, v_6262);
                const float v_6293 = mad(v_6243, asfloat(v_4868), -1.0f);
                const float v_6297 = mul_legacy(asfloat(v_4868), v_6243);
                const float v_6302 = mul_legacy(asfloat(v_4869), v_6243);
                const float v_6303 = mad(v_6243, asfloat(v_4869), -1.0f);
                const float v_6306 = mad(abs(asfloat(cb0_101[69u].w)), v_6271, 1.0f);
                const float v_6307 = mad(abs(asfloat(cb0_101[69u].w)), v_6293, 1.0f);
                const float v_6312 = mul_legacy(v_5074, v_6213);
                const float v_6317 = mul_legacy(v_5070, v_6233);
                const float v_6318 = mad(abs(asfloat(cb0_101[69u].w)), v_6303, 1.0f);
                const float v_6322 = mul_legacy(v_6213, v_6306);
                const float v_6324 = mad((-(v_6306)), v_6213, 1.0f);
                const float v_6328 = mul_legacy(v_6233, v_6307);
                const float v_6330 = mad((-(v_6307)), v_6233, 1.0f);
                const float v_6335 = mul_legacy(v_5066, v_6223);
                const float v_6339 = mul_legacy(v_6223, v_6318);
                const float v_6340 = mad(asfloat(0x3f400000u), v_6324, v_6322);
                const float v_6343 = mad(v_6261, asfloat(cb0_101[130u].x), asfloat(cb0_101[131u].x));
                const float v_6344 = saturate(v_6343);
                const float v_6347 = mad(v_6261, asfloat(cb0_101[130u].y), asfloat(cb0_101[131u].y));
                const float v_6348 = saturate(v_6347);
                const float v_6350 = mad((-(v_6318)), v_6223, 1.0f);
                const float v_6351 = mad(asfloat(0x3f400000u), v_6330, v_6328);
                const float v_6354 = mad(v_6261, asfloat(cb0_101[130u].z), asfloat(cb0_101[131u].z));
                const float v_6355 = saturate(v_6354);
                const float v_6360 = mul_legacy(v_897, v_6344);
                const float v_6361 = mad(asfloat(0x3f400000u), v_6350, v_6339);
                const float v_6367 = mul_legacy(asfloat(v_5228), v_6355);
                const float v_6368 = mad(asfloat(0x3ea2f983u), v_6348, v_6360);
                const float v_6369 = (v_5349 + v_6368);
                const float v_6370 = (v_5364 + v_6368);
                const float v_6371 = (v_5368 + v_6368);
                const float v_6376 = mul_legacy(v_6312, v_6369);
                const float v_6381 = mul_legacy(v_6317, v_6370);
                const float v_6386 = mul_legacy(v_6335, v_6371);
                const float v_6391 = mul_legacy(asfloat(v_5227), v_6355);
                const float v_6396 = mul_legacy(asfloat(v_5226), v_6355);
                const float v_6397 = mad(v_6376, v_6270, v_6283);
                const float v_6398 = mad(v_6381, v_6297, v_6287);
                const float v_6399 = mad(v_6386, v_6302, v_6291);
                const float v_6400 = mad(v_6367, v_6340, v_6397);
                const float v_6402 = mad(v_6391, v_6351, v_6398);
                const float v_6404 = mad(v_6396, v_6361, v_6399);
                v_6407 = asuint(v_6404);
                v_6408 = asuint(v_6402);
                v_6409 = asuint(v_6400);
                v_6410 = v_6204;
            }
            else
            {
                v_6407 = 0u;
                v_6408 = 0u;
                v_6409 = 0u;
                v_6410 = v_4873;
            }
            const float v_6431 = mad(asfloat(cb0_101[139u].z), v_986, asfloat(cb0_101[139u].x));
            const float v_6434 = mad(asfloat(cb0_101[139u].w), v_985, asfloat(cb0_101[139u].y));
            const float v_6443 = mul_legacy(v_987, rcp(asfloat(cb0_101[138u].z)));
            const float v_6444 = log2(v_6443);
            const float v_6447 = (v_6444 + 1.0f);
            const float v_6449 = (asfloat(cb0_101[148u].w) + v_6447);
            const float v_6454 = max0(v_6449);
            const float4 v_6457 = tex_0_66.SampleLevel(s5, float2(v_6431, v_6434), v_6454);
            const float v_6458 = v_6457.x;
            const float v_6459 = v_6457.y;
            const float v_6460 = v_6457.z;
            const float v_6465 = (v_2519 * v_2519);
            const float v_6470 = mad(v_2518, v_2518, v_6465);
            const float v_6474 = mad(v_2520, v_2520, v_6470);
            const float v_6475 = sqrt(v_6474);
            const float v_6478 = mad(asfloat(cb0_101[137u].z), v_987, asfloat(cb0_101[137u].y));
            const float v_6479 = (1.0f - v_6478);
            const float v_6480 = saturate(v_6479);
            const float v_6483 = mad(v_6475, asfloat(cb0_101[140u].x), asfloat(cb0_101[140u].y));
            const float v_6484 = saturate(v_6483);
            const float v_6485 = log2(v_6480);
            const float v_6486 = mad((asfloat(cb0_101[140u].w) - asfloat(cb0_101[140u].z)), v_6484, asfloat(cb0_101[140u].z));
            const float v_6492 = mul_legacy(asfloat(cb0_101[137u].w), v_6485);
            const float v_6493 = exp2(v_6492);
            const float v_6496 = mad(asfloat(cb0_101[136u].x), v_6458, asfloat(cb0_101[180u].y));
            const float v_6499 = mad(asfloat(cb0_101[136u].y), v_6459, asfloat(cb0_101[180u].z));
            const float v_6502 = mad(asfloat(cb0_101[136u].z), v_6460, asfloat(cb0_101[180u].w));
            const float v_6507 = mul_legacy(v_6493, v_6496);
            const float v_6511 = mul_legacy(v_6493, v_6499);
            const float v_6515 = mul_legacy(v_6493, v_6502);
            v_6520 = mul_legacy(v_6486, v_6507);
            v_6524 = mul_legacy(v_6486, v_6511);
            v_6528 = mul_legacy(v_6486, v_6515);
            if ((asfloat(cb0_101[141u].z) == -1.0f))
            {
                v_6552 = 1.0f;
            }
            else
            {
                const float v_6531 = (v_985 - asfloat(cb0_101[141u].y));
                const float v_6533 = (v_986 - asfloat(cb0_101[141u].x));
                const float v_6536 = (v_6531 * v_6531);
                const float v_6537 = mad(v_6533, v_6533, v_6536);
                const float v_6538 = sqrt(v_6537);
                const float v_6541 = mad(asfloat(cb0_101[141u].z), v_6538, (-(asfloat(cb0_101[141u].w))));
                const float v_6546 = mul_legacy(rcp((1.0f - asfloat(cb0_101[141u].w))), v_6541);
                const float v_6547 = saturate(v_6546);
                const float v_6548 = mad(-2.0f, v_6547, asfloat(0x40400000u));
                const float v_6549 = (v_6547 * v_6547);
                const float v_6550 = mad(v_6549, v_6548, asfloat(0x38d1b717u));
                v_6552 = v_6550;
            }
            const float v_6555 = mz(v_6524, v_6552);
            const uint v_6556 = select((cb1_19[3u].w == 0u), asuint(v_3253), 1065353216u);
            const float v_6557 = (v_5183 + v_5465);
            const float v_6558 = (v_3638 + asfloat(0xbe800000u));
            const float v_6561 = mz(v_6520, v_6552);
            const float v_6564 = mz(v_6528, v_6552);
            const float v_6565 = (v_5179 + v_5452);
            const float v_6569 = mul_legacy(v_1307, v_4885);
            const float v_6571 = mad(asfloat(v_6556), v_6555, v_5405);
            const float v_6575 = mul_legacy(asfloat(v_2360), v_6555);
            const float v_6578 = mz(v_6558, asfloat(0x3faaaaabu));
            const float v_6579 = saturate(v_6578);
            const float v_6580 = (v_5175 + v_5461);
            const float v_6581 = mad(asfloat(v_6556), v_6561, v_5378);
            const float v_6582 = mad(asfloat(v_6556), v_6564, v_5457);
            const float v_6586 = mul_legacy(v_1303, v_5060);
            const float v_6590 = mul_legacy(v_1284, v_5059);
            const float v_6594 = mul_legacy(asfloat(v_2360), v_6561);
            const float v_6598 = mul_legacy(asfloat(v_2360), v_6564);
            const float v_6599 = mad(v_6575, asfloat(v_6556), v_5189);
            const float v_6608 = mul_legacy(v_6569, v_6579);
            const float v_6616 = mul_legacy(asfloat(v_3224), asfloat(v_6408));
            const float v_6623 = mul_legacy(asfloat(v_3225), asfloat(v_6409));
            const float v_6624 = mad(v_6594, asfloat(v_6556), v_5193);
            const float v_6628 = mul_legacy(v_6586, v_6579);
            const float v_6636 = mul_legacy(asfloat(v_3223), asfloat(v_6407));
            const float v_6637 = mad(v_6598, asfloat(v_6556), v_5197);
            const float v_6641 = mul_legacy(v_6590, v_6579);
            const float v_6644 = (asfloat(v_3222) + asfloat(v_3225));
            const float v_6645 = (v_3221 + asfloat(v_3224));
            const float v_6646 = (v_3220 + asfloat(v_3223));
            const float v_6647 = mad(v_6599, v_3221, v_6616);
            const float v_6648 = mad(v_6571, asfloat(v_2360), v_6580);
            const float v_6649 = mad(v_6581, asfloat(v_2360), v_6565);
            const float v_6650 = mad(v_6624, asfloat(v_3222), v_6623);
            const float v_6651 = mad(v_6582, asfloat(v_2360), v_6557);
            const float v_6652 = mad(v_6637, v_3220, v_6636);
            const float v_6653 = (v_6644 + asfloat(v_3503));
            const float v_6655 = (v_6645 + asfloat(v_3502));
            const float v_6657 = min(v_6608, 0.0f);
            const float v_6658 = max(v_6608, 0.0f);
            const float v_6659 = min(v_6658, asfloat(raw0_9.Load(srv_bias(0u) + 1224u)));
            const float v_6660 = max(v_6657, v_6659);
            const float v_6661 = min(v_6657, asfloat(raw0_9.Load(srv_bias(0u) + 1224u)));
            const uint v_6662 = (asuint(v_6608) & 2147483647u);
            const bool v_6663 = (v_6662 > 2139095040u);
            const bool v_6666 = bool_or(v_6663, ((raw0_9.Load(srv_bias(0u) + 1224u) & 2147483647u) > 2139095040u));
            const float v_6667 = select(v_6666, v_6661, v_6660);
            const float v_6668 = min(v_6628, 0.0f);
            const float v_6669 = max(v_6628, 0.0f);
            const float v_6670 = min(v_6669, asfloat(raw0_9.Load(srv_bias(0u) + 1224u)));
            const float v_6671 = max(v_6668, v_6670);
            const float v_6672 = min(v_6668, asfloat(raw0_9.Load(srv_bias(0u) + 1224u)));
            const uint v_6673 = (asuint(v_6628) & 2147483647u);
            const bool v_6674 = (v_6673 > 2139095040u);
            const bool v_6675 = bool_or(v_6674, ((raw0_9.Load(srv_bias(0u) + 1224u) & 2147483647u) > 2139095040u));
            const float v_6676 = select(v_6675, v_6672, v_6671);
            const float v_6677 = min(v_6641, 0.0f);
            const float v_6678 = max(v_6641, 0.0f);
            const float v_6679 = min(v_6678, asfloat(raw0_9.Load(srv_bias(0u) + 1224u)));
            const float v_6680 = max(v_6677, v_6679);
            const float v_6681 = min(v_6677, asfloat(raw0_9.Load(srv_bias(0u) + 1224u)));
            const uint v_6682 = (asuint(v_6641) & 2147483647u);
            const bool v_6683 = (v_6682 > 2139095040u);
            const bool v_6684 = bool_or(v_6683, ((raw0_9.Load(srv_bias(0u) + 1224u) & 2147483647u) > 2139095040u));
            const float v_6685 = select(v_6684, v_6681, v_6680);
            const float v_6686 = mad(v_6649, asfloat(v_3503), v_6650);
            const float v_6687 = mad(v_6648, asfloat(v_3502), v_6647);
            const float v_6691 = mul_legacy(asfloat(v_2360), v_6667);
            v_6692 = (asfloat(v_943) + v_976);
            const float v_6697 = mul_legacy(asfloat(v_2360), v_6676);
            const float v_6698 = mad(v_6651, asfloat(v_3501), v_6652);
            const float v_6702 = mul_legacy(asfloat(v_2360), v_6685);
            const float v_6703 = (v_6646 + asfloat(v_3501));
            const bool v_6705 = (asfloat(v_943) < v_654);
            const bool v_6706 = (v_654 < v_6692);
            v_6707 = mad(v_6697, asfloat(v_6556), v_6686);
            v_6708 = mad(v_6691, asfloat(v_6556), v_6687);
            v_6709 = mad(v_6702, asfloat(v_6556), v_6698);
            const float v_6716 = max_sz(v_6653, v_6655);
            v_6724 = max_sz(v_6716, v_6703);
            v_6726 = max(asfloat(0x358637bdu), v_3498);
            v_6727 = max(asfloat(0x358637bdu), v_3499);
            v_6728 = max(asfloat(0x358637bdu), v_3500);
            const bool v_6729 = bool_and(v_6705, v_6706);
            if ((!(v_6729)))
            {
                const float v__pre = rcp(v_6726);
                const float v__pre5 = rcp(v_6728);
                const float v__pre7 = rcp(v_6727);
                v__pre_phi14 = asfloat(v_956);
                v__pre_phi12 = asfloat(v_957);
                v__pre_phi10 = asfloat(v_955);
                v__pre_phi8 = v__pre7;
                v__pre_phi6 = v__pre5;
                v__pre_phi = v__pre;
                v_6814 = v_951;
                v_6815 = v_952;
                v_6816 = v_953;
                v_6817 = v_954;
                v_6818 = v_960;
                v_6819 = v_961;
                v_6820 = v_962;
            }
            else
            {
                const float v_6732 = (v_654 - asfloat(v_943));
                const float v_6733 = rcp(v_6726);
                const float v_6736 = mz(v_6732, asfloat(0xbfb8aa3bu));
                const float v_6737 = rcp(v_6728);
                const float v_6742 = mul_legacy(v_6736, v_3498);
                const float v_6746 = mul_legacy(v_6736, v_3499);
                const float v_6750 = mul_legacy(v_6736, v_3500);
                const float v_6751 = rcp(v_6727);
                const float v_6752 = exp2(v_6742);
                const float v_6753 = exp2(v_6746);
                const float v_6754 = exp2(v_6750);
                const float v_6755 = (1.0f - v_6752);
                const float v_6756 = (1.0f - v_6753);
                const float v_6761 = mul_legacy(v_6707, v_6755);
                const float v_6767 = mul_legacy(asfloat(v_955), v_6752);
                const float v_6769 = (1.0f - v_6754);
                const float v_6774 = mul_legacy(v_6708, v_6756);
                const float v_6779 = mul_legacy(v_6733, v_6761);
                const float v_6784 = mul_legacy(v_6709, v_6769);
                const float v_6789 = mul_legacy(v_6751, v_6774);
                const float v_6795 = mul_legacy(asfloat(v_957), v_6754);
                const float v_6796 = mad(v_6779, asfloat(v_955), v_940);
                const float v_6802 = mul_legacy(v_6737, v_6784);
                const float v_6808 = mul_legacy(asfloat(v_956), v_6753);
                const float v_6809 = mad(v_6789, asfloat(v_956), v_941);
                const float v_6811 = mad(v_6802, asfloat(v_957), v_942);
                v__pre_phi14 = asfloat(v_956);
                v__pre_phi12 = asfloat(v_957);
                v__pre_phi10 = asfloat(v_955);
                v__pre_phi8 = v_6751;
                v__pre_phi6 = v_6737;
                v__pre_phi = v_6733;
                v_6814 = 1u;
                v_6815 = asuint(v_6811);
                v_6816 = asuint(v_6809);
                v_6817 = asuint(v_6796);
                v_6818 = v_6795;
                v_6819 = asuint(v_6767);
                v_6820 = v_6808;
            }
            const float v_6823 = mz(v_976, asfloat(0xbfb8aa3bu));
            const float v_6824 = rcp(v_2167);
            const bool v_6825 = (0.0f < v_2167);
            const float v_6827 = (asfloat(v_943) - asfloat(v_950));
            const float v_6832 = mul_legacy(v_6823, v_3498);
            const float v_6836 = mul_legacy(v_6823, v_3499);
            const float v_6840 = mul_legacy(v_6823, v_3500);
            const float v_6845 = mul_legacy(v_2169, v_6824);
            const float v_6850 = mul_legacy(v_2166, v_6824);
            const float v_6852 = exp2(v_6832);
            const float v_6854 = (asfloat(v_937) + 1.0f);
            const float v_6856 = exp2(v_6836);
            v_6857 = WaveReadLaneFirst(asuint(v_6854));
            const float v_6858 = exp2(v_6840);
            const float v_6859 = (1.0f - v_6852);
            const float v_6864 = mul_legacy(v_6707, v_6859);
            const float v_6865 = (1.0f - v_6856);
            const float v_6870 = mul_legacy(asfloat(v_2168), v_6824);
            const float v_6872 = (1.0f - v_6858);
            const float v_6877 = mul_legacy(v_6708, v_6865);
            const float v_6882 = mul_legacy(v__pre_phi, v_6864);
            const float v_6888 = mul_legacy(v_6709, v_6872);
            v_6891 = mad(v_6882, v__pre_phi10, v_940);
            v_6897 = mul_legacy(v__pre_phi10, v_6852);
            const float v_6903 = mul_legacy(v__pre_phi6, v_6888);
            const float v_6909 = mul_legacy(v_6877, v__pre_phi8);
            const uint v_6911 = select(v_6825, asuint(v_6845), 0u);
            const uint v_6912 = select(v_6825, asuint(v_6870), 0u);
            const uint v_6913 = select(v_6825, asuint(v_6850), 0u);
            v_6914 = mad(v_6903, v__pre_phi12, v_942);
            const float v_6922 = max_sz(v_6882, v_6909);
            const float v_6930 = max_sz(v_6922, v_6903);
            v_6931 = mad(v_6909, v__pre_phi14, v_941);
            const float v_6933 = (v_6897 * v_6897);
            v_6938 = mul_legacy(v__pre_phi14, v_6856);
            const float v_6944 = mul_legacy(v_6692, rcp(asfloat(cb0_101[65u].w)));
            v_6945 = saturate(v_6944);
            const float v_6946 = max(asfloat(0x2b8cbcccu), v_6930);
            v_6951 = mul_legacy(v__pre_phi12, v_6858);
            const float v_6953 = (v_6933 * v_6933);
            v_6954 = mad(v_6946, asfloat(v_943), v_947);
            v_6956 = (v_944 + v_6946);
            v_6958 = mad(asfloat(v_6911), v_6946, v_948);
            v_6960 = mad(asfloat(v_6912), v_6946, v_946);
            v_6962 = mad(asfloat(v_6913), v_6946, v_945);
            v_6963 = mad(v_6953, v_6827, asfloat(v_950));
            v_6965 = (v_949 + v_6946);
            const bool v_6966 = (1.0f > v_6945);
            if (v_6966)
            {
                const float v_6985 = mad(asfloat(cb0_101[154u].z), v_6692, 1.0f);
                const float v_6989 = log2(v_6985);
                const float v_6995 = mul_legacy(v_168, float(cb0_101[155u].y));
                const float v_7001 = mul_legacy(v_186, float(cb0_101[155u].x));
                const float v_7004 = floor(v_6995);
                const float v_7006 = floor(v_7001);
                const float v_7013 = mul_legacy(asfloat(cb0_101[154u].w), v_6989);
                const float v_7019 = min_sz((float(cb0_101[155u].y) + -1.0f), v_7004);
                const float v_7027 = min_sz((float(cb0_101[155u].x) + -1.0f), v_7006);
                const float v_7032 = mul_legacy(float(cb0_101[155u].z), v_7013);
                const float4 v_7033 = tex_0_35.SampleLevel(s0, float3(v_186, v_168, v_7013), 0.0f);
                const float v_7034 = v_7033.x;
                const uint v_7035 = asuint(int(v_7019));
                const float v_7036 = mad(v_6945, (asfloat(cb0_101[153u].y) + -1.0f), 1.0f);
                const uint v_7037 = asuint(int(v_7027));
                const float v_7038 = floor(v_7032);
                const float v_7041 = (1.0f - asfloat(v_963));
                const float v_7042 = saturate(v_7041);
                const float v_7044 = mad(v_7036, asfloat(cb0_101[153u].x), asfloat(0xbdcccccdu));
                const float v_7050 = min_sz((float(cb0_101[155u].z) + -1.0f), v_7038);
                const float v_7057 = max_sz(v_6897, v_6938);
                const float v_7065 = max_sz(v_7057, v_6951);
                const uint v_7066 = asuint(int(v_7050));
                const float v_7067 = (1.0f - v_7065);
                const float4 v_7068 = tex_0_53.Load(int4(asint(v_7037), asint(v_7035), asint(v_7066), asint(0u)));
                const float v_7069 = v_7068.x;
                const float v_7070 = float(asint(v_7066));
                const float v_7075 = mul_legacy(v_6692, asfloat(cb0_101[154u].x));
                const float v_7081 = mul_legacy(asfloat(cb0_101[156u].z), v_7070);
                const float v_7082 = exp2(v_7075);
                const float v_7088 = mul_legacy(asfloat(cb0_101[155u].w), v_7081);
                const float v_7089 = exp2(v_7088);
                const float v_7090 = (v_7082 + -1.0f);
                const float v_7096 = mul_legacy(asfloat(cb0_101[154u].y), v_7090);
                const float v_7097 = saturate(v_7096);
                const float v_7098 = (v_7089 + -1.0f);
                const float v_7099 = mad(v_7097, v_7044, asfloat(0x3dcccccdu));
                const float v_7102 = mad(v_7098, (-(asfloat(cb0_101[157u].x))), v_6692);
                const float v_7107 = max0(v_7102);
                const float v_7109 = mad((-(v_7042)), v_6945, v_7034);
                const float v_7110 = saturate(v_7109);
                const float v_7111 = mad(asfloat(0x3dcccccdu), v_7067, 1.0f);
                const float v_7112 = mad((asfloat(cb0_101[153u].z) + -1.0f), v_7110, 1.0f);
                const float v_7113 = (asfloat(v_963) - v_7110);
                const float v_7118 = max0(v_7113);
                const float v_7120 = (v_7069 - v_7107);
                const float v_7125 = mul_legacy(v_7099, v_7112);
                const float v_7131 = mul_legacy(v_7111, v_7120);
                const float v_7138 = min_sz(v_7125, v_7131);
                v_7140 = asuint(v_7118);
                v_7141 = v_7138;
            }
            else
            {
                v_7140 = v_963;
                v_7141 = v_976;
            }
            v_7142 = max(asfloat(0x3dcccccdu), v_7141);
            if (v_238)
            {
                // -------------------------------------------------------------------------
                // Stage 7: 3D Froxel Volume Slice Scatter
                // -------------------------------------------------------------------------
                const float v_7161 = mul_legacy(asfloat(v_958), rcp(asfloat(raw0_8.Load(srv_bias(1u) + 576u))));
                const float v_7162 = saturate(v_7161);
                const float v_7165 = mul_legacy(v_6692, rcp(asfloat(raw0_8.Load(srv_bias(1u) + 576u))));
                const float v_7166 = saturate(v_7165);
                const float v_7167 = mad(v_7162, asfloat(raw0_8.Load(srv_bias(1u) + 596u)), 1.0f);
                const float v_7168 = mad(v_7166, asfloat(raw0_8.Load(srv_bias(1u) + 596u)), 1.0f);
                const float v_7169 = log2(v_7167);
                const float v_7170 = log2(v_7168);
                const float v_7175 = mul_legacy(mz(asfloat(raw0_8.Load(srv_bias(1u) + 592u)), 68.0f), v_7169);
                const float v_7179 = mul_legacy(mz(asfloat(raw0_8.Load(srv_bias(1u) + 592u)), 68.0f), v_7170);
                const uint v_7180 = asuint(int(v_7175));
                v_7181 = asuint(int(v_7179));
                const bool v_7182 = (asint(v_7180) < asint(v_7181));
                if (v_7182)
                {
                    v_7183 = 0u;
                    v_7184 = v_7180;
                    v_7185 = v_6410;
                    [loop]
                    for (;;)
                    {
                        uav_froxel_b[uint3((v_89 >> 1u), (v_93 >> 1u), v_7184)] = float4(v_6891, v_6931, v_6914, 0.0f);
                        uav_froxel_a[uint3((v_89 >> 1u), (v_93 >> 1u), v_7184)] = float4(v_6897, v_6938, v_6951, 1.0f);
                        v_7186 = (v_7184 + 1u);
                        const bool v_7187 = (v_7186 == v_7181);
                        const bool v_7188 = (v_7183 >= 4095u);
                        v_7189 = bool_or(v_7188, v_7185);
                        const bool v_7190 = bool_or(v_7188, v_7187);
                        if (v_7190)
                        {
                            v_7194 = v_7189;
                            break;
                        }
                        else
                        {
                            const uint v_7192 = (v_7183 + 1u);
                            v_7183 = v_7192;
                            v_7184 = v_7186;
                            v_7185 = v_7189;
                            continue;
                        }
                    }
                }
                else
                {
                    v_7194 = v_6410;
                }
            }
            else
            {
                v_7194 = v_6410;
            }
            const bool v_7195 = (asfloat(cb0_101[65u].z) >= v_6897);
            const bool v_7196 = (asfloat(cb0_101[65u].z) >= v_6938);
            const bool v_7197 = (asfloat(cb0_101[65u].z) >= v_6951);
            const bool v_7198 = (v_6692 > v_621);
            const float v_7206 = max_sz(asfloat(v_939), v_6724);
            v_7208 = (v_938 + 1u);
            const bool v_7210 = (0.0f < asfloat(v_2355));
            const bool v_7211 = (0.0f > asfloat(v_2355));
            const bool v_7212 = bool_or(v_7210, v_7211);
            const bool v_7213 = (v_6692 > v_628);
            const bool v_7214 = (asint(v_7208) > asint(9999u));
            v_7215 = select(v_7213, v_939, asuint(v_7206));
            const bool v_7216 = bool_and(v_7195, v_7196);
            const bool v_7217 = bool_and(v_7216, v_7197);
            const bool v_7218 = bool_or(v_7198, v_7217);
            const bool v_7219 = bool_or(v_7212, v_7218);
            const bool v_7220 = bool_or(v_7214, v_7219);
            const bool v_7222 = (v_936 >= 4095u);
            v_7223 = bool_or(v_7222, v_7194);
            const bool v_7224 = (v_936 < 4095u);
            const bool v_7225 = select(v_7194, false, v_7224);
            const bool v_7226 = bool_and((!(v_7220)), v_7225);
            if (v_7226)
            {
                const uint v_7228 = (v_936 + 1u);
                v_936 = v_7228;
                v_937 = v_6857;
                v_938 = v_7208;
                v_939 = v_7215;
                v_940 = v_6891;
                v_941 = v_6931;
                v_942 = v_6914;
                v_943 = asuint(v_6692);
                v_944 = v_6956;
                v_945 = v_6962;
                v_946 = v_6960;
                v_947 = v_6954;
                v_948 = v_6958;
                v_949 = v_6965;
                v_950 = asuint(v_6963);
                v_951 = v_6814;
                v_952 = v_6815;
                v_953 = v_6816;
                v_954 = v_6817;
                v_955 = asuint(v_6897);
                v_956 = asuint(v_6938);
                v_957 = asuint(v_6951);
                v_958 = asuint(v_6692);
                v_959 = v_2355;
                v_960 = v_6818;
                v_961 = v_6819;
                v_962 = v_6820;
                v_963 = v_7140;
                v_964 = asuint(v_7142);
                v_965 = v_7223;
                continue;
            }
            else
            {
                v_7230 = v_7215;
                v_7231 = asuint(v_6891);
                v_7232 = asuint(v_6931);
                v_7233 = asuint(v_6914);
                v_7234 = v_6956;
                v_7235 = v_6962;
                v_7236 = v_6960;
                v_7237 = asuint(v_6954);
                v_7238 = v_6958;
                v_7239 = v_6965;
                v_7240 = asuint(v_6963);
                v_7241 = v_6814;
                v_7242 = v_6815;
                v_7243 = v_6816;
                v_7244 = v_6817;
                v_7245 = v_6897;
                v_7246 = asuint(v_6938);
                v_7247 = asuint(v_6951);
                v_7248 = v_2355;
                v_7249 = v_6818;
                v_7250 = v_6819;
                v_7251 = v_6820;
                v_7252 = asuint(v_6692);
                v_7253 = v_6857;
                v_7254 = v_6692;
                break;
            }
        }
    }
    // -------------------------------------------------------------------------
    // Stage 8: Epilogue Depth/RMW Composition and Output Stores
    // -------------------------------------------------------------------------
    if (v_238)
    {
        const float v_7268 = mul_legacy(v_7254, rcp(asfloat(raw0_8.Load(srv_bias(1u) + 576u))));
        const float v_7269 = saturate(v_7268);
        const float v_7270 = mad(v_7269, asfloat(raw0_8.Load(srv_bias(1u) + 596u)), 1.0f);
        const float v_7274 = log2(v_7270);
        const float v_7279 = mul_legacy(mz(asfloat(raw0_8.Load(srv_bias(1u) + 592u)), 68.0f), v_7274);
        v_7280 = asuint(int(v_7279));
        const bool v_7281 = (asint(68u) > asint(v_7280));
        if (v_7281)
        {
            const float v_7286 = mul_legacy(v_621, rcp(asfloat(raw0_8.Load(srv_bias(1u) + 576u))));
            const float v_7287 = saturate(v_7286);
            const float v_7288 = mad(v_7287, asfloat(raw0_8.Load(srv_bias(1u) + 596u)), 1.0f);
            const float v_7289 = log2(v_7288);
            const float v_7293 = mul_legacy(mz(asfloat(raw0_8.Load(srv_bias(1u) + 592u)), 68.0f), v_7289);
            v_7294 = asuint(int(v_7293));
            v_7296 = 0u;
            v_7297 = v_7280;
            [loop]
            for (;;)
            {
                const bool v_7298 = (asint(v_7297) > asint(v_7294));
                const uint v_7299 = select(v_7298, 0u, 1065353216u);
                uav_froxel_b[uint3((v_89 >> 1u), (v_93 >> 1u), v_7297)] = float4(asfloat(v_7231), asfloat(v_7232), asfloat(v_7233), 0.0f);
                uav_froxel_a[uint3((v_89 >> 1u), (v_93 >> 1u), v_7297)] = float4(v_7245, asfloat(v_7246), asfloat(v_7247), asfloat(v_7299));
                v_7306 = (v_7297 + 1u);
                const bool v_7307 = (68u == v_7306);
                const bool v_7308 = (v_7296 >= 4095u);
                const bool v_7309 = bool_or(v_7308, v_7307);
                if (!(v_7309))
                {
                    const uint v_7311 = (v_7296 + 1u);
                    v_7296 = v_7311;
                    v_7297 = v_7306;
                    continue;
                }
                break;
            }
        }
    }
    const float v_7315 = (asfloat(v_7246) - asfloat(cb0_101[65u].z));
    const float v_7317 = (asfloat(v_7247) - asfloat(cb0_101[65u].z));
    const float v_7319 = (asfloat(v_7250) - asfloat(cb0_101[65u].z));
    const float v_7320 = (v_7251 - asfloat(cb0_101[65u].z));
    const float v_7329 = (v_7245 - asfloat(cb0_101[65u].z));
    const float v_7330 = (v_7249 - asfloat(cb0_101[65u].z));
    const bool v_7332 = (0.0f < asfloat(v_7248));
    const float v_7338 = mul_legacy(v_7320, asfloat(select(((asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))) & 2147483647u) == 2139095040u), (asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))) & 2147483647u), asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))))));
    v_7339 = saturate(v_7338);
    const float v_7344 = mul_legacy(v_7329, asfloat(select(((asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))) & 2147483647u) == 2139095040u), (asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))) & 2147483647u), asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))))));
    v_7345 = saturate(v_7344);
    const float v_7350 = mul_legacy(v_7317, asfloat(select(((asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))) & 2147483647u) == 2139095040u), (asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))) & 2147483647u), asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))))));
    v_7351 = saturate(v_7350);
    const float v_7356 = mul_legacy(v_7315, asfloat(select(((asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))) & 2147483647u) == 2139095040u), (asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))) & 2147483647u), asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))))));
    v_7357 = saturate(v_7356);
    const float v_7362 = mul_legacy(v_7319, asfloat(select(((asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))) & 2147483647u) == 2139095040u), (asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))) & 2147483647u), asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))))));
    v_7363 = saturate(v_7362);
    const float v_7368 = mul_legacy(v_7330, asfloat(select(((asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))) & 2147483647u) == 2139095040u), (asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))) & 2147483647u), asuint(rcp((1.0f - asfloat(cb0_101[65u].z)))))));
    v_7369 = saturate(v_7368);
    const bool v_7372 = (asfloat(raw1_2.Load(srv_bias(3u) + 56u)) < asfloat(v_7252));
    const bool v_7373 = bool_and(v_7332, v_7372);
    if ((!(v_7373)))
    {
        v_7467 = asuint(v_7351);
        v_7468 = asuint(v_7357);
        v_7469 = v_7231;
        v_7470 = v_7232;
        v_7471 = v_7233;
        v_7472 = v_7234;
        v_7473 = v_7237;
        v_7474 = v_7240;
        v_7475 = asuint(v_7345);
    }
    else
    {
        const float v_7376 = mad(asfloat(v_7252), v_239, (0.0f - asfloat(cb1_20[12u].x)));
        const float v_7377 = mad(asfloat(v_7252), v_240, (0.0f - asfloat(cb1_20[12u].y)));
        const float v_7386 = mad(asfloat(raw0_9.Load(srv_bias(0u) + 1760u)), v_7376, asfloat(raw0_9.Load(srv_bias(0u) + 1772u)));
        const float v_7387 = mad(asfloat(raw0_9.Load(srv_bias(0u) + 1764u)), v_7377, asfloat(raw0_9.Load(srv_bias(0u) + 1776u)));
        const float4 v_7390 = tex_0_19.SampleLevel(s0, float2(v_7386, v_7387), 0.0f);
        const float v_7391 = v_7390.x;
        const float v_7392 = v_7390.y;
        const float v_7393 = v_7390.z;
        const float v_7404 = mad(asfloat(v_7252), asfloat(cb0_101[161u].x), asfloat(cb0_101[161u].y));
        const float v_7405 = saturate(v_7404);
        const float v_7406 = max(asfloat(0x3d4ccccdu), v_7405);
        const float v_7411 = mul_legacy(v_7391, asfloat(raw0_6.Load(srv_bias(2u) + 8u)));
        const float v_7416 = mul_legacy(v_7392, asfloat(raw0_6.Load(srv_bias(2u) + 8u)));
        const float v_7421 = mul_legacy(v_7393, asfloat(raw0_6.Load(srv_bias(2u) + 8u)));
        const float v_7427 = mul_legacy(v_7345, v_7411);
        const float v_7432 = mul_legacy(v_7357, v_7416);
        const float v_7437 = mul_legacy(v_7351, v_7421);
        const float v_7444 = max_sz(v_7411, v_7416);
        const float v_7452 = max_sz(v_7444, v_7421);
        const float v_7454 = mad(v_7427, v_7406, asfloat(v_7231));
        const float v_7457 = mad(v_7432, v_7406, asfloat(v_7232));
        const float v_7460 = mad(v_7437, v_7406, asfloat(v_7233));
        const float v_7463 = mad(v_7452, asfloat(v_7252), asfloat(v_7237));
        const float v_7465 = (v_7234 + v_7452);
        v_7467 = 0u;
        v_7468 = 0u;
        v_7469 = asuint(v_7454);
        v_7470 = asuint(v_7457);
        v_7471 = asuint(v_7460);
        v_7472 = v_7465;
        v_7473 = asuint(v_7463);
        v_7474 = v_7252;
        v_7475 = 0u;
    }
    const bool v_7476 = (0u == v_655);
    const bool v_7477 = (0u != v_7241);
    const bool v_7480 = bool_or(v_7476, v_7477);
    v_7481 = select(v_7480, asuint(v_7363), v_7475);
    v_7482 = select(v_7480, v_7244, v_7469);
    v_7483 = select(v_7480, asuint(v_7339), v_7468);
    v_7484 = select(v_7480, asuint(v_7369), v_7467);
    const float v_7491 = min_sz(asfloat(v_7474), v_83);
    v_7493 = select(v_7480, v_7243, v_7470);
    v_7494 = select(v_7480, v_7242, v_7471);
    const bool v_7495 = (asfloat(v_7474) > asfloat(v_395));
    v_7496 = select(v_7495, asuint(v_7491), asuint(v_83));
    const bool v_7497 = ((asfloat(cb0_101[145u].w) + asfloat(cb0_101[145u].w)) > v_83);
    if (v_7497)
    {
        const float v_7504 = mad(v_83, asfloat(cb0_101[161u].x), asfloat(cb0_101[161u].y));
        const float v_7505 = saturate(v_7504);
        const float v_7506 = max(asfloat(0x3d4ccccdu), v_7505);
        const float v_7510 = mz(asfloat(v_7475), v_7506);
        const float v_7515 = mz(asfloat(v_7468), v_7506);
        const float v_7520 = mz(asfloat(v_7467), v_7506);
        v_7523 = asuint(v_7520);
        v_7524 = asuint(v_7515);
        v_7525 = asuint(v_7510);
    }
    else
    {
        v_7523 = v_7467;
        v_7524 = v_7468;
        v_7525 = v_7475;
    }
    const float v_7526 = rcp(v_7472);
    const bool v_7527 = (0.0f < v_7472);
    const float v_7528 = rcp(v_7239);
    const bool v_7529 = (0.0f < v_7239);
    const float v_7531 = max(1.0f, asfloat(v_7253));
    const float v_7537 = mul_legacy(asfloat(v_7473), v_7526);
    const float v_7543 = mul_legacy(v_7238, v_7528);
    const uint v_7545 = select(v_7527, asuint(v_7537), v_7473);
    const bool v_7546 = (0.0f > v_7472);
    const bool v_7547 = bool_or(v_7527, v_7546);
    const float v_7551 = mul_legacy(v_7236, v_7528);
    const float v_7556 = mul_legacy(v_7235, v_7528);
    const uint v_7558 = select(v_7529, asuint(v_7543), 0u);
    const float v_7559 = (0.5f - v_186);
    const uint v_7560 = select(v_7547, v_7545, v_7496);
    const uint v_7580 = select(v_7529, asuint(v_7551), 0u);
    const uint v_7581 = select(v_7529, asuint(v_7556), 0u);
    const float v_7583 = mad(asfloat(v_7560), v_239, (0.0f - asfloat(cb1_20[12u].x)));
    const float v_7584 = mad(asfloat(v_7560), v_240, (0.0f - asfloat(cb1_20[12u].y)));
    const float v_7585 = mad(asfloat(v_7560), v_241, (0.0f - asfloat(cb1_20[12u].z)));
    const float v_7591 = (0.5f - v_168);
    const float v_7593 = (asfloat(v_7558) + v_7583);
    const float v_7595 = (asfloat(v_7580) + v_7584);
    const float v_7596 = rcp(v_7531);
    const float v_7598 = (asfloat(v_7581) + v_7585);
    const float v_7599 = (asfloat(cb1_20[12u].x) + v_7593);
    const float v_7600 = (asfloat(cb1_20[12u].y) + v_7595);
    const float v_7601 = (asfloat(cb1_20[12u].z) + v_7598);
    const float v_7604 = mad(v_654, asfloat(cb0_101[161u].x), asfloat(cb0_101[161u].y));
    const float v_7605 = saturate(v_7604);
    const float v_7610 = mul_legacy(v_7472, v_7596);
    const float v_7616 = mul_legacy(asfloat(cb1_20[26u].w), v_7599);
    const float v_7621 = mul_legacy(asfloat(cb1_20[26u].x), v_7599);
    const float v_7626 = mul_legacy(asfloat(cb1_20[26u].y), v_7599);
    const float v_7627 = max(asfloat(0x3d4ccccdu), v_7605);
    const float v_7629 = mad(asfloat(cb1_20[27u].w), v_7600, v_7616);
    const float v_7631 = mad(asfloat(cb1_20[27u].x), v_7600, v_7621);
    const float v_7633 = mad(asfloat(cb1_20[27u].y), v_7600, v_7626);
    const float v_7639 = mul_legacy(asfloat(v_7469), asfloat(raw0_6.Load(srv_bias(2u) + 4u)));
    const float v_7643 = mz(asfloat(v_7481), v_7627);
    const float v_7645 = mad(asfloat(cb1_20[28u].w), v_7601, v_7629);
    const float v_7647 = mad(asfloat(cb1_20[28u].x), v_7601, v_7631);
    const float v_7649 = mad(asfloat(cb1_20[28u].y), v_7601, v_7633);
    const float v_7653 = mz(asfloat(v_7484), v_7627);
    const float v_7657 = mz(asfloat(v_7483), v_7627);
    const float v_7659 = (asfloat(cb1_20[29u].w) + v_7645);
    const float v_7661 = (asfloat(cb1_20[29u].x) + v_7647);
    const float v_7663 = (asfloat(cb1_20[29u].y) + v_7649);
    const float v_7668 = mul_legacy(asfloat(v_7470), asfloat(raw0_6.Load(srv_bias(2u) + 4u)));
    const float v_7673 = mul_legacy(asfloat(v_7471), asfloat(raw0_6.Load(srv_bias(2u) + 4u)));
    const float v_7674 = rcp(v_7659);
    const float v_7679 = mul_legacy(asfloat(v_7482), asfloat(raw0_6.Load(srv_bias(2u) + 4u)));
    const float v_7684 = mul_legacy(asfloat(v_7493), asfloat(raw0_6.Load(srv_bias(2u) + 4u)));
    const float v_7689 = mul_legacy(asfloat(v_7494), asfloat(raw0_6.Load(srv_bias(2u) + 4u)));
    uav_out_16[uint2(v_77, v_76)] = float4(v_7639, v_7668, v_7673, 0.0f);
    const float v_7699 = mz(v_7668, asfloat(0x3f372474u));
    uav_out_14[uint2(v_77, v_76)] = float4(v_7679, v_7684, v_7689, 0.0f);
    uav_out_10[uint2(v_77, v_76)] = float4(asfloat(v_7525), asfloat(v_7524), asfloat(v_7523), 0.0f);
    const float v_7707 = mul_legacy(v_7661, v_7674);
    const float v_7711 = mul_legacy(v_7663, v_7674);
    uav_out_9[uint2(v_77, v_76)] = float4(v_7643, v_7657, v_7653, 0.0f);
    const float v_7712 = mad(asfloat(0x3e59999au), v_7639, v_7699);
    const float v_7714 = max(asfloat(0x358637bdu), asfloat(v_7230));
    const float v_7715 = mad(0.5f, v_7707, v_7559);
    const float v_7716 = mad(-0.5f, v_7711, v_7591);
    const float v_7717 = mad(asfloat(0x3d93a92au), v_7673, v_7712);
    const float v_7724 = max_sz(asfloat(v_7525), asfloat(v_7524));
    const float v_7732 = max_sz(v_7724, asfloat(v_7523));
    uav_out_15[uint2(v_77, v_76)] = float4(v_7715, v_7716, asfloat(v_7545), v_7610);
    const float4 v_7734 = uav_rmw_b[uint2(v_77, v_76)];
    const float v_7735 = v_7734.y;
    const float v_7736 = v_7734.z;
    const float v_7737 = v_7734.w;
    uav_rmw_b[uint2(v_77, v_76)] = float4(v_7714, v_7735, v_7736, v_7737);
    const float4 v_7738 = uav_rmw_a[uint2(v_77, v_76)];
    const float v_7739 = v_7738.x;
    const float v_7740 = v_7738.y;
    const float v_7741 = v_7738.z;
    const float v_7742 = v_7738.w;
    const float v_7743 = mad(v_7739, v_7732, v_7717);
    uav_rmw_a[uint2(v_77, v_76)] = float4(v_7743, v_7740, v_7741, v_7742);
    uav_out_17[uint2(v_77, v_76)] = float4(0.0f, 0.0f, 0.0f, 0.0f);
    return;
}
