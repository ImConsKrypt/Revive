// 60aa3af524b8e3d4, pixel: tiled deferred lighting, full variant (0 inputs, 2 render targets).
//
// Derived from the translator's own output: every operation below comes from that DXIL, and only
// rewrites that keep the exact result were applied. vN names follow the translation's value numbers.
//
// Interface:
// - b0, space0: user data; ud[2].x = table A, ud[2].y = table B, ud[3].w = packed raw SRV shifts
// - s0..s4, space0: immediate samplers
// - t252, space1: table lists with non-heap byte shifts packed in bits 28..29
// - SV_Target0: colour, with luminance in w; SV_Target1: packed colour word
// Root CBVs and SRVs use space1, the 42 table SRVs share one range in space2.
// An / Bn denotes entry n of table A / B. Only A42, A180 and B11 still need the lists.
//
// What changed against the translation:
// - The console shader takes a quad average of a register it has just set to 0 (0x888 to 0x928) and
//   branches on the result being above 0. It never is, so those 13 branches are resolved and the code
//   behind them is gone, with the quad reads it contained (90 of 132 remain).
// - v_mul_legacy_f32 stays guarded (mul_legacy) unless interval analysis proves both operands finite,
//   or the operands are the same value (x * x needs no guard). mul_zero tests one operand: the other
//   may be Inf or NaN, the tested one may not, and the sign of a zero result cannot be observed.
// - max/min/med3/fract/compare sequences that only spelled out console corner cases use the short form
//   where it gives the same bits. Forms that differ for NaN or for -0 against +0 are kept.
// - Buffer words next to each other are read with Load2/3/4. Descriptor opens, buffer reads and single
//   use values move into the branch that uses them. Operands of quad and wave reads do not move.
// - The 128-pass guard of the inner light loop is gone: that loop clears one bit of a 32-bit mask per
//   pass. The outer loop keeps its own limit.

#include "view_heap_layout.hlsli"

cbuffer UserData : register(b0, space0)
{
    uint4 ud[4];
};

cbuffer Constants_A178 : register(b128, space1) { uint4 A178[34]; };
cbuffer Constants_B12 : register(b129, space1) { uint4 B12[13]; };
cbuffer Constants_A177 : register(b130, space1) { uint4 A177[173]; };
cbuffer Constants_A181 : register(b131, space1) { uint4 A181[48]; };

ByteAddressBuffer A24 : register(t128, space1);
ByteAddressBuffer B4 : register(t129, space1);
ByteAddressBuffer A22 : register(t130, space1);
ByteAddressBuffer B0 : register(t131, space1);
ByteAddressBuffer A44 : register(t132, space1);

ByteAddressBuffer A27 : register(t0, space2);
ByteAddressBuffer A0 : register(t1, space2);
ByteAddressBuffer A10 : register(t2, space2);
ByteAddressBuffer A30 : register(t3, space2);
ByteAddressBuffer B3 : register(t4, space2);
ByteAddressBuffer A7 : register(t5, space2);
ByteAddressBuffer A21 : register(t6, space2);
ByteAddressBuffer A29 : register(t7, space2);
Texture2D<float4> A100 : register(t8, space2);
Texture2D<uint4> A121 : register(t9, space2);
Texture2D<uint4> A145 : register(t10, space2);
Texture2D<float4> A110 : register(t11, space2);
Texture2D<float4> A95 : register(t12, space2);
Texture3D<uint4> B10 : register(t13, space2);
Texture2DArray<float4> A72 : register(t14, space2);
// Keep A50 (t16) in the translated range even though its samples folded away.
Texture2D<float4> A155_A50_A57[3] : register(t15, space2);
Texture2D<float4> A84 : register(t18, space2);
Texture2D<float4> A93 : register(t19, space2);
Texture2D<float4> A132 : register(t20, space2);
Texture1D<float4> A153 : register(t21, space2);
Texture2D<float4> A54 : register(t22, space2);
Texture2D<float4> A55 : register(t23, space2);
Texture2D<uint4> A61 : register(t24, space2);
Texture2D<float4> A67 : register(t25, space2);
Texture2D<float4> A73 : register(t26, space2);
Texture2D<float4> A83 : register(t27, space2);
Texture2D<float4> A94 : register(t28, space2);
Texture2D<float4> A101 : register(t29, space2);
Texture2D<float4> A116 : register(t30, space2);
Texture2D<float4> A117 : register(t31, space2);
Texture2D<float4> A124 : register(t32, space2);
Texture2D<float4> A125 : register(t33, space2);
Texture2D<float4> A126 : register(t34, space2);
Texture2D<float4> A134 : register(t35, space2);
Texture2D<float4> A146 : register(t36, space2);
Texture2D<float4> A156 : register(t37, space2);
Texture2D<float4> A160 : register(t38, space2);
Texture2D<float4> A164 : register(t39, space2);
Texture2D<float4> B9 : register(t40, space2);
Buffer<float4> A4 : register(t41, space2);

// Two bits per 4-byte bias. Root t128 grows up from bit 0, table t0 down from bit 30.
// Index root constants through the host zero, as in the NVIDIA graphics translation.
uint srv_bias(uint bit) { return ((ud[3u + ud[0].x].w >> bit) & 3u) << 2u; }

ByteAddressBuffer t_tables : register(t252, space1);

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);
SamplerState s2 : register(s2, space0);
SamplerState s3 : register(s3, space0);
SamplerState s4 : register(s4, space0);

static const uint RAW_MAX_OFFSET = 2147483584u;

uint table_word(uint table, uint entry)
{
    return t_tables.Load(((table + entry * 32u) >> 5u) << 2u);
}

// A word with bit 31 set names a byte range of the heap view; otherwise it is a descriptor slot.
uint buf_slot(uint word)
{
    return min(select((word >> 31u) != 0u, HEAP_VIEW_SLOT, word & 0x0fffffffu), NULL_SLOT);
}
uint cbv_base(uint word)
{
    return select((word >> 31u) != 0u, word << 4u, 0u);
}
uint raw_base(uint word)
{
    return select((word >> 31u) != 0u, word << 4u, (word >> 26u) & 12u);
}

uint raw_off(uint base_off, uint off)
{
    uint sum = base_off + off;
    return min(select(sum < base_off, off, sum), RAW_MAX_OFFSET);
}

// v_mul_legacy_f32: 0 * anything is +0, including 0 * Inf and 0 * NaN.
float mul_legacy(float a, float b)
{
    return select(or(a == 0.0f, b == 0.0f), 0.0f, a * b);
}

// The same product where z is proved finite, so only a zero z can meet Inf or NaN.
float mul_zero(float z, float x)
{
    return select(z == 0.0f, 0.0f, z * x);
}

float max_zero(float x)
{
    return select(0.0f < x, x, 0.0f);
}

// max/min that order -0 below +0, as the console does.
float smax(float a, float b)
{
    return select(and(a == 0.0f, b == 0.0f), asfloat(asuint(a) & asuint(b)), max(a, b));
}

float smin(float a, float b)
{
    return select(and(a == 0.0f, b == 0.0f), asfloat(asuint(a) | asuint(b)), min(a, b));
}

float med3_nan(float a, float b, float c, bool is_nan)
{
    return select(is_nan, min(min(a, b), c), max(min(a, b), min(max(a, b), c)));
}

bool less_or_greater(float a, float b)
{
    return or(a < b, a > b);
}

uint bitfield(uint width, uint offset, uint x)
{
    return (x >> (offset & 31u)) & ((1u << (width & 31u)) - 1u);
}

struct PSOutput
{
    float4 color : SV_Target0;
    uint   word  : SV_Target1;
};

PSOutput main(noperspective float4 pos : SV_Position)
{
    const uint tableA = ud[2u + ud[0].x].x;
    const uint tableB = ud[2u + ud[0].x].y;
    PSOutput o;

    const uint A7_base = srv_bias(20u);
    uint wA42 = table_word(tableA, 42u);
    uint A42_base = raw_base(wA42);
    ByteAddressBuffer A42 = ResourceDescriptorHeap[buf_slot(wA42)];
    const uint A24_base = srv_bias(0u);
    const uint B4_base = srv_bias(2u);
    uint v5 = (uint)pos.y;
    uint v7 = (uint)pos.x;
    uint v8 = v5 >> 4u;
    float4 v13 = A146.Load(uint3(v7, v5, 0u));
    float2 v25 = asfloat(B4.Load2(raw_off(B4_base, 76u)));
    uint2 v33 = A24.Load2(raw_off(A24_base, 900u));
    float4 v39 = A73.Load(uint3(v7, v5, 0u));
    uint v46 = A24.Load(raw_off(A24_base, 1804u));
    uint v48 = v33.x + 0xffffffffu;
    float4 v51 = A125.Load(uint3(v7, v5, 0u));
    float2 v57 = A54.Load(uint3(v7, v5, 0u)).xy;
    uint v60 = v33.y + 0xffffffffu;
    uint v62 = select((v48 < v7), v48, v7);
    uint v64 = select((v60 < v8), v60, v8);
    float4 v67 = A94.Load(uint3(v7, v5, 0u));
    float2 v75 = asfloat(B12[6].xy);
    uint v80 = A61.Load(uint3(v62, v64, 0u)).x;
    float4 v88 = asfloat(B4.Load4(raw_off(B4_base, 16u)));
    float4 v94 = asfloat(B4.Load4(raw_off(B4_base, 32u)));
    float v100 = asfloat(B4.Load(raw_off(B4_base, 48u)));
    bool v101 = (v46 & 0x200000u) == 0u;
    uint v119 = ((uint)(255.0f * v13.z) << 8u) | (uint)(255.0f * v13.y);
    uint v121 = (uint)(255.0f * v39.w);
    float v131 = mad(0.0004884005f, (float)(v119 & 4095u), (-1.0f));
    float v137 = mad(0.0004884005f, (float)(((((uint)(255.0f * v13.w) << 16u) | v119) >> 12u) & 4095u), (-1.0f));
    float v145 = (1.0f - abs(v131)) - abs(v137);
    float v153 = saturate((-v145));
    float v159 = select((0.0f <= v137), (-v153), v153) + v137;
    float v161 = 0.5f + (float)v5;
    float v162 = 0.5f + (float)v7;
    float v164 = select((0.0f <= v131), (-v153), v153) + v131;
    float v173 = mad((v162 + v162), v25.x, ((-1.0f) - v75.x));
    float v178 = mad((-(v161 + v161)), v25.y, 1.0f) - v75.y;
    uint v179 = v80 & (1u << (v5 & 15u));
    float v180 = rsqrt(mad(v145, v145, mad(v164, v164, (v159 * v159))));
    float v190 = mul_legacy((v67.x * v67.x), mad((-v67.x), v67.x, 2.0f));
    float v195 = mul_legacy((v67.y * v67.y), mad((-v67.y), v67.y, 2.0f));
    float v196 = mad(v94.z, v173, mad(v94.w, v178, v100));
    float v197 = mad(v88.w, v173, mad(v94.x, v178, v94.y));
    float v198 = mad(v88.x, v173, mad(v178, v88.y, v88.z));
    float v203 = mul_legacy((v67.z * v67.z), mad((-v67.z), v67.z, 2.0f));
    uint v205 = ((uint)(255.0f * v51.w) << 8u) | (uint)(255.0f * v51.z);
    float v210 = mul_legacy(v180, v145);
    float v214 = mul_legacy(v159, v180);
    float v218 = mul_legacy(v164, v180);
    float v295 = 0.0f;
    [branch]
    if (!v101)
    {
        uint v242 = asuint(v57.y) & 7u;
        uint v263 = A42.Load(raw_off(A42_base, (v205 * 48u) + 12u));
        bool v266 = 2u == v242;
        uint v267 = (v121 & 128u) >> 7u;
        uint v268 = select(v266, v267, (v263 >> 16u));
        float v271 = select(v266, (float)v267, asfloat(v242));
        float v293 = v271;
        [branch]
        if (!v266)
        {
            [branch]
            if (!or((1u == (asuint(v57.y) & 3u)), (0u == asuint(v271))))
            {
                v293 = 0.0f;
            }
            else
            {
                uint v286 = A7.Load(raw_off(A7_base, (v268 * 32u) + 24u));
                v293 = (0.003921569f * (float)(v286 & 255u));
            }
        }
        v295 = v293;
    }
    float v84 = A124.Load(uint3(v7, v5, 0u)).x;
    float v1000287 = abs(v84);
    float2 v304 = asfloat(B4.Load2(raw_off(B4_base, 52u)));
    float v306 = v304.y - v304.x;
    float v311 = mul_legacy(v304.y, v304.x);
    float v319 = mul_legacy(v311, (1.0f / mad(v306, v1000287, v304.x)));
    float v332 = mul_legacy(v319, v196);
    float v405 = 0.0f;
    [branch]
    if (0u != v179)
    {
        float v335 = asfloat(A177[147].x);
        float v344 = v335;
        [branch]
        if (!less_or_greater(v335, (-1.0f)))
        {
            float v342 = asfloat(A177[116].w);
            v344 = v342;
        }
        float v350 = asfloat(B12[12].z);
        float v351 = A164.Load(uint3(v7, v5, 0u)).x;
        float v353 = A83.Load(uint3(v7, v5, 0u)).x;
        float v387 = (-1e+03f);
        [branch]
        if (or((0.0f < v353), (0.0f < v351)))
        {
            bool v360 = v353 > v351;
            float v370 = (-1e+03f);
            [branch]
            if (v360)
            {
                float v367 = asfloat(A24.Load(raw_off(A24_base, 880u)));
                v370 = v367;
            }
            [branch]
            if (v360)
            {
                v387 = v370;
            }
            else
            {
                float v375 = asfloat(B4.Load(raw_off(B4_base, 52u)));
                v387 = mad(mul_legacy(v311, (1.0f / mad(v306, v351, v375))), v196, (-v350));
            }
        }
        v405 = max(max(((v350 - v332) + select(less_or_greater((-1e+03f), v387), v387, v344)), 0.0f), 0.0001f);
    }
    uint v406 = v121 & 31u;
    bool v407 = 26u != v406;
    uint v425 = 0u;
    [branch]
    if (v407)
    {
        uint v412 = select(v407, 1u, 0u);
        uint v413 = QuadReadAcrossX(v412);
        bool v414 = 0u != v413;
        uint v415 = QuadReadAcrossY(v412);
        uint v420 = QuadReadAcrossDiagonal(v412);
        uint v423 = select(and((0u != select(v414, v415, v413)), v414), select((0u != v420), 0u, 3u), select(v414, 2u, 1u));
        v425 = v423;
    }
    uint v427 = select(v407, 0u, (uint)(255.0f * v67.w));
    bool v428 = 3u == v425;
    uint v429 = QuadReadAcrossDiagonal(v427);
    uint v430 = select(v428, v429, v427);
    uint v441 = v430;
    [branch]
    if (!v428)
    {
        uint v433 = QuadReadAcrossX(v430);
        uint v434 = select((1u == v425), v433, v430);
        uint v438 = QuadReadAcrossY(v434);
        v441 = select(and((2u == v425), (1u != v425)), v438, v434);
    }
    uint4 v443 = A177[115];
    float3 v445 = asfloat(A177[116].xyz);
    float2 v449 = asfloat(B12[12].xy);
    float v324 = mul_legacy(v319, v198);
    float v456 = v324 - v449.x;
    float v328 = mul_legacy(v319, v197);
    float v458 = v328 - v449.y;
    float v632 = v445.z;
    float v633 = asfloat(v443.z);
    float v634 = asfloat(v443.y);
    float v635 = v445.y;
    float v636 = asfloat(v443.x);
    float v637 = v445.x;
    [branch]
    if ((v443.w & 8u) != 0u)
    {
        uint wA180 = table_word(tableA, 180u);
        uint A180_base = cbv_base(wA180);
        ByteAddressBuffer A180 = ResourceDescriptorHeap[buf_slot(wA180)];
        float4 v482 = asfloat(A180.Load4(min(A180_base + 0u, RAW_MAX_OFFSET)));
        float4 v488 = asfloat(A180.Load4(min(A180_base + 16u, RAW_MAX_OFFSET)));
        float v500 = mul_legacy(v488.z, 0.5f);
        float v503 = mul_legacy(v488.w, 0.5f);
        float v509 = mul_legacy((v456 - v488.x), (1.0f / v488.z));
        float v515 = mul_legacy((v456 - v482.x), (1.0f / v482.z));
        float v517 = mad((-(v458 - v482.y)), (1.0f / v482.w), 1.0f);
        float v521 = mad((-(v458 - v488.y)), (1.0f / v488.w), 1.0f);
        float4 v527 = A116.SampleLevel(s0, float2(v509, v521), 0.0f);
        float4 v532 = A67.SampleLevel(s0, float2(v515, v517), 0.0f);
        float4 v537 = A156.SampleLevel(s0, float2(v509, v521), 0.0f);
        float4 v542 = A55.SampleLevel(s0, float2(v515, v517), 0.0f);
        float v570 = max(saturate(mul_legacy(abs(((v456 - v500) - v488.x)), (1.0f / v500))), saturate(mul_legacy(abs(((v458 - v503) - v488.y)), (1.0f / v503))));
        float v575 = saturate((5.0000005f * ((-0.8f) + v570)));
        float v582 = (v575 * v575) * mad((-2.0f), v575, 3.0f);
        float v593 = mad(v582, (v532.w - v527.w), v527.w);
        float v597 = mad(v582, (v542.w - v537.w), v537.w);
        v632 = mul_legacy(mad(v582, (v542.z - v537.z), v537.z), v597);
        v633 = mul_legacy(mad(v582, (v532.z - v527.z), v527.z), v593);
        v634 = mul_legacy(mad(v582, (v532.y - v527.y), v527.y), v593);
        v635 = mul_legacy(mad(v582, (v542.y - v537.y), v537.y), v597);
        v636 = mul_legacy(mad(v582, (v532.x - v527.x), v527.x), v593);
        v637 = mul_legacy(mad(v582, (v542.x - v537.x), v537.x), v597);
    }
    float v690 = v632;
    float v691 = v633;
    float v692 = v634;
    float v693 = v635;
    float v694 = v636;
    float v695 = v637;
    if ((v443.w & 40u) == 40u)
    {
        v690 = mul_legacy(v445.z, v632);
        v691 = mul_legacy(asfloat(v443.z), v633);
        v692 = mul_legacy(asfloat(v443.y), v634);
        v693 = mul_legacy(v445.y, v635);
        v694 = mul_legacy(asfloat(v443.x), v636);
        v695 = mul_legacy(v445.x, v637);
    }
    float v740 = v690;
    float v741 = v691;
    float v742 = v692;
    float v743 = v693;
    float v744 = v694;
    float v745 = v695;
    [branch]
    if ((v443.w & 16u) != 0u)
    {
        float4 v700 = asfloat(A177[112]);
        float3 v705 = asfloat(A177[113].xyz);
        v740 = mad(v700.w, (v705.z - v690), v690);
        v741 = mad(v700.w, (v700.z - v691), v691);
        v742 = mad(v700.w, (v700.y - v692), v692);
        v743 = mad(v700.w, (v705.y - v693), v693);
        v744 = mad(v700.w, (v700.x - v694), v694);
        v745 = mad(v700.w, (v705.x - v695), v695);
    }
    float v759 = max(v745, v744);
    float v767 = max_zero((15.0f * v39.z));
    float v768 = mad(v39.x, 0.05859375f, 0.001953125f);
    float v769 = mad(v39.y, 0.9375f, 0.03125f);
    float v770 = floor(v767);
    float v773 = mad(0.0625f, v770, v768);
    float v782 = max(v740, v741);
    float v784 = mad(0.0625f, (1.0f + v770), v768);
    float3 v789 = asfloat(A24.Load3(raw_off(A24_base, 1588u)));
    float3 v794 = A93.SampleLevel(s1, float2(v773, v769), 0.0f).xyz;
    float3 v800 = A93.SampleLevel(s1, float2(v784, v769), 0.0f).xyz;
    float v812 = max(v743, v742);
    float v813 = frac(v767);
    float v815 = select((v813 >= 1.0f), 0.99999994f, v813);
    float v819 = rsqrt(mad(v196, v196, mad(v198, v198, (v197 * v197))));
    float v825 = mad(16.5f, v203, mad(16.5f, v190, mul_legacy(16.5f, v195)));
    float v829 = mul_legacy(v819, v197);
    float v832 = mul_legacy(v819, v198);
    float v839 = mul_legacy(v819, v196);
    float v841 = saturate(((1.0f - v13.x) + v789.x));
    float v846 = mul_legacy(v829, v214);
    float v858 = mad((-v839), v210, mad((-v832), v218, (-v846)));
    float v859 = mad(v789.z, (v789.y - v841), v841);
    float v863 = mad((v800.x - v794.x), v815, v794.x);
    float v864 = mad((v800.y - v794.y), v815, v794.y);
    float v865 = mad((v800.z - v794.z), v815, v794.z);
    float v941 = mad(v839, v210, mad(v832, v218, v846)) * 2.0f;
    bool v943 = v25.y == 0.0f;
    float v949 = mad(v173, 0.5f, 0.5f);
    float v953 = mad(((v75.y + (-1.0f)) + select(v943, 0.0f, (v25.y * (v161 + v161)))), 0.5f, 0.5f);
    float v955 = A110.SampleLevel(s1, float2(v949, v953), 0.0f).x;
    float v960 = asfloat(B4.Load(raw_off(B4_base, 52u)));
    float v968 = mul_legacy(v311, (1.0f / mad(v306, v955, v960)));
    float v972 = mul_legacy(v968, v198);
    float v975 = mul_legacy(v968, v197);
    float v978 = mul_legacy(v968, v196);
    float v1076 = 0.31830987f;
    uint v1077 = 1u;
    float v1078 = 0.0f;
    float v1079 = 1.0f;
    [branch]
    if (and((16.0f > (float)v441), (0u != v441)))
    {
        uint v986 = (uint)(float)v441;
        uint v1032 = ((v986 << 1u) + v986) * 16u;
        uint v997 = A181[(v1032 >> 4u) + 2u].y;
        bool v998 = 2u == v997;
        uint v1017 = 1u;
        float v1018 = v815;
        uint v1019 = asuint(v941);
        [branch]
        if (v998)
        {
            float v1004 = asfloat(A24.Load(raw_off(A24_base, 1620u)));
            [branch]
            if (0.0f > v1004)
            {
                v1017 = 0u;
                v1018 = v859;
                v1019 = 0u;
            }
            else
            {
                float v1011 = asfloat(A24.Load(raw_off(A24_base, 1616u)));
                uint v1015 = 1u;
                if (!(0.0f <= v1011))
                {
                    v1015 = 0u;
                }
                v1017 = 2u;
                v1018 = 0.0f;
                v1019 = v1015;
            }
        }
        float v1021 = mad(0.0721f, v39.z, mad(0.2125f, v39.x, mul_legacy(0.7154f, v39.y)));
        bool v1023 = 0u != select(v998, v1019, 1u);
        float v1026 = select(v1023, v859, v1018);
        float4 v1035 = asfloat(A181[(v1032 >> 4u)]);
        float4 v1042 = asfloat(A181[(v1032 >> 4u) + 1u]);
        float v1048 = asfloat(A181[(v1032 >> 4u) + 2u].x);
        float v1062 = mad((v1035.y - v1035.x), v1021, v1035.x);
        float v1066 = mad((v1042.y - v1042.x), v1021, v1042.x);
        v1076 = (0.31830987f * max(1.0f, v1048));
        v1077 = select(v1023, (1u ^ 0u), v1017);
        v1078 = mad((mad((v1042.w - v1042.z), v1021, v1042.z) - v1066), v1026, v1066);
        v1079 = mad((mad((v1035.w - v1035.z), v1021, v1035.z) - v1062), v1026, v1062);
    }
    float v1080 = asfloat(B12[12].z);
    float v1082 = v972 - v449.x;
    float v1083 = v975 - v449.y;
    float v1084 = v978 - v1080;
    float v1085 = 1.0f - v51.y;
    float v1000065 = QuadReadLaneAt(v1084, 2u);
    float v1000066 = QuadReadLaneAt(v1084, 0u);
    float v1000067 = QuadReadLaneAt(v1082, 1u);
    float v1000068 = QuadReadLaneAt(v1082, 0u);
    float v1000069 = QuadReadLaneAt(v1083, 2u);
    float v1000070 = QuadReadLaneAt(v1083, 0u);
    float v1000071 = QuadReadLaneAt(v1084, 1u);
    float v1000072 = QuadReadLaneAt(v1082, 2u);
    float v1000073 = QuadReadLaneAt(v1083, 1u);
    float v1103 = v1000065 - v1000066;
    float v1106 = v1000067 - v1000068;
    float v1109 = v1000069 - v1000070;
    float v1111 = v1000071 - v1000066;
    float v1113 = v1000072 - v1000068;
    float v1120 = v1000073 - v1000070;
    float v1000074 = QuadReadLaneAt(v972, 2u);
    float v1000075 = QuadReadLaneAt(v972, 0u);
    float v1129 = mad(v1111, v1113, (-mul_legacy(v1106, v1103)));
    float v1000076 = QuadReadLaneAt(v975, 2u);
    float v1137 = mad(v1120, v1103, (-mul_legacy(v1111, v1109)));
    float v1000077 = QuadReadLaneAt(v978, 0u);
    float v1141 = mad(v1106, v1109, (-mul_legacy(v1120, v1113)));
    float v1000078 = QuadReadLaneAt(v975, 1u);
    float v1000079 = QuadReadLaneAt(v975, 0u);
    float v1000080 = QuadReadLaneAt(v972, 1u);
    float v1000081 = QuadReadLaneAt(v978, 1u);
    float v1000082 = QuadReadLaneAt(v978, 2u);
    float v1154 = abs(rsqrt(mad(v1141, v1141, mad(v1137, v1137, (v1129 * v1129)))));
    float v1166 = mul_legacy(abs(v1129), v1154);
    float v1172 = mul_legacy(abs(v1137), v1154);
    uint v1174 = QuadReadAcrossX(asuint(v1079));
    float v1189 = max(max(v1172, v1166), mul_legacy(v1154, abs(v1141)));
    float v1192 = asfloat(v1174) + v1079;
    bool v1194 = v1189 == v1172;
    float v1198 = v1000076 - v1000079;
    float v1204 = v1000078 - v1000079;
    float v1213 = select(v1194, v1198, (v1000074 - v1000075));
    float v1214 = select(v1194, v1204, (v1000080 - v1000075));
    bool v1215 = or((v1189 == v1166), v1194);
    float v1216 = select(v1215, (v1000081 - v1000077), v1204);
    float v1217 = select(v1215, v1084, v1083);
    float v1218 = select(v1215, (v1000082 - v1000077), v1198);
    uint v1219 = QuadReadAcrossX(asuint(v1213));
    uint v1220 = QuadReadAcrossX(asuint(v1214));
    uint v1221 = QuadReadAcrossX(asuint(v1216));
    float v1222 = select(v1194, v1083, v1082);
    uint v1223 = QuadReadAcrossX(asuint(v1218));
    float v1226 = asfloat(v1219) + v1213;
    float v1230 = asfloat(v1220) + v1214;
    float v1234 = asfloat(v1221) + v1216;
    uint v1236 = QuadReadAcrossX(asuint(v1078));
    float v1239 = asfloat(v1223) + v1218;
    float v1000083 = QuadReadAcrossY(v1192);
    uint v1242 = QuadReadAcrossX(asuint(v1222));
    float v1000084 = QuadReadAcrossY(v1234);
    float v1000085 = QuadReadAcrossY(v1226);
    uint v1245 = QuadReadAcrossX(asuint(v1217));
    float v1000086 = QuadReadAcrossY(v1239);
    float v1000087 = QuadReadAcrossY(v1230);
    float v1254 = asfloat(v1245) + v1217;
    float v1258 = asfloat(v1236) + v1078;
    uint v1260 = QuadReadAcrossX(v1077);
    float v1263 = asfloat(v1242) + v1222;
    uint v1272 = select((v1077 < v1260), v1077, v1260);
    float v1275 = mul_legacy(0.25f, (v1000084 + v1234));
    float v1278 = mul_legacy(0.25f, (v1000085 + v1226));
    float v1000088 = QuadReadAcrossY(v1258);
    float v1000089 = QuadReadAcrossY(v1254);
    float v1000090 = QuadReadAcrossY(v1263);
    float v1285 = mul_legacy(0.25f, (v1000086 + v1239));
    float v1288 = mul_legacy(0.25f, (v1000087 + v1230));
    float v1292 = v1000089 + v1254;
    float v1298 = mad(mad(0.25f, (v1192 + v1000083), (-1.0f)), v1085, 1.0f);
    float v1300 = v1000090 + v1263;
    uint v1304 = QuadReadAcrossY(v1272);
    float v1306 = mad(v1285, v1288, (-mul_legacy(v1278, v1275)));
    uint v1308 = select((v1272 < v1304), v1272, v1304);
    float v1313 = mul_legacy((12.5f * v1085), (v1258 + v1000088));
    const uint A22_base = srv_bias(4u);
    float v2376 = 0.0f;
    float v2377 = 0.0f;
    float v2378 = 0.0f;
    float v2379 = 0.0f;
    float v2380 = 0.0f;
    float v2381 = 0.0f;
    float v2382 = 0.0f;
    float v2383 = 0.0f;
    float v2384 = 0.0f;
    float v2385 = 0.0f;
    float v2386 = 0.0f;
    float v2387 = 0.0f;
    uint v2388 = 0u;
    [branch]
    if (less_or_greater(0.0f, v1306))
    {
        float v1330 = 1.0f / v1306;
        float v1335 = mul_legacy(v1285, v1330);
        float v1340 = mul_legacy((-v1278), v1330);
        float v1345 = mul_legacy((-v1275), v1330);
        float v1349 = mul_legacy(v1288, v1330);
        float v1357 = mad(v1345, v1345, (v1335 * v1335));
        float v1358 = mad(v1349, v1349, (v1340 * v1340));
        float v1359 = mad(v1345, v1349, mul_legacy(v1340, v1335));
        float v1364 = asfloat(A22.Load(raw_off(A22_base, 288u)));
        float v1365 = v1358 + v1357;
        float v1373 = 0.5000006f * v1365;
        float v1377 = sqrt(mad(v1373, v1373, mad(v1359, v1359, (-mul_legacy(v1358, v1357)))));
        float v1379 = mad(0.5000006f, v1365, (-v1377));
        float v1380 = mad(0.5000006f, v1365, v1377);
        float v1387 = mad((-v1349), v1349, mad((-v1340), v1340, v1379));
        float v1396 = rsqrt(mad(v1387, v1387, (v1359 * v1359)));
        float v1397 = min(1024.0f, mul_legacy(rsqrt(v1379), sqrt(v1380)));
        float v1408 = mul_legacy(v1396, v1359);
        float v1412 = mul_legacy(v1387, v1396);
        bool v1415 = (-0.0f) < v1412;
        float v1423 = mul_legacy((-v1412), (1.0f / v1408));
        float v1427 = abs(v1423);
        bool v1428 = !(v1427 <= 1.0f);
        float v1431 = select(v1428, (1.0f / v1427), abs(v1423));
        float v1433 = v1431 * v1431;
        bool v1435 = 0.0f > v1408;
        float v1438 = mad(mad(mad(mad(v1433, 0.0208351f, (-0.085133f)), v1433, 0.180141f), v1433, (-0.3302995f)), v1433, 0.999866f);
        float v1444 = max(1.0f, exp2((float)(int)(uint)(int)log2(v1397)));
        uint v1446 = select(v1428, asuint(mad((-v1431), v1438, 1.5707964f)), asuint((v1431 * v1438)));
        float v1448 = max(2.0f, v1444);
        float v1449 = 1.0f / v1444;
        uint v1452 = (asuint(v1444) & 0x7fffffu) | 0x800000u;
        float v1467 = (float)(int)(v1452 * ((asuint(v1449) & 0x7fffffu) | 0x800000u)) * ((abs(v1449) * asfloat((asuint(v1444) & 0x7f800000u))) * 1.1920929e-07f);
        uint v1470 = asuint(v1449) - (uint)(int)round(v1467);
        uint v1474 = (v1452 * ((v1470 & 0x7fffffu) | 0x800000u)) << 1u;
        uint v1481 = (v1470 - select(((int)v1474 > (int)v1452), 1u, 0u)) + select(((int)v1474 < (int)(0u - v1452)), 1u, 0u);
        uint v1482 = select(((((asuint(v1444) >> 23u) & 255u) - 1u) <= 250u), v1481, asuint(v1449));
        float v1484 = v1397 - v1444;
        uint v1487 = select(!(0.0f <= v1423), (v1446 ^ 0x80000000u), v1446);
        bool v1488 = (-0.0f) >= v1412;
        float v1489 = 1.0f / v1448;
        float v1505 = saturate((mul_legacy((-asfloat(v1482)), v1484) + 1.0f));
        bool v1509 = 0.0f == v1408;
        float v1512 = 1.5707964f * v1489;
        uint v1515 = select(and(v1435, v1415), asuint(((-3.1415927f) + asfloat(v1487))), select(and(v1488, v1435), asuint((3.1415927f + asfloat(v1487))), v1487));
        float v1516 = log2(max(0.0001f, mul_legacy(v1364, (rsqrt(v1380) * 0.5f))));
        float v1519 = 1.0f / v1512;
        uint v1522 = (asuint(v1512) & 0x7fffffu) | 0x800000u;
        float v1537 = (float)(int)(v1522 * ((asuint(v1519) & 0x7fffffu) | 0x800000u)) * ((abs(v1519) * asfloat((asuint(v1512) & 0x7f800000u))) * 1.1920929e-07f);
        uint v1540 = asuint(v1519) - (uint)(int)round(v1537);
        uint v1544 = (v1522 * ((v1540 & 0x7fffffu) | 0x800000u)) << 1u;
        uint v1551 = (v1540 - select(((int)v1544 > (int)v1522), 1u, 0u)) + select(((int)v1544 < (int)(0u - v1522)), 1u, 0u);
        float v1557 = frac(v1516);
        float v1559 = select((v1557 >= 1.0f), 0.99999994f, v1557);
        float v1560 = asfloat(select(and(v1509, v1488), 0x3fc90fdbu, select(and(v1509, v1415), 0xbfc90fdbu, v1515)));
        float v1565 = mul_legacy(v1560, asfloat(select(((((asuint(v1512) >> 23u) & 255u) - 1u) <= 250u), v1551, asuint(v1519))));
        float v1567 = (float)(int)(uint)(int)v1565;
        float v1578 = mul_legacy((0.5f + v1567), v1512);
        float v1581 = select((v1560 < v1578), mul_legacy(v1567, v1512), v1578);
        bool v1582 = 1.0f == v1444;
        float v1587 = saturate(mul_legacy(asfloat(v1482), v1484));
        float v1589 = v1560 - v1581;
        float v1591 = 3.1415927f + v1581;
        float v1594 = mad(0.3926991f, v1489, v1581);
        float v1595 = mad(0.7853982f, v1489, v1581);
        float v1601 = saturate(mul_legacy(v1589, (1.2732395f * v1448)));
        float v1602 = select((0.0f >= v1581), v1591, v1581);
        float v1629 = v1601;
        float v1630 = v1589;
        uint v1631 = v1482;
        float v1632 = v1581;
        float v1633 = v1484;
        float v1634 = v1591;
        float v1635 = v1298;
        float v1636 = v1292;
        float v1637 = v1300;
        float v1638 = 0.0f;
        float v1639 = 0.0f;
        float v1640 = v1505;
        float v1641 = 0.0f;
        [branch]
        if (v1582)
        {
            float v1617 = 0.0f;
            float v1618 = 0.0f;
            float v1619 = 1.0f;
            float v1620 = 1.0f;
            float v1621 = 1.0f;
            float v1622 = 0.0f;
            if (v1559 > v1505)
            {
                float v1608 = ((-1.0f) + v1559) + v1587;
                bool v1613 = saturate(select((v1608 == 0.0f), 0.0f, ((1.0f / v1587) * v1608))) <= v1601;
                float v1614 = select(v1613, 0.0f, 1.0f);
                float v1615 = select(v1613, 1.0f, 0.0f);
                v1617 = v1614;
                v1618 = v1615;
                v1619 = v1615;
                v1620 = v1614;
                v1621 = 0.0f;
                v1622 = 1.0f;
            }
            v1629 = mul_legacy(v1601, v1587);
            v1630 = v1617;
            v1631 = asuint(v1622);
            v1632 = v1618;
            v1633 = v1622;
            v1634 = v1617;
            v1635 = v1619;
            v1636 = v1620;
            v1637 = 1.0f;
            v1638 = v1621;
            v1639 = v1622;
            v1640 = 0.0f;
            v1641 = v1618;
        }
        float v1792 = v1630;
        uint v1793 = v1631;
        float v1794 = v1632;
        float v1795 = v1633;
        float v1796 = v1634;
        float v1797 = v1635;
        float v1798 = v1636;
        float v1799 = v1637;
        float v1800 = v1638;
        float v1801 = v1639;
        float v1802 = v1640;
        float v1803 = v1641;
        [branch]
        if (!v1582)
        {
            float v1643 = v1629 + v1629;
            bool v1647 = and((v1643 < v1587), (0.5f > v1629));
            float v1673 = v1643;
            uint v1674 = v1631;
            float v1675 = v1632;
            float v1676 = v1633;
            float v1677 = v1634;
            float v1678 = v1635;
            float v1679 = v1637;
            float v1680 = v1638;
            float v1681 = v1639;
            float v1682 = v1640;
            [branch]
            if (v1647)
            {
                float v1669 = 0.0f;
                float v1670 = 0.0f;
                float v1671 = 0.0f;
                if (v1559 > v1640)
                {
                    float v1653 = v1629 + v1629;
                    float v1655 = 1.0f / v1587;
                    float v1656 = ((-1.0f) + v1559) + v1587;
                    bool v1665 = saturate(select((v1656 == 0.0f), 0.0f, (v1655 * v1656))) <= saturate(select((v1653 == 0.0f), 0.0f, (v1653 * v1655)));
                    v1669 = select(v1665, 0.5f, 0.0f);
                    v1670 = select(v1665, 0.0f, 1.0f);
                    v1671 = 1.0f;
                }
                v1673 = 0.0f;
                v1674 = 0u;
                v1675 = v1669;
                v1676 = v1670;
                v1677 = v1671;
                v1678 = 0.5f;
                v1679 = 1.0f;
                v1680 = 1.0f;
                v1681 = v1671;
                v1682 = 0.0f;
            }
            float v1781 = v1673;
            uint v1782 = v1674;
            float v1783 = v1675;
            float v1784 = v1676;
            float v1785 = v1677;
            float v1786 = v1678;
            float v1787 = v1679;
            float v1788 = v1680;
            float v1789 = v1681;
            float v1790 = v1682;
            [branch]
            if (!v1647)
            {
                float v1684 = (-0.5f) + v1629;
                float v1685 = mad(v1684, (-2.0f), 1.0f);
                bool v1689 = v1685 > v1587;
                float v1741 = (v1684 + v1684);
                uint v1742 = asuint(v1685);
                float v1743 = v1675;
                float v1744 = v1676;
                float v1745 = v1677;
                float v1746 = v1678;
                float v1747 = v1679;
                float v1748 = v1680;
                float v1749 = v1681;
                float v1750 = v1682;
                [branch]
                if (v1689)
                {
                    bool v1693 = v1559 < v1682;
                    float v1733 = 1.0f;
                    uint v1734 = 0u;
                    float v1735 = 0.5f;
                    float v1736 = 1.0f;
                    float v1737 = 0.5f;
                    float v1738 = 1.0f;
                    float v1739 = 1.0f;
                    [branch]
                    if (v1693)
                    {
                        float v1697 = mad(v1682, (-0.5f), 0.5f);
                        float v1698 = 1.0f / v1682;
                        float v1702 = 1.0f / (mad(v1682, 0.5f, 0.5f) - v1697);
                        float v1000289 = abs(v1698);
                        bool v1706 = and(v1693, v1689);
                        float v1000290 = abs(v1702);
                        float v1726 = saturate(mul_zero((v1629 - v1697), select(and((asuint(v1000290) == 0x7f800000u), v1706), v1000290, v1702)));
                        bool v1727 = saturate(mul_legacy(select(and((asuint(v1000289) == 0x7f800000u), v1706), v1000289, v1698), v1559)) <= v1726;
                        float v1728 = select(v1727, 1.0f, 0.0f);
                        float v1730 = select(v1727, 0.0f, 1.0f);
                        v1733 = select(v1727, 1.0f, 0.5f);
                        v1734 = asuint(v1730);
                        v1735 = v1728;
                        v1736 = v1730;
                        v1737 = select(v1727, 0.5f, 1.0f);
                        v1738 = v1728;
                        v1739 = 0.0f;
                    }
                    v1741 = v1733;
                    v1742 = v1734;
                    v1743 = v1735;
                    v1744 = v1736;
                    v1745 = v1736;
                    v1746 = v1737;
                    v1747 = v1738;
                    v1748 = 0.0f;
                    v1749 = v1739;
                    v1750 = 0.0f;
                }
                [branch]
                if (v1689)
                {
                    v1781 = v1741;
                    v1782 = v1742;
                    v1783 = v1743;
                    v1784 = v1744;
                    v1785 = v1745;
                    v1786 = v1746;
                    v1787 = v1747;
                    v1788 = v1748;
                    v1789 = v1749;
                    v1790 = v1750;
                }
                else
                {
                    uint v1775 = 0u;
                    float v1776 = 1.0f;
                    float v1777 = 0.0f;
                    float v1778 = 0.0f;
                    float v1779 = 1.0f;
                    if (v1559 > v1750)
                    {
                        float v1758 = 1.0f / v1587;
                        float v1759 = ((-1.0f) + v1559) + v1587;
                        float v1761 = ((-1.0f) + v1587) + v1741;
                        bool v1770 = saturate(select((v1759 == 0.0f), 0.0f, (v1758 * v1759))) <= saturate(select((v1761 == 0.0f), 0.0f, (v1758 * v1761)));
                        float v1772 = select(v1770, 0.0f, 1.0f);
                        v1775 = select(v1770, 0x3f800000u, 0u);
                        v1776 = select(v1770, 1.0f, 0.5f);
                        v1777 = 1.0f;
                        v1778 = v1772;
                        v1779 = v1772;
                    }
                    v1781 = 1.0f;
                    v1782 = v1775;
                    v1783 = v1776;
                    v1784 = v1777;
                    v1785 = v1778;
                    v1786 = 0.5f;
                    v1787 = 1.0f;
                    v1788 = v1779;
                    v1789 = v1777;
                    v1790 = 1.0f;
                }
            }
            v1792 = v1781;
            v1793 = v1782;
            v1794 = v1783;
            v1795 = v1784;
            v1796 = v1785;
            v1797 = v1786;
            v1798 = v1787;
            v1799 = v1787;
            v1800 = v1788;
            v1801 = v1789;
            v1802 = v1790;
            v1803 = 0.0f;
        }
        uint v1556 = (uint)(int)v1516;
        float v1806 = (float)(int)v1556;
        float v1807 = (float)(int)(1u + v1556);
        float v1808 = exp2(v1806);
        float v1809 = exp2(v1807);
        float v1822 = floor(v162);
        float v1823 = floor(v161);
        float v1825 = v1792 - v1629;
        uint v1841 = ((uint)mad(2.0f, (-trunc((0.5f * v1822))), v1822) << 1u) + (uint)mad(2.0f, (-trunc((0.5f * v1823))), v1823);
        bool v1842 = 1u == v1841;
        bool v1843 = 2u == v1841;
        bool v1844 = 3u == v1841;
        float v1851 = v1802 - v1792;
        float v1858 = asfloat(select(v1844, v1793, select(v1843, asuint(v1799), select(v1842, asuint(v1800), asuint(v1801)))));
        uint v1859 = (uint)v1858;
        float v1860 = select(v1844, v1792, select(v1843, v1797, select(v1842, v1802, v1794)));
        uint v1864 = (uint)(v1860 + v1860);
        float v1868 = select((1u == v1859), (v1444 + v1444), v1444);
        float v1872 = v1794 - v1792;
        float v1877 = select(and((0u == v1859), v1582), 0.0f, select((2u == v1864), v1595, select((1u == v1864), v1594, v1602)));
        float v1886 = select((3u != v1864), v1877, 0.0f);
        bool v1896 = 1u == (uint)select(v1844, v1798, select(v1843, v1796, select(v1842, v1795, v1803)));
        float v1898 = mad(v1886, 0.15915494f, (-trunc((0.15915494f * v1886))));
        float v1900 = select(v1896, v1809, v1808);
        float v1909 = select((v1898 == 0.0f), v1898, (v1898 - round(v1898)));
        float v1910 = v1909 * 6.2831855f;
        float v1912 = abs(v1909);
        float v1914 = select((v1912 == 0.5f), 0.0f, sin(v1910));
        float v1927 = frac((0.1031f * v1868));
        float v1929 = select((v1927 >= 1.0f), 0.99999994f, v1927);
        float v1932 = select((v1912 == 0.25f), 0.0f, cos(v1910));
        float v1933 = frac((0.1031f * mad((-6.2831855f), trunc((0.15915494f * v1886)), v1886)));
        float v1935 = select((v1933 >= 1.0f), 0.99999994f, v1933);
        float v1937 = frac((0.1031f * select(v1896, v1807, v1806)));
        float v1939 = select((v1937 >= 1.0f), 0.99999994f, v1937);
        float v1322 = 0.25f * v1292;
        float v1319 = 0.25f * v1300;
        float v1955 = mul_legacy(select(v1896, (v1809 * v1809), (v1808 * v1808)), v1868);
        float v1971 = 1.0f / (v1797 - v1792);
        float v1977 = mul_legacy(mad(v1932, v1322, (-mul_zero(v1914, v1319))), (1.0f / mul_legacy(v1868, v1900)));
        float v1980 = mad((-0.57735026f), v1977, mul_legacy(mad(v1932, v1319, mul_zero(v1914, v1322)), (1.0f / v1900)));
        float v1981 = mad(v1929, (33.33f + v1939), mad(v1939, (33.33f + v1929), (v1935 * (33.33f + v1935))));
        float v1984 = 1.1547005f * v1977;
        float v1993 = mul_legacy((v1796 - v1798), v1971);
        float v1994 = frac(v1980);
        float v1996 = select((v1994 >= 1.0f), 0.99999994f, v1994);
        float v1999 = frac(v1984);
        float v2001 = select((v1999 >= 1.0f), 0.99999994f, v1999);
        float v2010 = -mul_legacy((v1799 - asfloat(v1793)), v1971);
        uint v2012 = (uint)(int)floor(v1980);
        float v2013 = (1.0f - v1996) - v2001;
        uint v2014 = (uint)(int)floor(v1984);
        float v2015 = frac(mul_legacy(mad(2.0f, v1981, (v1935 + v1939)), (v1981 + v1929)));
        float v2018 = mad(v2010, v1872, (v1801 - asfloat(v1793)));
        float v2019 = mad(v2010, v1825, (asfloat(v1793) - v1587));
        float v2021 = 1.0f / mad(v2010, v1851, (v1800 - asfloat(v1793)));
        float v2028 = select(((-0.0f) < v2013), 0.0f, 1.0f);
        uint v2032 = (uint)(int)v2028;
        uint v2036 = (0xc083c5u * ((uint)(4.2949673e+09f * select((v2015 >= 1.0f), 0.99999994f, v2015)) & 16777215u)) + 0x3c6ef35fu;
        float v2041 = mul_legacy(mad((-v1993), v1851, (v1795 - v1798)), v2021);
        uint v2044 = (uint)(int)(1.0f - v2028);
        float v2047 = mad(v2019, v2041, mad(v1993, v1825, (v1559 - v1798)));
        uint v2050 = (0xc083c5u * ((v2032 + v2012) & 16777215u)) + 0x3c6ef35fu;
        uint v2053 = (0xc083c5u * ((v2032 + v2014) & 16777215u)) + 0x3c6ef35fu;
        float v2056 = 1.0f / mad((-v2018), v2041, mad((-v1993), v1872, (v1803 - v1798)));
        uint v2058 = v2036 & 16777215u;
        uint v2059 = (v2053 & 16777215u) * v2058;
        uint v2060 = v2059 + v2050;
        uint v2063 = (0xc083c5u * ((v2044 + v2014) & 16777215u)) + 0x3c6ef35fu;
        uint v2067 = v2060 & 16777215u;
        uint v2069 = (v2067 * v2058) + v2053;
        uint v2072 = ((v2063 & 16777215u) * v2058) + v2050;
        uint v2073 = v2059 + ((0xc083c5u * ((v2044 + v2012) & 16777215u)) + 0x3c6ef35fu);
        uint v2076 = v2072 & 16777215u;
        uint v2078 = (v2076 * v2058) + v2063;
        uint v2079 = v2073 & 16777215u;
        uint v2081 = (v2079 * v2058) + v2053;
        uint v2084 = (v2067 * (v2069 & 16777215u)) + v2036;
        uint v2086 = (v2069 >> 12u) ^ v2069;
        uint v2089 = (v2076 * (v2078 & 16777215u)) + v2036;
        uint v2093 = (v2079 * (v2081 & 16777215u)) + v2036;
        uint v2102 = (v2084 >> 12u) ^ v2084;
        uint v2103 = (v2081 >> 12u) ^ v2081;
        uint v2104 = (v2093 >> 12u) ^ v2093;
        uint v2105 = (v2078 >> 12u) ^ v2078;
        uint v2106 = (v2089 >> 12u) ^ v2089;
        float v2111 = mul_legacy(v2047, v2056);
        float v2127 = mad(v2111, v2018, v2019);
        uint v2128 = (((v2086 & 16777215u) * (v2102 & 16777215u)) + ((v2060 >> 12u) ^ v2060)) & 16777215u;
        uint v2129 = (((v2103 & 16777215u) * (v2104 & 16777215u)) + ((v2073 >> 12u) ^ v2073)) & 16777215u;
        uint v2130 = (((v2105 & 16777215u) * (v2106 & 16777215u)) + ((v2072 >> 12u) ^ v2072)) & 16777215u;
        float v2135 = mul_legacy((-v2127), v2021);
        float v2142 = mad(1.1920929e-07f, (float)v2128, (-1.0f));
        float v2145 = mad(1.1920929e-07f, (float)v2130, (-1.0f));
        float v2147 = mad(1.1920929e-07f, (float)v2129, (-1.0f));
        float v2149 = mad(v2111, v1872, mad(v2135, v1851, v1825));
        float v2150 = abs(v2142);
        float v2156 = abs(v2145);
        float v2159 = abs(v2147);
        float v2171 = max(((-0.247836f) + v2150), 0.0f);
        float v2177 = max(((-0.247836f) + v2156), 0.0f);
        float v2181 = max(((-0.247836f) + v2159), 0.0f);
        float v2186 = select(v1844, mad(v2149, v1971, mad(v2127, v2021, mad((-v2047), v2056, 1.0f))), select(v1843, mul_legacy((-v2149), v1971), select(v1842, v2135, v2111)));
        float v2188 = mad(v2028, 2.0f, (-1.0f));
        uint v2222 = ((v2128 * (v2102 & 16777215u)) + v2086) & 16777215u;
        float v2239 = mul_zero(mad(1.2533141f, v2150, (-(0.256091f * log2(mad((-1.76662f), (v2171 * v2171), 1.0f))))), v1313);
        float v2246 = mul_zero(mad(1.2533141f, v2156, (-(0.256091f * log2(mad((-1.76662f), (v2177 * v2177), 1.0f))))), v1313);
        float v1316 = 32.0f * v1298;
        float v2249 = mad(v2239, asfloat(select(less_or_greater(0.0f, v2142), (0x3f800000u | (asuint(v2142) & 0x80000000u)), 0u)), v1316);
        float v2254 = mul_zero(mad(1.2533141f, v2159, (-(0.256091f * log2(mad((-1.76662f), (v2181 * v2181), 1.0f))))), v1313);
        float v2256 = mad(v2246, asfloat(select(less_or_greater(0.0f, v2145), (0x3f800000u | (asuint(v2145) & 0x80000000u)), 0u)), v1316);
        float v2267 = mad(v2254, asfloat(select(less_or_greater(0.0f, v2147), (0x3f800000u | (asuint(v2147) & 0x80000000u)), 0u)), v1316);
        uint v2299 = ((v2130 * (v2106 & 16777215u)) + v2105) & 16777215u;
        uint v2305 = ((v2129 * (v2104 & 16777215u)) + v2103) & 16777215u;
        float v2329 = max(0.0001f, (exp2((1.442695f * min(max(v2256, 0.0f), 5e+01f))) * v1955));
        float v2332 = max(0.0001f, (exp2((1.442695f * min(max(v2249, 0.0f), 5e+01f))) * v1955));
        float v2333 = max(0.0001f, (exp2((1.442695f * min(max(v2267, 0.0f), 5e+01f))) * v1955));
        v2376 = (3.0517578e-05f * (float)v2222);
        v2377 = mul_legacy(v2333, v2186);
        v2378 = (3.0517578e-05f * (float)(((v2128 * v2222) + v2102) & 16777215u));
        v2379 = (3.0517578e-05f * (float)v2299);
        v2380 = (3.0517578e-05f * (float)v2305);
        v2381 = (3.0517578e-05f * (float)(((v2130 * v2299) + v2106) & 16777215u));
        v2382 = (3.0517578e-05f * (float)(((v2129 * v2305) + v2104) & 16777215u));
        v2383 = mul_legacy(v2332, v2186);
        v2384 = mul_legacy(mul_legacy(v2013, v2188), (1.0f / (-v2332)));
        v2385 = mul_legacy(v2329, v2186);
        v2386 = mul_legacy((1.0f / v2329), mad(v2001, (-v2188), v2028));
        v2387 = mul_legacy((1.0f / v2333), mad((-v2188), v1996, v2028));
        v2388 = 1u;
    }
    float v2546 = v203;
    float v2547 = v195;
    float v2548 = v190;
    if (0.0f < v405)
    {
        float v2512 = sqrt(v190);
        float v2513 = sqrt(v195);
        float v2514 = sqrt(v203);
        float v2529 = saturate(mul_legacy(mad(2.33f, v2512, (-0.33000004f)), (1.0f / mad((-0.33000004f), v2512, 2.33f))));
        float v2535 = saturate(mul_legacy(mad(2.33f, v2513, (-0.33000004f)), (1.0f / mad((-0.33000004f), v2513, 2.33f))));
        float v2542 = saturate(mul_legacy(mad(2.33f, v2514, (-0.33000004f)), (1.0f / mad((-0.33000004f), v2514, 2.33f))));
        v2546 = (v2542 * v2542);
        v2547 = (v2535 * v2535);
        v2548 = (v2529 * v2529);
    }
    float v2591 = 0.0f;
    [branch]
    if (65535u != v205)
    {
        uint v2573 = A42.Load(raw_off(A42_base, (v205 * 48u) + 12u));
        uint v2582 = A7.Load(raw_off(A7_base, ((v2573 >> 16u) * 32u) + 4u));
        [branch]
        if (1u == ((v2582 >> 2u) & 1u))
        {
            float v2589 = asfloat(A178[30].w);
            v2591 = v2589;
        }
        else
        {
            v2591 = 0.0f;
        }
    }
    uint v2593 = A178[3].x;
    float v2833 = 0.0f;
    [branch]
    if (v2593 != 0u)
    {
        float2 v2604 = asfloat(B4.Load2(raw_off(B4_base, 68u)));
        uint v2611 = ((uint)v2604.x + 15u) >> 4u;
        uint v2618 = min((((v2611 * (v5 >> 4u)) + (v7 >> 4u)) + (((((uint)v2604.y + 15u) >> 4u) * v2611) << 1u)), 0x7ffffffu);
        float v2619 = A4.Load(v2618).x;
        float v2622 = A95.Load(uint3(v7, v5, 0u)).x;
        float v2625 = v2622 * v2622;
        float v2831 = v2625;
        [branch]
        if (1u == ((asuint(v2619) >> 14u) & 1u))
        {
            uint v2630 = 0xffffffffu + v7;
            uint v2631 = 0xffffffffu + v5;
            uint v2632 = 1u + v7;
            uint v2633 = 1u + v5;
            uint v2634 = 0xfffffffeu + v7;
            uint v2635 = 0xfffffffeu + v5;
            uint v2636 = 2u + v5;
            uint v2637 = 0xfffffffcu + v7;
            uint v2638 = 4u + v7;
            uint v2639 = 0xfffffffcu + v5;
            uint v2640 = 4u + v5;
            float v2643 = 0.00275f * v1000287;
            float v2644 = A110.Load(uint3(v2630, v2631, 0u)).x;
            float v2646 = A110.Load(uint3(v2632, v2631, 0u)).x;
            float v2648 = A95.Load(uint3(v2630, v2631, 0u)).x;
            float v2650 = A110.Load(uint3(v2630, v2633, 0u)).x;
            float v2652 = A95.Load(uint3(v2632, v2631, 0u)).x;
            float v2654 = A110.Load(uint3(v2632, v2633, 0u)).x;
            float v2656 = A95.Load(uint3(v2630, v2633, 0u)).x;
            float v2658 = A110.Load(uint3(v2634, v5, 0u)).x;
            float v2660 = A95.Load(uint3(v2632, v2633, 0u)).x;
            uint v2662 = 2u + v7;
            float v2663 = A110.Load(uint3(v2662, v5, 0u)).x;
            float v2665 = A95.Load(uint3(v2634, v5, 0u)).x;
            float v2667 = A110.Load(uint3(v7, v2635, 0u)).x;
            float v2669 = A95.Load(uint3(v2662, v5, 0u)).x;
            float v2671 = A110.Load(uint3(v7, v2636, 0u)).x;
            float v2673 = A95.Load(uint3(v7, v2635, 0u)).x;
            float v2675 = A110.Load(uint3(v2637, v5, 0u)).x;
            float v2677 = A95.Load(uint3(v7, v2636, 0u)).x;
            float v2679 = A110.Load(uint3(v2638, v5, 0u)).x;
            float v2681 = A95.Load(uint3(v2637, v5, 0u)).x;
            float v2683 = A110.Load(uint3(v7, v2639, 0u)).x;
            float v2685 = A95.Load(uint3(v2638, v5, 0u)).x;
            float v2687 = A110.Load(uint3(v7, v2640, 0u)).x;
            float v2689 = A95.Load(uint3(v7, v2639, 0u)).x;
            float v2691 = A95.Load(uint3(v7, v2640, 0u)).x;
            bool v2697 = abs((v2644 - v1000287)) < v2643;
            float v2699 = select(v2697, 2.0f, 1.0f);
            bool v2701 = abs((v2646 - v1000287)) < v2643;
            float v2702 = select(v2697, mad(v2648, v2648, v2625), v2625);
            bool v2711 = abs((v2650 - v1000287)) < v2643;
            float v2712 = select(v2701, (1.0f + v2699), v2699);
            float v2713 = select(v2701, mad(v2652, v2652, v2702), v2702);
            bool v2722 = abs((v2654 - v1000287)) < v2643;
            float v2723 = select(v2711, (1.0f + v2712), v2712);
            float v2724 = select(v2711, mad(v2656, v2656, v2713), v2713);
            bool v2730 = abs((v2658 - v1000287)) < v2643;
            float v2731 = select(v2722, (1.0f + v2723), v2723);
            float v2738 = select(v2722, mad(v2660, v2660, v2724), v2724);
            float v2740 = select(v2730, (1.0f + v2731), v2731);
            bool v2745 = abs((v2663 - v1000287)) < v2643;
            float v2749 = select(v2730, mad(v2665, v2665, v2738), v2738);
            float v2751 = select(v2745, (1.0f + v2740), v2740);
            bool v2756 = abs((v2667 - v1000287)) < v2643;
            float v2760 = select(v2745, mad(v2669, v2669, v2749), v2749);
            float v2762 = select(v2756, (1.0f + v2751), v2751);
            bool v2767 = abs((v2671 - v1000287)) < v2643;
            float v2771 = select(v2756, mad(v2673, v2673, v2760), v2760);
            float v2773 = select(v2767, (1.0f + v2762), v2762);
            bool v2778 = abs((v2675 - v1000287)) < v2643;
            float v2782 = select(v2767, mad(v2677, v2677, v2771), v2771);
            float v2784 = select(v2778, (1.0f + v2773), v2773);
            bool v2789 = abs((v2679 - v1000287)) < v2643;
            float v2793 = select(v2778, mad(v2681, v2681, v2782), v2782);
            float v2796 = select(v2789, (1.0f + v2784), v2784);
            bool v2801 = abs((v2683 - v1000287)) < v2643;
            float v2805 = select(v2789, mad(v2685, v2685, v2793), v2793);
            bool v2807 = abs((v2687 - v1000287)) < v2643;
            float v2808 = select(v2801, (1.0f + v2796), v2796);
            float v2815 = select(v2801, mad(v2689, v2689, v2805), v2805);
            v2831 = (select(v2807, mad(v2691, v2691, v2815), v2815) * (1.0f / select(v2807, (1.0f + v2808), v2808)));
        }
        v2833 = v2831;
    }
    uint wB11 = table_word(tableB, 11u);
    uint B11_base = cbv_base(wB11);
    ByteAddressBuffer B11 = ResourceDescriptorHeap[buf_slot(wB11)];
    float4 v2851 = asfloat(B11.Load4(min(B11_base + 528u, RAW_MAX_OFFSET)));
    float4 v2857 = asfloat(B11.Load4(min(B11_base + 544u, RAW_MAX_OFFSET)));
    float4 v2863 = asfloat(B11.Load4(min(B11_base + 560u, RAW_MAX_OFFSET)));
    float v2892 = v2851.w + mad(v2851.z, v332, mad(v2851.y, v328, mul_legacy(v2851.x, v324)));
    float v2893 = v2857.w + mad(v2857.z, v332, mad(v2857.y, v328, mul_legacy(v2857.x, v324)));
    float v2894 = v2863.w + mad(v2863.z, v332, mad(v2863.y, v328, mul_legacy(v2863.x, v324)));
    float v2895 = mad(v2892, 2.0f, (-1.0f));
    float v2896 = mad(v2893, 2.0f, (-1.0f));
    float v2931 = 1.0f;
    float v2932 = 0.0f;
    float v2933 = 0.0f;
    float v2934 = 0.0f;
    [branch]
    if (!or((abs(v2896) > 1.0f), (abs(v2895) > 1.0f)))
    {
        float v1000291 = abs(v2895);
        float v1000292 = abs(v2896);
        float3 v2911 = A117.SampleLevel(s0, float2(v2892, v2893), 1.0f).xyz;
        float v2923 = select(((asuint(v1000291) | asuint(v1000292)) == 0u), asfloat((asuint(v1000291) & asuint(v1000292))), max(v1000291, v1000292));
        v2931 = saturate((1e+01f * ((-0.9f) + v2923)));
        v2932 = v2911.x;
        v2933 = v2911.y;
        v2934 = v2911.z;
    }
    float v2941 = v332 - v1080;
    float v2960 = A160.Load(uint3(v7, v5, 0u)).x;
    float2 v2964 = asfloat(A178[29].zw);
    float2 v2885 = asfloat(A22.Load2(raw_off(A22_base, 580u)));
    float v2968 = saturate((exp2(((-1.442695f) * min(v2934, max(mad(v2933, v2894, (-v2932)), 0.0f)))) + v2885.y));
    float v2975 = mad((v2885.x - v2968), v2931, v2968);
    float v2983 = smax(select((1u == ((asuint(v57.y) >> 3u) & 1u)), 1.0f, 0.0f), v2960);
    float v3809 = 0.0f;
    uint v3810 = 0u;
    [branch]
    if (!and((v2964.x <= 0.0f), (v2964.y <= 0.0f)))
    {
        uint v2997 = v7 & 0xfffffffeu;
        uint v2998 = v5 & 0xfffffffeu;
        float4 v3002 = asfloat(B4.Load4(raw_off(B4_base, 68u)));
        float v3008 = select((v3002.z == 0.0f), 0.0f, (v3002.z * (1.0f + (float)v7)));
        float v3011 = select((v3002.w == 0.0f), 0.0f, (v3002.w * (1.0f + (float)v5)));
        float4 v3014 = B9.GatherRed(s0, float2(v3008, v3011));
        float v3028 = saturate((0.032258064f * (float)((asuint(v3014.x) >> 6u) & 31u)));
        float v3032 = saturate((0.032258064f * (float)((asuint(v3014.y) >> 6u) & 31u)));
        uint v3034 = asuint(v3014.w) & 63u;
        float v3039 = saturate((0.032258064f * (float)((asuint(v3014.z) >> 6u) & 31u)));
        float v3045 = saturate((0.032258064f * (float)((asuint(v3014.w) >> 6u) & 31u)));
        float v3050 = saturate((0.032258064f * (float)((asuint(v3014.x) >> 11u) & 31u)));
        float v3054 = saturate((0.015873017f * (float)(asuint(v3014.x) & 63u)));
        float v3059 = saturate((0.032258064f * (float)((asuint(v3014.y) >> 11u) & 31u)));
        float v3063 = saturate((0.015873017f * (float)(asuint(v3014.y) & 63u)));
        float v3068 = saturate((0.032258064f * (float)((asuint(v3014.z) >> 11u) & 31u)));
        float v3072 = saturate((0.015873017f * (float)(asuint(v3014.z) & 63u)));
        float v3076 = saturate((0.032258064f * (float)((asuint(v3014.w) >> 11u) & 31u)));
        float v3079 = saturate((0.015873017f * (float)v3034));
        bool v3082 = or((0.0f < v3045), or((0.0f < v3039), or((0.0f < v3032), (0.0f < v3028))));
        uint v2393 = A24.Load(raw_off(A24_base, 1520u));
        float2 v962 = asfloat(B4.Load2(raw_off(B4_base, 52u)));
        Texture2D<float4> A155 = A155_A50_A57[0];
        float v3437 = (float)v3034;
        float v3438 = (float)v5;
        float v3439 = (float)v7;
        uint v3440 = v2998;
        uint v3441 = v3034;
        uint v3442 = v2997;
        float v3443 = v458;
        float v3444 = v3028;
        float v3445 = v3039;
        float v3446 = v3032;
        float v3447 = v3054;
        float v3448 = v3063;
        [branch]
        if (v3082)
        {
            uint v3087 = 2u + v2998;
            uint v3088 = 2u + v2997;
            uint v3090 = (uint)(v3002.x + (-1.0f));
            uint v3091 = (uint)(v3002.y + (-1.0f));
            float v3093 = v962.y - v962.x;
            float v3094 = frac((0.5f * (float)v7));
            float v3096 = select((v3094 >= 1.0f), 0.99999994f, v3094);
            uint v3098 = select((v3090 < v2997), v3090, v2997);
            uint v3100 = select((v3091 < v3087), v3091, v3087);
            uint v3102 = select((v3090 < v3088), v3090, v3088);
            uint v3104 = select((v3091 < v2998), v3091, v2998);
            float v3105 = frac((0.5f * (float)v5));
            float v3107 = select((v3105 >= 1.0f), 0.99999994f, v3105);
            float v3109 = 1.0f - v3096;
            float v3114 = mul_legacy(v962.y, v962.x);
            float v3115 = A110.Load(uint3(v3098, v3100, 0u)).x;
            float v3117 = A110.Load(uint3(v3102, v3100, 0u)).x;
            float v3119 = A110.Load(uint3(v3098, v3104, 0u)).x;
            float v3121 = A110.Load(uint3(v3102, v3104, 0u)).x;
            float v3123 = 1.0f - v3107;
            float v3126 = 0.125f * max(1e-05f, v319);
            float v3139 = v3123 * v3096;
            float v3142 = v3109 * v3107;
            float v3144 = asfloat(A177[172].w);
            float2 v3146 = asfloat(A178[30].yz);
            float v3162 = select((abs(mad(v3114, (1.0f / mad(v3093, v3115, v962.x)), (-v319))) < v3126), 1.0f, 0.0f);
            float v3177 = (v3107 * v3096) * select((abs(mad(v3114, (1.0f / mad(v3093, v3117, v962.x)), (-v319))) < v3126), 1.0f, 0.0f);
            float v3183 = v3142 * v3162;
            float v3189 = (v3123 * v3109) * select((abs(mad(v3114, (1.0f / mad(v3093, v3119, v962.x)), (-v319))) < v3126), 1.0f, 0.0f);
            float v3190 = select((abs(mad(v3114, (1.0f / mad(v3093, v3121, v962.x)), (-v319))) < v3126), 1.0f, 0.0f);
            float v3210 = v3139 * v3190;
            float v3219 = 1.0f / (mad(v3142, v3162, v3177) + mad(v3139, v3190, v3189));
            float v3220 = mad(v3072, v3210, mad(v3079, v3189, mad(v3054, v3183, (v3063 * v3177))));
            float v3221 = mad(v3039, v3210, mad(v3045, v3189, mad(v3028, v3183, (v3032 * v3177))));
            float v3229 = saturate(mul_legacy(v3220, v3219));
            float v3236 = saturate((mul_zero((-v3220), v3219) + 1.0f));
            float v3246 = saturate(mul_legacy(mad(v3068, v3210, mad(v3076, v3189, mad(v3050, v3183, (v3059 * v3177)))), v3219));
            float v3247 = 0.2f + v3229;
            float v3255 = mad((-v3146.x), v3229, (-0.5f));
            float v3267 = mul_legacy(v2964.y, mul_legacy(v3236, v3246));
            bool v3270 = 0.0f < v3267;
            float v3279 = mul_legacy(mul_legacy(v2964.x, saturate(mul_legacy(v3221, v3219))), mad(v3146.y, (mad((1.0f / (v3247 * v3247)), 0.04f, (-0.0286f)) - v3236), v3236));
            float v3286 = mul_legacy(v3144, v3229);
            bool v3288 = 0.0f < v3279;
            float v3293 = mul_legacy(exp2(v3255), v2941);
            float v3424 = v3267;
            float v3425 = (float)v5;
            float v3426 = (float)v7;
            uint v3427 = asuint(v3286);
            uint v3428 = asuint(v3279);
            uint v3429 = asuint(v3293);
            float v3430 = v458;
            float v3431 = v3255;
            float v3432 = v3039;
            float v3433 = v3221;
            [branch]
            if (or(v3288, v3270))
            {
                float v3305 = 5.588238f * (float)(v2393 & 63u);
                float v3311 = saturate(((abs(v218) + (-0.5f)) * 2.0f));
                float v3319 = asfloat(A24.Load(raw_off(A24_base, 1544u)));
                float3 v3326 = asfloat(uint3(A177[117].w, A177[118].xy));
                float v3329 = asfloat(A177[118].w);
                float v3330 = frac(mad(0.06711056f, (v3305 + (float)v7), (0.00583715f * (v3305 + (float)v5))));
                float v3333 = v3311 + saturate(((abs(v214) + (-0.5f)) * 2.0f));
                float v3338 = frac((52.982918f * select((v3330 >= 1.0f), 0.99999994f, v3330)));
                float v3345 = (v3333 + saturate(((abs(v210) + (-0.5f)) * 2.0f))) * select((v3338 >= 1.0f), 0.99999994f, v3338);
                float v3348 = mul_legacy(0.023873242f, v3319);
                bool v3353 = v3345 < v3311;
                bool v3356 = or(v3288, v3270);
                float v3359 = select(select(v3353, v3356, and((v3345 < v3333), v3356)), v3293, v458);
                float v3361 = select(and(v3353, v3356), v458, v456);
                float v3372 = mad(v3326.z, v3359, 0.5f);
                float v3377 = 0.075f * mad(v3326.z, v3359, v3348);
                float v3380 = 0.075f * mul_legacy(v3326.z, v3361);
                float v3381 = mad(v3326.z, v3361, 0.5f) - v3348;
                float v3386 = max_zero(log2(mad(v3286, v3329, 1.0f)));
                float3 v3390 = A84.SampleLevel(s2, float2(v3380, v3377), 0.0f).xyz;
                float v3393 = mad(v3326.z, v3359, v3390.z);
                float v3395 = mad(v3326.z, v3361, v3348) + v3390.y;
                float v3397 = v3372 - v3390.z;
                float v3398 = v3381 - v3390.y;
                float3 v3399 = A155.SampleLevel(s2, float2(v3398, v3397), v3386).xyz;
                float3 v3401 = A155.SampleLevel(s2, float2(v3395, v3393), v3386).xyz;
                float v3411 = mul_legacy(v3326.x, ((v3399.z + v3401.z) * 0.5f));
                v3424 = mul_legacy(v3411, v3267);
                v3425 = v3411;
                v3426 = v3401.z;
                v3427 = asuint(v3386);
                v3428 = asuint(mul_legacy(v3411, v3279));
                v3429 = asuint(v3393);
                v3430 = v3395;
                v3431 = v3381;
                v3432 = v3348;
                v3433 = v3372;
            }
            v3437 = v3424;
            v3438 = v3425;
            v3439 = v3426;
            v3440 = v3427;
            v3441 = v3428;
            v3442 = v3429;
            v3443 = v3430;
            v3444 = v3431;
            v3445 = v3432;
            v3446 = v3433;
            v3447 = v3229;
            v3448 = v3220;
        }
        float v3806 = v3437;
        uint v3807 = v3441;
        [branch]
        if (!v3082)
        {
            bool v3450 = 0.0f < v3059;
            bool v3451 = 0.0f < v3050;
            bool v3452 = 0.0f < v3068;
            bool v3453 = 0.0f < v3076;
            [branch]
            if (!or(v3453, or(v3452, or(v3451, v3450))))
            {
                v3806 = 0.0f;
                v3807 = 0u;
            }
            else
            {
                uint v3461 = 2u + v3440;
                uint v3462 = 2u + v3442;
                uint v3467 = (uint)(v3002.x + (-1.0f));
                uint v3468 = (uint)(v3002.y + (-1.0f));
                float v3473 = v962.y - v962.x;
                float v3474 = frac(mul_legacy(0.5f, v3439));
                float v3476 = select((v3474 >= 1.0f), 0.99999994f, v3474);
                uint v3478 = select((v3467 < v3442), v3467, v3442);
                uint v3480 = select((v3468 < v3461), v3468, v3461);
                uint v3482 = select((v3467 < v3462), v3467, v3462);
                uint v3484 = select((v3468 < v3440), v3468, v3440);
                float v3485 = frac((0.5f * v3438));
                float v3487 = select((v3485 >= 1.0f), 0.99999994f, v3485);
                float v3489 = 1.0f - v3476;
                float v3494 = mul_legacy(v962.y, v962.x);
                float v3495 = A110.Load(uint3(v3478, v3480, 0u)).x;
                float v3497 = A110.Load(uint3(v3482, v3480, 0u)).x;
                float v3499 = A110.Load(uint3(v3478, v3484, 0u)).x;
                float v3501 = A110.Load(uint3(v3482, v3484, 0u)).x;
                float v3503 = 1.0f - v3487;
                float v3506 = 0.125f * max(1e-05f, v319);
                float v3519 = mul_legacy(v3503, v3476);
                float v3522 = mul_legacy(v3489, v3487);
                float v3524 = asfloat(A177[172].w);
                float2 v3526 = asfloat(A178[30].yz);
                bool v3544 = or(or(v3453, or(v3452, v3451)), v3450);
                float v3546 = select(and((abs(mad(v3494, (1.0f / mad(v3473, v3495, v962.x)), (-v319))) < v3506), v3544), 1.0f, 0.0f);
                float v3551 = select(and((abs(mad(v3494, (1.0f / mad(v3473, v3497, v962.x)), (-v319))) < v3506), v3544), 1.0f, 0.0f);
                float v3555 = select(and((abs(mad(v3494, (1.0f / mad(v3473, v3499, v962.x)), (-v319))) < v3506), v3544), 1.0f, 0.0f);
                float v3563 = mul_zero(v3551, mul_legacy(v3487, v3476));
                float v3569 = mul_zero(v3546, v3522);
                float v3575 = mul_legacy(mul_legacy(v3503, v3489), v3555);
                float v3577 = select(and((abs(mad(v3494, (1.0f / mad(v3473, v3501, v962.x)), (-v319))) < v3506), v3544), 1.0f, 0.0f);
                float v3599 = mul_legacy(v3519, v3577);
                float v3610 = 1.0f / (mad(v3522, v3546, v3563) + mad(v3519, v3577, v3575));
                float v3611 = mad(v3072, v3599, mad(v3079, v3575, mad(v3447, v3569, mul_zero(v3448, v3563))));
                float v3620 = saturate(mul_legacy(v3611, v3610));
                float v3627 = saturate((mul_legacy((-v3611), v3610) + 1.0f));
                float v3631 = mul_legacy(mad(v3445, v3599, mad(v3045, v3575, mad(v3444, v3569, mul_legacy(v3446, v3563)))), v3610);
                float v3637 = saturate(mul_legacy(mad(v3068, v3599, mad(v3076, v3575, mad(v3050, v3569, mul_zero(v3059, v3563)))), v3610));
                float v3638 = 0.2f + v3620;
                float v3646 = mad((-v3526.x), v3620, (-0.5f));
                float v3657 = mul_legacy(v2964.y, mul_legacy(v3627, v3637));
                bool v3660 = 0.0f < v3657;
                float v3669 = mul_legacy(mul_legacy(v2964.x, saturate(v3631)), mad(v3526.y, (mad((1.0f / (v3638 * v3638)), 0.04f, (-0.0286f)) - v3627), v3627));
                float v3676 = mul_zero(v3620, v3524);
                bool v3677 = 0.0f < v3669;
                [branch]
                if (!or(v3677, v3660))
                {
                    v3806 = v3657;
                    v3807 = asuint(v3669);
                }
                else
                {
                    float v3694 = 5.588238f * (float)(v2393 & 63u);
                    float v3700 = saturate(((abs(v218) + (-0.5f)) * 2.0f));
                    float v3708 = asfloat(A24.Load(raw_off(A24_base, 1544u)));
                    float3 v3715 = asfloat(uint3(A177[117].w, A177[118].xy));
                    float v3718 = asfloat(A177[118].w);
                    float v3719 = frac(mad(0.06711056f, (v3694 + v3439), (0.00583715f * (v3694 + v3438))));
                    float v3722 = v3700 + saturate(((abs(v214) + (-0.5f)) * 2.0f));
                    float v3727 = frac((52.982918f * select((v3719 >= 1.0f), 0.99999994f, v3719)));
                    float v3734 = mul_zero((v3722 + saturate(((abs(v210) + (-0.5f)) * 2.0f))), select((v3727 >= 1.0f), 0.99999994f, v3727));
                    float v3737 = 0.023873242f * v3708;
                    bool v3741 = v3734 < v3700;
                    bool v3745 = select(v3677, v3544, and(v3660, v3544));
                    float v3748 = select(select(v3741, v3745, and((v3734 < v3722), v3745)), mul_legacy(exp2(v3646), v2941), v3443);
                    float v3750 = select(and(v3741, v3745), v3443, v456);
                    float v3765 = 0.075f * mad(v3715.z, v3748, v3737);
                    float v3768 = 0.075f * mul_legacy(v3715.z, v3750);
                    float v3773 = max(log2(mad(v3676, v3718, 1.0f)), 0.0f);
                    float3 v3776 = A84.SampleLevel(s2, float2(v3768, v3765), 0.0f).xyz;
                    float v3779 = mad(v3715.z, v3748, v3776.z);
                    float v3780 = mad(v3715.z, v3750, v3737) + v3776.y;
                    float v3781 = mad(v3715.z, v3748, 0.5f) - v3776.z;
                    float v3782 = (mad(v3715.z, v3750, 0.5f) - v3737) - v3776.y;
                    float3 v3783 = A155.SampleLevel(s2, float2(v3782, v3781), v3773).xyz;
                    float3 v3785 = A155.SampleLevel(s2, float2(v3780, v3779), v3773).xyz;
                    float v3794 = mul_legacy(v3715.x, ((v3783.z + v3785.z) * 0.5f));
                    v3806 = mul_legacy(v3794, v3657);
                    v3807 = asuint(mul_legacy(v3794, v3669));
                }
            }
        }
        v3809 = v3806;
        v3810 = v3807;
    }
    float v3827 = saturate(v825);
    float v3829 = mad(v218, (-v941), v832);
    float v3830 = mad(v214, (-v941), v829);
    float v3831 = mad(v210, (-v941), v839);
    uint v3832 = QuadReadAcrossX(asuint(v2833));
    float v3835 = asfloat(v3832) + v2833;
    float v1000103 = QuadReadAcrossY(v3835);
    float v2440 = max(0.001f, (v859 * v859));
    float v2449 = mad((-v2440), v2440, 1.0f);
    float v2447 = v2440 * v2440;
    float v2435 = max(0.0001f, abs(v858));
    float v2438 = v2435 * v2435;
    float v2451 = sqrt(mad(v2438, v2449, v2447));
    const uint B0_base = srv_bias(6u);
    const uint A29_base = srv_bias(16u);
    const uint A21_base = srv_bias(18u);
    float v7050 = 0.0f;
    float v7051 = 0.0f;
    float v7052 = 0.0f;
    float v7053 = 0.0f;
    float v7054 = 0.0f;
    float v7055 = 0.0f;
    [branch]
    if (0.0f < (v3835 + v1000103))
    {
        float2 v3854 = asfloat(A22.Load2(raw_off(A22_base, 280u)));
        float3 v3858 = asfloat(A22.Load3(raw_off(A22_base, 1996u)));
        float3 v3863 = asfloat(A22.Load3(raw_off(A22_base, 236u)));
        float4 v3868 = asfloat(A22.Load4(raw_off(A22_base, 264u)));
        float v3875 = exp2((0.25f * log2((0.000125f * v2941))));
        float v3876 = mad(v3858.z, v324, v3858.x);
        float v3877 = mad(v3858.z, v328, v3858.y);
        float4 v3884 = A72.SampleLevel(s0, float3(v3876, v3877, 0.0f), 0.0f);
        float4 v3889 = A72.SampleLevel(s0, float3(v3876, v3877, 2.0f), 0.0f);
        float v3896 = 1.0233277f * v3863.z;
        float v3900 = mul_legacy(v3863.z, (0.8580852f * v3863.x));
        float4 v3904 = A72.SampleLevel(s0, float3(v3876, v3877, 1.0f), 0.0f);
        float v3911 = 1.0233277f * v3863.y;
        float v3913 = 0.8580852f * v3863.y;
        float v3915 = 1.0233277f * v3863.x;
        float v3921 = mul_legacy(v3863.z, v3913);
        float3 v3926 = asfloat(B0.Load3(raw_off(B0_base, 272u)));
        float3 v3931 = asfloat(B0.Load3(raw_off(B0_base, 300u)));
        float2 v3938 = asfloat(B4.Load2(raw_off(B4_base, 76u)));
        float v3947 = select((v3938.x == 0.0f), 0.0f, (v3938.x * v162));
        float v3950 = select((v3938.y == 0.0f), 0.0f, (v3938.y * v161));
        float v3955 = asfloat(A29.Load(raw_off(A29_base, 84u)));
        float v3962 = asfloat(A21.Load(raw_off(A21_base, 8u)));
        float v3964 = mad((-v3926.z), v210, mad((-v3926.x), v218, mul_legacy((-v3926.y), v214)));
        float v3966 = sqrt(abs(v3964));
        float v3970 = select((0.0f > v3964), (-v3966), v3966);
        float4 v3983 = A72.SampleLevel(s0, float3(v3876, v3877, 3.0f), 0.0f);
        float4 v3988 = A72.SampleLevel(s0, float3(v3876, v3877, 4.0f), 0.0f);
        float3 v3994 = A72.SampleLevel(s0, float3(v3876, v3877, 6.0f), 0.0f).xyz;
        float4 v4001 = A72.SampleLevel(s0, float3(v3876, v3877, 5.0f), 0.0f);
        float3 v4006 = A101.SampleLevel(s1, float2(v3947, v3950), 0.0f).xyz;
        float3 v4010 = A153.SampleLevel(s0, v3875, 0.0f).xyz;
        float v4021 = mul_legacy(v3863.x, v3913);
        float v4023 = (-0.24770829f) + (0.7431249f * (v3863.z * v3863.z));
        float3 v4027 = asfloat(B0.Load3(raw_off(B0_base, 328u)));
        float v4033 = 0.4290426f * ((v3863.x * v3863.x) - (v3863.y * v3863.y));
        float v4038 = mul_legacy(v3955, v3931.x);
        float v4042 = mul_legacy(v3955, v3931.z);
        float v4048 = mul_legacy(v3868.w, (1.0f - v2975));
        float v4049 = mad(v3921, v3988.y, mad(v3915, v3904.w, mad(v3911, v3904.y, mad(v3896, v3889.y, (0.88622755f * v3884.y)))));
        float v4050 = mad(v3921, v3988.x, mad(v3915, v3884.w, mad(v3911, v3904.x, mad(v3896, v3889.x, (0.88622755f * v3884.x)))));
        float v4051 = mad(v3921, v3988.z, mad(v3915, v3889.w, mad(v3911, v3904.z, mad(v3896, v3889.z, (0.88622755f * v3884.z)))));
        float v4065 = mul_legacy(v3955, v3931.y);
        float v4068 = 1.0f / max(0.001f, v2975);
        float v4079 = mul_legacy(v3962, mad(v4033, v3988.w, mad(v4023, v3994.y, mad(v4021, v4001.y, mad(v3900, v3983.y, v4049)))));
        float v4084 = mul_legacy(v3962, mad(v4033, v3983.w, mad(v4023, v3994.x, mad(v4021, v4001.x, mad(v3900, v3983.x, v4050)))));
        float v4089 = mul_legacy(v3962, mad(v4033, v4001.w, mad(v4023, v3994.z, mad(v4021, v4001.z, mad(v3900, v3983.z, v4051)))));
        float v4146 = mad(v4048, mad((-v4065), v4010.y, mul_legacy(mul_legacy(v3868.z, max_zero(v4079)), v4068)), mul_legacy(v4065, v4010.y));
        float v4148 = mad(v4048, mad((-v4038), v4010.x, mul_legacy(mul_legacy(v3868.z, max_zero(v4084)), v4068)), mul_legacy(v4038, v4010.x));
        float v4149 = mad(v4048, mad((-v4042), v4010.z, mul_legacy(mul_legacy(v3868.z, max_zero(v4089)), v4068)), mul_legacy(v4042, v4010.z));
        float v4150 = mad((v4027.y + (-1.0f)), v2983, 1.0f);
        float v4165 = mad((v4027.x + (-1.0f)), v2983, 1.0f);
        float v4170 = mul_legacy(mul_legacy(v4146, v2833), v4006.y);
        float v4171 = mad((v4027.z + (-1.0f)), v2983, 1.0f);
        float v4176 = mul_legacy(mul_legacy(v4148, v2833), v4006.x);
        float v4181 = mul_legacy(mul_legacy(v4149, v2833), v4006.z);
        float v4190 = mul_legacy(v4170, v4150);
        float v4195 = mul_legacy(v4176, v4165);
        float v4200 = mul_legacy(v4181, v4171);
        float v4206 = saturate(mad((-v3926.z), v3831, mad((-v3926.x), v3829, mul_legacy((-v3926.y), v3830))));
        float v4208 = mad((v3868.x - v3868.y), v2975, v3868.y);
        float v4209 = mad(0.0721f, v4200, mad(0.2125f, v4195, mul_legacy(0.7154f, v4190)));
        float v4211 = mad(v4165, (-v4176), v4209);
        float v4213 = mad(v4150, (-v4170), v4209);
        float v4215 = mad(v4171, (-v4181), v4209);
        float v4264 = v3830;
        float v4265 = v3829;
        float v4266 = v3831;
        if (v3854.y > v4206)
        {
            float v4223 = mad((-v3926.z), (-v4206), v3831);
            float v4224 = mad((-v3926.y), (-v4206), v3830);
            float v4225 = mad((-v3926.x), (-v4206), v3829);
            float v4242 = rsqrt(mad(v4223, v4223, mad(v4225, v4225, (v4224 * v4224))));
            float v4243 = mad(mul_legacy(v3854.x, v4224), v4242, (-v3926.y));
            float v4244 = mad(mul_legacy(v3854.x, v4225), v4242, (-v3926.x));
            float v4245 = mad(mul_legacy(v3854.x, v4223), v4242, (-v3926.z));
            float v4249 = rsqrt(mad(v4245, v4245, mad(v4244, v4244, (v4243 * v4243))));
            v4264 = mul_legacy(v4243, v4249);
            v4265 = mul_legacy(v4244, v4249);
            v4266 = mul_legacy(v4245, v4249);
        }
        float v4268 = 0.0f - v3926.x;
        float v4269 = 0.0f - v3926.y;
        float v4270 = 0.0f - v3926.z;
        float v3819 = mad((-2.0f), v839, v839);
        float v4277 = saturate(mad(v4270, v3819, mad(v4268, v832, mul_legacy(v4269, v829))));
        float v4325 = v3819;
        if (v3854.y > v4277)
        {
            float v4281 = mad(v4268, (-v4277), v832);
            float v4282 = mad(v4269, (-v4277), v829);
            float v4283 = mad(v4270, (-v4277), v3819);
            float v4300 = rsqrt(mad(v4283, v4283, mad(v4281, v4281, (v4282 * v4282))));
            float v4301 = mad(mul_legacy(v3854.x, v4282), v4300, (-v3926.y));
            float v4302 = mad(mul_legacy(v3854.x, v4281), v4300, (-v3926.x));
            float v4303 = mad(mul_legacy(v3854.x, v4283), v4300, (-v3926.z));
            v4325 = mul_legacy(v4303, rsqrt(mad(v4303, v4303, mad(v4302, v4302, (v4301 * v4301)))));
        }
        float v4328 = v4264 - v829;
        float v4329 = v4269 - v829;
        float v4330 = v4268 - v832;
        float v4331 = v4265 - v832;
        float v4338 = v4266 - v839;
        float v4340 = v4270 - v839;
        float v4346 = asfloat(B12[5].y);
        float v4348 = rsqrt(mad(v4338, v4338, mad(v4331, v4331, (v4328 * v4328))));
        float2 v4353 = asfloat(A24.Load2(raw_off(A24_base, 1640u)));
        float v4356 = rsqrt(mad(v4340, v4340, mad(v4330, v4330, (v4329 * v4329))));
        float v4361 = mul_legacy(v4348, v4328);
        float v4365 = mul_legacy(v4348, v4331);
        float v4369 = mul_legacy(v4348, v4338);
        float v3937 = asfloat(B4.Load(raw_off(B4_base, 72u)));
        float v4429 = v4353.y + v4353.x;
        float v4433 = mul_legacy(v319, (1.0f / mul_legacy(v4346, v3937)));
        float v4440 = mad(v210, v4266, mad(v218, v4265, mul_legacy(v214, v4264)));
        float v4445 = mad(v4266, v4369, mad(v4265, v4365, mul_legacy(v4264, v4361)));
        float v4446 = mad(v210, v4369, mad(v218, v4365, mul_legacy(v214, v4361)));
        float v4447 = mad(v4270, mul_legacy(v4356, v4340), mad(v4268, mul_legacy(v4356, v4330), mul_legacy(v4269, mul_legacy(v4356, v4329))));
        bool v4448 = v4429 > v4433;
        float v4466 = v4325;
        if (v4448)
        {
            float v4451 = 1.0f / (-v4353.y);
            float v1000110 = abs(v4451);
            v4466 = saturate(mul_legacy(select((asuint(v1000110) == 0x7f800000u), v1000110, v4451), (v4433 - v4429)));
        }
        float v4492 = v4466;
        [branch]
        if (!v4448)
        {
            float2 v4472 = asfloat(A24.Load2(raw_off(A24_base, 1648u)));
            float v4474 = v4472.x - v4472.y;
            if (v4474 < v4433)
            {
                float v4477 = 1.0f / v4472.y;
                float v1000111 = abs(v4477);
                v4492 = saturate(mul_legacy(select((asuint(v1000111) == 0x7f800000u), v1000111, v4477), (v4433 - v4474)));
            }
            else
            {
                v4492 = 0.0f;
            }
        }
        float v4497 = asfloat(A24.Load(raw_off(A24_base, 1624u)));
        float v4506 = smax(v4497, v4492);
        float v4526 = v2440;
        float v4527 = v2447;
        float v4529 = v2449;
        float v4530 = v2451;
        if (0.0f < v4208)
        {
            float v4512 = mad(v4208, (1.0f - v859), v859);
            float v4516 = max(0.001f, (v4512 * v4512));
            float v4519 = v4516 * v4516;
            float v4521 = mad((-v4516), v4516, 1.0f);
            v4526 = v4516;
            v4527 = v4519;
            v4529 = v4521;
            v4530 = sqrt(mad(v2438, v4521, v4519));
        }
        float v4532 = saturate(v4440);
        float v4533 = saturate(v4446);
        float v4534 = saturate(v4447);
        float v4535 = 1.0f - v2435;
        float v4536 = 1.0f - saturate(v3964);
        float v4541 = mul_zero(v4533, v4526);
        float v4545 = v4535 * v4535;
        float v4546 = v4536 * v4536;
        float v4551 = v4546 * v4546;
        float v4552 = mad(v4534, v4534, (v4534 * v4534));
        float v4563 = mul_legacy((v4545 * v4545), v4535);
        float v4568 = v4551 * v4536;
        float v4571 = mad(v4526, 0.5f, (-1.0f));
        float v4585 = mul_legacy(v4526, (1.0f / mad(v4541, v4541, mad((-v4533), v4533, 1.0f))));
        float v4589 = mad(sqrt(mad((v4532 * v4532), v4529, v4527)), v2435, mul_legacy(v4530, v4532));
        float v4595 = mul_legacy(mad(mul_legacy(v4568, v4563), mad(v4552, v4526, (-1.0f)), mad(v4551, v4536, v4563)), mul_legacy(v4552, v4526));
        float v4598 = 0.31830987f * (v4585 * v4585);
        float v4599 = mad(mad(v4571, v4568, 1.0f), mad(v4571, v4563, 1.0f), v4595);
        float v5666 = v4598;
        [branch]
        if (1u == v1308)
        {
            bool v4602 = 1.0f > v4506;
            uint v4604 = QuadReadAcrossX(select(v4602, 1u, 0u));
            uint v4606 = v4604 + (uint)v4602;
            uint v4607 = QuadReadAcrossY(v4606);
            [branch]
            if (v4606 != (0u - v4607))
            {
                float v4614 = min(0.9999f, v4526);
                bool v4617 = and((0u != v2388), (26u == v406));
                float v4618 = select(v4617, v4598, 0.0f);
                float v4619 = select(v4617, v4614, 0.0f);
                float v4623 = mul_zero((1.0f / v4527), v4526);
                float v4625 = select(v4617, 1.0f, 0.0f);
                float v4630 = mul_legacy((v4623 * v4623), v1076);
                uint v4632 = QuadReadAcrossX(asuint(v4625));
                float v4633 = select(v4617, v4630, 0.0f);
                bool v4637 = less_or_greater(0.0f, asfloat(v4632));
                float v1000112 = QuadReadAcrossX(v4630);
                float v4639 = select(v4637, v1000112, v4625);
                float v1000113 = QuadReadAcrossX(v4598);
                float v1000114 = QuadReadAcrossX(v4614);
                float v4645 = select(v4637, (v4639 + v4633), v4633);
                float v4649 = select(v4637, (v1000113 + v4618), v4618);
                float v4653 = select(v4637, (v1000114 + v4619), v4619);
                float v4656 = select(v4637, (1.0f + v4625), v4639);
                uint v4657 = QuadReadAcrossY(asuint(v4625));
                bool v4661 = less_or_greater(0.0f, asfloat(v4657));
                float v1000115 = QuadReadAcrossY(v4630);
                float v1000116 = QuadReadAcrossY(v4598);
                float v1000117 = QuadReadAcrossY(v4614);
                float v4666 = select(v4661, (1.0f + v4656), v4656);
                float v4669 = select(v4661, (v1000115 + v4645), v4645);
                float v4672 = select(v4661, (v1000116 + v4649), v4649);
                float v4675 = select(v4661, (v1000117 + v4653), v4653);
                uint v4676 = QuadReadAcrossDiagonal(asuint(v4625));
                bool v4680 = less_or_greater(0.0f, asfloat(v4676));
                float v1000118 = QuadReadAcrossDiagonal(v4630);
                float v1000119 = QuadReadAcrossDiagonal(v4598);
                float v1000120 = QuadReadAcrossDiagonal(v4614);
                float v4685 = select(v4680, (1.0f + v4666), v4666);
                float v4688 = select(v4680, (v1000118 + v4669), v4669);
                float v4691 = select(v4680, (v1000119 + v4672), v4672);
                float v4694 = select(v4680, (v1000120 + v4675), v4675);
                float v5662 = v4598;
                [branch]
                if (less_or_greater(0.0f, v4685))
                {
                    float v4699 = 1.0f / v4685;
                    float v4710 = mul_legacy(v4699, v4694);
                    float v4715 = mul_legacy(v4699, v4688);
                    float v4720 = 1.0f / v4710;
                    uint v4723 = (asuint(v4710) & 0x7fffffu) | 0x800000u;
                    float v4738 = (float)(int)(v4723 * ((asuint(v4720) & 0x7fffffu) | 0x800000u)) * ((abs(v4720) * asfloat((asuint(v4710) & 0x7f800000u))) * 1.1920929e-07f);
                    uint v4741 = asuint(v4720) - (uint)(int)round(v4738);
                    uint v4745 = (v4723 * ((v4741 & 0x7fffffu) | 0x800000u)) << 1u;
                    uint v4752 = (v4741 - select(((int)v4745 > (int)v4723), 1u, 0u)) + select(((int)v4745 < (int)(0u - v4723)), 1u, 0u);
                    float v4754 = asfloat(select(((((asuint(v4710) >> 23u) & 255u) - 1u) <= 250u), v4752, asuint(v4720)));
                    float v4756 = abs(v4365);
                    float v4757 = mad(v4754, v4756, v2376);
                    float v4758 = abs(v4361);
                    float v4759 = mad(v4754, v4758, v2378);
                    float v4764 = mul_legacy(mul_legacy(v4699, v4691), (1.0f / v4715));
                    float v4767 = mad((-v4710), v4764, 1.0f);
                    float v4772 = mul_legacy(v4710, v4764);
                    float v4779 = log2(v4767);
                    float v4784 = mul_legacy(v4772, ((-1.0f) + v2383));
                    float v4788 = mul_legacy(v4772, ((-1.0f) + v2385));
                    float v4793 = mul_legacy(v4772, ((-1.0f) + v2377));
                    uint v4805 = ((uint)floor(v4757) & 16777215u) * 0xc083c5u;
                    uint v4815 = (0xc083c5u * ((uint)floor(v4759) & 16777215u)) + 0x3c6ef35fu;
                    uint v4826 = (0xc083c5u * ((v4805 + 0x61c88639u) & 16777215u)) + 0x3c6ef35fu;
                    float v4831 = exp2(mul_legacy(v4779, v2385));
                    uint v4835 = ((v4815 & 16777215u) * (v4826 & 16777215u)) + (v4805 + 0x3c6ef35fu);
                    float v4840 = exp2(mul_legacy(v4779, v2377));
                    float v4842 = exp2(mul_legacy(v4779, v2383));
                    uint v4847 = (v4835 >> 12u) ^ v4835;
                    uint v4848 = v4835 & 16777215u;
                    uint v4850 = (v4848 * 0xee4306u) + v4815;
                    uint v4852 = (v4848 * 0x59aa47u) + v4815;
                    float v4853 = 1.0f - v4840;
                    float v4858 = 1.0f - v4842;
                    uint v4860 = v4850 & 16777215u;
                    uint v4862 = (v4848 * v4860) + 0x98ee4306u;
                    uint v4863 = v4852 & 16777215u;
                    uint v4865 = (v4848 * v4863) + 0x9359aa47u;
                    float v4866 = sqrt(mul_legacy(v4784, v4767));
                    float v4867 = 1.0f - v4831;
                    uint v4871 = (v4860 * (v4862 & 16777215u)) + v4826;
                    uint v4875 = (v4863 * (v4865 & 16777215u)) + v4826;
                    uint v4880 = (v4850 >> 12u) ^ v4850;
                    uint v4882 = (v4852 >> 12u) ^ v4852;
                    uint v4893 = (v4871 >> 12u) ^ v4871;
                    uint v4894 = (v4875 >> 12u) ^ v4875;
                    uint v4899 = (v4862 >> 12u) ^ v4862;
                    float v4904 = mul_legacy(mul_legacy(0.1f, saturate(mul_legacy(1e+01f, v4858))), saturate((1e+01f * v4842)));
                    uint v4914 = (v4865 >> 12u) ^ v4865;
                    uint v4922 = (((v4880 & 16777215u) * (v4893 & 16777215u)) + v4847) & 16777215u;
                    uint v4926 = (((v4882 & 16777215u) * (v4894 & 16777215u)) + v4847) & 16777215u;
                    float v4937 = mul_legacy(mul_legacy(0.1f, saturate(mul_legacy(1e+01f, v4853))), saturate((1e+01f * v4840)));
                    uint v4938 = ((v4922 * (v4899 & 16777215u)) + v4880) & 16777215u;
                    uint v4941 = ((v4926 * (v4914 & 16777215u)) + v4882) & 16777215u;
                    float v4948 = mul_legacy(mul_legacy(0.1f, saturate(mul_legacy(1e+01f, v4867))), saturate((1e+01f * v4831)));
                    uint v4949 = ((v4922 * v4938) + v4899) & 16777215u;
                    uint v4952 = ((v4926 * v4941) + v4914) & 16777215u;
                    float v4962 = 5.9604645e-08f * (float)v4938;
                    float v4967 = 5.9604645e-08f * (float)v4922;
                    float v4972 = 5.9604645e-08f * (float)(((v4938 * v4949) + v4893) & 16777215u);
                    float v4974 = frac(v4757);
                    float v4976 = select((v4974 >= 1.0f), 0.99999994f, v4974);
                    float v4977 = frac(v4759);
                    float v4979 = select((v4977 >= 1.0f), 0.99999994f, v4977);
                    float v4980 = 5.9604645e-08f * (float)v4949;
                    float v4981 = mad(mad(1.1920929e-07f, (float)v4941, (-1.0f)), v4866, v4784);
                    float v4982 = mad(mad(1.1920929e-07f, (float)v4926, (-1.0f)), v4866, v4784);
                    float v4983 = mad(mad(1.1920929e-07f, (float)v4952, (-1.0f)), v4866, v4784);
                    float v4984 = mad(mad(1.1920929e-07f, (float)(((v4941 * v4952) + v4894) & 16777215u), (-1.0f)), v4866, v4784);
                    bool v4985 = 1e-07f < v4904;
                    float v5020 = v4858;
                    float v5021 = v4904;
                    float v5022 = v4967;
                    float v5023 = v4980;
                    float v5024 = v4962;
                    if (v4985)
                    {
                        float v4988 = v4904 + v4858;
                        float v4991 = v4980 - v4988;
                        float v4993 = (-0.5f) * (1.0f / v4904);
                        v5020 = saturate(mul_legacy(v4993, (v4972 - v4988)));
                        v5021 = saturate(mul_legacy(v4993, (v4967 - v4988)));
                        v5022 = saturate(mul_legacy(v4993, v4991));
                        v5023 = v4991;
                        v5024 = saturate(mul_legacy(v4993, (v4962 - v4988)));
                    }
                    float v5026 = sqrt(mul_legacy(v4788, v4767));
                    float v5034 = select(v4985, v5021, select((v5022 < v5020), 1.0f, 0.0f));
                    float v4777 = mul_legacy(v4756, v4754);
                    float v5045 = v4777 + v2379;
                    float v5046 = floor(v4981);
                    float v4839 = mul_legacy(v4758, v4754);
                    float v5048 = v4839 + v2381;
                    float v5049 = floor(v4982);
                    float v5051 = floor(v4984);
                    float v5066 = floor(v4983);
                    uint v5090 = ((uint)floor(v5045) & 16777215u) * 0xc083c5u;
                    float v5107 = mul_legacy((1.0f + med3_nan(v5046, 0.0f, v2383, or(isnan(v5046), isnan(v2383)))), select(v4985, v5024, select((v5024 < v5020), 1.0f, 0.0f)));
                    uint v5111 = (0xc083c5u * ((uint)floor(v5048) & 16777215u)) + 0x3c6ef35fu;
                    uint v5114 = (0xc083c5u * ((v5090 + 0x61c88639u) & 16777215u)) + 0x3c6ef35fu;
                    float v5115 = 1.0f + med3_nan(v5049, 0.0f, v2383, or(isnan(v5049), isnan(v2383)));
                    float v5118 = mad((1.0f + med3_nan(v5051, 0.0f, v2383, or(isnan(v5051), isnan(v2383)))), select(v4985, v5020, select((v4972 < v5020), 1.0f, 0.0f)), (-v5107));
                    uint v5123 = ((v5111 & 16777215u) * (v5114 & 16777215u)) + (v5090 + 0x3c6ef35fu);
                    float v5129 = mul_legacy(v5115, v5034);
                    uint v5131 = v5123 & 16777215u;
                    uint v5133 = (v5131 * 0xee4306u) + v5111;
                    float v5136 = mad((1.0f + med3_nan(v5066, 0.0f, v2383, or(isnan(v5066), isnan(v2383)))), select(v4985, v5022, select((v5023 < v5020), 1.0f, 0.0f)), (-v5129));
                    uint v5138 = (v5131 * 0x59aa47u) + v5111;
                    uint v5142 = v5133 & 16777215u;
                    uint v5144 = (v5131 * v5142) + 0x98ee4306u;
                    uint v5146 = v5138 & 16777215u;
                    uint v5148 = (v5131 * v5146) + 0x9359aa47u;
                    uint v5154 = (v5142 * (v5144 & 16777215u)) + v5114;
                    uint v5155 = (v5123 >> 12u) ^ v5123;
                    uint v5158 = (v5146 * (v5148 & 16777215u)) + v5114;
                    uint v5162 = (v5133 >> 12u) ^ v5133;
                    uint v5165 = (v5138 >> 12u) ^ v5138;
                    uint v5166 = (v5154 >> 12u) ^ v5154;
                    float v5167 = mad(mad((-v5136), v4976, mad((-v5115), v5034, mad(v5118, v4976, v5107))), v4979, mad(v5136, v4976, v5129));
                    uint v5168 = (v5158 >> 12u) ^ v5158;
                    uint v5169 = (v5144 >> 12u) ^ v5144;
                    uint v5170 = (v5148 >> 12u) ^ v5148;
                    float v5175 = frac(v5045);
                    float v5177 = select((v5175 >= 1.0f), 0.99999994f, v5175);
                    uint v5182 = (((v5162 & 16777215u) * (v5166 & 16777215u)) + v5155) & 16777215u;
                    uint v5191 = (((v5165 & 16777215u) * (v5168 & 16777215u)) + v5155) & 16777215u;
                    uint v5195 = ((v5182 * (v5169 & 16777215u)) + v5162) & 16777215u;
                    uint v5198 = ((v5191 * (v5170 & 16777215u)) + v5165) & 16777215u;
                    uint v5203 = ((v5182 * v5195) + v5169) & 16777215u;
                    float v5206 = 5.9604645e-08f * (float)v5182;
                    uint v5208 = ((v5191 * v5198) + v5170) & 16777215u;
                    float v5218 = 5.9604645e-08f * (float)v5195;
                    float v5223 = 5.9604645e-08f * (float)v5203;
                    float v5225 = 5.9604645e-08f * (float)(((v5195 * v5203) + v5166) & 16777215u);
                    float v5226 = mad(mad(1.1920929e-07f, (float)v5198, (-1.0f)), v5026, v4788);
                    float v5227 = frac(v5048);
                    float v5229 = select((v5227 >= 1.0f), 0.99999994f, v5227);
                    float v5230 = mad(mad(1.1920929e-07f, (float)v5191, (-1.0f)), v5026, v4788);
                    float v5231 = mad(mad(1.1920929e-07f, (float)v5208, (-1.0f)), v5026, v4788);
                    float v5232 = mad(mad(1.1920929e-07f, (float)(((v5198 * v5208) + v5168) & 16777215u), (-1.0f)), v5026, v4788);
                    bool v5233 = 1e-07f < v4948;
                    float v5268 = v4867;
                    float v5269 = v5026;
                    float v5270 = v4948;
                    float v5271 = v5206;
                    float v5272 = v5218;
                    if (v5233)
                    {
                        float v5236 = v4948 + v4867;
                        float v5239 = v5223 - v5236;
                        float v5241 = (-0.5f) * (1.0f / v4948);
                        v5268 = saturate(mul_legacy(v5241, (v5225 - v5236)));
                        v5269 = saturate(mul_legacy(v5241, (v5206 - v5236)));
                        v5270 = saturate(mul_legacy(v5241, v5239));
                        v5271 = saturate(mul_legacy(v5241, (v5218 - v5236)));
                        v5272 = v5239;
                    }
                    float v5274 = sqrt(mul_legacy(v4793, v4767));
                    float v5282 = select(v5233, v5269, select((v5271 < v5268), 1.0f, 0.0f));
                    float v5292 = v4777 + v2380;
                    float v5293 = floor(v5226);
                    float v5295 = v4839 + v2382;
                    float v5296 = floor(v5230);
                    float v5298 = floor(v5232);
                    float v5313 = floor(v5231);
                    uint v5337 = ((uint)floor(v5292) & 16777215u) * 0xc083c5u;
                    float v5354 = mul_legacy((1.0f + med3_nan(v5293, 0.0f, v2385, or(isnan(v5293), isnan(v2385)))), select(v5233, v5271, select((v5272 < v5268), 1.0f, 0.0f)));
                    uint v5358 = (0xc083c5u * ((uint)floor(v5295) & 16777215u)) + 0x3c6ef35fu;
                    uint v5361 = (0xc083c5u * ((v5337 + 0x61c88639u) & 16777215u)) + 0x3c6ef35fu;
                    float v5362 = 1.0f + med3_nan(v5296, 0.0f, v2385, or(isnan(v5296), isnan(v2385)));
                    float v5365 = mad((1.0f + med3_nan(v5298, 0.0f, v2385, or(isnan(v5298), isnan(v2385)))), select(v5233, v5268, select((v5225 < v5268), 1.0f, 0.0f)), (-v5354));
                    float v5367 = frac(v5292);
                    float v5369 = select((v5367 >= 1.0f), 0.99999994f, v5367);
                    uint v5373 = ((v5358 & 16777215u) * (v5361 & 16777215u)) + (v5337 + 0x3c6ef35fu);
                    float v5379 = mul_legacy(v5362, v5282);
                    uint v5381 = v5373 & 16777215u;
                    uint v5383 = (v5381 * 0xee4306u) + v5358;
                    float v5386 = mad((1.0f + med3_nan(v5313, 0.0f, v2385, or(isnan(v5313), isnan(v2385)))), select(v5233, v5270, select((v5223 < v5268), 1.0f, 0.0f)), (-v5379));
                    uint v5388 = (v5381 * 0x59aa47u) + v5358;
                    uint v5392 = v5383 & 16777215u;
                    uint v5394 = (v5381 * v5392) + 0x98ee4306u;
                    uint v5396 = v5388 & 16777215u;
                    uint v5398 = (v5381 * v5396) + 0x9359aa47u;
                    uint v5404 = (v5392 * (v5394 & 16777215u)) + v5361;
                    uint v5405 = (v5373 >> 12u) ^ v5373;
                    uint v5408 = (v5396 * (v5398 & 16777215u)) + v5361;
                    uint v5410 = (v5383 >> 12u) ^ v5383;
                    uint v5414 = (v5388 >> 12u) ^ v5388;
                    uint v5416 = (v5404 >> 12u) ^ v5404;
                    float v5417 = mad(mad((-v5386), v5177, mad((-v5362), v5282, mad(v5365, v5177, v5354))), v5229, mad(v5386, v5177, v5379));
                    uint v5418 = (v5408 >> 12u) ^ v5408;
                    uint v5419 = (v5398 >> 12u) ^ v5398;
                    uint v5420 = (v5394 >> 12u) ^ v5394;
                    float v5425 = mad(v5417, v2386, mul_legacy(v5167, v2384));
                    uint v5430 = (((v5410 & 16777215u) * (v5416 & 16777215u)) + v5405) & 16777215u;
                    uint v5434 = (((v5414 & 16777215u) * (v5418 & 16777215u)) + v5405) & 16777215u;
                    uint v5439 = ((v5430 * (v5420 & 16777215u)) + v5410) & 16777215u;
                    uint v5442 = ((v5434 * (v5419 & 16777215u)) + v5414) & 16777215u;
                    float v5446 = 5.9604645e-08f * (float)v5430;
                    uint v5448 = ((v5430 * v5439) + v5420) & 16777215u;
                    uint v5451 = ((v5434 * v5442) + v5419) & 16777215u;
                    float v5462 = 5.9604645e-08f * (float)v5439;
                    float v5468 = 5.9604645e-08f * (float)v5448;
                    float v5469 = 5.9604645e-08f * (float)(((v5439 * v5448) + v5416) & 16777215u);
                    float v5470 = frac(v5295);
                    float v5472 = select((v5470 >= 1.0f), 0.99999994f, v5470);
                    float v5473 = mad(mad(1.1920929e-07f, (float)v5434, (-1.0f)), v5274, v4793);
                    float v5474 = mad(mad(1.1920929e-07f, (float)v5442, (-1.0f)), v5274, v4793);
                    float v5475 = mad(mad(1.1920929e-07f, (float)v5451, (-1.0f)), v5274, v4793);
                    float v5476 = mad(mad(1.1920929e-07f, (float)(((v5442 * v5451) + v5418) & 16777215u), (-1.0f)), v5274, v4793);
                    bool v5477 = 1e-07f < v4937;
                    float v5513 = v4853;
                    float v5514 = v5274;
                    float v5515 = v4937;
                    float v5516 = v5446;
                    float v5517 = v5462;
                    if (v5477)
                    {
                        float v5480 = v4937 + v4853;
                        float v5483 = v5468 - v5480;
                        float v5486 = (-0.5f) * (1.0f / v4937);
                        v5513 = saturate(mul_legacy(v5486, (v5469 - v5480)));
                        v5514 = saturate(mul_legacy(v5486, (v5446 - v5480)));
                        v5515 = saturate(mul_legacy(v5486, v5483));
                        v5516 = saturate(mul_legacy(v5486, (v5462 - v5480)));
                        v5517 = v5483;
                    }
                    float v5523 = select(v5477, v5514, select((v5516 < v5513), 1.0f, 0.0f));
                    float v5534 = floor(v5474);
                    float v5536 = floor(v5476);
                    float v5538 = floor(v5473);
                    float v5540 = floor(v5475);
                    float v5582 = 1.0f + med3_nan(v5538, 0.0f, v2377, or(isnan(v5538), isnan(v2377)));
                    float v5588 = mul_legacy((1.0f + med3_nan(v5534, 0.0f, v2377, or(isnan(v5534), isnan(v2377)))), select(v5477, v5516, select((v5517 < v5513), 1.0f, 0.0f)));
                    float v5591 = mad((1.0f + med3_nan(v5536, 0.0f, v2377, or(isnan(v5536), isnan(v2377)))), select(v5477, v5513, select((v5469 < v5513), 1.0f, 0.0f)), (-v5588));
                    float v5598 = mul_legacy(v5582, v5523);
                    float v5602 = mad((1.0f + med3_nan(v5540, 0.0f, v2377, or(isnan(v5540), isnan(v2377)))), select(v5477, v5515, select((v5468 < v5513), 1.0f, 0.0f)), (-v5598));
                    uint v5605 = QuadReadAcrossX(asuint(v4625));
                    float v5609 = mad(mad((-v5602), v5369, mad((-v5582), v5523, mad(v5591, v5369, v5588))), v5472, mad(v5602, v5369, v5598));
                    float v5610 = mad(v5609, v2387, v5425);
                    bool v5615 = less_or_greater(0.0f, asfloat(v5605));
                    float v1000134 = QuadReadAcrossX(v5610);
                    float v5617 = select(v5615, v1000134, v5610);
                    float v5618 = select(v5615, 2.0f, 1.0f);
                    float v5621 = select(v5615, (v5617 + v5610), v5617);
                    uint v5622 = QuadReadAcrossY(asuint(v4625));
                    bool v5626 = less_or_greater(0.0f, asfloat(v5622));
                    float v1000135 = QuadReadAcrossY(v5610);
                    float v5630 = select(v5626, (1.0f + v5618), v5618);
                    float v5633 = select(v5626, (v1000135 + v5621), v5621);
                    uint v5634 = QuadReadAcrossDiagonal(asuint(v4625));
                    bool v5638 = less_or_greater(0.0f, asfloat(v5634));
                    float v1000136 = QuadReadAcrossDiagonal(v5610);
                    float v5644 = select(v5638, (v1000136 + v5633), v5633);
                    float v5660 = mul_legacy(mul_legacy(mul_legacy(4.0f, v4715), v4754), select((v5644 == 0.0f), 0.0f, (v5644 * (1.0f / select(v5638, (1.0f + v5630), v5630)))));
                    v5662 = v5660;
                }
                v5666 = mad((v4598 - v5662), v4506, v5662);
            }
            else
            {
                v5666 = v4598;
            }
        }
        float v5668 = saturate(v4445);
        float v5669 = mad((-0.33774835f), v4526, 1.0f);
        float v5682 = select((v4527 == 0.0f), 0.0f, (v4527 * (0.001f + v5668)));
        float v5683 = 1.0f - v5668;
        float v5700 = mul_legacy(mul_legacy(mul_legacy(((1.0f / v4589) * 0.5f), v4532), v5666), mul_legacy(v5682, (1.0f / mad((0.25f * v3854.x), mad(3.0f, v4526, v3854.x), v5682))));
        float v5702 = v5683 * v5683;
        float v5712 = (v5702 * v5702) * v5683;
        float v5715 = mad(mad(mad(mad(v4532, 4.51786f, (-13.70343f)), v4532, 15.88844f), v4532, (-9.11368f)), v4532, 3.09507f);
        float v5718 = mad(v5712, (v3827 - v2548), v2548);
        float v5742 = mad(mul_zero((((-1.4594f) * v4532) * v5715), v4526), mad(mad(mad(v4526, 0.73343f, (-2.61748f)), v4526, 2.77203f), v4526, (-0.20276f)), 1.0f);
        float v5750 = mad(v5712, (v3827 - v2547), v2547);
        float v5755 = mul_legacy(mul_legacy(mul_legacy(0.31830987f, (1.0f - v5718)), v5669), v4599);
        float v5763 = (-1.0f) + (1.0f / v5742);
        float v5780 = mul_legacy(mul_legacy(mul_legacy(v5718, mad(v4211, v2591, v4195)), v5700), mad(v5763, v2548, 1.0f));
        float v5785 = mul_legacy(mul_legacy(mul_legacy(0.31830987f, (1.0f - v5750)), v5669), v4599);
        float v5792 = mul_legacy(mul_legacy(mul_legacy(v5750, mad(v4213, v2591, v4190)), v5700), mad(v5763, v2547, 1.0f));
        float v5794 = mad(v5712, (v3827 - v2546), v2546);
        float v5806 = mul_legacy(mul_legacy(mul_legacy(0.31830987f, (1.0f - v5794)), v5669), v4599);
        float v5821 = mul_legacy(mul_legacy(mul_legacy(v5794, mad(v4215, v2591, v4200)), v5700), mad(v5763, v2546, 1.0f));
        float v3972 = mad(v3970, 0.5f, 0.5f);
        float v4014 = A100.SampleLevel(s0, float2(v3972, 1.0f), 0.0f).x;
        v7050 = v5780;
        v7051 = v5792;
        v7052 = v5821;
        v7053 = mul_legacy(mul_legacy(v4014, v4200), v5806);
        v7054 = mul_legacy(mul_legacy(v4014, v4190), v5785);
        v7055 = mul_legacy(mul_legacy(v4014, v4195), v5755);
    }
    float v7165 = v7053;
    float v7166 = v7054;
    float v7167 = v7055;
    [branch]
    if (0.0f < asfloat(v3810))
    {
        float v7063 = asfloat(B12[12].z);
        float v7073 = exp2((0.25f * log2((0.000125f * (v332 - v7063)))));
        float3 v7076 = A153.SampleLevel(s0, v7073, 0.0f).xyz;
        float v7084 = asfloat(A29.Load(raw_off(A29_base, 84u)));
        float3 v7089 = asfloat(B0.Load3(raw_off(B0_base, 272u)));
        float3 v7094 = asfloat(B0.Load3(raw_off(B0_base, 300u)));
        float v7112 = v7089.z - (v7089.z + v7089.z);
        float v7120 = 1.0f - abs((0.0f - v7112));
        float v7125 = mul_legacy(mul_legacy(0.31830987f, asfloat(v3810)), saturate(mad((-v7112), v210, mad((-v7089.x), v218, mul_legacy((-v7089.y), v214)))));
        float v7126 = v7120 * v7120;
        float v7145 = mul_legacy((0.02f + mul_legacy((0.98f * v7120), (v7126 * v7126))), v7125);
        v7165 = mad(mul_legacy(mul_legacy(v7084, v7094.z), v7076.z), v7145, v7053);
        v7166 = mad(mul_legacy(mul_legacy(v7084, v7094.y), v7076.y), v7145, v7054);
        v7167 = mad(mul_legacy(mul_legacy(v7084, v7094.x), v7076.x), v7145, v7055);
    }
    uint v7172 = (uint)(0.125f * v162);
    uint v7173 = (uint)(0.125f * v161);
    uint v7174 = B10.Load(uint4(v7172, v7173, 0u, 0u)).x;
    float v13894 = v7050;
    float v13895 = v7051;
    float v13896 = v7052;
    float v13897 = 0.0f;
    float v13898 = v7165;
    float v13899 = v7166;
    float v13900 = v7167;
    float v13901 = 0.0f;
    float v13902 = 0.0f;
    [branch]
    if (0xffffffffu != v7174)
    {
        uint v7180 = WaveActiveMin((v7174 & 65535u));
        uint v7181 = WaveActiveMax((v7174 >> 16u));
        float v2445 = saturate((1.0869565f * ((-0.08f) + v859)));
        float v874 = mul_legacy(0.31830987f, v865);
        float v871 = mul_legacy(0.31830987f, v864);
        float v868 = mul_legacy(0.31830987f, v863);
        const uint A27_base = srv_bias(30u);
        const uint B3_base = srv_bias(22u);
        const uint A10_base = srv_bias(26u);
        const uint A30_base = srv_bias(24u);
        const uint A0_base = srv_bias(28u);
        [branch]
        if (v7180 > v7181)
        {
            v13894 = v7050;
            v13895 = v7051;
            v13896 = v7052;
            v13897 = 0.0f;
            v13898 = v7165;
            v13899 = v7166;
            v13900 = v7167;
            v13901 = 0.0f;
            v13902 = 0.0f;
        }
        else
        {
            uint v7184 = 0u;
            float v7185 = v7050;
            float v7186 = v7051;
            float v7187 = v7052;
            float v7188 = 0.0f;
            float v7189 = v7165;
            float v7190 = v7166;
            float v7191 = v7167;
            float v7192 = 0.0f;
            float v7193 = 0.0f;
            uint v7194 = v7180;
            [loop]
            for (;;)
            {
                uint v7195 = WaveReadLaneFirst(v7194);
                uint v7197 = select(IsHelperLane(), v7194, v7195);
                uint v7198 = v7197 + 1u;
                uint v7199 = B10.Load(uint4(v7172, v7173, v7198, 0u)).x;
                uint v7201 = WaveActiveBitOr(v7199);
                float v13875 = v7185;
                float v13876 = v7186;
                float v13877 = v7187;
                float v13878 = v7188;
                float v13879 = v7189;
                float v13880 = v7190;
                float v13881 = v7191;
                float v13882 = v7192;
                float v13883 = v7193;
                [branch]
                if (v7201 != 0u)
                {
                    uint v7204 = 0u;
                    float v7205 = v7185;
                    float v7206 = v7186;
                    float v7207 = v7187;
                    float v7208 = v7188;
                    float v7209 = v7189;
                    float v7210 = v7190;
                    float v7211 = v7191;
                    float v7212 = v7192;
                    float v7213 = v7193;
                    uint v7214 = v7201;
                    [loop]
                    for (;;)
                    {
                        uint v7215 = WaveReadLaneFirst(v7214);
                        uint v7217 = select(IsHelperLane(), v7214, v7215);
                        uint v7218 = firstbitlow(v7217);
                        uint v7220 = 1u << (v7218 & 31u);
                        float v13855 = v7205;
                        float v13856 = v7206;
                        float v13857 = v7207;
                        float v13858 = v7208;
                        float v13859 = v7209;
                        float v13860 = v7210;
                        float v13861 = v7211;
                        float v13862 = v7212;
                        float v13863 = v7213;
                        [branch]
                        if (0u != (v7220 & v7199))
                        {
                            uint v7225 = v7218 + (v7197 << 5u);
                            uint v7226 = v7225 << 9u;
                            uint v7234 = A27.Load(raw_off(A27_base, v7226 + 76u));
                            float v7245 = 0.003921569f * (float)(v7234 >> 24u);
                            float v7282 = v2440;
                            float v7283 = v2451;
                            float v7284 = v859;
                            float v7286 = v2445;
                            if (!(0.0f >= v7245))
                            {
                                float v7249 = mad(v7245, (1.0f - v859), v859);
                                float v7253 = max(0.001f, (v7249 * v7249));
                                v7282 = v7253;
                                v7283 = sqrt(mad(v2438, mad((-v7253), v7253, 1.0f), (v7253 * v7253)));
                                v7284 = v7249;
                                v7286 = saturate((1.0869565f * ((-0.08f) + v7249)));
                            }
                            float3 v7240 = asfloat(A27.Load3(raw_off(A27_base, v7226)));
                            float v7289 = v7240.y - v328;
                            float v7290 = v7240.x - v324;
                            float v7291 = v7240.z - v332;
                            uint4 v7297 = A27.Load4(raw_off(A27_base, v7226 + 20u));
                            uint3 v7307 = A27.Load3(raw_off(A27_base, v7226 + 36u));
                            float v7311 = f16tof32((v7297.x & 65535u));
                            float v7312 = f16tof32((v7297.x >> 16u));
                            float v7315 = f16tof32((v7297.w & 65535u));
                            float v7316 = f16tof32((v7297.w >> 16u));
                            float v7318 = f16tof32((v7297.y & 65535u));
                            float v7320 = f16tof32((v7307.x & 65535u));
                            uint v7335 = asuint(v57.y) & 3u;
                            float v7336 = rsqrt(((v7318 * v7318) + ((v7312 * v7312) + (v7311 * v7311))));
                            bool v7338 = 1u == v7335;
                            float v7339 = rsqrt(((v7320 * v7320) + ((v7316 * v7316) + (v7315 * v7315))));
                            uint v7345 = asuint(mul_legacy(v7311, v7336));
                            uint v7350 = asuint(mul_legacy(v7312, v7336));
                            uint v7355 = asuint(mul_legacy(v7318, v7336));
                            uint v7362 = asuint(mul_legacy(v7320, v7339));
                            uint v7367 = asuint(mul_legacy(v7316, v7339));
                            uint v7372 = asuint(mul_legacy(v7315, v7339));
                            uint v7373 = WaveReadLaneFirst(v7350);
                            bool v7374 = IsHelperLane();
                            uint v7376 = WaveReadLaneFirst(v7355);
                            uint v7378 = WaveReadLaneFirst(v7362);
                            uint v7380 = WaveReadLaneFirst(v7367);
                            uint v7382 = WaveReadLaneFirst(v7372);
                            uint v7384 = WaveReadLaneFirst(v7345);
                            float v7387 = asfloat(select(v7374, v7362, v7378));
                            float v7388 = asfloat(select(v7374, v7350, v7373));
                            float v7394 = asfloat(select(v7374, v7367, v7380));
                            float v7395 = asfloat(select(v7374, v7355, v7376));
                            float v7401 = asfloat(select(v7374, v7372, v7382));
                            float v7406 = asfloat(select(v7374, v7345, v7384));
                            uint v7418 = asuint((mul_legacy(v7387, v7388) - mul_legacy(v7394, v7395)));
                            uint v7420 = asuint(f16tof32((v7307.z >> 16u)));
                            uint v7422 = asuint((mul_legacy(v7401, v7395) - mul_legacy(v7387, v7406)));
                            uint v7424 = asuint((mul_legacy(v7394, v7406) - mul_legacy(v7401, v7388)));
                            uint v7440 = asuint(f16tof32((v7307.z & 65535u)));
                            uint v7442 = WaveReadLaneFirst(v7420);
                            uint v7443 = select(v7374, v7420, v7442);
                            bool v7444 = (v7297.y & 0x20000u) == 0u;
                            uint v7445 = WaveReadLaneFirst(v7418);
                            uint v7446 = select(v7374, v7418, v7445);
                            uint v7447 = WaveReadLaneFirst(v7440);
                            uint v7448 = select(v7374, v7440, v7447);
                            uint v7449 = WaveReadLaneFirst(v7422);
                            uint v7450 = select(v7374, v7422, v7449);
                            uint v7451 = WaveReadLaneFirst(v7424);
                            uint v7452 = select(v7374, v7424, v7451);
                            float v7596 = 0.0f;
                            [branch]
                            if (or(v7444, v7338))
                            {
                                bool v7458 = ((v7297.y >> 26u) & 1u) == 1u;
                                [branch]
                                if (and(v7458, select(v7444, v7338, true)))
                                {
                                    v7596 = 0.0f;
                                }
                                else
                                {
                                    float v7486 = 1.0f;
                                    if (!select(v7458, and(v7444, select(v7338, false, v101)), select(v7444, v101, and(v7338, v101))))
                                    {
                                        bool v7478 = select(v7458, and(v7444, (1u != v7335)), or(v7444, v7338));
                                        float v7484 = select(and((((v7297.y >> 23u) & 1u) == 1u), v7478), (1.0f - v295), select(and((((v7297.y >> 22u) & 1u) == 1u), v7478), v295, 1.0f));
                                        v7486 = v7484;
                                    }
                                    bool v7500 = select(v7458, and(v7444, (1u != v7335)), or(v7444, v7338));
                                    float v7502 = select(and((((v7297.y >> 20u) & 1u) == 1u), v7500), mul_legacy(v7486, v2983), v7486);
                                    float v7515 = select(and((((v7297.y >> 21u) & 1u) == 1u), v7500), mul_legacy(v7502, (1.0f - v2983)), v7502);
                                    [branch]
                                    if ((v7297.y & 0x1000000u) == 0u)
                                    {
                                        v7596 = v7515;
                                    }
                                    else
                                    {
                                        uint v7525 = A27.Load(raw_off(A27_base, v7226 + 60u));
                                        float v7578 = 1.0f;
                                        [branch]
                                        if (!(v7525 < 0x1000000u))
                                        {
                                            uint v7529 = v7525 >> 24u;
                                            bool v7533 = (-v7289) == 0.0f;
                                            uint v7535 = 0u;
                                            uint v7536 = 0u;
                                            float v7537 = 1.0f;
                                            [loop]
                                            for (;;)
                                            {
                                                uint v7541 = v7536 << 5u;
                                                uint v7542 = v7536 + 1u;
                                                float4 v7551 = asfloat(A27.Load4(raw_off(A27_base, v7226 + v7541 + 160u)));
                                                float v7564 = mad((-v7291), v7551.z, mad((-v7290), v7551.x, select(or(v7533, (v7551.y == 0.0f)), 0.0f, ((-v7289) * v7551.y))));
                                                float v7566 = saturate((v7564 + v7551.w));
                                                float v7572 = mul_legacy((v7566 * v7566), v7537);
                                                uint v7574 = v7535 + 1u;
                                                if (or((v7542 >= v7529), (v7574 >= 128u)))
                                                {
                                                    v7578 = v7572;
                                                    break;
                                                }
                                                v7535 = v7574;
                                                v7536 = v7542;
                                                v7537 = v7572;
                                            }
                                        }
                                        v7596 = mul_legacy(select(and((((v7297.y >> 27u) & 1u) == 1u), v7500), (1.0f - v7578), v7578), v7515);
                                    }
                                }
                            }
                            uint v7597 = QuadReadAcrossX(asuint(v7596));
                            float v7600 = asfloat(v7597) + v7596;
                            float v1000162 = QuadReadAcrossY(v7600);
                            float v11237 = 0.0f;
                            float v11238 = 0.0f;
                            float v11244 = 0.0f;
                            float v11245 = 0.0f;
                            float v11246 = 0.0f;
                            float v11247 = 0.0f;
                            float v11248 = 0.0f;
                            float v11249 = 0.0f;
                            float v11252 = 0.0f;
                            float v11254 = 0.0f;
                            float v11255 = 0.0f;
                            float v11256 = 0.0f;
                            float v11257 = 0.0f;
                            float v11258 = 0.0f;
                            float v11259 = 0.0f;
                            float v11260 = 0.0f;
                            float v11261 = 0.0f;
                            float v11262 = 0.0f;
                            float v11263 = 0.0f;
                            [branch]
                            if (less_or_greater(0.0f, (v7600 + v1000162)))
                            {
                                uint v7615 = A27.Load(raw_off(A27_base, v7226 + 84u));
                                uint v7617 = v7615 & 511u;
                                float v7831 = 1.0f;
                                [branch]
                                if (v7617 != 511u)
                                {
                                    uint v7620 = v7617 << 3u;
                                    uint2 v7627 = B3.Load2(raw_off(B3_base, v7620));
                                    uint v7631 = v7627.x + (uint)(int)v162;
                                    uint v7632 = v7627.y + (uint)(int)v161;
                                    uint v7639 = (uint)((int)(v7631 + ((uint)((int)v7631 >> 31u) >> 29u)) >> 3u);
                                    uint v7640 = (uint)((int)(v7632 + ((uint)((int)v7632 >> 31u) >> 29u)) >> 3u);
                                    uint v7641 = A121.Load(uint3(v7639, v7640, 0u)).x;
                                    uint v7644 = A178[8].z;
                                    float v7653 = select(((float)v7641 == 0.0f), 0.0f, ((float)v7641 * (1.0f / select(((v7644 & 1u) == 1u), 15.0f, 255.0f))));
                                    float v7824 = v7653;
                                    float v7825 = v7653;
                                    [branch]
                                    if (255u < v7641)
                                    {
                                        uint v7659 = v7644 & 1u;
                                        uint v7664 = v7659 + 1u;
                                        float v7667 = 1.0f / (float)v7664;
                                        uint v7702 = asuint(v7667);
                                        if ((((asuint((float)v7664) >> 23u) & 255u) - 1u) <= 250u)
                                        {
                                            uint v7675 = (asuint((float)v7664) & 0x7fffffu) | 0x800000u;
                                            float v7686 = (float)(int)(v7675 * ((asuint(v7667) & 0x7fffffu) | 0x800000u)) * ((abs(v7667) * asfloat((asuint((float)v7664) & 0x7f800000u))) * 1.1920929e-07f);
                                            uint v7689 = asuint(v7667) - (uint)(int)round(v7686);
                                            uint v7693 = (v7675 * ((v7689 & 0x7fffffu) | 0x800000u)) << 1u;
                                            uint v7700 = (v7689 - select(((int)v7693 > (int)v7675), 1u, 0u)) + select(((int)v7693 < (int)(0u - v7675)), 1u, 0u);
                                            v7702 = v7700;
                                        }
                                        uint v7663 = A178[5].x;
                                        float v7710 = 1.0f / (float)v7663;
                                        uint v7713 = (asuint((float)v7663) & 0x7fffffu) | 0x800000u;
                                        float v7728 = (float)(int)(v7713 * ((asuint(v7710) & 0x7fffffu) | 0x800000u)) * ((abs(v7710) * asfloat((asuint((float)v7663) & 0x7f800000u))) * 1.1920929e-07f);
                                        uint v7731 = asuint(v7710) - (uint)(int)round(v7728);
                                        uint v7735 = (v7713 * ((v7731 & 0x7fffffu) | 0x800000u)) << 1u;
                                        uint v7742 = (v7731 - select(((int)v7735 > (int)v7713), 1u, 0u)) + select(((int)v7735 < (int)(0u - v7713)), 1u, 0u);
                                        float v7747 = 4.2949668e+09f * asfloat(select(((((asuint((float)v7663) >> 23u) & 255u) - 1u) <= 250u), v7742, asuint(v7710)));
                                        uint v7748 = (uint)v7747;
                                        uint v7749 = (uint)(4.2949668e+09f * asfloat(v7702));
                                        uint v7660 = 0xffffff00u + v7641;
                                        uint64_t v7760 = (uint64_t)v7660 * (uint64_t)(v7748 + (uint)(((uint64_t)v7748 * (uint64_t)((0u - v7663) * v7748)) >> 32u));
                                        uint v7762 = (uint)(v7760 >> 32u);
                                        uint v7658 = (uint)(int)v162;
                                        uint64_t v7774 = (uint64_t)v7658 * (uint64_t)(v7749 + (uint)(((uint64_t)v7749 * (uint64_t)((v7659 ^ 0xffffffffu) * v7749)) >> 32u));
                                        uint v7776 = (uint)(v7774 >> 32u);
                                        uint v7777 = v7660 - (v7762 * v7663);
                                        bool v7778 = v7663 <= v7777;
                                        uint v7781 = select(v7778, (1u + v7762), v7762);
                                        uint v7786 = v7658 - (v7776 * v7664);
                                        uint v7787 = select((v7663 <= select(v7778, (v7777 - v7663), v7777)), (1u + v7781), v7781);
                                        bool v7788 = v7664 <= v7786;
                                        uint v7791 = select(v7788, (1u + v7776), v7776);
                                        uint v7794 = (v7644 << 2u) & 4u;
                                        uint v7804 = (v7787 << 3u) | ((uint)(int)v161 & 7u);
                                        uint v7807 = ((v7794 ^ 7u) & select((v7664 <= select(v7788, (v7786 - v7664), v7786)), (1u + v7791), v7791)) + (((v7794 ^ 4u) + 4u) * (v7660 - (v7787 * v7663)));
                                        uint v7808 = A145.Load(uint3(v7807, v7804, 0u)).x;
                                        if (v7659 == 0u)
                                        {
                                            float v7821 = 0.003921569f * (float)v7808;
                                            v7824 = v7821;
                                            v7825 = v7821;
                                        }
                                        else
                                        {
                                            v7824 = (0.06666667f * (float)((v7808 >> 4u) & 15u));
                                            v7825 = (0.06666667f * (float)(v7808 & 15u));
                                        }
                                    }
                                    v7831 = select((1u == ((uint)(int)v162 & 1u)), v7824, v7825);
                                }
                                uint v7843 = A27.Load(raw_off(A27_base, v7226 + 96u));
                                float v7847 = mad((0.003921569f * ((-1.0f) + v7831)), (float)(v7843 >> 24u), 1.0f);
                                float v7852 = mul_legacy(v7847, v7596);
                                float v1000165 = QuadReadAcrossX(v7852);
                                float v7856 = mad(v7847, v7596, v1000165);
                                float v1000166 = QuadReadAcrossY(v7856);
                                [branch]
                                if (less_or_greater(0.0f, (v7856 + v1000166)))
                                {
                                    uint v7865 = v7297.y >> 30u;
                                    uint v7884 = A27.Load(raw_off(A27_base, v7226 + 80u));
                                    uint v7892 = asuint(f16tof32((v7884 & 65535u)));
                                    uint v7895 = asuint(f16tof32((v7884 >> 16u)));
                                    uint v7903 = WaveReadLaneFirst(v7892);
                                    bool v7904 = IsHelperLane();
                                    uint v7905 = select(v7904, v7892, v7903);
                                    uint v7906 = WaveReadLaneFirst(v7895);
                                    uint v7907 = select(v7904, v7895, v7906);
                                    uint v7913 = A27.Load(raw_off(A27_base, v7226 + 16u));
                                    uint2 v7919 = A27.Load2(raw_off(A27_base, v7226 + 116u));
                                    uint v7930 = asuint(f16tof32((v7919.x & 65535u)));
                                    uint v7933 = asuint(f16tof32((v7919.y & 65535u)));
                                    uint v7935 = asuint((float)((v7913 >> 262162u) & 15u));
                                    uint v7937 = asuint(f16tof32((v7919.x >> 16u)));
                                    uint v7939 = asuint(f16tof32((v7919.y >> 16u)));
                                    uint v7940 = WaveReadLaneFirst(v7930);
                                    uint v7941 = select(v7904, v7930, v7940);
                                    uint v7942 = WaveReadLaneFirst(v7933);
                                    uint v7943 = select(v7904, v7933, v7942);
                                    uint v7944 = WaveReadLaneFirst(v7935);
                                    uint v7945 = select(v7904, v7935, v7944);
                                    uint v7946 = WaveReadLaneFirst(v7937);
                                    uint v7947 = select(v7904, v7937, v7946);
                                    uint v7948 = WaveReadLaneFirst(v7939);
                                    uint v7949 = select(v7904, v7939, v7948);
                                    float v7984 = v7286;
                                    [branch]
                                    if (v7865 == 1u)
                                    {
                                        uint v7956 = A24.Load(raw_off(A24_base, 2044u));
                                        float v7976 = sqrt(v7286);
                                        float v7981 = mad(saturate((f16tof32((v7956 & 65535u)) + mul_legacy(asfloat(v7448), f16tof32((v7956 >> 16u))))), (v7286 - v7976), v7976);
                                        v7984 = v7981;
                                    }
                                    uint4 v7877 = A27.Load4(raw_off(A27_base, v7226 + 48u));
                                    uint v7989 = v7877.x & 16777215u;
                                    uint4 v7902 = A27.Load4(raw_off(A27_base, v7226 + 64u));
                                    uint v7990 = v7902.w & 16777215u;
                                    float v7994 = mad(v7395, v7291, mad(v7406, v7290, mul_legacy(v7388, v7289)));
                                    bool v7996 = v7989 != 0u;
                                    bool v7998 = v7990 != 0u;
                                    float v7337 = mad(v7291, v7291, mad(v7290, v7290, (v7289 * v7289)));
                                    float v7356 = rsqrt(v7337);
                                    float v7433 = mul_legacy(v7356, v7289);
                                    uint v7242 = A27.Load(raw_off(A27_base, v7226 + 12u));
                                    uint v8009 = asuint(f16tof32((v7242 & 65535u)));
                                    float v8011 = f16tof32((v7877.w & 65535u));
                                    float v7429 = mul_legacy(v7356, v7290);
                                    uint v8014 = WaveReadLaneFirst(v8009);
                                    uint v8016 = select(IsHelperLane(), v8009, v8014);
                                    float v7437 = mul_legacy(v7356, v7291);
                                    float v8017 = mad(v210, v7437, mad(v218, v7429, mul_legacy(v214, v7433)));
                                    float v8020 = asfloat(v7945) * v7984;
                                    Texture2D<float4> tex1000048 = ResourceDescriptorHeap[min(v7989, TITLE_LIMIT)];
                                    Texture2D<float4> tex1000049 = ResourceDescriptorHeap[min(v7990, TITLE_LIMIT)];
                                    uint v7924 = A27.Load(raw_off(A27_base, v7226 + 28u));
                                    uint v7918 = A27.Load(raw_off(A27_base, v7226 + 112u));
                                    float v7887 = asfloat(A27.Load(raw_off(A27_base, v7226 + 88u)));
                                    float v10581;
                                    float v10582;
                                    float v10583;
                                    float v10584;
                                    float v10585;
                                    float v10586;
                                    float v10587;
                                    float v10591;
                                    float v10592;
                                    float v10593;
                                    float v10594;
                                    float v10595;
                                    float v10596;
                                    float v10597;
                                    float v10598;
                                    float v10599;
                                    float v10600;
                                    float v10601;
                                    float v10602;
                                    float v10603;
                                    [branch]
                                    if (v7865 == 1u)
                                    {
                                        float v10061 = asfloat(v7448) * asfloat(v7448);
                                        float v10066 = 0.003921569f * (float)(v7902.x >> 24u);
                                        float v10071 = v7240.y + mul_legacy(v7388, v10066);
                                        float v10072 = v10071 - v328;
                                        float v10076 = v7240.x + mul_legacy(v7406, v10066);
                                        float v10077 = v10076 - v324;
                                        float v10082 = v7240.z + mul_legacy(v7395, v10066);
                                        float v10083 = v10082 - v332;
                                        float v10086 = sqrt(abs(v8017));
                                        float v10088 = mad(v10083, v10083, mad(v10077, v10077, (v10072 * v10072)));
                                        float v10097 = select((0.0f > v8017), (-v10086), v10086);
                                        uint v7888 = A27.Load(raw_off(A27_base, v7226 + 92u));
                                        float v10115 = mul_legacy(v10061, (1.0f / (v10061 + v10088)));
                                        float v10118 = mad((-v7406), (-v7994), (-v7290));
                                        float v10123 = mad((-v7395), (-v7994), (-v7291));
                                        uint v7900 = A27.Load(raw_off(A27_base, v7226 + 68u));
                                        float v10152 = asfloat(A10.Load(raw_off(A10_base, (v7225 << 3u))));
                                        float v10155 = f16tof32((v7900 >> 16u));
                                        float v10162 = -(0.001f + saturate(mad(v3831, v7395, mad(v7406, v3829, mul_legacy(v7388, v3830)))));
                                        float v10163 = mad(v7388, v10162, v3830);
                                        float v10164 = mad(v7406, v10162, v3829);
                                        float v10165 = mad(v7395, v10162, v3831);
                                        float v10178 = mul_legacy(mad(v7395, v10083, mad(v7406, v10077, mul_legacy(v7388, v10072))), (1.0f / mad(v7395, v10165, mad(v7406, v10164, mul_legacy(v7388, v10163)))));
                                        float v10179 = mad(v10163, v10178, (v328 - v10071));
                                        float v10181 = mad(v10164, v10178, (v324 - v10076));
                                        float v10183 = mad(v10165, v10178, (v332 - v10082));
                                        float v10187 = mad((-v7388), (-v7994), (-v7289));
                                        float v10195 = mul_legacy(v7388, v7433);
                                        float v10201 = mul_legacy(asfloat(v8016), v7337);
                                        float v10208 = saturate(mul_legacy(max(((-v7994) - f16tof32((v7888 >> 16u))), 0.0f), f16tof32((v7888 & 65535u))));
                                        float v10221 = saturate(mad((-v10201), v10201, 1.0f));
                                        float v10229 = mad(saturate(mad((-v7395), v7437, mad(v7406, (-v7429), (-v10195)))), f16tof32((v7924 & 65535u)), f16tof32((v7924 >> 16u)));
                                        float v10230 = saturate(v10229);
                                        float v10242 = mad(mul_zero((v10208 * v10208), (f16tof32((v7900 & 65535u)) - v10155)), mad(v10208, (-2.0f), 3.0f), v10155);
                                        float v10255 = saturate(mul_legacy(asfloat(v7448), rsqrt(mad(v10183, v10183, mad(v10181, v10181, (v10179 * v10179))))));
                                        float v10256 = v10230 * v10230;
                                        float v10259 = (-v7994) - v10066;
                                        float v10260 = mad(v10255, v10179, v10072);
                                        float v10261 = mad(v10255, v10181, v10077);
                                        float v10262 = mad(v10255, v10183, v10083);
                                        float v10269 = saturate(mul_legacy(v10242, sqrt(mad(v10123, v10123, mad(v10118, v10118, (v10187 * v10187))))));
                                        float v10275 = mul_legacy(mul_legacy((v10221 * v10221), mul_legacy(select(((-v7994) <= v10152), 1.0f, 0.0f), v7852)), saturate(mad(v8011, v7337, asfloat(v7877.z))));
                                        float v10276 = mad((v10256 * v10256), mad((-v10230), v10230, mad((-v10230), v10230, 3.0f)), mad(v10230, (-v10230), v10230));
                                        float v10306 = mul_legacy(mul_legacy(mul_legacy(v10275, v10230), v10276), mad((-(v10269 * v10269)), mad(v10269, (-2.0f), 3.0f), 1.0f));
                                        float v10311 = rsqrt((1e-06f + mad(v10262, v10262, mad(v10261, v10261, (v10260 * v10260)))));
                                        float v10316 = mul_legacy(mul_legacy(v7887, v10115), v10306);
                                        float v10334 = mul_legacy((v10311 * v10311), v10306);
                                        float v10490 = 1.0f;
                                        float v10491 = 1.0f;
                                        float v10492 = 1.0f;
                                        [branch]
                                        if (v7996)
                                        {
                                            uint v10438 = A27.Load(raw_off(A27_base, v7226 + 40u));
                                            float v10447 = f16tof32((v10438 & 65535u));
                                            float v10459 = mul_legacy(v10447, mad(asfloat(v7452), v7437, mad(asfloat(v7446), v7429, mul_legacy(asfloat(v7450), v7433))));
                                            float v10460 = 1.0f / mul_legacy(f16tof32((v10438 >> 16u)), mad(v7395, v7437, mad(v7406, v7429, v10195)));
                                            float v10473 = mul_legacy(mul_legacy(v10447, mad(v7387, v7437, mad(v7401, v7429, mul_legacy(v7394, v7433)))), v10460);
                                            float v10474 = mad((0.5f * f16tof32((v7918 & 65535u))), mul_legacy(v10459, v10460), 0.5f);
                                            float v10476 = mad((-(0.5f * f16tof32((v7918 >> 16u)))), v10473, 0.5f);
                                            float3 v10482 = tex1000048.SampleLevel(s3, float2(v10474, v10476), 0.0f).xyz;
                                            v10490 = v10482.x;
                                            v10491 = v10482.y;
                                            v10492 = v10482.z;
                                        }
                                        float v10137 = sqrt(saturate(mad(rsqrt(v10115), 0.01010101f, (-0.01010101f))));
                                        float v10103 = mad(v10097, 0.5f, 0.5f);
                                        float v10140 = A100.SampleLevel(s0, float2(v10103, v10137), 0.0f).x;
                                        float v10339 = mul_legacy(v10316, v10140);
                                        float v10330 = mul_legacy(v10261, v10311);
                                        float v10326 = mul_legacy(v10260, v10311);
                                        float v10322 = mul_legacy(v10262, v10311);
                                        float v10134 = rsqrt(v10088);
                                        float v10310 = mul_legacy(v10077, v10134);
                                        float v10300 = mul_legacy(v10072, v10134);
                                        float v10289 = mul_legacy(v10083, v10134);
                                        [branch]
                                        if (v7998)
                                        {
                                            float v10522 = 1.0f / (1.0f + v10259);
                                            float v10525 = mad((-v10083), asfloat(v7452), mad((-v10077), asfloat(v7446), (-mul_legacy(asfloat(v7450), v10072))));
                                            float v10531 = mul_zero(saturate(mul_legacy(v10259, asfloat(v7905))), asfloat(v7945));
                                            float v10543 = mul_legacy(asfloat(v7947), mad((-v10083), v7387, mad((-v10077), v7401, (-mul_legacy(v7394, v10072)))));
                                            float v10545 = mad(mul_legacy(asfloat(v7941), v10525), v10522, asfloat(v7943));
                                            float v10548 = mad((-v10543), v10522, asfloat(v7949));
                                            float3 v10552 = tex1000049.SampleLevel(s1, float2(v10545, v10548), v10531).xyz;
                                            float v10570 = mad(mad(asfloat(v7452), v10183, mad(asfloat(v7446), v10181, mul_legacy(asfloat(v7450), v10179))), asfloat(v7941), asfloat(v7943));
                                            float v10572 = mad((-mad(v7387, v10183, mad(v7401, v10181, mul_legacy(v7394, v10179)))), asfloat(v7947), asfloat(v7949));
                                            float3 v10573 = tex1000049.SampleLevel(s1, float2(v10570, v10572), v8020).xyz;
                                            v10581 = v10339;
                                            v10582 = v10334;
                                            v10583 = v7337;
                                            v10584 = v10322;
                                            v10585 = v10326;
                                            v10586 = v10311;
                                            v10587 = v10330;
                                            v10591 = v10310;
                                            v10592 = v10300;
                                            v10593 = v10289;
                                            v10594 = v10316;
                                            v10595 = v10490;
                                            v10596 = v10491;
                                            v10597 = v10492;
                                            v10598 = v10573.x;
                                            v10599 = v10573.y;
                                            v10600 = v10573.z;
                                            v10601 = v10552.x;
                                            v10602 = v10552.y;
                                            v10603 = v10552.z;
                                        }
                                        else
                                        {
                                            v10581 = v10339;
                                            v10582 = v10334;
                                            v10583 = v7337;
                                            v10584 = v10322;
                                            v10585 = v10326;
                                            v10586 = v10311;
                                            v10587 = v10330;
                                            v10591 = v10310;
                                            v10592 = v10300;
                                            v10593 = v10289;
                                            v10594 = v10316;
                                            v10595 = v10490;
                                            v10596 = v10491;
                                            v10597 = v10492;
                                            v10598 = 1.0f;
                                            v10599 = 1.0f;
                                            v10600 = 1.0f;
                                            v10601 = 1.0f;
                                            v10602 = 1.0f;
                                            v10603 = 1.0f;
                                        }
                                    }
                                    else
                                    {
                                        TextureCube<float4> tex1000046 = ResourceDescriptorHeap[min(v7989, TITLE_LIMIT)];
                                        TextureCube<float4> tex1000047 = ResourceDescriptorHeap[min(v7990, TITLE_LIMIT)];
                                        [branch]
                                        if (v7865 != 0u)
                                        {
                                            [branch]
                                            if (v7865 != 2u)
                                            {
                                                float v10041 = 0.0f;
                                                float v10042 = 0.0f;
                                                float v10043 = v7437;
                                                float v10044 = v7433;
                                                float v10045 = 1.0f;
                                                float v10046 = v7429;
                                                float v10050 = 0.0f;
                                                float v10051 = 1.0f;
                                                float v10052 = 1.0f;
                                                float v10053 = 1.0f;
                                                float v10054 = 1.0f;
                                                float v10055 = 1.0f;
                                                float v10056 = 1.0f;
                                                float v10057 = 1.0f;
                                                float v10058 = 1.0f;
                                                float v10059 = 1.0f;
                                                [branch]
                                                if ((-0.0f) > v7994)
                                                {
                                                    float v9149 = mul_legacy(v7394, asfloat(v7448));
                                                    uint v9157 = asuint((0.0f - asfloat(v7448)));
                                                    float v9162 = mul_legacy(asfloat(v7450), asfloat(v7443));
                                                    float v9164 = mad((-v7291), v7387, mad((-v7290), v7401, (-mul_legacy(v7394, v7289))));
                                                    float v9166 = mad((-v7291), asfloat(v7452), mad((-v7290), asfloat(v7446), (-mul_legacy(asfloat(v7450), v7289))));
                                                    uint v9167 = WaveReadLaneFirst(v9157);
                                                    bool v9168 = IsHelperLane();
                                                    uint v9169 = select(v9168, v9157, v9167);
                                                    uint v9171 = asuint((0.0f - asfloat(v7443)));
                                                    float v9174 = mul_legacy(v7401, asfloat(v7448));
                                                    bool v9175 = 0.0f <= v9164;
                                                    uint v9180 = WaveReadLaneFirst(v9171);
                                                    uint v9181 = select(v9168, v9171, v9180);
                                                    bool v9182 = 0.0f <= v9166;
                                                    float v9190 = -asfloat(select(v9175, v7448, v9169));
                                                    float v9191 = mad(v9190, v7394, mad((-v9166), asfloat(v7450), (-v7289)));
                                                    float v9192 = mad(v9190, v7401, mad((-v9166), asfloat(v7446), (-v7290)));
                                                    float v9193 = mad(v9190, v7387, mad((-v9166), asfloat(v7452), (-v7291)));
                                                    float v9196 = -asfloat(select(v9182, v7443, v9181));
                                                    float v9197 = mad(v9196, asfloat(v7450), mad((-v9164), v7394, (-v7289)));
                                                    float v9199 = mad(v9196, asfloat(v7446), mad((-v9164), v7401, (-v7290)));
                                                    float v9200 = mad(v9196, asfloat(v7452), mad((-v9164), v7387, (-v7291)));
                                                    float v9210 = mul_legacy(asfloat(v7446), asfloat(v7443));
                                                    float v9215 = rsqrt(mad(v9193, v9193, mad(v9192, v9192, (v9191 * v9191))));
                                                    float v9218 = mul_legacy(v7387, asfloat(v7448));
                                                    float v9219 = v9174 - v9210;
                                                    float v9220 = v9219 + v7290;
                                                    float v9221 = v9210 + (v9174 + v7290);
                                                    float v9227 = rsqrt(mad(v9200, v9200, mad(v9199, v9199, (v9197 * v9197))));
                                                    float v9241 = v9149 - v9162;
                                                    float v9243 = v9241 + v7289;
                                                    float v9254 = v9162 + (v9149 + v7289);
                                                    float v9255 = (v7290 - v9174) - v9210;
                                                    float v9256 = mad(v7387, mul_legacy(v9215, v9193), mad(v7401, mul_legacy(v9215, v9192), mul_legacy(v7394, mul_legacy(v9215, v9191))));
                                                    float v9271 = (v7289 - v9149) - v9162;
                                                    float v9276 = saturate(mad(select(v9175, (-v9256), v9256), f16tof32((v7924 & 65535u)), f16tof32((v7924 >> 16u))));
                                                    float v9282 = mul_legacy(asfloat(v7452), asfloat(v7443));
                                                    float v9283 = v9218 - v9282;
                                                    float v9284 = (v7291 - v9218) - v9282;
                                                    float v9286 = v7289 - v9241;
                                                    float v9287 = v9283 + v7291;
                                                    float v9289 = v9282 + (v9218 + v7291);
                                                    float v9293 = v7290 - v9219;
                                                    float v9296 = mad(asfloat(v7452), mul_legacy(v9227, v9200), mad(asfloat(v7446), mul_legacy(v9227, v9199), mul_legacy(asfloat(v7450), mul_legacy(v9227, v9197))));
                                                    float v9298 = rsqrt(mad(v9284, v9284, mad(v9255, v9255, (v9271 * v9271))));
                                                    float v9299 = v7291 - v9283;
                                                    float v9307 = mul_legacy(asfloat(v8016), v7337);
                                                    float v9308 = rsqrt(mad(v9287, v9287, mad(v9220, v9220, (v9243 * v9243))));
                                                    float v9315 = rsqrt(mad(v9289, v9289, mad(v9221, v9221, (v9254 * v9254))));
                                                    float v9320 = mul_legacy(v9298, v9284);
                                                    float v9324 = mul_legacy(v9298, v9255);
                                                    uint v9330 = A27.Load(raw_off(A27_base, v7226 + 40u));
                                                    float v9335 = mul_legacy(v9298, v9271);
                                                    float v9336 = rsqrt(mad(v9299, v9299, mad(v9293, v9293, (v9286 * v9286))));
                                                    float v9341 = mul_legacy(v9308, v9220);
                                                    float v9345 = mul_legacy(v9308, v9287);
                                                    float v9349 = mul_legacy(v9308, v9243);
                                                    float v9355 = mul_legacy(v9315, v9289);
                                                    float v9359 = mul_legacy(v9315, v9221);
                                                    float v9363 = mul_legacy(v9315, v9254);
                                                    float v9383 = mul_legacy(v9336, v9299);
                                                    float v9395 = mul_legacy(v9336, v9286);
                                                    float v9397 = mad(v9359, v9345, (-mul_legacy(v9355, v9341)));
                                                    float v9401 = mul_legacy(v9336, v9293);
                                                    float v9407 = mad(v9341, v9320, (-mul_legacy(v9345, v9324)));
                                                    float v9409 = mad(v9355, v9349, (-mul_legacy(v9363, v9345)));
                                                    float v9420 = mad(v9345, v9335, (-mul_legacy(v9349, v9320)));
                                                    float v9423 = mad(v9363, v9341, (-mul_legacy(v9359, v9349)));
                                                    float v9426 = mad(v9401, v9355, (-mul_legacy(v9383, v9359)));
                                                    float v9437 = saturate(mad(select(v9182, (-v9296), v9296), f16tof32((v9330 & 65535u)), f16tof32((v9330 >> 16u))));
                                                    float v9439 = mad(v9383, v9363, (-mul_legacy(v9395, v9355)));
                                                    float v9442 = mad(v9349, v9324, (-mul_legacy(v9341, v9335)));
                                                    float v9447 = mad(v9395, v9359, (-mul_legacy(v9401, v9363)));
                                                    float v9450 = rsqrt(mad(v9423, v9423, mad(v9409, v9409, (v9397 * v9397))));
                                                    float v9452 = (saturate(mad((-v9307), v9307, 1.0f)) * v9276) * v9437;
                                                    float v9457 = rsqrt(mad(v9442, v9442, mad(v9420, v9420, (v9407 * v9407))));
                                                    float v9465 = mad(v9383, v9324, (-mul_legacy(v9401, v9320)));
                                                    float v9466 = rsqrt(mad(v9447, v9447, mad(v9439, v9439, (v9426 * v9426))));
                                                    float v9468 = mad(v9395, v9320, (-mul_legacy(v9383, v9335)));
                                                    float v9473 = mul_legacy(v9450, v9397);
                                                    float v9478 = mul_legacy(v9450, v9409);
                                                    float v9483 = mul_legacy(v9457, v9407);
                                                    float v9487 = mul_legacy(v9457, v9420);
                                                    float v9491 = mul_legacy(v9457, v9442);
                                                    float v9493 = mad(v9401, v9335, (-mul_legacy(v9395, v9324)));
                                                    float v9503 = mul_legacy(v9450, v9423);
                                                    float v9514 = mul_legacy(v9466, v9426);
                                                    float v9519 = mul_legacy(v9466, v9439);
                                                    float v9523 = mul_legacy(v9466, v9447);
                                                    float v9533 = rsqrt(mad(v9493, v9493, mad(v9468, v9468, (v9465 * v9465))));
                                                    float v9538 = mul_legacy(mul_legacy(saturate(mad(v8011, v7337, asfloat(v7877.z))), v7852), mad((-2.0f), v9276, 3.0f));
                                                    float v9540 = mad(v9491, v9503, mad(v9487, v9478, mul_legacy(v9483, v9473)));
                                                    float v9552 = abs(v9540);
                                                    float v9554 = mad(v9503, v9523, mad(v9478, v9519, mul_legacy(v9473, v9514)));
                                                    float v9559 = mul_legacy(v9533, v9465);
                                                    float v9563 = mul_legacy(v9533, v9468);
                                                    float v9567 = mul_legacy(v9533, v9493);
                                                    float v9574 = abs(v9554);
                                                    float v9577 = -(0.001f + saturate(mad(v3831, v7395, mad(v7406, v3829, mul_legacy(v7388, v3830)))));
                                                    float v9578 = mad(v7388, v9577, v3830);
                                                    float v9583 = sqrt((1.0f - v9574));
                                                    float v9584 = mad(v7406, v9577, v3829);
                                                    float v9589 = mad(mad(mad(mad((-0.0043601324f), v9552, 0.019467467f), v9552, (-0.045130268f)), v9552, 0.08797309f), v9552, (-0.21453293f));
                                                    float v9594 = sqrt((1.0f - v9552));
                                                    float v9595 = mad(v7395, v9577, v3831);
                                                    float v9597 = mad(v9589, v9552, 1.5707964f);
                                                    float v9599 = mad(v9523, v9567, mad(v9519, v9563, mul_legacy(v9514, v9559)));
                                                    float v9600 = mad(mad(mad(mad((-0.0043601324f), v9574, 0.019467467f), v9574, (-0.045130268f)), v9574, 0.08797309f), v9574, (-0.21453293f));
                                                    float v9603 = mad(v9567, v9491, mad(v9563, v9487, mul_legacy(v9559, v9483)));
                                                    float v9604 = abs(v9599);
                                                    float v9615 = mad(v9600, v9574, 1.5707964f);
                                                    float v9618 = abs(v9603);
                                                    float v9634 = (-6.2831855f) + select(((-0.0f) > v9540), mul_legacy(v9597, v9594), mad((-v9597), v9594, 3.1415927f));
                                                    float v9637 = sqrt((1.0f - v9604));
                                                    float v9643 = mul_legacy(v7994, (1.0f / mad(v7395, v9595, mad(v7406, v9584, mul_legacy(v7388, v9578)))));
                                                    float v9645 = mad(mad(mad(mad((-0.0043601324f), v9604, 0.019467467f), v9604, (-0.045130268f)), v9604, 0.08797309f), v9604, (-0.21453293f));
                                                    float v9649 = mad(v9578, v9643, (v328 - v7240.y));
                                                    float v9650 = mad(v9645, v9604, 1.5707964f);
                                                    float v9651 = sqrt((1.0f - v9618));
                                                    float v9653 = mad(v9584, v9643, (v324 - v7240.x));
                                                    float v9670 = mad(v9595, v9643, (v332 - v7240.z));
                                                    float v9672 = mad(mad(mad(mad((-0.0043601324f), v9618, 0.019467467f), v9618, (-0.045130268f)), v9618, 0.08797309f), v9618, (-0.21453293f));
                                                    float v9677 = mad(v7387, v9670, mad(v7401, v9653, mul_legacy(v7394, v9649)));
                                                    float v9683 = mad(v9672, v9618, 1.5707964f);
                                                    float v9684 = mad(asfloat(v7452), v9670, mad(asfloat(v7446), v9653, mul_legacy(asfloat(v7450), v9649)));
                                                    float v9687 = min(v9677, asfloat(v9169));
                                                    bool v9699 = or(or((asuint(abs(v9677)) > 0x7f800000u), ((v9169 & 0x7fffffffu) > 0x7f800000u)), ((v7448 & 0x7fffffffu) > 0x7f800000u));
                                                    float v9700 = select(v9699, min(v9687, asfloat(v7448)), max(v9687, min(max(v9677, asfloat(v9169)), asfloat(v7448))));
                                                    float v9703 = (v9634 + select(((-0.0f) > v9554), mul_legacy(v9615, v9583), mad((-v9615), v9583, 3.1415927f))) + select(((-0.0f) > v9599), mul_legacy(v9650, v9637), mad((-v9650), v9637, 3.1415927f));
                                                    float v9715 = min(v9684, asfloat(v9181));
                                                    bool v9727 = or(or((asuint(abs(v9684)) > 0x7f800000u), ((v9181 & 0x7fffffffu) > 0x7f800000u)), ((v7443 & 0x7fffffffu) > 0x7f800000u));
                                                    float v9728 = select(v9727, min(v9715, asfloat(v7443)), max(v9715, min(max(v9684, asfloat(v9181)), asfloat(v7443))));
                                                    float v9738 = mad(asfloat(v7450), v9728, mad(v7394, v9700, v7289));
                                                    float v9743 = mad(asfloat(v7446), v9728, mad(v7401, v9700, v7290));
                                                    float v9747 = mad(asfloat(v7452), v9728, mad(v7387, v9700, v7291));
                                                    float v9755 = saturate(mad(v210, v9345, mad(v218, v9341, mul_legacy(v214, v9349)))) + saturate(mad(v210, v9320, mad(v218, v9324, mul_legacy(v214, v9335))));
                                                    float v9760 = mul_legacy(mul_legacy(v9538, mad(v9437, (-2.0f), 3.0f)), (v9452 * v9452));
                                                    float v9767 = max_zero((v9703 + select(((-0.0f) > v9603), mul_legacy(v9683, v9651), mad((-v9683), v9651, 3.1415927f))));
                                                    float v9779 = (v9755 + saturate(mad(v210, v9355, mad(v218, v9359, mul_legacy(v214, v9363))))) + saturate(mad(v210, v9383, mad(v218, v9401, mul_legacy(v214, v9395))));
                                                    float v9784 = mul_legacy(mul_legacy(v7887, v9760), v9767);
                                                    float v9794 = mul_legacy(mul_legacy(0.039788734f, v9784), mad(4.0f, saturate(v8017), v9779));
                                                    float v9785 = rsqrt((1e-06f + mad(v9747, v9747, mad(v9743, v9743, (v9738 * v9738)))));
                                                    float v9803 = mul_legacy(v9738, v9785);
                                                    float v9799 = mul_legacy(v9743, v9785);
                                                    float v9807 = mul_legacy(v9747, v9785);
                                                    float v9929 = mul_legacy(mul_legacy((v9785 * v9785), v9760), saturate(mad(v7395, (-v9807), (-mad(v7406, v9799, mul_legacy(v7388, v9803))))));
                                                    float v9977 = 1.0f;
                                                    float v9978 = 1.0f;
                                                    float v9979 = 1.0f;
                                                    [branch]
                                                    if (v7996)
                                                    {
                                                        float v9947 = (1.0f / (1.0f - v7994)) * 0.5f;
                                                        float v9961 = mad(mul_legacy(f16tof32((v7918 & 65535u)), mul_legacy(asfloat(v7907), v9166)), v9947, 0.5f);
                                                        float v9963 = mad((-mul_legacy(f16tof32((v7918 >> 16u)), mul_legacy(asfloat(v7905), v9164))), v9947, 0.5f);
                                                        float3 v9969 = tex1000048.SampleLevel(s0, float2(v9961, v9963), 0.0f).xyz;
                                                        v9977 = v9969.x;
                                                        v9978 = v9969.y;
                                                        v9979 = v9969.z;
                                                    }
                                                    [branch]
                                                    if (v7998)
                                                    {
                                                        float v9992 = 1.0f / (1.0f - v7994);
                                                        float v10013 = mad(v9684, asfloat(v7941), asfloat(v7943));
                                                        float v10017 = mad((-v9677), asfloat(v7947), asfloat(v7949));
                                                        float v10022 = mul_zero(saturate(mul_legacy(((-0.5f) * v7994), (asfloat(v7907) + asfloat(v7905)))), asfloat(v7945));
                                                        float v10023 = mad(mul_legacy(asfloat(v7941), v9166), v9992, asfloat(v7943));
                                                        float v10025 = mad((-mul_legacy(asfloat(v7947), v9164)), v9992, asfloat(v7949));
                                                        float3 v10029 = tex1000049.SampleLevel(s1, float2(v10023, v10025), v10022).xyz;
                                                        float3 v10033 = tex1000049.SampleLevel(s1, float2(v10013, v10017), v8020).xyz;
                                                        v10041 = v9794;
                                                        v10042 = v9929;
                                                        v10043 = v9807;
                                                        v10044 = v9803;
                                                        v10045 = v9785;
                                                        v10046 = v9799;
                                                        v10050 = v9784;
                                                        v10051 = v9977;
                                                        v10052 = v9978;
                                                        v10053 = v9979;
                                                        v10054 = v10033.x;
                                                        v10055 = v10033.y;
                                                        v10056 = v10033.z;
                                                        v10057 = v10029.x;
                                                        v10058 = v10029.y;
                                                        v10059 = v10029.z;
                                                    }
                                                    else
                                                    {
                                                        v10041 = v9794;
                                                        v10042 = v9929;
                                                        v10043 = v9807;
                                                        v10044 = v9803;
                                                        v10045 = v9785;
                                                        v10046 = v9799;
                                                        v10050 = v9784;
                                                        v10051 = v9977;
                                                        v10052 = v9978;
                                                        v10053 = v9979;
                                                        v10054 = 1.0f;
                                                        v10055 = 1.0f;
                                                        v10056 = 1.0f;
                                                        v10057 = 1.0f;
                                                        v10058 = 1.0f;
                                                        v10059 = 1.0f;
                                                    }
                                                }
                                                v10581 = v10041;
                                                v10582 = v10042;
                                                v10583 = v7337;
                                                v10584 = v10043;
                                                v10585 = v10044;
                                                v10586 = v10045;
                                                v10587 = v10046;
                                                v10591 = v7429;
                                                v10592 = v7433;
                                                v10593 = v7437;
                                                v10594 = v10050;
                                                v10595 = v10051;
                                                v10596 = v10052;
                                                v10597 = v10053;
                                                v10598 = v10054;
                                                v10599 = v10055;
                                                v10600 = v10056;
                                                v10601 = v10057;
                                                v10602 = v10058;
                                                v10603 = v10059;
                                            }
                                            else
                                            {
                                                float v8476 = mul_legacy(asfloat(v7443), 0.5f);
                                                float v8479 = mul_legacy(asfloat(v7443), v7406);
                                                float v8482 = mul_legacy(asfloat(v7443), v7388);
                                                float v8491 = v7240.y - mul_legacy(v7388, v8476);
                                                float v8492 = v7240.x - mul_legacy(v7406, v8476);
                                                float v8498 = v7240.z - mul_legacy(v7395, v8476);
                                                float v8507 = mul_legacy(asfloat(v7443), v7395);
                                                float v8515 = v8491 - v328;
                                                float v8521 = mul_legacy(mad(v8507, (v332 - v8498), mad(v8479, (v324 - v8492), mul_legacy(v8482, (v328 - v8491)))), (1.0f / ((v8507 * v8507) + ((v8482 * v8482) + (v8479 * v8479)))));
                                                float v8522 = saturate(v8521);
                                                float v8527 = mad(v8522, v8482, v8491);
                                                float v8528 = mad(v8522, v8479, v8492);
                                                float v8529 = mad(v8522, v8507, v8498);
                                                float v8530 = v8492 - v324;
                                                float v8531 = v8498 - v332;
                                                float v8532 = v8527 - v328;
                                                float v8533 = v8528 - v324;
                                                float v8534 = v8529 - v332;
                                                float v8539 = mad(v8534, v8534, mad(v8533, v8533, (v8532 * v8532)));
                                                float v8540 = rsqrt(v8539);
                                                float v8546 = mul_legacy(v8532, v8540);
                                                float v8550 = mul_legacy(v8533, v8540);
                                                float v8554 = mul_legacy(v8534, v8540);
                                                float v8563 = mul_legacy((asfloat(v7448) * asfloat(v7448)), (1.0f / v8539));
                                                float v8571 = mad(v210, v8554, mad(v218, v8550, mul_legacy(v214, v8546)));
                                                float v8573 = sqrt(abs(v8571));
                                                float v8580 = select((0.0f > v8571), (-v8573), v8573);
                                                float v8590 = v7282 * v7282;
                                                float v8595 = mad(mad(v8533, v8540, (-v3829)), v8590, v3829);
                                                float v8596 = mad(mad(v8532, v8540, (-v3830)), v8590, v3830);
                                                float v8597 = mad(mad(v8534, v8540, (-v3831)), v8590, v3831);
                                                float v8607 = mad(v8507, v8597, mad(v8479, v8595, mul_legacy(v8482, v8596)));
                                                float v8612 = mad(v8607, mad(v8597, v8531, mad(v8595, v8530, mul_legacy(v8596, v8515))), (-mad(v8507, v8531, mad(v8479, v8530, mul_legacy(v8482, v8515)))));
                                                float v8619 = saturate(mul_legacy(v8612, (1.0f / mad((-v8607), v8607, (asfloat(v7443) * asfloat(v7443))))));
                                                float v8620 = mad(v8482, v8619, v8515);
                                                float v8622 = mad(v8479, v8619, v8530);
                                                float v8624 = mad(v8507, v8619, v8531);
                                                float v8631 = mad(v8624, v8597, mad(v8622, v8595, mul_legacy(v8620, v8596)));
                                                float v8633 = mad(v8631, v8596, (-v8620));
                                                float v8635 = mad(v8631, v8595, (-v8622));
                                                float v8637 = mad(v8631, v8597, (-v8624));
                                                float v8647 = mul_legacy(rsqrt((0.0001f + mad(v8637, v8637, mad(v8635, v8635, (v8633 * v8633))))), asfloat(v7448));
                                                float v8648 = saturate(v8647);
                                                float v8649 = mad(v8648, v8633, v8620);
                                                float v8651 = mad(v8648, v8635, v8622);
                                                float v8653 = mad(v8648, v8637, v8624);
                                                float v8660 = mul_legacy(asfloat(v8016), v8539);
                                                float v8666 = saturate(mad((-v8660), v8660, 1.0f));
                                                float v8680 = mul_legacy(mul_legacy((v8666 * v8666), v7852), saturate(mad(v8539, v8011, asfloat(v7877.z))));
                                                float v8681 = rsqrt((0.0001f + mad(v8653, v8653, mad(v8651, v8651, (v8649 * v8649)))));
                                                float v8687 = mul_legacy(mul_legacy(v7887, v8563), v8680);
                                                float v8705 = mul_legacy((v8681 * v8681), v8680);
                                                float v8821 = 0.003921569f * (float)(v7877.x >> 24u);
                                                float v8823 = mad(v8821, (v7240.y - v8527), (v8527 - v328));
                                                float v8825 = mad(v8821, (v7240.x - v8528), (v8528 - v324));
                                                float v8838 = mad(v8821, (v7240.z - v8529), (v8529 - v332));
                                                float v8844 = mad(asfloat(v7452), v8838, mad(asfloat(v7446), v8825, mul_legacy(asfloat(v7450), v8823)));
                                                float v8847 = mad((-v7387), v8838, (-mad(v7401, v8825, mul_legacy(v7394, v8823))));
                                                float v8848 = mad(v7395, v8838, mad(v7406, v8825, mul_legacy(v7388, v8823)));
                                                float v8920 = 1.0f;
                                                float v8921 = 1.0f;
                                                float v8922 = 1.0f;
                                                [branch]
                                                if (v7996)
                                                {
                                                    float v8851 = abs(v8844);
                                                    float v8852 = abs(v8847);
                                                    float v8853 = abs(v8848);
                                                    bool v8856 = and((v8853 >= v8851), (v8853 >= v8852));
                                                    bool v8857 = v8852 >= v8851;
                                                    bool v8861 = v8848 < 0.0f;
                                                    bool v8862 = v8844 < 0.0f;
                                                    bool v8869 = v8847 < 0.0f;
                                                    float v8875 = 1.0f / abs((select(v8856, v8848, select(v8857, v8847, v8844)) * 2.0f));
                                                    float v8880 = select(v8856, select(v8861, 5.0f, 4.0f), select(v8857, select(v8869, 3.0f, 2.0f), select(v8862, 1.0f, 0.0f)));
                                                    float v8881 = mad(select(v8856, select(v8861, (-v8844), v8844), select(v8857, v8844, select(v8862, v8848, (-v8848)))), v8875, 1.5f);
                                                    float v8887 = (v8881 * 2.0f) - 3.0f;
                                                    float v8888 = mad(select(v8856, (-v8847), select(v8857, select(v8869, (-v8848), v8848), (-v8847))), v8875, 1.5f) * 2.0f;
                                                    float v8889 = v8888 - 3.0f;
                                                    uint v8892 = (uint)v8880;
                                                    bool v8893 = v8892 == 1u;
                                                    bool v8895 = v8892 == 2u;
                                                    bool v8896 = v8892 == 3u;
                                                    bool v8898 = v8892 == 4u;
                                                    bool v8901 = v8892 == 5u;
                                                    float v8902 = select(v8901, (-v8887), select(or(v8898, or(v8896, v8895)), v8887, select(v8893, (-1.0f), 1.0f)));
                                                    float v8906 = select(or(v8901, v8898), (-v8889), select(v8896, (-1.0f), select(v8895, 1.0f, (-v8889))));
                                                    float v8911 = select(v8901, (-1.0f), select(v8898, 1.0f, select(v8896, (-v8889), select(v8895, v8889, select(v8893, v8887, (-v8887))))));
                                                    float3 v8912 = tex1000046.SampleLevel(s0, float3(v8902, v8906, v8911), 0.0f).xyz;
                                                    v8920 = v8912.x;
                                                    v8921 = v8912.y;
                                                    v8922 = v8912.z;
                                                }
                                                float v8584 = mad(v8580, 0.5f, 0.5f);
                                                float v8578 = sqrt(saturate(mad(rsqrt(v8563), 0.01010101f, (-0.01010101f))));
                                                float v8587 = A100.SampleLevel(s0, float2(v8584, v8578), 0.0f).x;
                                                float v8710 = mul_legacy(v8687, v8587);
                                                float v8701 = mul_legacy(v8653, v8681);
                                                float v8697 = mul_legacy(v8649, v8681);
                                                float v8693 = mul_legacy(v8651, v8681);
                                                [branch]
                                                if (v7998)
                                                {
                                                    float v8932 = abs(v8844);
                                                    float v8933 = abs(v8847);
                                                    float v8934 = abs(v8848);
                                                    bool v8937 = and((v8934 >= v8932), (v8934 >= v8933));
                                                    bool v8938 = v8933 >= v8932;
                                                    bool v8942 = v8847 < 0.0f;
                                                    bool v8948 = v8848 < 0.0f;
                                                    bool v8949 = v8844 < 0.0f;
                                                    float v8954 = select(v8937, select(v8948, 5.0f, 4.0f), select(v8938, select(v8942, 3.0f, 2.0f), select(v8949, 1.0f, 0.0f)));
                                                    float v8961 = 1.0f / abs((select(v8937, v8848, select(v8938, v8847, v8844)) * 2.0f));
                                                    float v8963 = 4e+01f * asfloat(v7448);
                                                    float v8967 = mad(select(v8937, select(v8948, (-v8844), v8844), select(v8938, v8844, select(v8949, v8848, (-v8848)))), v8961, 1.5f);
                                                    float v8979 = (v8967 * 2.0f) - 3.0f;
                                                    float v8980 = mad(select(v8937, (-v8847), select(v8938, select(v8942, (-v8848), v8848), (-v8847))), v8961, 1.5f) * 2.0f;
                                                    float v8981 = v8980 - 3.0f;
                                                    uint v8984 = (uint)v8954;
                                                    bool v8985 = v8984 == 1u;
                                                    bool v8987 = v8984 == 2u;
                                                    bool v8988 = v8984 == 3u;
                                                    bool v8990 = v8984 == 4u;
                                                    bool v8993 = v8984 == 5u;
                                                    float v8994 = select(v8993, (-v8979), select(or(v8990, or(v8988, v8987)), v8979, select(v8985, (-1.0f), 1.0f)));
                                                    float v8998 = select(or(v8993, v8990), (-v8981), select(v8988, (-1.0f), select(v8987, 1.0f, (-v8981))));
                                                    float v9003 = select(v8993, (-1.0f), select(v8990, 1.0f, select(v8988, (-v8981), select(v8987, v8981, select(v8985, v8979, (-v8979))))));
                                                    float3 v9004 = tex1000047.SampleLevel(s2, float3(v8994, v8998, v9003), v8963).xyz;
                                                    float v9019 = mul_legacy(mad(v7284, (v8622 - v8651), v8651), v8681);
                                                    float v9026 = mul_legacy(mad(v7284, (v8620 - v8649), v8649), v8681);
                                                    float v9030 = mul_legacy(mad(v7284, (v8624 - v8653), v8653), v8681);
                                                    float v9038 = mad(v9030, v8624, mad(v9019, v8622, mul_legacy(v9026, v8620)));
                                                    float v9040 = mad(v9038, v9038, ((asfloat(v7448) * asfloat(v7448)) - mad(v8624, v8624, mad(v8622, v8622, (v8620 * v8620)))));
                                                    float v9042 = v9038 - sqrt(v9040);
                                                    float v9044 = mad(v9042, v9026, (v328 - v7240.y));
                                                    float v9045 = mad(v9042, v9019, (v324 - v7240.x));
                                                    float v9060 = mad(v9042, v9030, (v332 - v7240.z));
                                                    float v9061 = mad(v7387, v9060, mad(v7401, v9045, mul_legacy(v7394, v9044)));
                                                    float v9062 = mad(asfloat(v7452), v9060, mad(asfloat(v7446), v9045, mul_legacy(asfloat(v7450), v9044)));
                                                    float v9063 = mad(v7395, v9060, mad(v7406, v9045, mul_legacy(v7388, v9044)));
                                                    float v9066 = abs((-v9062));
                                                    float v9067 = abs(v9061);
                                                    float v9068 = abs((-v9063));
                                                    bool v9071 = and((v9068 >= v9066), (v9068 >= v9067));
                                                    bool v9072 = v9067 >= v9066;
                                                    bool v9076 = v9061 < 0.0f;
                                                    bool v9082 = (-v9063) < 0.0f;
                                                    bool v9083 = (-v9062) < 0.0f;
                                                    float v9088 = select(v9071, select(v9082, v9062, (-v9062)), select(v9072, (-v9062), select(v9083, (-v9063), v9063)));
                                                    float v9093 = select(v9071, select(v9082, 5.0f, 4.0f), select(v9072, select(v9076, 3.0f, 2.0f), select(v9083, 1.0f, 0.0f)));
                                                    float v9095 = 1.0f / abs((select(v9071, (-v9063), select(v9072, v9061, (-v9062))) * 2.0f));
                                                    float v9099 = (mad(v9088, v9095, 1.5f) * 2.0f) - 3.0f;
                                                    float v9100 = mad(select(v9071, (-v9061), select(v9072, select(v9076, v9063, (-v9063)), (-v9061))), v9095, 1.5f) * 2.0f;
                                                    float v9101 = v9100 - 3.0f;
                                                    uint v9104 = (uint)v9093;
                                                    bool v9105 = v9104 == 1u;
                                                    bool v9107 = v9104 == 2u;
                                                    bool v9108 = v9104 == 3u;
                                                    bool v9110 = v9104 == 4u;
                                                    bool v9113 = v9104 == 5u;
                                                    float v9114 = select(v9113, (-v9099), select(or(v9110, or(v9108, v9107)), v9099, select(v9105, (-1.0f), 1.0f)));
                                                    float v9118 = select(or(v9113, v9110), (-v9101), select(v9108, (-1.0f), select(v9107, 1.0f, (-v9101))));
                                                    float v9123 = select(v9113, (-1.0f), select(v9110, 1.0f, select(v9108, (-v9101), select(v9107, v9101, select(v9105, v9099, (-v9099))))));
                                                    float3 v9124 = tex1000047.SampleLevel(s2, float3(v9114, v9118, v9123), v8020).xyz;
                                                    v10581 = v8710;
                                                    v10582 = v8705;
                                                    v10583 = v8539;
                                                    v10584 = v8701;
                                                    v10585 = v8697;
                                                    v10586 = v8681;
                                                    v10587 = v8693;
                                                    v10591 = v8550;
                                                    v10592 = v8546;
                                                    v10593 = v8554;
                                                    v10594 = v8687;
                                                    v10595 = v8920;
                                                    v10596 = v8921;
                                                    v10597 = v8922;
                                                    v10598 = v9124.x;
                                                    v10599 = v9124.y;
                                                    v10600 = v9124.z;
                                                    v10601 = v9004.x;
                                                    v10602 = v9004.y;
                                                    v10603 = v9004.z;
                                                }
                                                else
                                                {
                                                    v10581 = v8710;
                                                    v10582 = v8705;
                                                    v10583 = v8539;
                                                    v10584 = v8701;
                                                    v10585 = v8697;
                                                    v10586 = v8681;
                                                    v10587 = v8693;
                                                    v10591 = v8550;
                                                    v10592 = v8546;
                                                    v10593 = v8554;
                                                    v10594 = v8687;
                                                    v10595 = v8920;
                                                    v10596 = v8921;
                                                    v10597 = v8922;
                                                    v10598 = 1.0f;
                                                    v10599 = 1.0f;
                                                    v10600 = 1.0f;
                                                    v10601 = 1.0f;
                                                    v10602 = 1.0f;
                                                    v10603 = 1.0f;
                                                }
                                            }
                                        }
                                        else
                                        {
                                            float v8028 = sqrt(abs(v8017));
                                            float v8035 = mul_legacy(asfloat(v8016), v7337);
                                            float v8040 = mul_legacy((asfloat(v7448) * asfloat(v7448)), (1.0f / v7337));
                                            float v8043 = saturate(mad((-v8035), v8035, 1.0f));
                                            float v8046 = select((0.0f > v8017), (-v8028), v8028);
                                            float v8066 = mad(v7291, v3831, mad(v7290, v3829, mul_legacy(v7289, v3830)));
                                            float v8068 = mad(v8066, v3830, (-v7289));
                                            float v8070 = mad(v8066, v3829, (-v7290));
                                            float v8072 = mad(v8066, v3831, (-v7291));
                                            float v8082 = saturate(mul_legacy(rsqrt(mad(v8072, v8072, mad(v8070, v8070, (v8068 * v8068)))), asfloat(v7448)));
                                            float v8083 = mad(v8082, v8068, v7289);
                                            float v8084 = mad(v8082, v8070, v7290);
                                            float v8085 = mad(v8082, v8072, v7291);
                                            float v8100 = mul_legacy(mul_legacy((v8043 * v8043), v7852), saturate(mad(v8011, v7337, asfloat(v7877.z))));
                                            float v8106 = mul_legacy(mul_legacy(v7887, v8040), v8100);
                                            float v8107 = rsqrt(mad(v8085, v8085, mad(v8084, v8084, (v8083 * v8083))));
                                            float v8128 = mul_legacy((v8107 * v8107), v8100);
                                            float v8206 = mad(asfloat(v7452), v7437, mad(asfloat(v7446), v7429, mul_legacy(asfloat(v7450), v7433)));
                                            float v8209 = mad((-v7387), v7437, (-mad(v7401, v7429, mul_legacy(v7394, v7433))));
                                            float v8210 = mad(v7395, v7437, mad(v7406, v7429, mul_legacy(v7388, v7433)));
                                            float v8282 = 1.0f;
                                            float v8283 = 1.0f;
                                            float v8284 = 1.0f;
                                            [branch]
                                            if (v7996)
                                            {
                                                float v8213 = abs(v8206);
                                                float v8214 = abs(v8209);
                                                float v8215 = abs(v8210);
                                                bool v8218 = and((v8215 >= v8213), (v8215 >= v8214));
                                                bool v8219 = v8214 >= v8213;
                                                bool v8223 = v8210 < 0.0f;
                                                bool v8224 = v8206 < 0.0f;
                                                bool v8231 = v8209 < 0.0f;
                                                float v8237 = 1.0f / abs((select(v8218, v8210, select(v8219, v8209, v8206)) * 2.0f));
                                                float v8242 = select(v8218, select(v8223, 5.0f, 4.0f), select(v8219, select(v8231, 3.0f, 2.0f), select(v8224, 1.0f, 0.0f)));
                                                float v8243 = mad(select(v8218, select(v8223, (-v8206), v8206), select(v8219, v8206, select(v8224, v8210, (-v8210)))), v8237, 1.5f);
                                                float v8249 = (v8243 * 2.0f) - 3.0f;
                                                float v8250 = mad(select(v8218, (-v8209), select(v8219, select(v8231, (-v8210), v8210), (-v8209))), v8237, 1.5f) * 2.0f;
                                                float v8251 = v8250 - 3.0f;
                                                uint v8254 = (uint)v8242;
                                                bool v8255 = v8254 == 1u;
                                                bool v8257 = v8254 == 2u;
                                                bool v8258 = v8254 == 3u;
                                                bool v8260 = v8254 == 4u;
                                                bool v8263 = v8254 == 5u;
                                                float v8264 = select(v8263, (-v8249), select(or(v8260, or(v8258, v8257)), v8249, select(v8255, (-1.0f), 1.0f)));
                                                float v8268 = select(or(v8263, v8260), (-v8251), select(v8258, (-1.0f), select(v8257, 1.0f, (-v8251))));
                                                float v8273 = select(v8263, (-1.0f), select(v8260, 1.0f, select(v8258, (-v8251), select(v8257, v8251, select(v8255, v8249, (-v8249))))));
                                                float3 v8274 = tex1000046.SampleLevel(s0, float3(v8264, v8268, v8273), 0.0f).xyz;
                                                v8282 = v8274.x;
                                                v8283 = v8274.y;
                                                v8284 = v8274.z;
                                            }
                                            float v8056 = sqrt(saturate(mad(rsqrt(v8040), 0.01010101f, (-0.01010101f))));
                                            float v8053 = mad(v8046, 0.5f, 0.5f);
                                            float v8059 = A100.SampleLevel(s0, float2(v8053, v8056), 0.0f).x;
                                            float v8133 = mul_legacy(v8106, v8059);
                                            float v8122 = mul_legacy(v8083, v8107);
                                            float v8117 = mul_legacy(v8084, v8107);
                                            float v8112 = mul_legacy(v8085, v8107);
                                            [branch]
                                            if (v7998)
                                            {
                                                float v8294 = abs(v8206);
                                                float v8295 = abs(v8209);
                                                float v8296 = abs(v8210);
                                                bool v8299 = and((v8296 >= v8294), (v8296 >= v8295));
                                                bool v8300 = v8295 >= v8294;
                                                bool v8304 = v8209 < 0.0f;
                                                bool v8310 = v8210 < 0.0f;
                                                bool v8311 = v8206 < 0.0f;
                                                float v8316 = select(v8299, select(v8310, 5.0f, 4.0f), select(v8300, select(v8304, 3.0f, 2.0f), select(v8311, 1.0f, 0.0f)));
                                                float v8323 = 1.0f / abs((select(v8299, v8210, select(v8300, v8209, v8206)) * 2.0f));
                                                float v8325 = 4e+01f * asfloat(v7448);
                                                float v8329 = mad(select(v8299, select(v8310, (-v8206), v8206), select(v8300, v8206, select(v8311, v8210, (-v8210)))), v8323, 1.5f);
                                                float v8332 = mad(v7284, (v7437 - v8112), v8112);
                                                float v8339 = (v8329 * 2.0f) - 3.0f;
                                                float v8340 = mad(select(v8299, (-v8209), select(v8300, select(v8304, (-v8210), v8210), (-v8209))), v8323, 1.5f) * 2.0f;
                                                float v8341 = v8340 - 3.0f;
                                                uint v8344 = (uint)v8316;
                                                bool v8345 = v8344 == 1u;
                                                bool v8347 = v8344 == 2u;
                                                bool v8348 = v8344 == 3u;
                                                bool v8350 = v8344 == 4u;
                                                bool v8353 = v8344 == 5u;
                                                float v8354 = select(v8353, (-v8339), select(or(v8350, or(v8348, v8347)), v8339, select(v8345, (-1.0f), 1.0f)));
                                                float v8358 = select(or(v8353, v8350), (-v8341), select(v8348, (-1.0f), select(v8347, 1.0f, (-v8341))));
                                                float v8363 = select(v8353, (-1.0f), select(v8350, 1.0f, select(v8348, (-v8341), select(v8347, v8341, select(v8345, v8339, (-v8339))))));
                                                float3 v8364 = tex1000047.SampleLevel(s2, float3(v8354, v8358, v8363), v8325).xyz;
                                                float v8372 = mad(v7284, (v7433 - v8122), v8122);
                                                float v8373 = mad(v7284, (v7429 - v8117), v8117);
                                                float v8379 = mad(v8332, v7291, mad(v8373, v7290, mul_legacy(v8372, v7289)));
                                                float v8382 = v8379 - sqrt(mad(v8379, v8379, ((asfloat(v7448) * asfloat(v7448)) - v7337)));
                                                float v8383 = mad(v8382, v8372, (-v7289));
                                                float v8384 = mad(v8382, v8373, (-v7290));
                                                float v8385 = mad(v8382, v8332, (-v7291));
                                                float v8399 = mad(v7387, v8385, mad(v7401, v8384, mul_legacy(v7394, v8383)));
                                                float v8400 = mad(asfloat(v7452), v8385, mad(asfloat(v7446), v8384, mul_legacy(asfloat(v7450), v8383)));
                                                float v8401 = mad(v7395, v8385, mad(v7406, v8384, mul_legacy(v7388, v8383)));
                                                float v8404 = abs((-v8400));
                                                float v8405 = abs(v8399);
                                                float v8406 = abs((-v8401));
                                                bool v8409 = and((v8406 >= v8404), (v8406 >= v8405));
                                                bool v8410 = v8405 >= v8404;
                                                bool v8414 = v8399 < 0.0f;
                                                bool v8420 = (-v8401) < 0.0f;
                                                bool v8421 = (-v8400) < 0.0f;
                                                float v8426 = select(v8409, select(v8420, v8400, (-v8400)), select(v8410, (-v8400), select(v8421, (-v8401), v8401)));
                                                float v8431 = select(v8409, select(v8420, 5.0f, 4.0f), select(v8410, select(v8414, 3.0f, 2.0f), select(v8421, 1.0f, 0.0f)));
                                                float v8433 = 1.0f / abs((select(v8409, (-v8401), select(v8410, v8399, (-v8400))) * 2.0f));
                                                float v8437 = (mad(v8426, v8433, 1.5f) * 2.0f) - 3.0f;
                                                float v8438 = mad(select(v8409, (-v8399), select(v8410, select(v8414, v8401, (-v8401)), (-v8399))), v8433, 1.5f) * 2.0f;
                                                float v8439 = v8438 - 3.0f;
                                                uint v8442 = (uint)v8431;
                                                bool v8443 = v8442 == 1u;
                                                bool v8445 = v8442 == 2u;
                                                bool v8446 = v8442 == 3u;
                                                bool v8448 = v8442 == 4u;
                                                bool v8451 = v8442 == 5u;
                                                float v8452 = select(v8451, (-v8437), select(or(v8448, or(v8446, v8445)), v8437, select(v8443, (-1.0f), 1.0f)));
                                                float v8456 = select(or(v8451, v8448), (-v8439), select(v8446, (-1.0f), select(v8445, 1.0f, (-v8439))));
                                                float v8461 = select(v8451, (-1.0f), select(v8448, 1.0f, select(v8446, (-v8439), select(v8445, v8439, select(v8443, v8437, (-v8437))))));
                                                float3 v8462 = tex1000047.SampleLevel(s2, float3(v8452, v8456, v8461), v8020).xyz;
                                                v10581 = v8133;
                                                v10582 = v8128;
                                                v10583 = v7337;
                                                v10584 = v8112;
                                                v10585 = v8122;
                                                v10586 = v8107;
                                                v10587 = v8117;
                                                v10591 = v7429;
                                                v10592 = v7433;
                                                v10593 = v7437;
                                                v10594 = v8106;
                                                v10595 = v8282;
                                                v10596 = v8283;
                                                v10597 = v8284;
                                                v10598 = v8462.x;
                                                v10599 = v8462.y;
                                                v10600 = v8462.z;
                                                v10601 = v8364.x;
                                                v10602 = v8364.y;
                                                v10603 = v8364.z;
                                            }
                                            else
                                            {
                                                v10581 = v8133;
                                                v10582 = v8128;
                                                v10583 = v7337;
                                                v10584 = v8112;
                                                v10585 = v8122;
                                                v10586 = v8107;
                                                v10587 = v8117;
                                                v10591 = v7429;
                                                v10592 = v7433;
                                                v10593 = v7437;
                                                v10594 = v8106;
                                                v10595 = v8282;
                                                v10596 = v8283;
                                                v10597 = v8284;
                                                v10598 = 1.0f;
                                                v10599 = 1.0f;
                                                v10600 = 1.0f;
                                                v10601 = 1.0f;
                                                v10602 = 1.0f;
                                                v10603 = 1.0f;
                                            }
                                        }
                                    }
                                    uint4 v7886 = A27.Load4(raw_off(A27_base, v7226 + 72u));
                                    uint v10608 = (v7913 & 511u) << 4u;
                                    float v10614 = 0.003921569f * (float)((v7886.w >> 9u) & 255u);
                                    float v10616 = mad(v10614, ((-1.0f) + v10601), 1.0f);
                                    float v10617 = mad(v10614, ((-1.0f) + v10603), 1.0f);
                                    float v10619 = mad(v10614, ((-1.0f) + v10602), 1.0f);
                                    float v10620 = f16tof32(((v7886.x << 5u) & 32736u));
                                    float4 v10626 = asfloat(A30.Load4(raw_off(A30_base, v10608)));
                                    float v10634 = mul_legacy(v10626.x, v10626.w);
                                    float v10638 = mul_legacy(v10626.y, v10626.w);
                                    float v10642 = mul_legacy(v10626.z, v10626.w);
                                    float v10736 = v10634;
                                    float v10737 = v10638;
                                    float v10738 = v10642;
                                    float v10739 = v10620;
                                    [branch]
                                    if (v7996)
                                    {
                                        float v10684 = v10595;
                                        float v10685 = v10596;
                                        float v10686 = v10597;
                                        if ((v7902.x & 16777215u) != 0u)
                                        {
                                            uint v10647 = v7902.x & 16777215u;
                                            float v10652 = 1.0f - v10596;
                                            v10684 = mul_legacy(saturate(((0.003921569f * (float)(v7902.x & 255u)) + v10652)), v10595);
                                            v10685 = mul_legacy(saturate(((0.003921569f * (float)((v10647 >> 8u) & 255u)) + v10652)), v10595);
                                            v10686 = mul_legacy(saturate(((0.003921569f * (float)(v10647 >> 16u)) + v10652)), v10595);
                                        }
                                        uint v7878 = A27.Load(raw_off(A27_base, v7226 + 52u));
                                        float v10705 = asfloat(A27.Load(raw_off(A27_base, v7226 + 100u)));
                                        float v10708 = saturate(mad(f16tof32((v7878 & 65535u)), v10583, v10705));
                                        float v10709 = mad(v10708, (1.0f - v10684), v10684);
                                        float v10710 = mad(v10708, (1.0f - v10685), v10685);
                                        float v10711 = mad(v10708, (1.0f - v10686), v10686);
                                        v10736 = mul_legacy(v10634, v10709);
                                        v10737 = mul_legacy(v10638, v10710);
                                        v10738 = mul_legacy(v10642, v10711);
                                        v10739 = mul_legacy(mul_legacy(0.33333334f, v10620), ((v10709 + v10710) + v10711));
                                    }
                                    uint v7923 = A27.Load(raw_off(A27_base, v7226 + 24u));
                                    float v10771 = 1.0f;
                                    float v10772 = 1.0f;
                                    float v10773 = 1.0f;
                                    if ((v7923 & 0x40000u) != 0u)
                                    {
                                        float v10744 = sqrt(v7337);
                                        v10771 = exp2(mul_legacy(((-1.442695f) * v782), v10744));
                                        v10772 = exp2(mul_legacy(((-1.442695f) * v812), v10744));
                                        v10773 = exp2(mul_legacy(((-1.442695f) * v759), v10744));
                                    }
                                    float v10804 = v10771;
                                    float v10805 = v10772;
                                    float v10806 = v10773;
                                    if (((v7923 >> 18u) & 1u) == 1u)
                                    {
                                        float v10783 = max_zero((-v7437));
                                        float v10789 = mul_legacy((v10783 * v10783), v10783);
                                        v10804 = mul_legacy(v10789, v10771);
                                        v10805 = mul_legacy(v10789, v10772);
                                        v10806 = mul_legacy(v10789, v10773);
                                    }
                                    float v10807 = v10592 - v829;
                                    float v10808 = v10585 - v829;
                                    float v10810 = v10591 - v832;
                                    float v10812 = v10587 - v832;
                                    float v10818 = v10593 - v839;
                                    float v10820 = v10584 - v839;
                                    float v10830 = mul_legacy(v10805, v10737);
                                    float v10837 = rsqrt(mad(v10818, v10818, mad(v10810, v10810, (v10807 * v10807))));
                                    float v10842 = mul_legacy(v10806, v10736);
                                    float v10851 = mul_legacy(v10804, v10738);
                                    float v10853 = rsqrt(mad(v10820, v10820, mad(v10812, v10812, (v10808 * v10808))));
                                    uint v10856 = (v7913 >> 589833u) & 511u;
                                    float v10857 = mad(v210, v10593, mad(v218, v10591, mul_legacy(v214, v10592)));
                                    float v10864 = mad(v210, v10584, mad(v218, v10587, mul_legacy(v214, v10585)));
                                    float v10870 = mul_legacy(v10853, v10808);
                                    float v10882 = mul_legacy(v10853, v10812);
                                    float v10917 = mul_legacy(v10853, v10820);
                                    float v10921 = mad(v10593, mul_legacy(v10837, v10818), mad(v10591, mul_legacy(v10837, v10810), mul_legacy(v10592, mul_legacy(v10837, v10807))));
                                    float v10923 = mad(v10584, v10917, mad(v10587, v10882, mul_legacy(v10585, v10870)));
                                    float v10924 = mad(v210, v10917, mad(v218, v10882, mul_legacy(v214, v10870)));
                                    float v10936 = mul_legacy(f16tof32((v7886.x >> 16u)), v10586);
                                    uint v10949 = 0xffffffffu;
                                    [branch]
                                    if (v10856 != 511u)
                                    {
                                        uint v10943 = A0.Load(raw_off(A0_base, (v10856 * 136u)));
                                        v10949 = select((((v10943 >> 65541u) & 1u) != 0u), 0xffffffffu, 0u);
                                    }
                                    float v10964;
                                    [branch]
                                    if (0xffffffffu == v10949)
                                    {
                                        float v10962 = asfloat(A24.Load(raw_off(A24_base, 1632u)));
                                        v10964 = v10962;
                                    }
                                    else
                                    {
                                        float v10956 = asfloat(A24.Load(raw_off(A24_base, 1628u)));
                                        v10964 = v10956;
                                    }
                                    float v11001 = 0.0f;
                                    [branch]
                                    if (!(v10964 >= 1.0f))
                                    {
                                        float v10971 = asfloat(A24.Load(raw_off(A24_base, 1636u)));
                                        float v10978 = saturate((v10964 - max(0.0001f, v10971)));
                                        uint v10981 = asuint((1.0f / (v10964 - v10978)));
                                        uint v10986 = WaveReadLaneFirst(v10981);
                                        uint v10988 = select(IsHelperLane(), v10981, v10986);
                                        uint v10989 = v10988 & 0x7fffffffu;
                                        float v10997 = mul_legacy(asfloat(select((v10989 == 0x7f800000u), v10989, v10988)), mad(v10583, asfloat(v8016), (-v10978)));
                                        v11001 = saturate(v10997);
                                    }
                                    float v11077 = 0.0f;
                                    [branch]
                                    if (1.0f > v11001)
                                    {
                                        float v11006 = asfloat(B12[5].y);
                                        float v11010 = asfloat(B4.Load(raw_off(B4_base, 72u)));
                                        float2 v11015 = asfloat(A24.Load2(raw_off(A24_base, 1640u)));
                                        float v11023 = v11015.y + v11015.x;
                                        float v11028 = mul_legacy(v319, (1.0f / mul_legacy(v11006, v11010)));
                                        bool v11030 = v11023 > v11028;
                                        float v11049 = v11028;
                                        float v11050 = 0.0f;
                                        if (v11030)
                                        {
                                            float v11033 = 1.0f / (-v11015.y);
                                            float v11035 = v11028 - v11023;
                                            float v1000183 = abs(v11033);
                                            v11049 = v11035;
                                            v11050 = saturate(mul_legacy(select((asuint(v1000183) == 0x7f800000u), v1000183, v11033), v11035));
                                        }
                                        [branch]
                                        if (v11030)
                                        {
                                            v11077 = v11050;
                                        }
                                        else
                                        {
                                            float2 v11056 = asfloat(A24.Load2(raw_off(A24_base, 1648u)));
                                            float v11058 = v11056.x - v11056.y;
                                            if (v11058 < v11049)
                                            {
                                                float v11062 = 1.0f / v11056.y;
                                                float v1000184 = abs(v11062);
                                                float v11074 = saturate(mul_legacy(select((asuint(v1000184) == 0x7f800000u), v1000184, v11062), (v11049 - v11058)));
                                                v11077 = v11074;
                                            }
                                            else
                                            {
                                                v11077 = 0.0f;
                                            }
                                        }
                                    }
                                    float v11094 = smax(v11001, v11077);
                                    float v11100 = mul_legacy(mul_legacy(v10626.w, v10581), v10739);
                                    float v11178 = v10830;
                                    float v11179 = v10842;
                                    float v11180 = v10851;
                                    float v11181 = v10851;
                                    float v11182 = v10830;
                                    float v11183 = v10842;
                                    if (v7998)
                                    {
                                        float v11139 = saturate(mul_legacy(1e+01f, ((-0.1f) + abs((v7284 - v7284)))));
                                        v11178 = mul_legacy(v10830, v10619);
                                        v11179 = mul_legacy(v10842, v10616);
                                        v11180 = mul_legacy(v10851, v10617);
                                        v11181 = mul_legacy(mad(v11139, (1.0f - v10600), v10600), v10851);
                                        v11182 = mul_legacy(mad(v11139, (1.0f - v10599), v10599), v10830);
                                        v11183 = mul_legacy(mad(v11139, (1.0f - v10598), v10598), v10842);
                                    }
                                    float v11215 = mad(0.0721f, v11181, mad(0.2125f, v11183, mul_legacy(0.7154f, v11182)));
                                    v11237 = v10581;
                                    v11238 = v10582;
                                    v11244 = v10936;
                                    v11245 = v11100;
                                    v11246 = v11178;
                                    v11247 = v11179;
                                    v11248 = v11180;
                                    v11249 = v11094;
                                    v11252 = v10594;
                                    v11254 = saturate(v10864);
                                    v11255 = saturate(v10923);
                                    v11256 = mad((v11215 - v11181), v2591, v11181);
                                    v11257 = mad((v11215 - v11182), v2591, v11182);
                                    v11258 = mad((v11215 - v11183), v2591, v11183);
                                    v11259 = v10870;
                                    v11260 = v10882;
                                    v11261 = saturate(v10857);
                                    v11262 = saturate(v10921);
                                    v11263 = saturate(v10924);
                                }
                                else
                                {
                                    v11237 = 0.0f;
                                    v11238 = 0.0f;
                                    v11244 = 0.0f;
                                    v11245 = 0.0f;
                                    v11246 = 0.0f;
                                    v11247 = 0.0f;
                                    v11248 = 0.0f;
                                    v11249 = 0.0f;
                                    v11252 = 0.0f;
                                    v11254 = 0.0f;
                                    v11255 = 0.0f;
                                    v11256 = 0.0f;
                                    v11257 = 0.0f;
                                    v11258 = 0.0f;
                                    v11259 = 0.0f;
                                    v11260 = 0.0f;
                                    v11261 = 0.0f;
                                    v11262 = 0.0f;
                                    v11263 = 0.0f;
                                }
                            }
                            uint v11264 = QuadReadAcrossX(asuint(v11252));
                            float v11267 = asfloat(v11264) + v11252;
                            float v1000185 = QuadReadAcrossY(v11267);
                            [branch]
                            if (0.0f < (v11267 + v1000185))
                            {
                                float v11275 = 1.0f - v11261;
                                float v11276 = 1.0f - v2435;
                                float v11283 = mul_zero(v11263, v7282);
                                float v11291 = v11275 * v11275;
                                float v11293 = v11276 * v11276;
                                float v11294 = v7282 + v7282;
                                float v11296 = v11291 * v11291;
                                float v11300 = v11262 * v11262;
                                float v11301 = mad(v7282, 0.5f, (-1.0f));
                                float v11306 = v11296 * v11275;
                                float v11312 = mul_legacy((v11293 * v11293), v11276);
                                float v11323 = mul_legacy(v7282, (1.0f / mad(v11283, v11283, mad((-v11263), v11263, 1.0f))));
                                float v11331 = mad(sqrt(mad((v11254 * v11254), mad((-v7282), v7282, 1.0f), (v7282 * v7282))), v2435, mul_legacy(v11254, v7283));
                                float v11345 = mad(mad(mul_legacy(mad(v11300, v11294, (-1.0f)), v11312), v11306, mad(v11296, v11275, v11312)), mul_legacy(v11300, v11294), mul_legacy(mad(v11306, v11301, 1.0f), mad(v11301, v11312, 1.0f)));
                                float v11348 = 0.31830987f * (v11323 * v11323);
                                float v12422 = v11348;
                                [branch]
                                if (1u == v1308)
                                {
                                    bool v11352 = 1.0f > v11249;
                                    uint v11354 = QuadReadAcrossX(select(v11352, 1u, 0u));
                                    uint v11356 = v11354 + (uint)v11352;
                                    uint v11357 = QuadReadAcrossY(v11356);
                                    [branch]
                                    if (v11356 != (0u - v11357))
                                    {
                                        float v11365 = min(0.9999f, v7282);
                                        bool v11368 = and((0u != v2388), (26u == v406));
                                        float v11369 = select(v11368, v11348, 0.0f);
                                        float v11370 = select(v11368, v11365, 0.0f);
                                        float v11374 = mul_zero((1.0f / (v7282 * v7282)), v7282);
                                        float v11376 = select(v11368, 1.0f, 0.0f);
                                        float v11381 = mul_legacy((v11374 * v11374), v1076);
                                        uint v11383 = QuadReadAcrossX(asuint(v11376));
                                        float v11384 = select(v11368, v11381, 0.0f);
                                        bool v11388 = less_or_greater(0.0f, asfloat(v11383));
                                        float v1000186 = QuadReadAcrossX(v11381);
                                        float v11390 = select(v11388, v1000186, v11376);
                                        float v1000187 = QuadReadAcrossX(v11348);
                                        float v1000188 = QuadReadAcrossX(v11365);
                                        float v11396 = select(v11388, (v11390 + v11384), v11384);
                                        float v11400 = select(v11388, (v1000187 + v11369), v11369);
                                        float v11404 = select(v11388, (v1000188 + v11370), v11370);
                                        float v11407 = select(v11388, (1.0f + v11376), v11390);
                                        uint v11408 = QuadReadAcrossY(asuint(v11376));
                                        bool v11412 = less_or_greater(0.0f, asfloat(v11408));
                                        float v1000189 = QuadReadAcrossY(v11381);
                                        float v1000190 = QuadReadAcrossY(v11348);
                                        float v1000191 = QuadReadAcrossY(v11365);
                                        float v11417 = select(v11412, (1.0f + v11407), v11407);
                                        float v11420 = select(v11412, (v1000189 + v11396), v11396);
                                        float v11423 = select(v11412, (v1000190 + v11400), v11400);
                                        float v11426 = select(v11412, (v1000191 + v11404), v11404);
                                        uint v11427 = QuadReadAcrossDiagonal(asuint(v11376));
                                        bool v11431 = less_or_greater(0.0f, asfloat(v11427));
                                        float v1000192 = QuadReadAcrossDiagonal(v11381);
                                        float v1000193 = QuadReadAcrossDiagonal(v11348);
                                        float v1000194 = QuadReadAcrossDiagonal(v11365);
                                        float v11436 = select(v11431, (1.0f + v11417), v11417);
                                        float v11439 = select(v11431, (v1000192 + v11420), v11420);
                                        float v11442 = select(v11431, (v1000193 + v11423), v11423);
                                        float v11445 = select(v11431, (v1000194 + v11426), v11426);
                                        float v12417 = v11348;
                                        [branch]
                                        if (less_or_greater(0.0f, v11436))
                                        {
                                            float v11450 = 1.0f / v11436;
                                            float v11455 = mul_legacy(v11450, v11439);
                                            float v11463 = mul_legacy(v11450, v11445);
                                            float v11466 = 1.0f / v11463;
                                            uint v11469 = (asuint(v11463) & 0x7fffffu) | 0x800000u;
                                            float v11484 = (float)(int)(v11469 * ((asuint(v11466) & 0x7fffffu) | 0x800000u)) * ((abs(v11466) * asfloat((asuint(v11463) & 0x7f800000u))) * 1.1920929e-07f);
                                            uint v11487 = asuint(v11466) - (uint)(int)round(v11484);
                                            uint v11491 = (v11469 * ((v11487 & 0x7fffffu) | 0x800000u)) << 1u;
                                            uint v11498 = (v11487 - select(((int)v11491 > (int)v11469), 1u, 0u)) + select(((int)v11491 < (int)(0u - v11469)), 1u, 0u);
                                            float v11500 = asfloat(select(((((asuint(v11463) >> 23u) & 255u) - 1u) <= 250u), v11498, asuint(v11466)));
                                            float v11505 = mul_legacy(mul_legacy(v11450, v11442), (1.0f / v11455));
                                            float v11507 = abs(v11260);
                                            float v11508 = mad(v11500, v11507, v2376);
                                            float v11510 = abs(v11259);
                                            float v11511 = mad(v11500, v11510, v2378);
                                            float v11516 = mul_legacy(v11463, v11505);
                                            float v11518 = mad((-v11463), v11505, 1.0f);
                                            float v11526 = log2(v11518);
                                            uint v11530 = 0xc083c5u * ((uint)floor(v11508) & 16777215u);
                                            uint v11535 = (0xc083c5u * ((uint)floor(v11511) & 16777215u)) + 0x3c6ef35fu;
                                            uint v11544 = (0xc083c5u * ((v11530 + 0x61c88639u) & 16777215u)) + 0x3c6ef35fu;
                                            float v11545 = exp2(mul_legacy(v11526, v2383));
                                            uint v11549 = ((v11535 & 16777215u) * (v11544 & 16777215u)) + (v11530 + 0x3c6ef35fu);
                                            float v11551 = 1.0f - v11545;
                                            uint v11556 = (v11549 >> 12u) ^ v11549;
                                            uint v11557 = v11549 & 16777215u;
                                            uint v11559 = (v11557 * 0xee4306u) + v11535;
                                            uint v11561 = (v11557 * 0x59aa47u) + v11535;
                                            uint v11563 = v11559 & 16777215u;
                                            uint v11565 = (v11557 * v11563) + 0x98ee4306u;
                                            uint v11566 = v11561 & 16777215u;
                                            uint v11568 = (v11557 * v11566) + 0x9359aa47u;
                                            uint v11569 = (v11559 >> 12u) ^ v11559;
                                            uint v11573 = (v11563 * (v11565 & 16777215u)) + v11544;
                                            uint v11574 = (v11565 >> 12u) ^ v11565;
                                            uint v11576 = (v11573 >> 12u) ^ v11573;
                                            uint v11581 = (((v11569 & 16777215u) * (v11576 & 16777215u)) + v11556) & 16777215u;
                                            uint v11585 = ((v11581 * (v11574 & 16777215u)) + v11569) & 16777215u;
                                            uint v11589 = ((v11581 * v11585) + v11574) & 16777215u;
                                            float v11592 = 5.9604645e-08f * (float)v11581;
                                            float v11598 = 5.9604645e-08f * (float)v11589;
                                            float v11600 = 5.9604645e-08f * (float)v11585;
                                            float v11603 = 5.9604645e-08f * (float)(((v11585 * v11589) + v11576) & 16777215u);
                                            uint v11605 = (v11561 >> 12u) ^ v11561;
                                            uint v11609 = (v11566 * (v11568 & 16777215u)) + v11544;
                                            uint v11610 = (v11568 >> 12u) ^ v11568;
                                            uint v11612 = (v11609 >> 12u) ^ v11609;
                                            uint v11617 = (((v11605 & 16777215u) * (v11612 & 16777215u)) + v11556) & 16777215u;
                                            float v11625 = mul_legacy(v11516, ((-1.0f) + v2383));
                                            uint v11629 = ((v11617 * (v11610 & 16777215u)) + v11605) & 16777215u;
                                            uint v11632 = ((v11617 * v11629) + v11610) & 16777215u;
                                            float v11651 = mul_legacy(mul_legacy(0.1f, saturate(mul_legacy(1e+01f, v11551))), saturate((1e+01f * v11545)));
                                            float v11662 = exp2(mul_legacy(v11526, v2385));
                                            float v11663 = 1.0f - v11662;
                                            float v11679 = mul_legacy(mul_legacy(0.1f, saturate(mul_legacy(1e+01f, v11663))), saturate((1e+01f * v11662)));
                                            float v11680 = exp2(mul_legacy(v11526, v2377));
                                            float v11681 = 1.0f - v11680;
                                            float v11697 = mul_legacy(mul_legacy(0.1f, saturate(mul_legacy(1e+01f, v11681))), saturate((1e+01f * v11680)));
                                            float v11703 = sqrt(mul_legacy(v11625, v11518));
                                            float v11704 = mad(mad(1.1920929e-07f, (float)v11617, (-1.0f)), v11703, v11625);
                                            float v11705 = mad(mad(1.1920929e-07f, (float)v11629, (-1.0f)), v11703, v11625);
                                            float v11706 = frac(v11511);
                                            float v11708 = select((v11706 >= 1.0f), 0.99999994f, v11706);
                                            float v11715 = mad(mad(1.1920929e-07f, (float)v11632, (-1.0f)), v11703, v11625);
                                            float v11716 = mad(mad(1.1920929e-07f, (float)(((v11629 * v11632) + v11612) & 16777215u), (-1.0f)), v11703, v11625);
                                            float v11718 = frac(v11508);
                                            float v11720 = select((v11718 >= 1.0f), 0.99999994f, v11718);
                                            float v11724 = mul_legacy(v11516, ((-1.0f) + v2385));
                                            float v11733 = mul_legacy(v11516, ((-1.0f) + v2377));
                                            bool v11738 = 1e-07f < v11651;
                                            float v11773 = v11592;
                                            float v11774 = v11603;
                                            float v11775 = v11598;
                                            float v11776 = v11600;
                                            float v11777 = v11551;
                                            if (v11738)
                                            {
                                                float v11740 = v11651 + v11551;
                                                float v11746 = (-0.5f) * (1.0f / v11651);
                                                v11773 = saturate(mul_legacy(v11746, (v11592 - v11740)));
                                                v11774 = saturate(mul_legacy(v11746, (v11603 - v11740)));
                                                v11775 = saturate(mul_legacy(v11746, (v11598 - v11740)));
                                                v11776 = saturate(mul_legacy(v11746, (v11600 - v11740)));
                                                v11777 = v11740;
                                            }
                                            float v11779 = sqrt(mul_legacy(v11724, v11518));
                                            float v11786 = select(v11738, v11773, select((v11773 < v11777), 1.0f, 0.0f));
                                            float v11799 = floor(v11705);
                                            float v11801 = floor(v11716);
                                            float v11830 = mul_legacy((1.0f + med3_nan(v11799, 0.0f, v2383, or(isnan(v11799), isnan(v2383)))), select(v11738, v11776, select((v11776 < v11777), 1.0f, 0.0f)));
                                            float v11833 = mad((1.0f + med3_nan(v11801, 0.0f, v2383, or(isnan(v11801), isnan(v2383)))), select(v11738, v11774, select((v11774 < v11777), 1.0f, 0.0f)), (-v11830));
                                            float v11835 = floor(v11704);
                                            float v11846 = 1.0f + med3_nan(v11835, 0.0f, v2383, or(isnan(v11835), isnan(v2383)));
                                            float v11852 = mul_legacy(v11846, v11786);
                                            float v11855 = floor(v11715);
                                            float v11523 = mul_legacy(v11507, v11500);
                                            float v11857 = v11523 + v2379;
                                            float v11870 = mad((1.0f + med3_nan(v11855, 0.0f, v2383, or(isnan(v11855), isnan(v2383)))), select(v11738, v11775, select((v11775 < v11777), 1.0f, 0.0f)), (-v11852));
                                            float v11875 = mad(mad((-v11870), v11720, mad((-v11846), v11786, mad(v11833, v11720, v11830))), v11708, mad(v11870, v11720, v11852));
                                            float v11877 = frac(v11857);
                                            float v11879 = select((v11877 >= 1.0f), 0.99999994f, v11877);
                                            float v11884 = mul_legacy(v11875, v2384);
                                            float v11712 = mul_legacy(v11510, v11500);
                                            float v11885 = v11712 + v2381;
                                            float v11888 = frac(v11885);
                                            float v11890 = select((v11888 >= 1.0f), 0.99999994f, v11888);
                                            uint v11893 = (0xc083c5u * ((uint)floor(v11885) & 16777215u)) + 0x3c6ef35fu;
                                            uint v11895 = ((uint)floor(v11857) & 16777215u) * 0xc083c5u;
                                            uint v11900 = (0xc083c5u * ((v11895 + 0x61c88639u) & 16777215u)) + 0x3c6ef35fu;
                                            uint v11904 = ((v11893 & 16777215u) * (v11900 & 16777215u)) + (v11895 + 0x3c6ef35fu);
                                            uint v11905 = v11904 & 16777215u;
                                            uint v11907 = (v11905 * 0x59aa47u) + v11893;
                                            uint v11909 = (v11905 * 0xee4306u) + v11893;
                                            uint v11910 = v11907 & 16777215u;
                                            uint v11912 = (v11905 * v11910) + 0x9359aa47u;
                                            uint v11915 = (v11910 * (v11912 & 16777215u)) + v11900;
                                            uint v11917 = (v11915 >> 12u) ^ v11915;
                                            uint v11919 = (v11907 >> 12u) ^ v11907;
                                            uint v11920 = v11909 & 16777215u;
                                            uint v11922 = (v11905 * v11920) + 0x98ee4306u;
                                            uint v11926 = (v11920 * (v11922 & 16777215u)) + v11900;
                                            uint v11927 = (v11922 >> 12u) ^ v11922;
                                            uint v11929 = (v11926 >> 12u) ^ v11926;
                                            uint v11931 = (v11909 >> 12u) ^ v11909;
                                            uint v11933 = (v11904 >> 12u) ^ v11904;
                                            uint v11942 = (((v11931 & 16777215u) * (v11929 & 16777215u)) + v11933) & 16777215u;
                                            uint v11946 = ((v11942 * (v11927 & 16777215u)) + v11931) & 16777215u;
                                            uint v11949 = ((v11942 * v11946) + v11927) & 16777215u;
                                            float v11956 = 5.9604645e-08f * (float)v11942;
                                            float v11958 = 5.9604645e-08f * (float)v11946;
                                            float v11960 = 5.9604645e-08f * (float)v11949;
                                            float v11961 = 5.9604645e-08f * (float)(((v11946 * v11949) + v11929) & 16777215u);
                                            uint v11963 = (v11912 >> 12u) ^ v11912;
                                            uint v11964 = (((v11919 & 16777215u) * (v11917 & 16777215u)) + v11933) & 16777215u;
                                            uint v11968 = ((v11964 * (v11963 & 16777215u)) + v11919) & 16777215u;
                                            uint v11971 = ((v11964 * v11968) + v11963) & 16777215u;
                                            float v11983 = mad(mad(1.1920929e-07f, (float)v11964, (-1.0f)), v11779, v11724);
                                            float v11984 = mad(mad(1.1920929e-07f, (float)v11968, (-1.0f)), v11779, v11724);
                                            float v11985 = mad(mad(1.1920929e-07f, (float)v11971, (-1.0f)), v11779, v11724);
                                            float v11986 = mad(mad(1.1920929e-07f, (float)(((v11968 * v11971) + v11917) & 16777215u), (-1.0f)), v11779, v11724);
                                            bool v11987 = 1e-07f < v11679;
                                            float v12022 = v11663;
                                            float v12023 = v11679;
                                            float v12024 = v11779;
                                            float v12025 = v11960;
                                            float v12026 = v11958;
                                            float v12027 = v11956;
                                            if (v11987)
                                            {
                                                float v11990 = v11679 + v11663;
                                                float v11992 = v11960 - v11990;
                                                float v11993 = (-0.5f) * (1.0f / v11679);
                                                v12022 = saturate(mul_legacy(v11993, (v11961 - v11990)));
                                                v12023 = saturate(mul_legacy(v11993, (v11956 - v11990)));
                                                v12024 = saturate(mul_legacy(v11993, v11992));
                                                v12025 = v11992;
                                                v12026 = saturate(mul_legacy(v11993, (v11958 - v11990)));
                                                v12027 = v11993;
                                            }
                                            float v12029 = sqrt(mul_legacy(v11733, v11518));
                                            float v12036 = select(v11987, v12023, select((v12027 < v12022), 1.0f, 0.0f));
                                            float v12047 = v11523 + v2380;
                                            float v12048 = floor(v11984);
                                            float v12050 = floor(v11985);
                                            float v12052 = v11712 + v2382;
                                            float v12053 = floor(v11983);
                                            float v12056 = floor(v11986);
                                            uint v12092 = ((uint)floor(v12047) & 16777215u) * 0xc083c5u;
                                            float v12109 = mul_legacy((1.0f + med3_nan(v12048, 0.0f, v2385, or(isnan(v12048), isnan(v2385)))), select(v11987, v12026, select((v12026 < v12022), 1.0f, 0.0f)));
                                            uint v12113 = (0xc083c5u * ((uint)floor(v12052) & 16777215u)) + 0x3c6ef35fu;
                                            uint v12116 = (0xc083c5u * ((v12092 + 0x61c88639u) & 16777215u)) + 0x3c6ef35fu;
                                            float v12117 = 1.0f + med3_nan(v12053, 0.0f, v2385, or(isnan(v12053), isnan(v2385)));
                                            float v12120 = mad((1.0f + med3_nan(v12056, 0.0f, v2385, or(isnan(v12056), isnan(v2385)))), select(v11987, v12022, select((v11961 < v12022), 1.0f, 0.0f)), (-v12109));
                                            uint v12125 = ((v12113 & 16777215u) * (v12116 & 16777215u)) + (v12092 + 0x3c6ef35fu);
                                            float v12131 = mul_legacy(v12117, v12036);
                                            uint v12133 = v12125 & 16777215u;
                                            uint v12135 = (v12133 * 0xee4306u) + v12113;
                                            float v12138 = mad((1.0f + med3_nan(v12050, 0.0f, v2385, or(isnan(v12050), isnan(v2385)))), select(v11987, v12024, select((v12025 < v12022), 1.0f, 0.0f)), (-v12131));
                                            uint v12140 = (v12133 * 0x59aa47u) + v12113;
                                            uint v12144 = v12135 & 16777215u;
                                            uint v12146 = (v12133 * v12144) + 0x98ee4306u;
                                            uint v12148 = v12140 & 16777215u;
                                            uint v12150 = (v12133 * v12148) + 0x9359aa47u;
                                            uint v12156 = (v12144 * (v12146 & 16777215u)) + v12116;
                                            uint v12157 = (v12125 >> 12u) ^ v12125;
                                            uint v12160 = (v12148 * (v12150 & 16777215u)) + v12116;
                                            uint v12162 = (v12135 >> 12u) ^ v12135;
                                            uint v12166 = (v12140 >> 12u) ^ v12140;
                                            float v12167 = mad(mad((-v12138), v11879, mad((-v12117), v12036, mad(v12120, v11879, v12109))), v11890, mad(v12138, v11879, v12131));
                                            uint v12168 = (v12156 >> 12u) ^ v12156;
                                            uint v12170 = (v12160 >> 12u) ^ v12160;
                                            uint v12171 = (v12146 >> 12u) ^ v12146;
                                            float v12172 = mad(v12167, v2386, v11884);
                                            uint v12177 = (v12150 >> 12u) ^ v12150;
                                            float v12182 = frac(v12047);
                                            float v12184 = select((v12182 >= 1.0f), 0.99999994f, v12182);
                                            uint v12185 = (((v12162 & 16777215u) * (v12168 & 16777215u)) + v12157) & 16777215u;
                                            uint v12189 = (((v12166 & 16777215u) * (v12170 & 16777215u)) + v12157) & 16777215u;
                                            uint v12194 = ((v12185 * (v12171 & 16777215u)) + v12162) & 16777215u;
                                            uint v12197 = ((v12189 * (v12177 & 16777215u)) + v12166) & 16777215u;
                                            float v12200 = 5.9604645e-08f * (float)v12185;
                                            uint v12202 = ((v12185 * v12194) + v12171) & 16777215u;
                                            uint v12205 = ((v12189 * v12197) + v12177) & 16777215u;
                                            float v12216 = 5.9604645e-08f * (float)v12194;
                                            float v12223 = mad(mad(1.1920929e-07f, (float)v12189, (-1.0f)), v12029, v11733);
                                            float v12224 = 5.9604645e-08f * (float)v12202;
                                            float v12225 = mad(mad(1.1920929e-07f, (float)v12197, (-1.0f)), v12029, v11733);
                                            float v12226 = mad(mad(1.1920929e-07f, (float)v12205, (-1.0f)), v12029, v11733);
                                            float v12227 = 5.9604645e-08f * (float)(((v12194 * v12202) + v12168) & 16777215u);
                                            float v12228 = frac(v12052);
                                            float v12230 = select((v12228 >= 1.0f), 0.99999994f, v12228);
                                            float v12231 = mad(mad(1.1920929e-07f, (float)(((v12197 * v12205) + v12170) & 16777215u), (-1.0f)), v12029, v11733);
                                            bool v12232 = 1e-07f < v11697;
                                            float v12268 = v11681;
                                            float v12269 = v11697;
                                            float v12270 = v12029;
                                            float v12271 = v12200;
                                            float v12272 = v12216;
                                            if (v12232)
                                            {
                                                float v12235 = v11697 + v11681;
                                                float v12237 = (-0.5f) * (1.0f / v11697);
                                                float v12239 = v12224 - v12235;
                                                v12268 = saturate(mul_legacy(v12237, (v12227 - v12235)));
                                                v12269 = saturate(mul_legacy(v12237, (v12200 - v12235)));
                                                v12270 = saturate(mul_legacy(v12237, v12239));
                                                v12271 = saturate(mul_legacy(v12237, (v12216 - v12235)));
                                                v12272 = v12239;
                                            }
                                            float v12278 = select(v12232, v12269, select((v12271 < v12268), 1.0f, 0.0f));
                                            float v12289 = floor(v12225);
                                            float v12291 = floor(v12231);
                                            float v12293 = floor(v12223);
                                            float v12295 = floor(v12226);
                                            float v12337 = 1.0f + med3_nan(v12293, 0.0f, v2377, or(isnan(v12293), isnan(v2377)));
                                            float v12343 = mul_legacy((1.0f + med3_nan(v12289, 0.0f, v2377, or(isnan(v12289), isnan(v2377)))), select(v12232, v12271, select((v12272 < v12268), 1.0f, 0.0f)));
                                            float v12346 = mad((1.0f + med3_nan(v12291, 0.0f, v2377, or(isnan(v12291), isnan(v2377)))), select(v12232, v12268, select((v12227 < v12268), 1.0f, 0.0f)), (-v12343));
                                            float v12353 = mul_legacy(v12337, v12278);
                                            float v12357 = mad((1.0f + med3_nan(v12295, 0.0f, v2377, or(isnan(v12295), isnan(v2377)))), select(v12232, v12270, select((v12224 < v12268), 1.0f, 0.0f)), (-v12353));
                                            uint v12360 = QuadReadAcrossX(asuint(v11376));
                                            float v12364 = mad(mad((-v12357), v12184, mad((-v12337), v12278, mad(v12346, v12184, v12343))), v12230, mad(v12357, v12184, v12353));
                                            float v12365 = mad(v12364, v2387, v12172);
                                            bool v12370 = less_or_greater(0.0f, asfloat(v12360));
                                            float v1000208 = QuadReadAcrossX(v12365);
                                            float v12372 = select(v12370, v1000208, v12365);
                                            float v12373 = select(v12370, 2.0f, 1.0f);
                                            float v12376 = select(v12370, (v12372 + v12365), v12372);
                                            uint v12377 = QuadReadAcrossY(asuint(v11376));
                                            bool v12381 = less_or_greater(0.0f, asfloat(v12377));
                                            float v1000209 = QuadReadAcrossY(v12365);
                                            float v12385 = select(v12381, (1.0f + v12373), v12373);
                                            float v12388 = select(v12381, (v1000209 + v12376), v12376);
                                            uint v12389 = QuadReadAcrossDiagonal(asuint(v11376));
                                            bool v12393 = less_or_greater(0.0f, asfloat(v12389));
                                            float v1000210 = QuadReadAcrossDiagonal(v12365);
                                            float v12399 = select(v12393, (v1000210 + v12388), v12388);
                                            float v12415 = mul_legacy(mul_legacy(mul_legacy(4.0f, v11455), v11500), select((v12399 == 0.0f), 0.0f, (v12399 * (1.0f / select(v12393, (1.0f + v12385), v12385)))));
                                            v12417 = v12415;
                                        }
                                        v12422 = mad((v11348 - v12417), v11249, v12417);
                                    }
                                    else
                                    {
                                        v12422 = v11348;
                                    }
                                }
                                float v12439 = (0.001f + v11255) * (v7282 * v7282);
                                float v12461 = mul_legacy(mul_legacy(mul_legacy(((1.0f / v11331) * 0.5f), v11254), v12422), mul_legacy(v12439, (1.0f / mad((0.25f * v11244), mad(3.0f, v7282, v11244), v12439))));
                                float v12462 = 1.0f - v11255;
                                float v12463 = v12462 * v12462;
                                float v12469 = (v12463 * v12463) * v12462;
                                float v12473 = mad(v12469, (v3827 - v2548), v2548);
                                float v12485 = mul_legacy(((-1.4594f) * v7282), mad(mad(mad(v7282, 0.73343f, (-2.61748f)), v7282, 2.77203f), v7282, (-0.20276f)));
                                float v12503 = mul_legacy(mad((-0.10750864f), v7282, 0.31830987f), v11345);
                                float v12504 = mad(mad(mad(mad(v11254, 4.51786f, (-13.70343f)), v11254, 15.88844f), v11254, (-9.11368f)), v11254, 3.09507f);
                                float v12508 = mad(v12469, (v3827 - v2547), v2547);
                                float v12509 = mad(v12469, (v3827 - v2546), v2546);
                                float v12522 = (-1.0f) + (1.0f / mad(mul_zero(v11254, v12485), v12504, 1.0f));
                                float v12531 = 1.0f - v12509;
                                float v12537 = mul_legacy(v874, v12531);
                                float v12543 = mul_legacy(mul_legacy(mul_legacy(v11258, v12473), v12461), mad(v12522, v2548, 1.0f));
                                float v12551 = mul_legacy(mul_legacy(mul_legacy(v11257, v12508), v12461), mad(v12522, v2547, 1.0f));
                                float v12553 = 1.0f - v12508;
                                float v12558 = mul_legacy(mul_legacy(mul_legacy(v11256, v12509), v12461), mad(v12522, v2546, 1.0f));
                                float v12560 = 1.0f - v12473;
                                float v12565 = mul_legacy(v871, v12553);
                                float v12570 = mul_legacy(v12503, v12553);
                                float v12576 = mul_legacy(v868, v12560);
                                float v12580 = mul_legacy(v12503, v12560);
                                float v12584 = mul_legacy(v12503, v12531);
                                v13855 = mad(v12543, v11238, v7205);
                                v13856 = mad(v12551, v11238, v7206);
                                v13857 = mad(v12558, v11238, v7207);
                                v13858 = mad(v12537, v11245, v7208);
                                v13859 = mad(mul_legacy(v11248, v11237), v12584, v7209);
                                v13860 = mad(mul_legacy(v11246, v11237), v12570, v7210);
                                v13861 = mad(mul_legacy(v11247, v11237), v12580, v7211);
                                v13862 = mad(v12565, v11245, v7212);
                                v13863 = mad(v12576, v11245, v7213);
                            }
                            else
                            {
                                v13855 = v7205;
                                v13856 = v7206;
                                v13857 = v7207;
                                v13858 = v7208;
                                v13859 = v7209;
                                v13860 = v7210;
                                v13861 = v7211;
                                v13862 = v7212;
                                v13863 = v7213;
                            }
                        }
                        uint v13864 = v7220 ^ v7217;
                        uint v13866 = v7204 + 1u;
                        if (or((v7217 == v7220), (v13866 >= 128u)))
                        {
                            v13875 = v13855;
                            v13876 = v13856;
                            v13877 = v13857;
                            v13878 = v13858;
                            v13879 = v13859;
                            v13880 = v13860;
                            v13881 = v13861;
                            v13882 = v13862;
                            v13883 = v13863;
                            break;
                        }
                        v7204 = v13866;
                        v7205 = v13855;
                        v7206 = v13856;
                        v7207 = v13857;
                        v7208 = v13858;
                        v7209 = v13859;
                        v7210 = v13860;
                        v7211 = v13861;
                        v7212 = v13862;
                        v7213 = v13863;
                        v7214 = v13864;
                    }
                }
                uint v13885 = v7184 + 1u;
                if (or((v7198 > v7181), (v13885 >= 128u)))
                {
                    v13894 = v13875;
                    v13895 = v13876;
                    v13896 = v13877;
                    v13897 = v13878;
                    v13898 = v13879;
                    v13899 = v13880;
                    v13900 = v13881;
                    v13901 = v13882;
                    v13902 = v13883;
                    break;
                }
                v7184 = v13885;
                v7185 = v13875;
                v7186 = v13876;
                v7187 = v13877;
                v7188 = v13878;
                v7189 = v13879;
                v7190 = v13880;
                v7191 = v13881;
                v7192 = v13882;
                v7193 = v13883;
                v7194 = v7198;
            }
        }
    }
    float3 v13908 = A132.SampleLevel(s1, float2(v2435, v859), 0.0f).xyz;
    float v13926 = mad(v13908.x, (v3827 - v2548), mul_legacy(v13908.y, v2548));
    float v13927 = mad(v13908.x, (v3827 - v2547), mul_legacy(v13908.y, v2547));
    float v13928 = mad(v13908.x, (v3827 - v2546), mul_legacy(v13908.y, v2546));
    float v13929 = (-1.0f) + (1.0f / v13908.y);
    float v13930 = mad(v13929, v2548, 1.0f);
    float v13931 = mad(v13929, v2547, 1.0f);
    float v13932 = mad(v13929, v2546, 1.0f);
    float v13957 = select(v943, 0.0f, (v25.y * v161));
    float v13960 = select((v25.x == 0.0f), 0.0f, (v25.x * v162));
    Texture2D<float4> A57 = A155_A50_A57[2];
    float3 v13984 = A57.SampleLevel(s4, float2(v13960, v13957), 0.0f).xyz;
    float v13964 = asfloat(A21.Load(raw_off(A21_base, 0u)));
    float v13993 = v13964 * v13984.y;
    float v13995 = v13964 * v13984.x;
    float v14006 = v13964 * v13984.z;
    float3 v13968 = A126.SampleLevel(s0, float2(v13960, v13957), 0.0f).xyz;
    float v14037 = mad(0.0721f, v14006, mad(0.2125f, v13995, mul_legacy(0.7154f, v13993)));
    float v14052 = mul_legacy(v13964, mul_legacy(mul_legacy((1.0f - v13927), v13908.z), v13968.y));
    float v14061 = mul_legacy(v13964, mul_legacy(mul_legacy((1.0f - v13926), v13908.z), v13968.x));
    float v14069 = mul_legacy(v13964, mul_legacy(mul_legacy((1.0f - v13928), v13908.z), v13968.z));
    float v14074 = mul_legacy(mul_legacy(v13930, v13926), mad(mad(v13984.x, (-v13964), v14037), v2591, v13995));
    float v14079 = mul_legacy(mul_legacy(v13931, v13927), mad(mad(v13984.y, (-v13964), v14037), v2591, v13993));
    float v14085 = mul_legacy(mul_legacy(v13932, v13928), mad(mad((-v13964), v13984.z, v14037), v2591, v14006));
    bool v14161 = 65535u == v205;
    uint v14164 = select((1u == (asuint(v57.y) & 3u)), 1u, 0u);
    uint v14201 = v14164;
    [branch]
    if (!v14161)
    {
        uint v14186 = A42.Load(raw_off(A42_base, (v205 * 48u) + 12u));
        uint v14195 = A7.Load(raw_off(A7_base, ((v14186 >> 16u) * 32u) + 4u));
        v14201 = (((v14195 >> 1u) & 1u) | v14164);
    }
    float v14288 = v14052;
    float v14289 = v14061;
    float v14290 = v14069;
    float v14291 = v14085;
    float v14292 = v14079;
    float v14293 = v14074;
    [branch]
    if (0u != v14201)
    {
        const uint A44_base = srv_bias(8u);
        float4 v14213 = asfloat(A44.Load4(raw_off(A44_base, 144u)));
        float3 v14219 = asfloat(A44.Load3(raw_off(A44_base, 164u)));
        float v14230 = asfloat(A44.Load(raw_off(A44_base, 24u)));
        float3 v14234 = asfloat(A44.Load3(raw_off(A44_base, 0u)));
        float v14251 = mul_legacy(saturate((v14219.z + v210)), mad((v14213.z - v14213.y), saturate(mul_legacy(v319, (1.0f / v14213.x))), v14213.y));
        float v14256 = mul_legacy(v14251, mad((v14219.y - v14219.x), exp2(mul_legacy(v14213.w, log2(saturate((1.0f - v2435))))), v14219.x));
        float v14261 = mul_legacy(v14230, v14256);
        float v14266 = mul_legacy(v14234.x, v14261);
        float v14270 = mul_legacy(v14234.y, v14261);
        float v14274 = mul_legacy(v14234.z, v14261);
        v14288 = mad(v14270, v14052, v14052);
        v14289 = mad(v14266, v14061, v14061);
        v14290 = mad(v14274, v14069, v14069);
        v14291 = mad(v14274, v14085, v14085);
        v14292 = mad(v14270, v14079, v14079);
        v14293 = mad(v14266, v14074, v14074);
    }
    float v14300 = mad(v14289, v3809, (v14289 + v13900));
    float v14301 = mad(v14288, v3809, (v14288 + v13899));
    float v14302 = mad(v14290, v3809, (v14290 + v13898));
    float v14303 = v14293 + v13894;
    float v14306 = v14292 + v13895;
    float v14308 = v14291 + v13896;
    float v14314 = asfloat(A22.Load(raw_off(A22_base, 552u)));
    float v14469 = v14308;
    float v14470 = v14306;
    float v14471 = v14303;
    [branch]
    if (!or((v14314 <= 0.0f), (6u == (asuint(v57.y) & 7u))))
    {
        uint2 v14321 = A178[33].xy;
        uint v14335 = (uint)mul_zero((float)v14321.x, v13960);
        uint v14336 = (uint)mul_zero((float)v14321.y, v13957);
        float3 v14337 = A134.Load(uint3(v14335, v14336, 0u)).xyz;
        float v14341 = mad(v14337.y, 2.0f, (-1.0f));
        float v14342 = mad(v14337.x, 2.0f, (-1.0f));
        float v14343 = mad(v14337.z, 2.0f, (-1.0f));
        float v14346 = mad(v14343, v14343, mad(v14342, v14342, (v14341 * v14341)));
        float v14348 = saturate(sqrt(v14346));
        [branch]
        if (1.0f > v14348)
        {
            float v14351 = rsqrt(v14346);
            float v14365 = max(0.1f, v859);
            float v14366 = mad(mad((-v14351), v14341, v214), v14348, mul_legacy(v14351, v14341));
            float v14371 = mad(mad((-v14351), v14342, v218), v14348, mul_legacy(v14351, v14342));
            float3 v14373 = asfloat(A178[4].yzw);
            float v14378 = mad(mad((-v14351), v14343, v210), v14348, mul_legacy(v14351, v14343));
            float v14383 = rsqrt(mad(v14378, v14378, mad(v14371, v14371, (v14366 * v14366))));
            float v14407 = abs((v14365 - v14348));
            float v14411 = mad(mul_legacy(v14378, v14383), v3831, mad(mul_legacy(v14371, v14383), v3829, mul_legacy(mul_legacy(v14366, v14383), v3830)));
            float v14412 = 1.0f / (v14373.z - v14373.y);
            float v14418 = select((v14411 == 0.0f), 0.0f, (v14411 * (1.0f / max(0.0001f, v14348))));
            float v1000236 = abs(v14412);
            float v14425 = mad(mad((v14418 * v14418), (-0.698131f), (-0.872664f)), v14418, mad(v14407, (-3.1415927f), 1.5707964f));
            float v14433 = mul_legacy((-v14425), (1.0f / mad(3.1415927f, (v14365 + v14348), (-(3.1415927f * v14407))))) + 1.0f;
            float v14445 = mul_legacy(select((asuint(v1000236) == 0x7f800000u), v1000236, v14412), (saturate(v14433) - v14373.y));
            float v14452 = mad(max(mad((-v14373.x), v859, v14314), 0.0f), ((-1.0f) + saturate(v14445)), 1.0f);
            v14469 = mul_legacy(v14452, v14308);
            v14470 = mul_legacy(v14452, v14306);
            v14471 = mul_legacy(v14452, v14303);
        }
        else
        {
            v14469 = v14308;
            v14470 = v14306;
            v14471 = v14303;
        }
    }
    float v14473 = v14471 + v13902;
    float v14474 = v14470 + v13901;
    float v14476 = v14469 + v13897;
    float v14662 = v14473;
    float v14663 = v14474;
    float v14664 = v14476;
    [branch]
    if (!v14161)
    {
        uint v14498 = A42.Load(raw_off(A42_base, (v205 * 48u) + 12u));
        float v14501 = asfloat(A178[30].w);
        uint v14505 = (v14498 >> 16u) * 32u;
        uint v14511 = A7.Load(raw_off(A7_base, v14505 + 4u));
        float v14520 = mul_legacy((1.0f - v14501), (0.003921569f * (float)(v14511 >> 24u)));
        [branch]
        if (0u != asuint(v14520))
        {
            float v14532 = asfloat(A7.Load(raw_off(A7_base, v14505 + 20u)));
            uint v1000059 = ((v14511 >> 2u) & 14u) * 16u;
            float3 v14536 = asfloat(A178[(v1000059 >> 4u) + 14u].xyz);
            float v14543 = asfloat(A24.Load(raw_off(A24_base, 1544u)));
            float4 v14545 = asfloat(A178[11]);
            float3 v14548 = asfloat(A178[13].xyz);
            float v14553 = mad(v14548.x, v319, v14548.y);
            float v14577 = mul_legacy(v14545.x, v14543) + (v14532 + v456);
            float v14583 = mad(v14577, 0.15915494f, (-trunc((0.15915494f * v14577))));
            float v14589 = select((v14583 == 0.0f), v14583, (v14583 - round(v14583)));
            float v14595 = abs(select((abs(v14589) == 0.5f), 0.0f, sin((v14589 * 6.2831855f))));
            float v14603 = mul_legacy(v14595, (1.0f / max(0.01f, mad(v14595, (1.0f - v14548.z), v14548.z))));
            float v14620 = saturate(mul_legacy((v14553 * v14553), mad((-2.0f), v14553, 3.0f)));
            float v14657 = max(0.2f, mad(0.0721f, v14302, mad(0.2125f, v14300, (0.7154f * v14301))));
            float v14658 = mad(mul_legacy(v14545.w, mul_legacy(mul_legacy(mul_legacy(v14536.x, v14520), v14603), v14620)), v14657, v14473);
            float v14659 = mad(mul_legacy(v14545.w, mul_legacy(mul_legacy(mul_legacy(v14536.y, v14520), v14603), v14620)), v14657, v14474);
            float v14660 = mad(mul_legacy(v14545.w, mul_legacy(mul_legacy(mul_legacy(v14536.z, v14520), v14603), v14620)), v14657, v14476);
            v14662 = v14658;
            v14663 = v14659;
            v14664 = v14660;
        }
        else
        {
            v14662 = v14473;
            v14663 = v14474;
            v14664 = v14476;
        }
    }
    float v13965 = asfloat(A21.Load(raw_off(A21_base, 4u)));
    float v14673 = mul_legacy(v13965, v14663);
    float v14677 = mul_legacy(v13965, v14662);
    float v14679 = mad(0.0721f, v14302, mad(0.2125f, v14300, mul_legacy(0.7154f, v14301)));
    float v14684 = asfloat(A178[4].x);
    float v14691 = mul_legacy(v13965, v14664);
    float v14695 = mul_legacy(v13965, mad((v14679 - v14300), v2591, v14300));
    float v14699 = mul_legacy(v13965, mad((v14679 - v14301), v2591, v14301));
    float v14703 = mul_legacy(v13965, mad((v14679 - v14302), v2591, v14302));
    float v14704 = min(65504.0f, v14695);
    float v14706 = min(65504.0f, v14699);
    uint v14718 = ((asuint(abs(v14704)) + 0xc8000fffu) + (((asuint(abs(v14704)) - 0x38000000u) >> 13u) & 1u)) >> 13u;
    uint v14726 = select((asuint(abs(v14704)) < 0x38800000u), (uint)round(asfloat((asuint(abs(v14704)) + 0xc000000u))), select((v14718 >= 31744u), 31744u, v14718));
    uint v14731 = select((asuint(abs(v14704)) > 0x7f800000u), (((asuint(abs(v14704)) >> 13u) & 1023u) | 32256u), v14726);
    float v14737 = min(65504.0f, v14703);
    uint v14747 = ((asuint(abs(v14706)) + 0xc8000fffu) + (((asuint(abs(v14706)) - 0x38000000u) >> 13u) & 1u)) >> 13u;
    uint v14755 = select((asuint(abs(v14706)) < 0x38800000u), (uint)round(asfloat((asuint(abs(v14706)) + 0xc000000u))), select((v14747 >= 31744u), 31744u, v14747));
    uint v14760 = select((asuint(abs(v14706)) > 0x7f800000u), (((asuint(abs(v14706)) >> 13u) & 1023u) | 32256u), v14755);
    uint v14777 = ((asuint(abs(v14737)) + 0xc8000fffu) + (((asuint(abs(v14737)) - 0x38000000u) >> 13u) & 1u)) >> 13u;
    uint v14785 = select((asuint(abs(v14737)) < 0x38800000u), (uint)round(asfloat((asuint(abs(v14737)) + 0xc000000u))), select((v14777 >= 31744u), 31744u, v14777));
    uint v14790 = select((asuint(abs(v14737)) > 0x7f800000u), (((asuint(abs(v14737)) >> 13u) & 1023u) | 32256u), v14785);
    uint v14794 = (asuint(v14737) & 0xffff0000u) | ((v14790 | ((asuint(v14737) >> 16u) & 32768u)) & 65535u);
    uint v14800 = (((asuint(v39.z) & 0xffff0000u) | ((v14731 | ((asuint(v14704) >> 16u) & 32768u)) & 65535u)) << 17u) & 0xffc00000u;
    uint v14805 = (((asuint(v14706) & 0xffff0000u) | ((v14760 | ((asuint(v14706) >> 16u) & 32768u)) & 65535u)) << 7u) & 0x3ff000u;
    float v14810 = mad(0.0721f, mad(v14684, v14703, v14691), mad(0.2125f, mad(v14684, v14695, v14677), mul_legacy(0.7154f, mad(v14684, v14699, v14673))));
    uint v14812 = (v14805 | v14800) | (((((v14794 & 0xffff0000u) | ((v14794 & 65535u) >> 3u)) << 16u) >> 16u) & 4092u);
    o.color.x = mad(v14695, v39.x, v14677);
    o.color.y = mad(v14699, v39.y, v14673);
    o.color.z = mad(v14703, v39.z, v14691);
    o.color.w = v14810;
    o.word = v14812;

    return o;
}
