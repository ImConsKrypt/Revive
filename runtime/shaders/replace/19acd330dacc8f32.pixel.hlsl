// Replacement for 19acd330dacc8f32 (pixel): layered material G-buffer, six targets, no discard, no loop.
//
// Made from the runtime's translation of the program, rewritten by a tool and compiled back. It keeps the
// translation's arithmetic operation for operation: the same multiply-adds, v_mul_legacy zeros, half
// packing toward zero, quad reads and texture calls.
//
// What differs from the translation:
// - Neighbouring dwords of a buffer are read together, and a dword already read above is not read again.
// - A read, and the arithmetic on it, moves down to the block that needs it, never into a loop. Samples and
//   quad reads stay in their blocks.
// - Buffers are opened where first needed, their list words read in groups.
// - v_mul_legacy is a plain multiply where the ranges of both operands show the two cannot differ, and
//   signed-zero max/min a plain one where no use can tell the zeros apart.
// - Branches on flag bits that no path sets, and on quad reads of a constant, are gone.
// - Everything after the last quad read (layer blend, packing, export) is skipped by helper lanes.
//
// Bound through the lists (t252, t253), so it needs no sidecar.
// TEXCOORD22 (register 11.w), which the program never reads, is not declared: dxc would pack it into 6.w,
// away from where the vertex stage writes it. Every other input keeps its register.

// DXC calls any gradient fed by a quad read wave-sensitive. The console program samples at such
// coordinates itself, and a quad read is as well defined there as the gradient is.
#pragma dxc diagnostic ignored "-Winline-asm"

#include "view_heap_layout.hlsli"

cbuffer UserData : register(b0, space0)
{
    uint4 ud[4];
};

ByteAddressBuffer t_tables : register(t252, space1);
ByteAddressBuffer t_shifts : register(t253, space1);

static const uint SHIFT_MAX_SLOT = 2097151u;
static const uint RAW_MAX_OFFSET = 2147483584u;

ByteAddressBuffer open_cbv(uint w, out uint base_off)
{
    bool hi = (w >> 31u) != 0u;
    base_off = hi ? (w << 4u) : 0u;
    uint slot = min(hi ? HEAP_VIEW_SLOT : w, NULL_SLOT);
    ByteAddressBuffer buf = ResourceDescriptorHeap[slot];
    return buf;
}

ByteAddressBuffer open_raw(uint w, out uint base_off)
{
    bool hi = (w >> 31u) != 0u;
    base_off = hi ? (w << 4u) : t_shifts.Load(min(w, SHIFT_MAX_SLOT) << 2u);
    uint slot = min(hi ? HEAP_VIEW_SLOT : w, NULL_SLOT);
    ByteAddressBuffer buf = ResourceDescriptorHeap[slot];
    return buf;
}

uint raw_off(uint base_off, uint off)
{
    uint sum = base_off + off;
    return min((sum < base_off) ? off : sum, RAW_MAX_OFFSET);
}

uint cb_off(uint base_off, uint off)
{
    return min(base_off + off, RAW_MAX_OFFSET);
}

uint title_slot(uint idx)
{
    return min(idx & 0x07ffffffu, TITLE_LIMIT);
}

// v_mul_legacy_f32: 0 when either operand is 0, whatever the other.
float mul0(float a, float b)
{
    return select(or(a == 0.0f, b == 0.0f), 0.0f, a * b);
}

// v_max_f32 / v_min_f32 of two zeros of unlike sign.
float maxz(float a, float b)
{
    uint x = asuint(a), y = asuint(b);
    return select(((x | y) & 0x7fffffffu) == 0u, asfloat(x & y), max(a, b));
}

float minz(float a, float b)
{
    uint x = asuint(a), y = asuint(b);
    return select(((x | y) & 0x7fffffffu) == 0u, asfloat(x | y), min(a, b));
}

// v_cvt_f16_f32 toward zero: a finite value past the largest half stays finite.
uint half_bits(float x)
{
    uint h = f32tof16(x);
    return select(and((asuint(x) & 0x7fffffffu) < 0x7f800000u, (h & 0x7fffu) == 0x7c00u), h - 1u, h);
}

float q16(float x)
{
    return f16tof32(half_bits(x));
}

struct PSInput
{
    noperspective float4 pos : SV_Position;
    linear float4 col0 : COLOR0;
    linear float4 col1 : COLOR1;
    nointerpolation uint col3 : COLOR3;
    nointerpolation uint tc20 : TEXCOORD20;
    nointerpolation uint front : SV_IsFrontFace;
    linear float4 tc0 : TEXCOORD0;
    linear float2 tc1 : TEXCOORD1;
    linear float2 tc2 : TEXCOORD2;
    linear float3 tc3 : TEXCOORD3;
    linear float3 tc4 : TEXCOORD4;
    linear float3 tc13 : TEXCOORD13;
    linear float4 tc5 : TEXCOORD5;
    linear float4 tc6 : TEXCOORD6;
    linear float3 tc10 : TEXCOORD10;
    linear float4 tc19 : TEXCOORD19;
};

struct PSOutput
{
    float4 rt0 : SV_Target0;
    float4 rt1 : SV_Target1;
    float4 rt2 : SV_Target2;
    float4 rt3 : SV_Target3;
    float2 rt4 : SV_Target4;
    float4 rt5 : SV_Target5;
};

PSOutput main(PSInput i)
{
    SamplerState samp64 = SamplerDescriptorHeap[64];
    SamplerState samp67 = SamplerDescriptorHeap[67];
    SamplerState samp71 = SamplerDescriptorHeap[71];
    SamplerState samp75 = SamplerDescriptorHeap[75];

    PSOutput o = (PSOutput)0;
    uint3 r280 = 0u;
    uint3 r286 = 0u;
    const uint tabC0 = t_tables.Load(((ud[2].z >> 5u) + 0u) << 2u);
    const uint tabB10 = t_tables.Load(((ud[2].y >> 5u) + 10u) << 2u);
    const uint2 tabB2 = t_tables.Load2(((ud[2].y >> 5u) + 2u) << 2u);
    const uint2 tabA85 = t_tables.Load2(((ud[2].x >> 5u) + 85u) << 2u);
    const uint tabA46 = t_tables.Load(((ud[2].x >> 5u) + 46u) << 2u);
    uint texTable_at;
    ByteAddressBuffer texTable = open_raw(tabA46, texTable_at);
    uint matBuf_at;
    ByteAddressBuffer matBuf = open_raw(tabA85.y, matBuf_at);
    uint primBuf_at;
    ByteAddressBuffer primBuf = open_raw(tabB2.y, primBuf_at);
    uint cbFlags_at;
    ByteAddressBuffer cbFlags = open_cbv(tabB10, cbFlags_at);
    uint cbMat_at;
    ByteAddressBuffer cbMat = open_cbv(tabC0, cbMat_at);
    const uint4 r27 = matBuf.Load4(raw_off(matBuf_at, ud[3].z + 48u));
    const uint4 r5 = matBuf.Load4(raw_off(matBuf_at, ud[3].z));
    const uint3 r31 = matBuf.Load3(raw_off(matBuf_at, ud[3].z + 68u));
    const uint r8 = cbFlags.Load(cb_off(cbFlags_at, 0u));
    const uint4 r10 = cbMat.Load4(cb_off(cbMat_at, 8u));
    const bool v111 = r10.w == 0x3f800000u;
    const float v131 = select(v111, i.tc0.x, i.tc0.z);
    const float v136 = select(v111, i.tc0.y, i.tc0.w);
    Texture2D<float4> tx156 = ResourceDescriptorHeap[title_slot(r27.x)];
    const float4 v156 = tx156.Sample(samp75, float2(v131, v136));
    const uint v249 = (i.col3 >> 8u) & 255u;
    Texture2D<float4> tx292 = ResourceDescriptorHeap[title_slot(r27.y)];
    const float4 v292 = tx292.Sample(samp67, float2(v131, v136));
    Texture2D<float4> tx297 = ResourceDescriptorHeap[title_slot(r5.x)];
    const float4 v297 = tx297.Sample(samp75, float2(v131, v136));
    Texture2D<float4> tx304 = ResourceDescriptorHeap[title_slot(r31.x)];
    const float4 v304 = tx304.Sample(samp67, float2(v131, v136));
    float p470;
    float p471;
    [branch]
    if ((r8 & 0x2000u) != 0u)
    {
        p470 = 0.0f;
        p471 = 0.0f;
    }
    else
    {
        const uint3 r37 = primBuf.Load3(raw_off(primBuf_at, (v249 * 16u)));
        const uint v326 = r37.z >> 16u;
        float p391;
        float p392;
        [branch]
        if (0u != v326)
        {
            const uint v329 = v326 * 64u;
            const uint r40 = texTable.Load(raw_off(texTable_at, v329 + 36u));
            [branch]
            if (0u != r40)
            {
                const uint4 r42 = texTable.Load4(raw_off(texTable_at, v329));
                const uint v349 = r42.x & 255u;
                const bool v350 = v349 > 2u;
                const bool v351 = v349 > 3u;
                const bool v354 = v349 == 1u;
                const float v356 = select(v350, select(v351, i.tc2.x, i.tc1.x), select(v354, i.tc0.x, i.tc0.z));
                const float v358 = select(v350, select(v351, i.tc2.y, i.tc1.y), select(v354, i.tc0.y, i.tc0.w));
                Texture2D<float4> tx385 = ResourceDescriptorHeap[NonUniformResourceIndex(title_slot(r40))];
                const float4 v385 = tx385.Sample(samp64, float2(mad(v356, f16tof32(r42.z), mad(v358, f16tof32(r42.z >> 16u), f16tof32(r42.y))), mad(v356, f16tof32(r42.w), mad(v358, f16tof32(r42.w >> 16u), f16tof32(r42.y >> 16u)))));
                p391 = mad(v385.x, 2.0f, -1.0f);
                p392 = mad(v385.y, 2.0f, -1.0f);
            }
            else
            {
                p391 = 0.0f;
                p392 = 0.0f;
            }
        }
        else
        {
            p391 = 0.0f;
            p392 = 0.0f;
        }
        const uint v399 = r37.x >> 16u;
        float p466;
        float p467;
        [branch]
        if (0u != v399)
        {
            const uint v402 = v399 * 64u;
            const uint r47 = texTable.Load(raw_off(texTable_at, v402 + 36u));
            [branch]
            if (0u != r47)
            {
                const uint4 r49 = texTable.Load4(raw_off(texTable_at, v402));
                const uint v422 = r49.x & 255u;
                const bool v423 = v422 > 2u;
                const bool v424 = v422 > 3u;
                const bool v427 = v422 == 1u;
                const float v429 = select(v423, select(v424, i.tc2.x, i.tc1.x), select(v427, i.tc0.x, i.tc0.z));
                const float v431 = select(v423, select(v424, i.tc2.y, i.tc1.y), select(v427, i.tc0.y, i.tc0.w));
                Texture2D<float4> tx458 = ResourceDescriptorHeap[NonUniformResourceIndex(title_slot(r47))];
                const float4 v458 = tx458.Sample(samp64, float2(mad(v429, f16tof32(r49.z), mad(v431, f16tof32(r49.z >> 16u), f16tof32(r49.y))), mad(v429, f16tof32(r49.w), mad(v431, f16tof32(r49.w >> 16u), f16tof32(r49.y >> 16u)))));
                p466 = mad(2.0f, v458.x, (-1.0f) + p391);
                p467 = mad(2.0f, v458.y, (-1.0f) + p392);
            }
            else
            {
                p466 = p391;
                p467 = p392;
            }
        }
        else
        {
            p466 = p391;
            p467 = p392;
        }
        p470 = p466;
        p471 = p467;
    }
    const uint3 tabB6 = t_tables.Load3(((ud[2].y >> 5u) + 6u) << 2u);
    const uint tabA89 = t_tables.Load(((ud[2].x >> 5u) + 89u) << 2u);
    const uint tabA80 = t_tables.Load(((ud[2].x >> 5u) + 80u) << 2u);
    const uint tabA14 = t_tables.Load(((ud[2].x >> 5u) + 14u) << 2u);
    uint buf_a14_at;
    ByteAddressBuffer buf_a14 = open_raw(tabA14, buf_a14_at);
    uint layerBuf_at;
    ByteAddressBuffer layerBuf = open_raw(tabA80, layerBuf_at);
    uint buf_a85_at;
    ByteAddressBuffer buf_a85 = open_raw(tabA85.x, buf_a85_at);
    uint objTable_at;
    ByteAddressBuffer objTable = open_raw(tabA89, objTable_at);
    uint objBuf_at;
    ByteAddressBuffer objBuf = open_raw(tabB2.x, objBuf_at);
    uint buf_b8_at;
    ByteAddressBuffer buf_b8 = open_raw(tabB6.z, buf_b8_at);
    const uint r19 = objBuf.Load(raw_off(objBuf_at, 20u));
    const uint v83 = r19 * 48u;
    const uint r25 = objTable.Load(raw_off(objTable_at, v83 + 36u));
    const uint v481 = r25 >> 16u;
    const uint v483 = i.col3 & 255u;
    const uint r14 = objTable.Load(raw_off(objTable_at, v83 + 12u));
    const uint v503 = r14 >> 16u;
    const uint2 r16 = matBuf.Load2(raw_off(matBuf_at, ud[3].z + 16u));
    const uint3 r21 = matBuf.Load3(raw_off(matBuf_at, ud[3].z + 32u));
    uint p1172;
    float p1173;
    [branch]
    if ((r8 & 0x10014u) == 0x10014u)
    {
        p1172 = 0u;
        p1173 = 0.0f;
    }
    else
    {
        const uint r65 = buf_a14.Load(raw_off(buf_a14_at, (v503 << 5u) + 24u));
        uint p574;
        [branch]
        if ((r65 & 0x20000u) == 0u)
        {
            p574 = 0u;
        }
        else
        {
            const uint r69 = buf_b8.Load(raw_off(buf_b8_at, 1024u));
            const uint r67 = buf_a85.Load(raw_off(buf_a85_at, ((r69 + v483) * 100u) + 48u));
            p574 = select(1u == ((r67 >> 3u) & 1u), 0xffffffffu, 0u);
        }
        const uint v581 = v481 * 1580u;
        const uint r75 = layerBuf.Load(raw_off(layerBuf_at, v581 + 956u));
        const uint4 r71 = layerBuf.Load4(raw_off(layerBuf_at, v581 + 484u));
        const float v596 = mul0(asfloat(r75), asfloat(r71.x));
        Texture2D<float4> tx611 = ResourceDescriptorHeap[title_slot(r31.y)];
        const float4 v611 = tx611.Sample(samp67, float2(mul0(v596, i.tc0.z), mul0(v596, i.tc0.w)));
        float p674;
        float p675;
        float p676;
        [branch]
        if ((r8 & 0x10000u) != 0u)
        {
            p674 = 0.0f;
            p675 = 0.0f;
            p676 = 0.0f;
        }
        else
        {
            const float v651 = mul0(asfloat(r75), asfloat(r71.y));
            Texture2D<float4> tx666 = ResourceDescriptorHeap[title_slot(r21.y)];
            const float4 v666 = tx666.Sample(samp67, float2(mul0(v651, i.tc1.x), mul0(v651, i.tc1.y)));
            p674 = v666.x;
            p675 = v666.y;
            p676 = v666.z;
        }
        float p695;
        float p696;
        float p697;
        [branch]
        if ((r8 & 4u) != 0u)
        {
            p695 = 0.0f;
            p696 = 0.0f;
            p697 = 0.0f;
        }
        else
        {
            Texture2D<float4> tx687 = ResourceDescriptorHeap[title_slot(r16.y)];
            const float4 v687 = tx687.Sample(samp67, float2(i.tc2.x, i.tc2.y));
            p695 = v687.x;
            p696 = v687.y;
            p697 = v687.z;
        }
        float p959;
        float p960;
        float p961;
        if ((r8 & 0x10000u) == 0u)
        {
            const float v924 = q16(i.col1.y);
            p959 = mul0(saturate((v924 + (-0.5f)) * 2.0f), (-0.5f) + p676);
            p960 = mul0(saturate((0.5f - v924) * 2.0f), (-0.5f) + p674);
            p961 = mul0(saturate(((-0.75f) + v924) * 4.0f), (-0.5f) + p675);
        }
        else
        {
            p959 = 0.0f;
            p960 = 0.0f;
            p961 = 0.0f;
        }
        const float v964 = q16(i.col1.z);
        float p1007;
        float p1008;
        [branch]
        if ((r8 & 4u) == 0u)
        {
            const uint2 r105 = layerBuf.Load2(raw_off(layerBuf_at, v581 + 736u));
            p1007 = mul0((-0.5f) + select(r105.y == 2u, p697, select(r105.y == 1u, p696, p695)), saturate((0.5f - v964) * 2.0f));
            p1008 = mul0((-0.5f) + select(r105.x == 2u, p697, select(r105.x == 1u, p696, p695)), saturate((v964 + (-0.5f)) * 2.0f));
        }
        else
        {
            p1007 = 0.0f;
            p1008 = 0.0f;
        }
        const uint r116 = layerBuf.Load(raw_off(layerBuf_at, v581 + 552u));
        const uint r63 = primBuf.Load(raw_off(primBuf_at, (v249 * 16u) + 4u));
        const uint v522 = r63 & 0xffffu;
        const uint2 r113 = layerBuf.Load2(raw_off(layerBuf_at, v581 + 440u));
        const uint4 r108 = layerBuf.Load4(raw_off(layerBuf_at, v581 + 412u));
        const uint4 r87 = layerBuf.Load4(raw_off(layerBuf_at, v581 + 516u));
        const float v731 = q16(i.col1.x);
        const float v779 = saturate(mul0(mad(-asfloat(r87.y), 1.0f, v731), rcp(asfloat(r87.z) - asfloat(r87.y))));
        const uint4 r95 = layerBuf.Load4(raw_off(layerBuf_at, v581 + 828u));
        const uint4 r79 = layerBuf.Load4(raw_off(layerBuf_at, v581 + 392u));
        const float v921 = mul0(asfloat(r79.y), mul0(asfloat(r95.z), mul0(exp2(mul0(asfloat(r95.w), log2((v779 * v779) * mad(v779, -2.0f, 3.0f)))), v611.y)));
        const uint4 r84 = layerBuf.Load4(raw_off(layerBuf_at, v581 + 500u));
        const float v792 = saturate(mul0(mad(-asfloat(r84.w), 1.0f, v731), rcp(asfloat(r87.x) - asfloat(r84.w))));
        const uint4 r100 = layerBuf.Load4(raw_off(layerBuf_at, v581 + 844u));
        const float v911 = mul0(asfloat(r79.z), mul0(asfloat(r100.x), mul0(exp2(mul0(asfloat(r100.y), log2((v792 * v792) * mad(v792, -2.0f, 3.0f)))), v611.z)));
        const float v1054 = mul0(asfloat(r113.y), saturate(mul0(mad(1.0f - v297.y, v964, -asfloat(r116)), rcp(1.0f - asfloat(r116)))));
        const uint2 r92 = layerBuf.Load2(raw_off(layerBuf_at, v581 + 532u));
        const float v764 = saturate(mul0(mad(-asfloat(r87.w), 1.0f, v731), rcp(asfloat(r92.x) - asfloat(r87.w))));
        const float v874 = mul0(asfloat(r79.x), mul0(asfloat(r95.x), mul0(exp2(mul0(asfloat(r95.y), log2((v764 * v764) * mad(v764, -2.0f, 3.0f)))), v611.x)));
        const uint r77 = layerBuf.Load(raw_off(layerBuf_at, v581 + 352u));
        const float v1072 = mad(asfloat(r108.x), p1008, max(max(max(v874, mul0(asfloat(r77), mul0(v611.x, select(0xffffffffu == p574, 0.0f, 1.0f)))), v1054), max(v921, v911)));
        const float v1083 = saturate(mad(asfloat(r108.w), p959, mad(asfloat(r108.z), p961, mad(asfloat(r108.y), p960, mad(asfloat(r113.x), p1007, v1072)))));
        float p1136;
        [branch]
        if (!and((r8 & 0x20000u) == 0u, 0u != v522))
        {
            p1136 = v1083;
        }
        else
        {
            const uint v523 = v522 * 64u;
            const uint r118 = texTable.Load(raw_off(texTable_at, v523 + 36u));
            [branch]
            if (0u != r118)
            {
                const uint4 r58 = texTable.Load4(raw_off(texTable_at, v523));
                const uint v531 = r58.x & 255u;
                const bool v536 = v531 == 1u;
                const bool v533 = v531 > 3u;
                const bool v532 = v531 > 2u;
                const float v540 = select(v532, select(v533, i.tc2.y, i.tc1.y), select(v536, i.tc0.y, i.tc0.w));
                const float v538 = select(v532, select(v533, i.tc2.x, i.tc1.x), select(v536, i.tc0.x, i.tc0.z));
                Texture2D<float4> tx1129 = ResourceDescriptorHeap[NonUniformResourceIndex(title_slot(r118))];
                const float4 v1129 = tx1129.Sample(samp64, float2(mad(v538, f16tof32(r58.z), mad(v540, f16tof32(r58.z >> 16u), f16tof32(r58.y))), mad(v538, f16tof32(r58.w), mad(v540, f16tof32(r58.w >> 16u), f16tof32(r58.y >> 16u)))));
                p1136 = saturate(mad(v1129.x, 2.0f, (-1.0f) + v1083));
            }
            else
            {
                p1136 = v1083;
            }
        }
        const float v771 = saturate(mul0(mad(-asfloat(r71.w), 1.0f, v731), rcp(asfloat(r84.x) - asfloat(r71.w))));
        const float v916 = mul0(asfloat(r79.w), mul0(asfloat(r100.z), mul0(exp2(mul0(asfloat(r100.w), log2((v771 * v771) * mad(-2.0f, v771, 3.0f)))), v611.z)));
        const uint2 r120 = layerBuf.Load2(raw_off(layerBuf_at, v581 + 700u));
        p1172 = asuint(mul0(asfloat(r92.y), v916));
        p1173 = mul0(asfloat(r92.y), mad(asfloat(r120.y) - asfloat(r120.x), max(p1136, v916), asfloat(r120.x)));
    }
    float p1272;
    float p1273;
    float p1275;
    float p1276;
    [branch]
    if ((r8 & 0x4000u) != 0u)
    {
        p1272 = p470;
        p1273 = p471;
        p1275 = 0.0f;
        p1276 = 0.0f;
    }
    else
    {
        const uint r123 = primBuf.Load(raw_off(primBuf_at, (v249 * 16u) + 4u));
        const uint v1185 = r123 >> 16u;
        float p1266;
        float p1267;
        float p1269;
        float p1270;
        [branch]
        if (0u != v1185)
        {
            const uint v1188 = v1185 * 64u;
            const uint r125 = texTable.Load(raw_off(texTable_at, v1188 + 36u));
            [branch]
            if (0u != r125)
            {
                const uint4 r127 = texTable.Load4(raw_off(texTable_at, v1188));
                const uint v1208 = r127.x & 255u;
                const bool v1209 = v1208 > 2u;
                const bool v1210 = v1208 > 3u;
                const bool v1213 = v1208 == 1u;
                const float v1215 = select(v1209, select(v1210, i.tc2.x, i.tc1.x), select(v1213, i.tc0.x, i.tc0.z));
                const float v1217 = select(v1209, select(v1210, i.tc2.y, i.tc1.y), select(v1213, i.tc0.y, i.tc0.w));
                Texture2D<float4> tx1245 = ResourceDescriptorHeap[NonUniformResourceIndex(title_slot(r125))];
                const float4 v1245 = tx1245.Sample(samp64, float2(mad(v1215, f16tof32(r127.z), mad(v1217, f16tof32(r127.z >> 16u), f16tof32(r127.y))), mad(v1215, f16tof32(r127.w), mad(v1217, f16tof32(r127.w >> 16u), f16tof32(r127.y >> 16u)))));
                const float v1251 = saturate((v1245.z + (-0.5f)) * 2.0f);
                const bool v1258 = and(0.9f > v1251, 0.1f < v1251);
                p1266 = select(v1258, mad(2.0f, v1245.x, (-1.0f) + p470), p470);
                p1267 = select(v1258, mad(2.0f, v1245.y, (-1.0f) + p471), p471);
                p1269 = saturate(v1245.z + v1245.z);
                p1270 = v1251;
            }
            else
            {
                p1266 = p470;
                p1267 = p471;
                p1269 = 0.0f;
                p1270 = 0.0f;
            }
        }
        else
        {
            p1266 = p470;
            p1267 = p471;
            p1269 = 0.0f;
            p1270 = 0.0f;
        }
        p1272 = p1266;
        p1273 = p1267;
        p1275 = p1269;
        p1276 = p1270;
    }
    const uint v1287 = v481 * 1580u;
    const uint r151 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 956u));
    const uint r153 = buf_b8.Load(raw_off(buf_b8_at, 1024u));
    const uint2 r148 = cbMat.Load2(cb_off(cbMat_at, 208u));
    const uint v1304 = r153 + v483;
    const bool v1308 = or(asfloat(r148.y) < 0.0f, asfloat(r148.y) > 0.0f);
    const uint v1309 = v1304 * 100u;
    const uint4 r132 = buf_a85.Load4(raw_off(buf_a85_at, v1309 + 20u));
    const uint4 r137 = buf_a85.Load4(raw_off(buf_a85_at, v1309 + 36u));
    const float v286 = mul0(asfloat(r10.y), mad(saturate((-0.0019607844f) + v156.x), 2.0f, -1.0f));
    const float v1325 = select(v1308, v286, 0.0f);
    const float v312 = mul0(asfloat(r10.y), mad(saturate((-0.0019607844f) + v156.y), 2.0f, -1.0f));
    const float v1326 = select(v1308, v312, 0.0f);
    const float v1330 = mad(asfloat(r151), f16tof32(r137.x), 0.0f);
    const float v1391 = mad(0.003921569f, (float)((r137.x >> 16u) & 255u), mul0(v1330, i.tc0.z));
    const float v1392 = mad(0.003921569f, (float)(r137.x >> 24u), mul0(v1330, i.tc0.w));
    float p2048;
    float p2049;
    float p2050;
    float p2051;
    float p2052;
    float p2053;
    float p2057;
    float p2058;
    [branch]
    if ((r8 & 512u) != 0u)
    {
        p2048 = p1272;
        p2049 = p1273;
        p2050 = v1325;
        p2051 = v1326;
        p2052 = 0.0f;
        p2053 = 0.0f;
        p2057 = p1276;
        p2058 = 0.0f;
    }
    else
    {
        float p2036;
        float p2037;
        float p2038;
        float p2039;
        float p2040;
        float p2041;
        float p2045;
        float p2046;
        [branch]
        if (!and(1u == (r137.w & 1u), 1.0f > p1173))
        {
            p2036 = p1272;
            p2037 = p1273;
            p2038 = v1325;
            p2039 = v1326;
            p2040 = 0.0f;
            p2041 = 0.0f;
            p2045 = p1276;
            p2046 = 0.0f;
        }
        else
        {
            const uint4 r155 = buf_a85.Load4(raw_off(buf_a85_at, v1309 + 52u));
            const uint4 r158 = buf_a85.Load4(raw_off(buf_a85_at, v1309 + 68u));
            const uint2 r161 = buf_a85.Load2(raw_off(buf_a85_at, v1309 + 84u));
            Texture2D<float4> tx1473 = ResourceDescriptorHeap[title_slot(r21.z)];
            const float4 v1473 = tx1473.Sample(samp67, float2(v1391, v1392));
            const uint r164 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 544u));
            const float v1485 = (float)((r132.y >> 8u) & 255u);
            const float v1489 = (float)((r132.z >> 8u) & 255u);
            const float v1493 = (float)((r132.w >> 8u) & 255u);
            const float v1495 = (float)(r132.w & 255u);
            const float v1498 = (float)((r132.w >> 16u) & 255u);
            const float v1501 = (float)((r132.z >> 16u) & 255u);
            const float v1503 = (float)(r132.z & 255u);
            const float v1508 = (float)(r132.y & 255u);
            const float v1510 = mad(q16(i.col0.x), 0.003921569f, 0.0f);
            const float v1519 = (float)((r132.y >> 16u) & 255u);
            const float v1524 = mad(q16(i.col0.y), 0.003921569f, 0.0f);
            const float v1534 = mad(q16(i.col0.z), 0.003921569f, 0.0f);
            const float v1577 = (1e+02f) * rcp(max(0.001f, mul0(0.0015378703f, v1495 * v1495)));
            const float v1578 = (1e+02f) * rcp(max(0.001f, mul0(0.0015378703f, v1493 * v1493)));
            const float v1595 = (1e+02f) * rcp(max(0.001f, mul0(0.0015378703f, v1498 * v1498)));
            const float v1615 = saturate(exp2(log2(saturate(mul0(v1524, mad(v1485, v1473.y, v1489)))) * v1578));
            const float v1625 = saturate(exp2(log2(saturate(mul0(v1510, mad(v1508, v1473.x, v1503)))) * v1577));
            const float v1633 = saturate(exp2(log2(saturate(mul0(v1534, mad(v1519, v1473.z, v1501)))) * v1595));
            const float v1666 = f16tof32(r155.x);
            const float v1669 = saturate(mul0(254.99998f * rcp((float)((r158.x >> 8u) & 255u)), mad(-0.003921569f, (float)(r158.x & 255u), v1615))) + saturate(mul0(254.99998f * rcp((float)((r155.w >> 8u) & 255u)), mad(-0.003921569f, (float)(r155.w & 255u), v1625)));
            const float v1678 = saturate((v1615 + v1625) + v1633);
            const float v1688 = mul0(mad(v1666, v297.z, -(0.003921569f * ((float)((r155.w >> 16u) & 255u)))), 254.99998f * rcp((float)(r155.w >> 24u)));
            const float v1691 = saturate(v1669 + saturate(mul0(mad(-0.003921569f, (float)((r158.x >> 16u) & 255u), v1633), 254.99998f * rcp((float)(r158.x >> 24u)))));
            const float v1720 = mul0(mul0(254.99998f * rcp((float)((r161.x >> 8u) & 255u)), mad(-0.003921569f, (float)(r161.x & 255u), v1615)), 254.99998f * rcp((float)((r161.y >> 8u) & 255u)));
            const float v1726 = mul0(mul0(254.99998f * rcp((float)((r158.w >> 8u) & 255u)), mad(-0.003921569f, (float)(r158.w & 255u), v1625)), 254.99998f * rcp((float)(r161.y & 255u)));
            const float v1740 = mul0(mad(v1666, v297.z, -(0.003921569f * ((float)((r158.w >> 16u) & 255u)))), 254.99998f * rcp((float)(r158.w >> 24u)));
            const float v1747 = mul0(mul0(mad(-0.003921569f, (float)((r161.x >> 16u) & 255u), v1633), 254.99998f * rcp((float)(r161.x >> 24u))), 254.99998f * rcp((float)((r161.y >> 16u) & 255u)));
            const float v1753 = mul0(asfloat(r164), max(p1276, saturate(saturate(v1688) + v1691)));
            const float v1771 = maxz(saturate((saturate(v1720) + saturate(v1726)) + saturate(v1747)), saturate(mul0(v1740, 254.99998f * rcp((float)(r161.y >> 24u)))));
            const float v1776 = saturate(v1753);
            [branch]
            if (0u != asuint(v1678))
            {
                const uint v1780 = r137.w & 0x20000u;
                const bool v1781 = 0u == v1780;
                float p1996;
                float p1997;
                float p1998;
                float p1999;
                float p2000;
                float p2004;
                [branch]
                if (v1781)
                {
                    const uint v1785 = QuadReadLaneAt(asuint(v1391), 1u);
                    const uint v1786 = QuadReadLaneAt(asuint(v1391), 0u);
                    const uint v1787 = QuadReadLaneAt(asuint(v1391), 2u);
                    const uint v1788 = QuadReadLaneAt(asuint(v1392), 1u);
                    const uint v1789 = QuadReadLaneAt(asuint(v1392), 2u);
                    const uint v1790 = QuadReadLaneAt(asuint(v1392), 0u);
                    const float v1809 = maxz(abs(asfloat(v1785) - asfloat(v1786)), abs(asfloat(v1787) - asfloat(v1786)));
                    const float v1823 = maxz(abs(asfloat(v1788) - asfloat(v1790)), abs(asfloat(v1789) - asfloat(v1790)));
                    const float v1825 = sqrt(mad(v1823, v1823, v1809 * v1809));
                    Texture2D<float4> tx1832 = ResourceDescriptorHeap[title_slot(r21.z)];
                    const float4 v1832 = tx1832.Sample(samp67, float2(v1825 + v1391, v1392));
                    Texture2D<float4> tx1838 = ResourceDescriptorHeap[title_slot(r21.z)];
                    const float4 v1838 = tx1838.Sample(samp67, float2(v1391, v1825 + v1392));
                    const float v1851 = rcp(0.0001f + v1825);
                    const float v1891 = (float)((r137.y >> 16u) & 255u);
                    const float v1893 = mad(-0.003921569f, v1891, v1678);
                    const float v1935 = saturate(exp2(log2(saturate(mul0(v1524, mad(v1485, v1832.y, v1489)))) * v1578)) + saturate(exp2(log2(saturate(mul0(v1510, mad(v1508, v1832.x, v1503)))) * v1577));
                    const float v1941 = saturate(exp2(log2(saturate(mul0(v1524, mad(v1485, v1838.y, v1489)))) * v1578)) + saturate(exp2(log2(saturate(mul0(v1510, mad(v1508, v1838.x, v1503)))) * v1577));
                    const float v1944 = 254.99998f * rcp(((float)(r137.y >> 24u)) - v1891);
                    const float v1953 = saturate(mul0(v1893, v1944));
                    const float v1960 = saturate(mul0(mad(-0.003921569f, v1891, saturate(v1935 + saturate(exp2(log2(saturate(mul0(v1534, mad(v1519, v1832.z, v1501)))) * v1595)))), v1944)) - v1953;
                    const float v1972 = saturate(mul0(mad(-0.003921569f, v1891, saturate(v1941 + saturate(exp2(log2(saturate(mul0(v1534, mad(v1519, v1838.z, v1501)))) * v1595)))), v1944)) - v1953;
                    const float v1980 = mul0(0.010000001f * v1851, v1972);
                    const float v1985 = mul0((1e+01f) * v1960, 0.001f * v1851);
                    const float v1986 = f16tof32(r137.y);
                    p1996 = mad(v1985, v1986, p1272);
                    p1997 = mad(v1980, v1986, p1273);
                    p1998 = mad(v1985, v1986, v1325);
                    p1999 = mad(v1980, v1986, v1326);
                    p2000 = 0.0f;
                    p2004 = v1893;
                }
                else
                {
                    p1996 = p1272;
                    p1997 = p1273;
                    p1998 = v1325;
                    p1999 = v1326;
                    p2000 = asfloat(v1780);
                    p2004 = v1678;
                }
                [branch]
                if (v1781)
                {
                    p2036 = p1996;
                    p2037 = p1997;
                    p2038 = p1998;
                    p2039 = p1999;
                    p2040 = p2000;
                    p2041 = v1771;
                    p2045 = v1753;
                    p2046 = v1776;
                }
                else
                {
                    const float v2017 = (float)((r137.y >> 16u) & 255u);
                    p2036 = p1996;
                    p2037 = p1997;
                    p2038 = p1998;
                    p2039 = p1999;
                    p2040 = mad(saturate(mul0(mad(-0.003921569f, v2017, p2004), 254.99998f * rcp(((float)(r137.y >> 24u)) - v2017))), -f16tof32(r137.y), 0.0f);
                    p2041 = v1771;
                    p2045 = v1753;
                    p2046 = v1776;
                }
            }
            else
            {
                p2036 = p1272;
                p2037 = p1273;
                p2038 = v1325;
                p2039 = v1326;
                p2040 = 0.0f;
                p2041 = v1771;
                p2045 = v1753;
                p2046 = v1776;
            }
        }
        p2048 = p2036;
        p2049 = p2037;
        p2050 = p2038;
        p2051 = p2039;
        p2052 = p2040;
        p2053 = p2041;
        p2057 = p2045;
        p2058 = p2046;
    }
    float p2300;
    float p2304;
    [branch]
    if ((r8 & 256u) != 0u)
    {
        p2300 = p1275;
        p2304 = 0.0f;
    }
    else
    {
        float p2294;
        float p2298;
        [branch]
        if (!and(1u == (r137.w & 1u), 1.0f > p2058))
        {
            p2294 = p1275;
            p2298 = 0.0f;
        }
        else
        {
            const float v2080 = q16(i.col0.z);
            const float v2081 = q16(i.col0.y);
            const uint3 r166 = buf_a85.Load3(raw_off(buf_a85_at, v1309 + 8u));
            const uint r170 = buf_a85.Load(raw_off(buf_a85_at, v1309 + 72u));
            const uint r172 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 548u));
            const float v1328 = mad(asfloat(r151), f16tof32(r132.x), 0.0f);
            Texture2D<float4> tx2130 = ResourceDescriptorHeap[title_slot(r31.z)];
            const float4 v2130 = tx2130.Sample(samp67, float2(mad(0.003921569f, (float)((r132.x >> 16u) & 255u), mul0(v1328, i.tc0.z)), mad(0.003921569f, (float)(r132.x >> 24u), mul0(v1328, i.tc0.w))));
            Texture2D<float4> tx2140 = ResourceDescriptorHeap[title_slot(r21.z)];
            const float4 v2140 = tx2140.Sample(samp67, float2(v1391, v1392));
            const bool v2147 = 1u == ((r137.w >> 1u) & 1u);
            const float v2153 = (float)(r166.z & 255u);
            const float v2156 = (float)((r166.z >> 8u) & 255u);
            const float v2159 = (float)((r166.z >> 16u) & 255u);
            const float v2207 = mul0(0.003921569f * mad((float)(r166.x & 255u), select(v2147, v2140.x, v2130.x), (float)(r166.y & 255u)), saturate(mad(-(0.003921569f * mad(v2080, 1.0f, v2081)), (float)((r170 >> 16u) & 255u), q16(i.col0.x))));
            const float v2218 = mul0(mad(v2081, 0.003921569f, 0.0f), mad((float)((r166.x >> 8u) & 255u), select(v2147, v2140.y, v2130.y), (float)((r166.y >> 8u) & 255u)));
            const float v2224 = mul0(mad(v2080, 0.003921569f, 0.0f), mad((float)((r166.x >> 16u) & 255u), select(v2147, v2140.z, v2130.z), (float)((r166.y >> 16u) & 255u)));
            const float v2255 = saturate(exp2(log2(saturate(v2218)) * ((1e+02f) * rcp(max(0.001f, mul0(0.0015378703f, v2156 * v2156)))))) + saturate(exp2(log2(saturate(v2207)) * ((1e+02f) * rcp(max(0.001f, mul0(0.0015378703f, v2153 * v2153))))));
            const float v2269 = max(p1275, saturate(v2255 + saturate(exp2(log2(saturate(v2224)) * ((1e+02f) * rcp(max(0.001f, mul0(0.0015378703f, v2159 * v2159))))))));
            const float v2286 = mul0(saturate(mul0(mad(-0.003921569f, (float)(r170 & 255u), v2269), 254.99998f * rcp((float)((r170 >> 8u) & 255u)))), 1.0f - p2057);
            p2294 = v2269;
            p2298 = mul0(asfloat(r172), v2286);
        }
        p2300 = p2294;
        p2304 = p2298;
    }
    const uint v2307 = r8 & 0x1000u;
    const bool v2309 = v2307 == 0u;
    const float v2311 = (1.0f - p2057) - p2304;
    float p3510;
    float p3511;
    float p3512;
    float p3513;
    float p3514;
    float p3515;
    float p3516;
    float p3523;
    float p3524;
    float p3525;
    float p3526;
    float p3527;
    float p3528;
    float p3529;
    float p3530;
    float p2877;
    float p2878;
    float p2879;
    float p2880;
    float p2881;
    float p2882;
    float p2883;
    float p2884;
    float p2885;
    float p2889;
    float p2890;
    float p2891;
    float p2892;
    float p2893;
    float p2894;
    float p2895;
    float p2896;
    bool go2876 = false;
    [branch]
    if (v2307 != 0u)
    {
        [branch]
        if (v2309)
        {
            p2877 = 0.0f;
            p2878 = 0.0f;
            p2879 = 0.0f;
            p2880 = 0.0f;
            p2881 = 0.0f;
            p2882 = v304.z;
            p2883 = 0.0f;
            p2884 = v2311;
            p2885 = 1.0f;
            p2889 = p1173;
            p2890 = p2057;
            p2891 = v2311;
            p2892 = p2304;
            p2893 = 0.0f;
            p2894 = 0.0f;
            p2895 = 0.0f;
            p2896 = 1.0f;
            go2876 = true;
        }
        else
        {
            p3510 = 0.0f;
            p3511 = 0.0f;
            p3512 = 0.0f;
            p3513 = 0.0f;
            p3514 = 0.0f;
            p3515 = v304.z;
            p3516 = 0.0f;
            p3523 = p1173;
            p3524 = p2057;
            p3525 = v2311;
            p3526 = p2304;
            p3527 = 0.0f;
            p3528 = 0.0f;
            p3529 = 0.0f;
            p3530 = 1.0f;
        }
    }
    else
    {
        const uint r174 = primBuf.Load(raw_off(primBuf_at, (v249 * 16u) + 8u));
        const uint v2322 = r174 & 0xffffu;
        float p2855;
        float p2856;
        float p2857;
        float p2858;
        float p2859;
        float p2860;
        float p2861;
        float p2862;
        float p2863;
        float p2867;
        float p2868;
        float p2869;
        float p2870;
        float p2871;
        float p2872;
        float p2873;
        float p2874;
        [branch]
        if (0u != v2322)
        {
            const uint v2327 = v2322 * 64u;
            const uint4 r176 = texTable.Load4(raw_off(texTable_at, v2327));
            const uint v2335 = r176.x & 255u;
            const bool v2336 = v2335 > 2u;
            const bool v2337 = v2335 > 3u;
            const bool v2340 = v2335 == 1u;
            const float v2342 = select(v2336, select(v2337, i.tc2.x, i.tc1.x), select(v2340, i.tc0.x, i.tc0.z));
            const float v2344 = select(v2336, select(v2337, i.tc2.y, i.tc1.y), select(v2340, i.tc0.y, i.tc0.w));
            const float v2363 = mad(v2342, f16tof32(r176.z), mad(v2344, f16tof32(r176.z >> 16u), f16tof32(r176.y)));
            const float v2365 = mad(v2342, f16tof32(r176.w), mad(v2344, f16tof32(r176.w >> 16u), f16tof32(r176.y >> 16u)));
            [branch]
            if (!and(1.0f > v2365, and(0.0f < v2365, and(1.0f > v2363, 0.0f < v2363))))
            {
                p2855 = 0.0f;
                p2856 = 0.0f;
                p2857 = 0.0f;
                p2858 = 0.0f;
                p2859 = 0.0f;
                p2860 = v304.z;
                p2861 = 0.0f;
                p2862 = v2311;
                p2863 = 1.0f;
                p2867 = p1173;
                p2868 = p2057;
                p2869 = v2311;
                p2870 = p2304;
                p2871 = 0.0f;
                p2872 = 0.0f;
                p2873 = 0.0f;
                p2874 = 1.0f;
            }
            else
            {
                const uint4 r181 = texTable.Load4(raw_off(texTable_at, v2327 + 36u));
                const bool v2382 = 0u != r181.x;
                float p2799;
                float p2800;
                float p2801;
                float p2802;
                float p2803;
                float p2804;
                float p2806;
                float p2807;
                float p2808;
                float p2809;
                float p2810;
                float p2811;
                float p2812;
                float p2813;
                [branch]
                if (v2382)
                {
                    Texture2D<float4> tx2390 = ResourceDescriptorHeap[NonUniformResourceIndex(title_slot(r181.x))];
                    const float4 v2390 = tx2390.Sample(samp71, float2(v2363, v2365));
                    float p2718;
                    float p2719;
                    float p2720;
                    float p2721;
                    float p2722;
                    float p2723;
                    float p2724;
                    float p2725;
                    [branch]
                    if (or(0.0f < asfloat(r181.w), 0.0f > asfloat(r181.w)))
                    {
                        const uint4 r189 = texTable.Load4(raw_off(texTable_at, v2327 + 16u));
                        const uint r194 = texTable.Load(raw_off(texTable_at, v2327 + 32u));
                        const float v2482 = 0.003921569f * v2390.x;
                        const float v2485 = 0.003921569f * v2390.y;
                        const float v2511 = 0.003921569f * ((float)(r189.y >> 24u));
                        const float v2525 = 0.003921569f * ((float)(r189.z >> 24u));
                        const float v2530 = mul0(v2485, (float)(r189.z & 255u));
                        const float v2534 = mul0(v2485, (float)((r189.z >> 8u) & 255u));
                        const float v2538 = mul0(v2485, (float)((r189.z >> 16u) & 255u));
                        const float v2543 = mul0(mul0(v2482, (float)(r189.y & 255u)), v2511);
                        const float v2544 = 0.003921569f * ((float)(r194 & 255u));
                        const float v2548 = mul0(mul0(v2482, (float)((r189.y >> 8u) & 255u)), v2511);
                        const float v2552 = mul0(mul0(v2482, (float)((r189.y >> 16u) & 255u)), v2511);
                        const float v2555 = mul0(v2511, v2390.x);
                        const float v2613 = 0.003921569f * ((float)(r189.w >> 24u));
                        const float v2616 = 0.003921569f * v2390.z;
                        const float v2617 = 0.003921569f * ((float)((r194 >> 8u) & 255u));
                        const float v2623 = mul0(v2616, (float)(r189.w & 255u));
                        const float v2631 = mul0(v2616, (float)((r189.w >> 8u) & 255u));
                        const float v2635 = mul0(v2616, (float)((r189.w >> 16u) & 255u));
                        const float v2641 = mad((float)((r189.x >> 16u) & 255u), mul0(v2613, v2390.z), mad((float)((r189.x >> 8u) & 255u), mul0(v2525, v2390.y), mul0((float)(r189.x & 255u), v2555)));
                        const float v2662 = mul0(v2311, v2390.w);
                        const float v2675 = 0.003921569f * ((float)((r194 >> 16u) & 255u));
                        p2718 = mul0(v2662, mad(v2675, mul0(v2631, v2613), mad(v2617, mul0(v2534, v2525), mul0(v2544, v2548))));
                        p2719 = mul0(v2662, mad(v2675, mul0(v2623, v2613), mad(v2617, mul0(v2530, v2525), mul0(v2544, v2543))));
                        p2720 = mul0(0.003921569f * v2311, mul0(v2390.w, v2641));
                        p2721 = mul0(v2662, mad(v2675, mul0(v2635, v2613), mad(v2617, mul0(v2538, v2525), mul0(v2544, v2552))));
                        p2722 = saturate(mul0(mad(v2623, v2613, mad(v2530, v2525, v2543)), v2390.w));
                        p2723 = saturate(mul0(mad(v2631, v2613, mad(v2534, v2525, v2548)), v2390.w));
                        p2724 = saturate(mul0(mad(v2635, v2613, mad(v2538, v2525, v2552)), v2390.w));
                        p2725 = saturate(mul0(mad(v2613, v2390.z, mad(v2525, v2390.y, v2555)), v2390.w));
                    }
                    else
                    {
                        const uint r185 = texTable.Load(raw_off(texTable_at, v2327 + 16u));
                        const uint r187 = texTable.Load(raw_off(texTable_at, v2327 + 32u));
                        const float v2421 = mul0(v2390.x, v2390.w);
                        const float v2425 = mul0(v2390.y, v2390.w);
                        const float v2430 = mul0(v2390.z, v2390.w);
                        const float v2444 = 0.003921569f * ((float)(r187 & 255u));
                        p2718 = mul0(v2444, v2425);
                        p2719 = mul0(v2444, v2421);
                        p2720 = mul0(0.003921569f * v2390.w, (float)(r185 & 255u));
                        p2721 = mul0(v2444, v2430);
                        p2722 = v2421;
                        p2723 = v2425;
                        p2724 = v2430;
                        p2725 = v2390.w;
                    }
                    const float v2728 = 1.0f - p2725;
                    const uint v2736 = (r176.x << 16u) >> 24u;
                    const bool v2756 = v2736 > 1u;
                    const float v2757 = select(v2756, mul0(v2728, p2057), p2057);
                    const float v2758 = select(v2756, mul0(v2728, p2304), p2304);
                    const bool v2759 = v2736 != 0u;
                    const float v2764 = (1.0f - v2757) - v2758;
                    p2799 = p2718;
                    p2800 = p2719;
                    p2801 = p2720;
                    p2802 = p2721;
                    p2803 = v2764;
                    p2804 = select(v2759, v2728, 1.0f);
                    p2806 = select(v2736 > 2u, mul0(v2728, p1173), p1173);
                    p2807 = v2757;
                    p2808 = select(v2759, mul0(v2764, v2728), v2764);
                    p2809 = v2758;
                    p2810 = mul0(mul0(p2725, p2724), v2764);
                    p2811 = mul0(mul0(p2725, p2722), v2764);
                    p2812 = mul0(mul0(p2725, p2723), v2764);
                    p2813 = select(v2759, 1.0f, v2728);
                }
                else
                {
                    p2799 = 0.0f;
                    p2800 = 0.0f;
                    p2801 = 0.0f;
                    p2802 = 0.0f;
                    p2803 = v2311;
                    p2804 = 1.0f;
                    p2806 = p1173;
                    p2807 = p2057;
                    p2808 = v2311;
                    p2809 = p2304;
                    p2810 = 0.0f;
                    p2811 = 0.0f;
                    p2812 = 0.0f;
                    p2813 = 1.0f;
                }
                [branch]
                if (0u != r181.y)
                {
                    Texture2D<float4> tx2829 = ResourceDescriptorHeap[NonUniformResourceIndex(title_slot(r181.y))];
                    const float4 v2829 = tx2829.Sample(samp64, float2(v2363, v2365));
                    const float v2843 = mul0(select(v2382, p2813, v2829.w), p2803);
                    p2855 = p2799;
                    p2856 = p2800;
                    p2857 = p2801;
                    p2858 = p2802;
                    p2859 = mul0(v2843, v2829.y);
                    p2860 = mad(v2843, v2829.z - v304.z, v304.z);
                    p2861 = mul0(v2843, v2829.x);
                    p2862 = p2803;
                    p2863 = p2804;
                    p2867 = p2806;
                    p2868 = p2807;
                    p2869 = p2808;
                    p2870 = p2809;
                    p2871 = p2810;
                    p2872 = p2811;
                    p2873 = p2812;
                    p2874 = p2813;
                }
                else
                {
                    p2855 = p2799;
                    p2856 = p2800;
                    p2857 = p2801;
                    p2858 = p2802;
                    p2859 = 0.0f;
                    p2860 = v304.z;
                    p2861 = 0.0f;
                    p2862 = p2803;
                    p2863 = p2804;
                    p2867 = p2806;
                    p2868 = p2807;
                    p2869 = p2808;
                    p2870 = p2809;
                    p2871 = p2810;
                    p2872 = p2811;
                    p2873 = p2812;
                    p2874 = p2813;
                }
            }
        }
        else
        {
            p2855 = 0.0f;
            p2856 = 0.0f;
            p2857 = 0.0f;
            p2858 = 0.0f;
            p2859 = 0.0f;
            p2860 = v304.z;
            p2861 = 0.0f;
            p2862 = v2311;
            p2863 = 1.0f;
            p2867 = p1173;
            p2868 = p2057;
            p2869 = v2311;
            p2870 = p2304;
            p2871 = 0.0f;
            p2872 = 0.0f;
            p2873 = 0.0f;
            p2874 = 1.0f;
        }
        [branch]
        if (v2309)
        {
            p2877 = p2855;
            p2878 = p2856;
            p2879 = p2857;
            p2880 = p2858;
            p2881 = p2859;
            p2882 = p2860;
            p2883 = p2861;
            p2884 = p2862;
            p2885 = p2863;
            p2889 = p2867;
            p2890 = p2868;
            p2891 = p2869;
            p2892 = p2870;
            p2893 = p2871;
            p2894 = p2872;
            p2895 = p2873;
            p2896 = p2874;
            go2876 = true;
        }
        else
        {
            p3510 = p2855;
            p3511 = p2856;
            p3512 = p2857;
            p3513 = p2858;
            p3514 = p2859;
            p3515 = p2860;
            p3516 = p2861;
            p3523 = p2867;
            p3524 = p2868;
            p3525 = p2869;
            p3526 = p2870;
            p3527 = p2871;
            p3528 = p2872;
            p3529 = p2873;
            p3530 = p2874;
        }
    }
    [branch]
    if (go2876)
    {
        const uint r196 = primBuf.Load(raw_off(primBuf_at, (v249 * 16u)));
        const uint v2904 = r196 & 0xffffu;
        float p3489;
        float p3490;
        float p3491;
        float p3492;
        float p3493;
        float p3494;
        float p3495;
        float p3501;
        float p3502;
        float p3503;
        float p3504;
        float p3505;
        float p3506;
        float p3507;
        float p3508;
        [branch]
        if (0u != v2904)
        {
            const uint v2909 = v2904 * 64u;
            const uint4 r198 = texTable.Load4(raw_off(texTable_at, v2909));
            const uint v2917 = r198.x & 255u;
            const bool v2918 = v2917 > 2u;
            const bool v2919 = v2917 > 3u;
            const bool v2922 = v2917 == 1u;
            const float v2924 = select(v2918, select(v2919, i.tc2.x, i.tc1.x), select(v2922, i.tc0.x, i.tc0.z));
            const float v2926 = select(v2918, select(v2919, i.tc2.y, i.tc1.y), select(v2922, i.tc0.y, i.tc0.w));
            const float v2946 = mad(v2924, f16tof32(r198.z), mad(v2926, f16tof32(r198.z >> 16u), f16tof32(r198.y)));
            const float v2948 = mad(v2924, f16tof32(r198.w), mad(v2926, f16tof32(r198.w >> 16u), f16tof32(r198.y >> 16u)));
            [branch]
            if (!and(1.0f > v2948, and(0.0f < v2948, and(1.0f > v2946, 0.0f < v2946))))
            {
                p3489 = p2877;
                p3490 = p2878;
                p3491 = p2879;
                p3492 = p2880;
                p3493 = p2881;
                p3494 = p2882;
                p3495 = p2883;
                p3501 = p2889;
                p3502 = p2890;
                p3503 = p2891;
                p3504 = p2892;
                p3505 = p2893;
                p3506 = p2894;
                p3507 = p2895;
                p3508 = p2896;
            }
            else
            {
                const uint4 r203 = texTable.Load4(raw_off(texTable_at, v2909 + 36u));
                const bool v2965 = 0u != r203.x;
                float p3436;
                float p3437;
                float p3438;
                float p3439;
                float p3440;
                float p3442;
                float p3446;
                float p3447;
                float p3448;
                float p3449;
                float p3450;
                float p3451;
                float p3452;
                float p3453;
                [branch]
                if (v2965)
                {
                    Texture2D<float4> tx2973 = ResourceDescriptorHeap[NonUniformResourceIndex(title_slot(r203.x))];
                    const float4 v2973 = tx2973.Sample(samp71, float2(v2946, v2948));
                    float p3328;
                    float p3329;
                    float p3330;
                    float p3331;
                    float p3332;
                    float p3333;
                    float p3334;
                    float p3335;
                    [branch]
                    if (or(0.0f < asfloat(r203.w), 0.0f > asfloat(r203.w)))
                    {
                        const uint4 r211 = texTable.Load4(raw_off(texTable_at, v2909 + 16u));
                        const uint r216 = texTable.Load(raw_off(texTable_at, v2909 + 32u));
                        const float v3065 = 0.003921569f * v2973.x;
                        const float v3068 = 0.003921569f * v2973.y;
                        const float v3071 = 0.003921569f * v2973.z;
                        const float v3087 = 0.003921569f * ((float)(r211.y >> 24u));
                        const float v3088 = 0.003921569f * ((float)(r211.z >> 24u));
                        const float v3093 = mul0(v3068, (float)((r211.z >> 8u) & 255u));
                        const float v3097 = mul0(v3087, v2973.x);
                        const float v3138 = mul0(mul0(v3065, (float)((r211.y >> 16u) & 255u)), v3087);
                        const float v3142 = mul0(v3068, (float)(r211.z & 255u));
                        const float v3146 = mul0(v3068, (float)((r211.z >> 16u) & 255u));
                        const float v3150 = mul0(mul0(v3065, (float)(r211.y & 255u)), v3087);
                        const float v3154 = mul0(mul0(v3065, (float)((r211.y >> 8u) & 255u)), v3087);
                        const float v3164 = 0.003921569f * ((float)(r216 & 255u));
                        const float v3165 = 0.003921569f * ((float)((r216 >> 8u) & 255u));
                        const float v3190 = 0.003921569f * ((float)((r216 >> 16u) & 255u));
                        const float v3199 = 0.003921569f * ((float)(r211.w >> 24u));
                        const float v3205 = mad((float)((r211.x >> 16u) & 255u), mul0(v3199, v2973.z), mad((float)((r211.x >> 8u) & 255u), mul0(v3088, v2973.y), mul0((float)(r211.x & 255u), v3097)));
                        const float v3218 = mul0(v3071, (float)(r211.w & 255u));
                        const float v3222 = mul0(v3071, (float)((r211.w >> 8u) & 255u));
                        const float v3226 = mul0(v3071, (float)((r211.w >> 16u) & 255u));
                        p3328 = saturate(mul0(mad(v3199, v2973.z, mad(v3088, v2973.y, v3097)), v2973.w));
                        p3329 = saturate(mul0(mad(v3218, v3199, mad(v3142, v3088, v3150)), v2973.w));
                        p3330 = saturate(mul0(mad(v3222, v3199, mad(v3093, v3088, v3154)), v2973.w));
                        p3331 = mul0(mul0(p2891, mul0(p2896, mad(v3190, mul0(v3218, v3199), mad(v3165, mul0(v3142, v3088), mul0(v3164, v3150))))), v2973.w);
                        p3332 = saturate(mul0(mad(v3226, v3199, mad(v3146, v3088, v3138)), v2973.w));
                        p3333 = mul0(mul0(p2891, mul0(p2896, mad(v3190, mul0(v3222, v3199), mad(v3165, mul0(v3093, v3088), mul0(v3164, v3154))))), v2973.w);
                        p3334 = mul0(mul0(p2896, 0.003921569f * mul0(p2891, v3205)), v2973.w);
                        p3335 = mul0(mul0(p2891, mul0(p2896, mad(v3190, mul0(v3226, v3199), mad(v3165, mul0(v3146, v3088), mul0(v3164, v3138))))), v2973.w);
                    }
                    else
                    {
                        const uint r207 = texTable.Load(raw_off(texTable_at, v2909 + 16u));
                        const uint r209 = texTable.Load(raw_off(texTable_at, v2909 + 32u));
                        const float v3005 = mul0(v2973.x, v2973.w);
                        const float v3009 = mul0(v2973.y, v2973.w);
                        const float v3013 = mul0(v2973.z, v2973.w);
                        const float v3027 = 0.003921569f * ((float)(r209 & 255u));
                        p3328 = v2973.w;
                        p3329 = v3005;
                        p3330 = v3009;
                        p3331 = mul0(v3027, v3005);
                        p3332 = v3013;
                        p3333 = mul0(v3027, v3009);
                        p3334 = mul0(0.003921569f * v2973.w, (float)(r207 & 255u));
                        p3335 = mul0(v3027, v3013);
                    }
                    const float v3338 = 1.0f - p3328;
                    const uint v3345 = (r198.x << 16u) >> 24u;
                    const bool v3346 = v3345 > 1u;
                    const float v3378 = select(v3346, mul0(v3338, p2890), p2890);
                    const float v3379 = select(v3346, mul0(v3338, p2892), p2892);
                    const float v3397 = mul0(v3338, p2896);
                    const float v3406 = mul0((1.0f - v3378) - v3379, p2885);
                    const bool v3422 = v3345 == 0u;
                    p3436 = p3333 + p2877;
                    p3437 = p3331 + p2878;
                    p3438 = p3334 + p2879;
                    p3439 = p3335 + p2880;
                    p3440 = p3328;
                    p3442 = v3406;
                    p3446 = select(v3345 > 2u, mul0(v3338, p2889), p2889);
                    p3447 = v3378;
                    p3448 = select(v3422, v3406, mul0(v3406, v3338));
                    p3449 = v3379;
                    p3450 = mad(mul0(p3328, p3332), v3406, p2893);
                    p3451 = mad(mul0(p3328, p3329), v3406, p2894);
                    p3452 = mad(mul0(p3328, p3330), v3406, p2895);
                    p3453 = select(v3422, mul0(v3397, v3338), v3397);
                }
                else
                {
                    p3436 = p2877;
                    p3437 = p2878;
                    p3438 = p2879;
                    p3439 = p2880;
                    p3440 = 0.0f;
                    p3442 = p2884;
                    p3446 = p2889;
                    p3447 = p2890;
                    p3448 = p2891;
                    p3449 = p2892;
                    p3450 = p2893;
                    p3451 = p2894;
                    p3452 = p2895;
                    p3453 = p2896;
                }
                [branch]
                if (0u != r203.y)
                {
                    Texture2D<float4> tx3469 = ResourceDescriptorHeap[NonUniformResourceIndex(title_slot(r203.y))];
                    const float4 v3469 = tx3469.Sample(samp64, float2(v2946, v2948));
                    const float v3484 = mul0(select(v2965, p3440, v3469.w), p3442);
                    p3489 = p3436;
                    p3490 = p3437;
                    p3491 = p3438;
                    p3492 = p3439;
                    p3493 = mad(v3484, v3469.y, p2881);
                    p3494 = mad(v3484, v3469.z - p2882, p2882);
                    p3495 = mad(v3484, v3469.x, p2883);
                    p3501 = p3446;
                    p3502 = p3447;
                    p3503 = p3448;
                    p3504 = p3449;
                    p3505 = p3450;
                    p3506 = p3451;
                    p3507 = p3452;
                    p3508 = p3453;
                }
                else
                {
                    p3489 = p3436;
                    p3490 = p3437;
                    p3491 = p3438;
                    p3492 = p3439;
                    p3493 = p2881;
                    p3494 = p2882;
                    p3495 = p2883;
                    p3501 = p3446;
                    p3502 = p3447;
                    p3503 = p3448;
                    p3504 = p3449;
                    p3505 = p3450;
                    p3506 = p3451;
                    p3507 = p3452;
                    p3508 = p3453;
                }
            }
        }
        else
        {
            p3489 = p2877;
            p3490 = p2878;
            p3491 = p2879;
            p3492 = p2880;
            p3493 = p2881;
            p3494 = p2882;
            p3495 = p2883;
            p3501 = p2889;
            p3502 = p2890;
            p3503 = p2891;
            p3504 = p2892;
            p3505 = p2893;
            p3506 = p2894;
            p3507 = p2895;
            p3508 = p2896;
        }
        p3510 = p3489;
        p3511 = p3490;
        p3512 = p3491;
        p3513 = p3492;
        p3514 = p3493;
        p3515 = p3494;
        p3516 = p3495;
        p3523 = p3501;
        p3524 = p3502;
        p3525 = p3503;
        p3526 = p3504;
        p3527 = p3505;
        p3528 = p3506;
        p3529 = p3507;
        p3530 = p3508;
    }
    const uint2 tabA41 = t_tables.Load2(((ud[2].x >> 5u) + 41u) << 2u);
    uint buf_a42_at;
    ByteAddressBuffer buf_a42 = open_raw(tabA41.y, buf_a42_at);
    float p3700;
    float p3701;
    float p3703;
    float p3706;
    float p3707;
    float p3708;
    float p3709;
    [branch]
    if (!and(0.0f < p3524, (r8 & 512u) == 0u))
    {
        p3700 = p3514;
        p3701 = p3516;
        p3703 = 0.0f;
        p3706 = p3527;
        p3707 = p3528;
        p3708 = p3529;
        p3709 = 0.0f;
    }
    else
    {
        const float v3587 = mul0(0.003921569f, p3524);
        const uint r222 = buf_a85.Load(raw_off(buf_a85_at, v1309 + 56u));
        const uint3 r218 = buf_a42.Load3(raw_off(buf_a42_at, ((2u + ((v1304 << 1u) + v1304)) * 76u) + 16u));
        const float v3636 = (float)(r218.x & 255u);
        const float v3639 = (float)((r218.x >> 8u) & 255u);
        const float v3643 = (float)((r218.x >> 16u) & 255u);
        const float v3650 = (float)(r218.z & 255u);
        const float v3656 = (float)((r218.z >> 16u) & 255u);
        Texture2DArray<float4> tx3668 = ResourceDescriptorHeap[title_slot(r21.x)];
        const float4 v3668 = tx3668.SampleLevel(samp64, float3(saturate(v297.x), 0.00390625f * (0.5f + ((float)(r218.y & 255u))), (float)((r218.y >> 8u) & 255u)), 0.0f);
        p3700 = mad(v3587, mad(((float)(r218.z >> 24u)) - v3656, v304.y, v3656), p3514);
        p3701 = mad(v3587, mad(((float)((r218.z >> 8u) & 255u)) - v3650, v304.x, v3650), p3516);
        p3703 = mul0((-0.039215688f) * p3524, (float)(r222 >> 24u));
        p3706 = mad(mad(mad(-0.003921569f, v3643, v3668.z), p2053, 0.003921569f * v3643), p3524, p3527);
        p3707 = mad(mad(mad(-0.003921569f, v3636, v3668.x), p2053, 0.003921569f * v3636), p3524, p3528);
        p3708 = mad(mad(mad(-0.003921569f, v3639, v3668.y), p2053, 0.003921569f * v3639), p3524, p3529);
        p3709 = mul0(p3524, p2053);
    }
    float p3817;
    float p3818;
    float p3820;
    float p3821;
    float p3822;
    float p3823;
    [branch]
    if (!and(0.0f < p3526, (r8 & 256u) == 0u))
    {
        p3817 = p3700;
        p3818 = p3701;
        p3820 = p3703;
        p3821 = p3706;
        p3822 = p3707;
        p3823 = p3708;
    }
    else
    {
        const uint r227 = buf_a85.Load(raw_off(buf_a85_at, v1309 + 56u));
        const uint r229 = buf_a85.Load(raw_off(buf_a85_at, v1309 + 76u));
        const float v3737 = mul0(0.003921569f, p3526);
        const uint2 r224 = buf_a42.Load2(raw_off(buf_a42_at, ((1u + ((v1304 << 1u) + v1304)) * 76u) + 20u));
        const float v3777 = (float)(r224.y & 255u);
        const float v3791 = (float)((r224.y >> 16u) & 255u);
        Texture2DArray<float4> tx3797 = ResourceDescriptorHeap[title_slot(r21.x)];
        const float4 v3797 = tx3797.SampleLevel(samp64, float3(saturate(mul0(mad(-0.003921569f, (float)(r229 & 255u), p2300), 254.99998f * rcp((float)((r229 >> 8u) & 255u)))), 0.00390625f * (0.5f + ((float)(r224.x & 255u))), (float)((r224.x >> 8u) & 255u)), 0.0f);
        p3817 = mad(v3737, mad(((float)(r224.y >> 24u)) - v3791, v304.y, v3791), p3700);
        p3818 = mad(v3737, mad(((float)((r224.y >> 8u) & 255u)) - v3777, v304.x, v3777), p3701);
        p3820 = mad(mul0(-0.039215688f, p3526), (float)(r227 >> 24u), p3703);
        p3821 = mad(v3797.z, p3526, p3706);
        p3822 = mad(v3797.x, p3526, p3707);
        p3823 = mad(v3797.y, p3526, p3708);
    }
    const float v3578 = q16(i.tc3.y);
    float p5500;
    float p5501;
    float p5502;
    float p5503;
    float p5504;
    float p5505;
    float p5506;
    float p5507;
    float p5508;
    uint p5509;
    float p5510;
    float p5511;
    float p5512;
    float p5513;
    uint p5514;
    float p5515;
    float p5516;
    uint p5517;
    uint p5518;
    uint p5519;
    float p5520;
    float p5521;
    float p5522;
    float p5523;
    float p5524;
    uint p5525;
    float p5526;
    float p5527;
    float p5528;
    float p5529;
    float p5530;
    float p5531;
    float p5532;
    uint p5533;
    [branch]
    if (0.0f < p3525)
    {
        float p3907;
        [branch]
        if (1u == ((r137.w >> 27u) & 1u))
        {
            const uint4 r231 = layerBuf.Load4(raw_off(layerBuf_at, v1287 + 56u));
            const uint r236 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 72u));
            const float v3904 = mad(asfloat(r231.x), mad(asfloat(r236), i.tc10.z, mad(asfloat(r231.z), i.tc10.x, mul0(asfloat(r231.w), i.tc10.y))), asfloat(r231.y));
            p3907 = v3904;
        }
        else
        {
            p3907 = v297.y;
        }
        const uint4 r243 = layerBuf.Load4(raw_off(layerBuf_at, v1287 + 100u));
        const float v3966 = mul0(p3525, 1.0f - p3523);
        const uint4 r248 = layerBuf.Load4(raw_off(layerBuf_at, v1287 + 128u));
        const float v3977 = log2(v3966);
        const float v3993 = exp2(mul0(asfloat(r243.x), v3977));
        float p4009;
        [branch]
        if (asfloat(r248.x) < v3993)
        {
            const uint r253 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 156u));
            p4009 = select(r253 == 0u, v3993, 1.0f);
        }
        else
        {
            p4009 = 0.0f;
        }
        const float v3914 = saturate(p3907);
        const float v4010 = (-0.5f) + v3914;
        const float v4020 = saturate(mad(v3914, -2.0f, 1.0f));
        const bool v4021 = 1u == ((r137.w >> 28u) & 1u);
        const float v4022 = saturate(v4010 + v4010);
        const float v4023 = saturate(mad(abs(v4010), -2.0f, 1.0f));
        const uint v3909 = (v1304 << 1u) + v1304;
        const uint v3915 = v3909 * 76u;
        const uint4 r255 = buf_a42.Load4(raw_off(buf_a42_at, v3915 + 60u));
        const float v4040 = (float)(r255.w >> 24u);
        const float v4046 = mul0(0.003921569f * p4009, v4040);
        const bool v4047 = 1u == ((r137.w >> 8u) & 1u);
        const uint4 r238 = buf_a42.Load4(raw_off(buf_a42_at, v3915 + 12u));
        const float v3970 = 0.003921569f * ((float)(r238.y & 255u));
        const float v4050 = select(v4047, mad(v4046, v3970, p3511), p3511);
        const float v3960 = 0.003921569f * ((float)((r238.y >> 8u) & 255u));
        const float v4053 = select(v4047, mad(v4046, v3960, p3510), p3510);
        const float v3978 = 0.003921569f * ((float)((r238.y >> 16u) & 255u));
        const float v4056 = select(v4047, mad(v4046, v3978, p3513), p3513);
        const bool v4059 = 1u == ((r137.w >> 30u) & 1u);
        const float v4061 = select(v4059, mad(v4046, v297.x, v4050), v4050);
        const float v4064 = select(v4059, mad(v4046, v297.y, v4053), v4053);
        const float v4067 = select(v4059, mad(v4046, v297.z, v4056), v4056);
        float p4168;
        float p4169;
        float p4170;
        float p4171;
        float p4172;
        float p4173;
        float p4174;
        [branch]
        if (0u != (r137.w & 0x30000000u))
        {
            const uint r264 = buf_a42.Load(raw_off(buf_a42_at, v3915 + 4u));
            const uint r266 = buf_a42.Load(raw_off(buf_a42_at, ((1u + v3909) * 76u) + 4u));
            const uint r268 = buf_a42.Load(raw_off(buf_a42_at, ((2u + v3909) * 76u) + 4u));
            const float v4139 = mad((float)((r268 >> 8u) & 255u), v4022, mad((float)((r266 >> 8u) & 255u), v4023, ((float)((r264 >> 8u) & 255u)) * v4020));
            const float v4140 = mad((float)((r268 >> 16u) & 255u), v4022, mad((float)((r266 >> 16u) & 255u), v4023, ((float)((r264 >> 16u) & 255u)) * v4020));
            const float v4143 = mul0(0.003921569f, mad((float)(r268 & 255u), v4022, mad((float)(r266 & 255u), v4023, ((float)(r264 & 255u)) * v4020)));
            const float v4148 = mul0(0.003921569f, v4139);
            const float v4152 = mul0(0.003921569f, v4140);
            const bool v4157 = 1u == ((r137.w >> 29u) & 1u);
            p4168 = select(v4157, mad(v4148, v4046, v4064), v4064);
            p4169 = select(v4157, mad(v4143, v4046, v4061), v4061);
            p4170 = select(v4157, mad(v4152, v4046, v4067), v4067);
            p4171 = v4148;
            p4172 = select(v4021, v4148, v3960);
            p4173 = select(v4021, v4143, v3970);
            p4174 = select(v4021, v4152, v3978);
        }
        else
        {
            p4168 = v4064;
            p4169 = v4061;
            p4170 = v4067;
            p4171 = v4040;
            p4172 = v3960;
            p4173 = v3970;
            p4174 = v3978;
        }
        Texture2DArray<float4> tx3946 = ResourceDescriptorHeap[title_slot(r21.x)];
        const float4 v3946 = tx3946.SampleLevel(samp64, float3(v3914, 0.00390625f * (0.5f + ((float)(r238.z & 255u))), (float)((r238.z >> 8u) & 255u)), 0.0f);
        const float v4177 = v3946.x - p4173;
        float p4466;
        uint p4467;
        uint p4468;
        uint p4469;
        [branch]
        if (0u == (r137.w & 16u))
        {
            const float v4209 = exp2(mul0(asfloat(r243.y), v3977));
            float p4223;
            [branch]
            if (asfloat(r248.y) < v4209)
            {
                const uint r270 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 160u));
                p4223 = select(r270 == 0u, v4209, 1.0f);
            }
            else
            {
                p4223 = 0.0f;
            }
            const uint v4225 = r137.w & 1024u;
            const bool v4226 = 0u == v4225;
            float p4391;
            float p4392;
            float p4393;
            float p4394;
            [branch]
            if (v4021)
            {
                float p4268;
                float p4269;
                float p4270;
                float p4271;
                [branch]
                if (v4226)
                {
                    p4268 = 0.0f;
                    p4269 = 0.0f;
                    p4270 = 0.0f;
                    p4271 = 0.0f;
                }
                else
                {
                    const uint r272 = buf_a42.Load(raw_off(buf_a42_at, v3915 + 32u));
                    const float v4246 = 0.003921569f * ((float)(r272 & 255u));
                    const float v4248 = 0.003921569f * ((float)((r272 >> 8u) & 255u));
                    const float v4250 = 0.003921569f * ((float)((r272 >> 16u) & 255u));
                    const bool v4262 = select(or(or(0.0f < v4250, 0.0f > v4250), or(0.0f < v4248, 0.0f > v4248)), true, or(0.0f < v4246, 0.0f > v4246));
                    p4268 = select(v4262, v4250, 0.0f);
                    p4269 = select(v4262, v4248, 0.0f);
                    p4270 = select(v4262, v4246, 0.0f);
                    p4271 = select(v4262, 1.0f, 0.0f);
                }
                const uint r274 = buf_a42.Load(raw_off(buf_a42_at, ((1u + v3909) * 76u) + 32u));
                const uint r276 = buf_a42.Load(raw_off(buf_a42_at, ((2u + v3909) * 76u) + 32u));
                const float v4320 = 0.003921569f * ((float)((r274 >> 8u) & 255u));
                const float v4322 = 0.003921569f * ((float)(r274 & 255u));
                const float v4327 = 0.003921569f * ((float)((r274 >> 16u) & 255u));
                const float v4329 = 0.003921569f * ((float)(r276 & 255u));
                const float v4331 = 0.003921569f * ((float)((r276 >> 8u) & 255u));
                const float v4339 = 0.003921569f * ((float)((r276 >> 16u) & 255u));
                const bool v4359 = select(or(or(0.0f < v4327, 0.0f > v4327), or(0.0f < v4320, 0.0f > v4320)), true, or(0.0f < v4322, 0.0f > v4322));
                const bool v4369 = select(or(or(0.0f < v4339, 0.0f > v4339), or(0.0f < v4331, 0.0f > v4331)), true, or(0.0f < v4329, 0.0f > v4329));
                p4391 = mad(select(v4369, v4339, 0.0f), v4022, mad(select(v4359, v4327, 0.0f), v4023, p4268 * v4020));
                p4392 = mad(select(v4369, v4331, 0.0f), v4022, mad(select(v4359, v4320, 0.0f), v4023, p4269 * v4020));
                p4393 = mad(select(v4369, v4329, 0.0f), v4022, mad(select(v4359, v4322, 0.0f), v4023, p4270 * v4020));
                p4394 = mad(select(v4369, 1.0f, 0.0f), v4022, mad(select(v4359, 1.0f, 0.0f), v4023, p4271 * v4020));
            }
            else
            {
                p4391 = asfloat(v4225);
                p4392 = v4177;
                p4393 = 0.0f;
                p4394 = p4171;
            }
            float p4436;
            float p4437;
            float p4438;
            float p4439;
            [branch]
            if (v4021)
            {
                p4436 = p4391;
                p4437 = p4392;
                p4438 = p4393;
                p4439 = p4394;
            }
            else
            {
                [branch]
                if (v4226)
                {
                    p4436 = 0.0f;
                    p4437 = 0.0f;
                    p4438 = 0.0f;
                    p4439 = 0.0f;
                }
                else
                {
                    const uint r278 = buf_a42.Load(raw_off(buf_a42_at, v3915 + 32u));
                    const float v4414 = 0.003921569f * ((float)(r278 & 255u));
                    const float v4416 = 0.003921569f * ((float)((r278 >> 8u) & 255u));
                    const float v4418 = 0.003921569f * ((float)((r278 >> 16u) & 255u));
                    const bool v4430 = select(or(or(0.0f < v4418, 0.0f > v4418), or(0.0f < v4416, 0.0f > v4416)), true, or(0.0f < v4414, 0.0f > v4414));
                    p4436 = select(v4430, v4418, 0.0f);
                    p4437 = select(v4430, v4416, 0.0f);
                    p4438 = select(v4430, v4414, 0.0f);
                    p4439 = select(v4430, 1.0f, 0.0f);
                }
            }
            p4466 = mul0(p4439, p4223);
            p4467 = asuint(mul0(p4436, p4223));
            p4468 = asuint(mul0(p4437, p4223));
            p4469 = asuint(mul0(p4438, p4223));
        }
        else
        {
            p4466 = 0.0f;
            p4467 = 0u;
            p4468 = 0u;
            p4469 = 0u;
        }
        const float v4480 = (float)(r255.y & 255u);
        const float v4483 = (float)((r255.y >> 8u) & 255u);
        const float v4486 = (float)((r255.y >> 16u) & 255u);
        float p4545;
        float p4546;
        float p4547;
        [branch]
        if (v4021)
        {
            r280 = buf_a42.Load3(raw_off(buf_a42_at, ((1u + v3909) * 76u) + 60u));
            r286 = buf_a42.Load3(raw_off(buf_a42_at, ((2u + v3909) * 76u) + 60u));
            p4545 = mad((float)(r286.y & 255u), v4022, mad((float)(r280.y & 255u), v4023, v4480 * v4020));
            p4546 = mad((float)((r286.y >> 8u) & 255u), v4022, mad((float)((r280.y >> 8u) & 255u), v4023, mul0(v4483, v4020)));
            p4547 = mad((float)((r286.y >> 16u) & 255u), v4022, mad((float)((r280.y >> 16u) & 255u), v4023, mul0(v4486, v4020)));
        }
        else
        {
            p4545 = v4480;
            p4546 = v4483;
            p4547 = v4486;
        }
        const float v4568 = exp2(mul0(asfloat(r243.z), v3977));
        float p4582;
        [branch]
        if (asfloat(r248.z) < v4568)
        {
            const uint r298 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 164u));
            p4582 = select(r298 == 0u, v4568, 1.0f);
        }
        else
        {
            p4582 = 0.0f;
        }
        const float v4593 = (float)(r255.y >> 24u);
        float p4626;
        if (v4021)
        {
            p4626 = mad((float)(r286.y >> 24u), v4022, mad((float)(r280.y >> 24u), v4023, v4593 * v4020));
        }
        else
        {
            p4626 = v4593;
        }
        const float v4632 = exp2(mul0(asfloat(r243.w), v3977));
        float p4652;
        [branch]
        if (asfloat(r248.w) < v4632)
        {
            const uint r300 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 168u));
            p4652 = select(r300 == 0u, v4632, 1.0f);
        }
        else
        {
            p4652 = 0.0f;
        }
        const float v4664 = (float)((r255.z >> 16u) & 255u);
        float p4699;
        if (v4021)
        {
            p4699 = mad((float)((r286.z >> 16u) & 255u), v4022, mad((float)((r280.z >> 16u) & 255u), v4023, mul0(v4664, v4020)));
        }
        else
        {
            p4699 = v4664;
        }
        const float v4724 = 0.003921569f * ((float)(r238.w >> 24u));
        const float v4726 = 0.003921569f * ((float)((r238.w >> 16u) & 255u));
        const bool v4728 = 0u == (r255.x & 0x1000000u);
        const float v4730 = (float)(r238.w & 255u);
        const float v4733 = (float)((r238.w >> 8u) & 255u);
        float p4887;
        float p4890;
        [branch]
        if (v4021)
        {
            const float v4757 = 0.003921569f * ((float)((r255.x >> 16u) & 255u));
            const uint r302 = buf_a42.Load(raw_off(buf_a42_at, ((1u + v3909) * 76u) + 24u));
            const bool v4811 = 1u == ((r280.x >> 24u) & 1u);
            const float v4815 = 0.003921569f * ((float)((r280.x >> 16u) & 255u));
            const uint r304 = buf_a42.Load(raw_off(buf_a42_at, ((2u + v3909) * 76u) + 24u));
            const bool v4860 = 1u == ((r286.x >> 24u) & 1u);
            const float v4864 = 0.003921569f * ((float)((r286.x >> 16u) & 255u));
            const float v4871 = mad(select(v4860, v4864, 0.003921569f * ((float)((r304 >> 16u) & 255u))), v4022, mad(select(v4811, v4815, 0.003921569f * ((float)((r302 >> 16u) & 255u))), v4023, mul0(select(v4728, v4726, v4757), v4020)));
            const float v4872 = mad(select(v4860, v4864, 0.003921569f * ((float)(r304 >> 24u))), v4022, mad(select(v4811, v4815, 0.003921569f * ((float)(r302 >> 24u))), v4023, mul0(select(v4728, v4724, v4757), v4020)));
            const float v4873 = mad((float)(r304 & 255u), v4022, (((float)(r302 & 255u)) * v4023) + (v4730 * v4020));
            const float v4883 = 0.003921569f * (mad((float)((r304 >> 8u) & 255u), v4022, (((float)((r302 >> 8u) & 255u)) * v4023) + (v4733 * v4020)) - v4873);
            p4887 = mad(v4872 - v4871, v304.y, v4871);
            p4890 = mad(v4883, v304.x, 0.003921569f * v4873);
        }
        else
        {
            const float v4738 = 0.003921569f * ((float)((r255.x >> 16u) & 255u));
            const float v4741 = select(v4728, v4726, v4738);
            p4887 = mad(select(v4728, v4724, v4738) - v4741, v304.y, v4741);
            p4890 = 0.003921569f * mad(v4733 - v4730, v304.x, v4730);
        }
        const float v4908 = 0.003921569f * ((float)(r255.x & 255u));
        const float v4910 = 0.003921569f * ((float)((r255.x >> 8u) & 255u));
        float p4965;
        float p4966;
        if (v4021)
        {
            p4965 = mad(0.003921569f, mad((float)((r286.x >> 8u) & 255u), v4022, ((float)((r280.x >> 8u) & 255u)) * v4023), v4910 * v4020);
            p4966 = mad(0.003921569f, mad((float)(r286.x & 255u), v4022, mul0((float)(r280.x & 255u), v4023)), mul0(v4908, v4020));
        }
        else
        {
            p4965 = v4910;
            p4966 = v4908;
        }
        const uint2 r292 = layerBuf.Load2(raw_off(layerBuf_at, v1287 + 116u));
        const float v5061 = exp2(mul0(asfloat(r292.x), v3977));
        const uint2 r295 = layerBuf.Load2(raw_off(layerBuf_at, v1287 + 144u));
        float p5284;
        [branch]
        if (asfloat(r295.x) < v5061)
        {
            const uint r310 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 172u));
            p5284 = select(r310 == 0u, v5061, 1.0f);
        }
        else
        {
            p5284 = 0.0f;
        }
        const float v5298 = mul0(0.003921569f * p5284, (float)(r255.w & 255u));
        const float v3992 = select(select(or(or(0.0f < v3978, 0.0f > v3978), or(0.0f < v3970, 0.0f > v3970)), true, or(0.0f < v3960, 0.0f > v3960)), 0.0f, 1.0f);
        const float v4184 = mad(v3946.z - p4174, v3992, p4174);
        const float v4191 = mad(asfloat(r148.x), v297.z - v4184, v4184);
        const float v4183 = mad(v3946.y - p4172, v3992, p4172);
        const float v4190 = mad(asfloat(r148.x), v297.y - v4183, v4183);
        const float v4182 = mad(v4177, v3992, p4173);
        const float v4189 = mad(asfloat(r148.x), v297.x - v4182, v4182);
        float p5376;
        float p5377;
        float p5378;
        float p5379;
        uint p5380;
        float p5381;
        float p5382;
        float p5383;
        [branch]
        if (0.01f < v5298)
        {
            const uint r312 = buf_a42.Load(raw_off(buf_a42_at, v3915 + 32u));
            const float v5311 = sqrt(v4189);
            const float v5319 = sqrt(v4190);
            const float v5320 = select(0u != (r137.w & 16u), 1.0f, 0.0f);
            const float v5321 = 0.003921569f * ((float)((r255.w >> 8u) & 255u));
            const float v5322 = sqrt(v4191);
            p5376 = mul0(mad(v5320, mad(0.003921569f, (float)((r312 >> 16u) & 255u), -v5322), v5322), v5298);
            p5377 = mul0(mad(v5320, mad(0.003921569f, (float)((r312 >> 8u) & 255u), -v5319), v5319), v5298);
            p5378 = mul0(mad(v5320, mad(0.003921569f, (float)(r312 & 255u), -v5311), v5311), v5298);
            p5379 = mad(0.007843138f, (float)((r255.w >> 16u) & 255u), -1.0f);
            p5380 = 8u;
            p5381 = mul0(v5321, v4190);
            p5382 = mul0(v5321, v4189);
            p5383 = mul0(v5321, v4191);
        }
        else
        {
            p5376 = 0.0f;
            p5377 = 0.0f;
            p5378 = 0.0f;
            p5379 = asfloat(r10.x);
            p5380 = 0u;
            p5381 = v4190;
            p5382 = v4189;
            p5383 = v4191;
        }
        const float v5390 = exp2(mul0(asfloat(r292.y), log2(p3525)));
        float p5404;
        [branch]
        if (asfloat(r295.y) < v5390)
        {
            const uint r314 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 176u));
            p5404 = select(r314 == 0u, v5390, 1.0f);
        }
        else
        {
            p5404 = 0.0f;
        }
        const float v4638 = mul0(0.003921569f * p4626, p4582);
        float p5455;
        uint p5456;
        if (1u == ((r137.w >> 13u) & 1u))
        {
            p5455 = mad(mul0(0.003921569f, p3525), (float)(r255.y >> 24u), v4638);
            p5456 = v483;
        }
        else
        {
            p5455 = v4638;
            p5456 = 0u;
        }
        const uint r306 = buf_a42.Load(raw_off(buf_a42_at, ((2u + v3909) * 76u) + 12u));
        const uint r308 = buf_a42.Load(raw_off(buf_a42_at, ((1u + v3909) * 76u) + 12u));
        const float v5228 = f16tof32(r308 >> 16u);
        const float v5238 = select((asuint(v5228) & 0x7fffffffu) == 0u, 0.0f, max(0.0f, v5228));
        const float v5126 = f16tof32(0u);
        const uint v4996 = asuint(v3578 * v3578) & 0x7fffffffu;
        const uint v5002 = ((v4996 + 0xc8000fffu) + (((v4996 - 0x38000000u) >> 13u) & 1u)) >> 13u;
        const uint v5016 = select(v4996 > 0x7f800000u, ((v4996 >> 13u) & 1023u) | 0x7e00u, select(v4996 < 0x38800000u, (uint)round(asfloat(v4996 + 0xc000000u)), select(v5002 >= 0x7c00u, 0x7c00u, v5002))) | ((asuint(v3578 * v3578) >> 16u) & 0x8000u);
        const float v5030 = q16(i.tc3.x);
        const uint v5037 = asuint(mad(v5030, v5030, f16tof32(v5016))) & 0x7fffffffu;
        const uint v5043 = ((v5037 + 0xc8000fffu) + (((v5037 - 0x38000000u) >> 13u) & 1u)) >> 13u;
        const uint v5057 = select(v5037 > 0x7f800000u, ((v5037 >> 13u) & 1023u) | 0x7e00u, select(v5037 < 0x38800000u, (uint)round(asfloat(v5037 + 0xc000000u)), select(v5043 >= 0x7c00u, 0x7c00u, v5043))) | ((asuint(mad(v5030, v5030, f16tof32(v5016))) >> 16u) & 0x8000u);
        const float v5063 = q16(i.tc3.z);
        const uint v5070 = asuint(mad(v5063, v5063, f16tof32(v5057))) & 0x7fffffffu;
        const uint v5076 = ((v5070 + 0xc8000fffu) + (((v5070 - 0x38000000u) >> 13u) & 1u)) >> 13u;
        const uint v5090 = select(v5070 > 0x7f800000u, ((v5070 >> 13u) & 1023u) | 0x7e00u, select(v5070 < 0x38800000u, (uint)round(asfloat(v5070 + 0xc000000u)), select(v5076 >= 0x7c00u, 0x7c00u, v5076))) | ((asuint(mad(v5063, v5063, f16tof32(v5057))) >> 16u) & 0x8000u);
        const uint v5100 = asuint(rsqrt(f16tof32(v5090))) & 0x7fffffffu;
        const uint v5106 = ((v5100 + 0xc8000fffu) + (((v5100 - 0x38000000u) >> 13u) & 1u)) >> 13u;
        const uint v5120 = select(v5100 > 0x7f800000u, ((v5100 >> 13u) & 1023u) | 0x7e00u, select(v5100 < 0x38800000u, (uint)round(asfloat(v5100 + 0xc000000u)), select(v5106 >= 0x7c00u, 0x7c00u, v5106))) | ((asuint(rsqrt(f16tof32(v5090))) >> 16u) & 0x8000u);
        const float v5125 = f16tof32(v5120);
        const uint v5187 = asuint(mad(v5125, v5063, v5126)) & 0x7fffffffu;
        const uint v5193 = ((v5187 + 0xc8000fffu) + (((v5187 - 0x38000000u) >> 13u) & 1u)) >> 13u;
        const uint v5207 = select(v5187 > 0x7f800000u, ((v5187 >> 13u) & 1023u) | 0x7e00u, select(v5187 < 0x38800000u, (uint)round(asfloat(v5187 + 0xc000000u)), select(v5193 >= 0x7c00u, 0x7c00u, v5193))) | ((asuint(mad(v5125, v5063, v5126)) >> 16u) & 0x8000u);
        const uint v5159 = asuint(mad(v5125, v5030, v5126)) & 0x7fffffffu;
        const uint v5165 = ((v5159 + 0xc8000fffu) + (((v5159 - 0x38000000u) >> 13u) & 1u)) >> 13u;
        const uint v5179 = select(v5159 > 0x7f800000u, ((v5159 >> 13u) & 1023u) | 0x7e00u, select(v5159 < 0x38800000u, (uint)round(asfloat(v5159 + 0xc000000u)), select(v5165 >= 0x7c00u, 0x7c00u, v5165))) | ((asuint(mad(v5125, v5030, v5126)) >> 16u) & 0x8000u);
        const uint v5131 = asuint(mad(v5125, v3578, v5126)) & 0x7fffffffu;
        const uint v5137 = ((v5131 + 0xc8000fffu) + (((v5131 - 0x38000000u) >> 13u) & 1u)) >> 13u;
        const uint v5151 = select(v5131 > 0x7f800000u, ((v5131 >> 13u) & 1023u) | 0x7e00u, select(v5131 < 0x38800000u, (uint)round(asfloat(v5131 + 0xc000000u)), select(v5137 >= 0x7c00u, 0x7c00u, v5137))) | ((asuint(mad(v5125, v3578, v5126)) >> 16u) & 0x8000u);
        const float v5221 = max(0.0001f, abs(mad(q16(i.tc4.z), f16tof32(v5207), mad(q16(i.tc4.x), f16tof32(v5179), mad(q16(i.tc4.y), f16tof32(v5151), 0.0f)))));
        const float v5255 = mad(abs(f16tof32(r306)), minz(f16tof32(r306 >> 16u), mul0(select(0.0f < f16tof32(r306), rcp(v5221), v5221), v5238)) - v5238, v5238);
        const float v5263 = (-1.442695f) * select((asuint(v5255) & 0x7fffffffu) == 0u, 0.0f, max(0.0f, v5255));
        const float v5483 = mul0(p3530, p3525);
        const uint v5424 = r255.z >> 24u;
        p5500 = p4168;
        p5501 = p4169;
        p5502 = mad(0.003921569f * p4699, p4652, p3512);
        p5503 = p4170;
        p5504 = mad(p4887, p3525, p3817);
        p5505 = mad(p3525, p4890, p3818);
        p5506 = select(0u != v5424, v3966, 0.0f);
        p5507 = p5455;
        p5508 = p5376;
        p5509 = (r255.x >> 27u) & 1u;
        p5510 = p5377;
        p5511 = 0.5f * ((-1.0f) + mad(mad(0.011764707f, (float)(r255.z & 255u), -1.0f), p5404, 1.0f));
        p5512 = p5378;
        p5513 = mul0(0.011764707f * p5404, (float)((r255.z >> 8u) & 255u));
        p5514 = v5424;
        p5515 = mad(p4966, p3525, p3820);
        p5516 = p4466;
        p5517 = p4467;
        p5518 = p4468;
        p5519 = p4469;
        p5520 = mul0(p4965, p3525);
        p5521 = mad((-1.0f) + exp2(mad(v5263, f16tof32(r308), 0.0f)), p3525, 1.0f);
        p5522 = mad((-1.0f) + exp2(mad(v5263, f16tof32(r238.x >> 16u), 0.0f)), p3525, 1.0f);
        p5523 = mad((-1.0f) + exp2(mad(v5263, f16tof32(r238.x), 0.0f)), p3525, 1.0f);
        p5524 = p5379;
        p5525 = p5380;
        p5526 = mad(v5483, p5383, p3821);
        p5527 = mad(v5483, p5382, p3822);
        p5528 = mad(v5483, p5381, p3823);
        p5529 = 0.003921569f * p4547;
        p5530 = 0.003921569f * p4545;
        p5531 = 0.003921569f * p4546;
        p5532 = mad(v3992, p3525, p3709);
        p5533 = p5456;
    }
    else
    {
        p5500 = p3510;
        p5501 = p3511;
        p5502 = p3512;
        p5503 = p3513;
        p5504 = p3817;
        p5505 = p3818;
        p5506 = 0.0f;
        p5507 = 0.0f;
        p5508 = 0.0f;
        p5509 = 0u;
        p5510 = 0.0f;
        p5511 = 0.0f;
        p5512 = 0.0f;
        p5513 = 0.0f;
        p5514 = 0u;
        p5515 = p3820;
        p5516 = 0.0f;
        p5517 = 0u;
        p5518 = 0u;
        p5519 = 0u;
        p5520 = 0.0f;
        p5521 = 1.0f;
        p5522 = 1.0f;
        p5523 = 1.0f;
        p5524 = asfloat(r10.x);
        p5525 = 0u;
        p5526 = p3821;
        p5527 = p3822;
        p5528 = p3823;
        p5529 = 0.0f;
        p5530 = 0.0f;
        p5531 = 0.0f;
        p5532 = p3709;
        p5533 = 0u;
    }
    float p5781;
    float p5782;
    float p5783;
    float p5784;
    [branch]
    if ((r8 & 64u) != 0u)
    {
        p5781 = 0.0f;
        p5782 = 0.0f;
        p5783 = 0.0f;
        p5784 = 0.0f;
    }
    else
    {
        const uint r322 = buf_a85.Load(raw_off(buf_a85_at, v1309 + 60u));
        const uint2 r316 = buf_a85.Load2(raw_off(buf_a85_at, v1309));
        const uint r327 = buf_a85.Load(raw_off(buf_a85_at, v1309 + 92u));
        const uint2 r324 = layerBuf.Load2(raw_off(layerBuf_at, v1287 + 76u));
        const float v5609 = q16(i.col0.w);
        const float v5616 = mul0(asfloat(r151), 0.19607845f * ((float)(r327 >> 24u)));
        const uint r35 = matBuf.Load(raw_off(matBuf_at, ud[3].z + 84u));
        Texture2D<float4> tx5636 = ResourceDescriptorHeap[title_slot(r35)];
        const float4 v5636 = tx5636.Sample(samp67, float2(mad(v5616, i.tc0.z, asfloat(r324.x)), mad(v5616, i.tc0.w, asfloat(r324.y))));
        const uint2 r319 = layerBuf.Load2(raw_off(layerBuf_at, v1287 + 44u));
        const float v5658 = -asfloat(r319.x);
        const float v5677 = saturate(mul0(asfloat(r319.y), mad(v5658, 1.0f - v5636.y, 1.0f)));
        const float v5693 = saturate(mul0(0.003921569f * mad((float)(r316.y & 255u), v5609, (float)((r316.y >> 8u) & 255u)), v5677));
        const float v5703 = mul0(0.003921569f * saturate(mul0(asfloat(r319.y), mad(v5658, 1.0f - v5636.z, 1.0f))), (float)((r327 >> 16u) & 255u));
        const float v5709 = mul0(0.003921569f * saturate(mul0(asfloat(r319.y), mad(v5658, 1.0f - v5636.x, 1.0f))), (float)((r327 >> 8u) & 255u));
        const float v5736 = mad(mad(0.007843138f, (float)((r322 >> 8u) & 255u), -1.0f), v5709, mul0(0.003921569f * mad((float)(r316.x & 255u), v5609, (float)((r316.x >> 8u) & 255u)), v5677));
        const float v5742 = (select(1u == ((r137.w >> 22u) & 1u), v5703, 0.0f) + select(1u == ((r137.w >> 19u) & 1u), v5709, 0.0f)) + select(1u == ((r137.w >> 25u) & 1u), v5693, 0.0f);
        const float v5745 = (select(1u == ((r137.w >> 21u) & 1u), v5703, 0.0f) + select(1u == ((r137.w >> 18u) & 1u), v5709, 0.0f)) + select(1u == ((r137.w >> 24u) & 1u), v5693, 0.0f);
        const float v5764 = (select(1u == ((r137.w >> 23u) & 1u), v5703, 0.0f) + select(1u == ((r137.w >> 20u) & 1u), v5709, 0.0f)) + select(1u == ((r137.w >> 26u) & 1u), v5693, 0.0f);
        p5781 = min(1.0f, max(-1.0f, mad(mad(0.007843138f, (float)(r322 >> 24u), -1.0f), v5703, v5736)));
        p5782 = (0.039215688f * saturate(v5742)) * ((float)((r322 >> 16u) & 255u));
        p5783 = saturate(v5764);
        p5784 = (0.039215688f * saturate(v5745)) * ((float)(r322 & 255u));
    }
    const float v5793 = maxz(p5528, p5526);
    const float v5797 = minz(p5528, p5526);
    const float v5815 = minz(p5527, v5793);
    const float v5820 = maxz(p5527, v5793);
    const float v5835 = v5820 - minz(v5815, v5797);
    const uint v5850 = (v1304 << 1u) + v1304;
    const float v5868 = mul0(v5835, rcp((1e-10f) + v5820));
    const float v5880 = mul0((-0.5f) + v297.y, (1.0f - p5532) * 2.0f);
    float p5999;
    float p6000;
    [branch]
    if (0.0f > v5880)
    {
        const uint r335 = buf_a42.Load(raw_off(buf_a42_at, ((2u + v5850) * 76u) + 28u));
        const uint r337 = buf_a42.Load(raw_off(buf_a42_at, (v5850 * 76u) + 28u));
        const float v5988 = mad((-0.003921569f) * mad((float)((r337 >> 16u) & 255u), p3526 + p3525, mul0((float)((r335 >> 16u) & 255u), p3524)), saturate(-v5880), 1.0f);
        p5999 = mul0(v5988, v5820);
        p6000 = mad(-v5988, 1.0f - v5868, 1.0f);
    }
    else
    {
        const uint r331 = buf_a42.Load(raw_off(buf_a42_at, ((2u + v5850) * 76u) + 28u));
        const uint r333 = buf_a42.Load(raw_off(buf_a42_at, (v5850 * 76u) + 28u));
        const float v5937 = mad((-0.003921569f) * mad((float)(r333 >> 24u), p3526 + p3525, mul0((float)(r331 >> 24u), p3524)), saturate(v5880), 1.0f);
        p5999 = mad(-v5937, 1.0f - v5820, 1.0f);
        p6000 = mul0(v5937, v5868);
    }
    const uint r329 = buf_a85.Load(raw_off(buf_a85_at, v1309 + 56u));
    const float v5873 = mul0((float)((r329 >> 16u) & 255u), p3524);
    const float v5861 = (float)(r329 & 255u);
    const float v5859 = (float)((r329 >> 8u) & 255u);
    float p6065;
    float p6066;
    [branch]
    if (or(0.0f < p5781, 0.0f > p5781))
    {
        const uint r339 = buf_a42.Load(raw_off(buf_a42_at, ((2u + v5850) * 76u) + 28u));
        const uint r341 = buf_a42.Load(raw_off(buf_a42_at, (v5850 * 76u) + 28u));
        const float v6053 = mad(-(0.003921569f * mad((float)((r339 >> 8u) & 255u), p3524, mul0((float)((r341 >> 8u) & 255u), p3525 + p3526))), mul0(0.003921569f * p5781, (v5873 + mul0(v5861, p3525)) + mul0(v5859, p3526)), 1.0f);
        p6065 = mad(-v6053, 1.0f - p5999, 1.0f);
        p6066 = mul0(v6053, p6000);
    }
    else
    {
        p6065 = p5999;
        p6066 = p6000;
    }
    const bool v5799 = p5528 < p5526;
    const float v5832 = 0.003921569f * p3525;
    const float v6068 = saturate(mad(-mul0(v5832, p5784), v5861, p5515));
    const float v6069 = saturate(mad(mul0(v5832, p5782), v5861, p5520));
    const float v6070 = saturate(mad(mul0(0.003921569f, mad(v5861, p3525, mad(v5859, p3526, v5873))), p5783, p5504));
    const float v6082 = 2.0f - abs(mad(6.0f, asfloat(asuint(mad(v5815 - v5797, rcp(mad(6.0f, v5835, 1e-10f)), select(p5527 < v5793, select(v5799, 0.6666667f, -0.33333334f), select(v5799, -1.0f, 0.0f)))) & 0x7fffffffu), -2.0f));
    const float v6085 = 2.0f - abs(mad(6.0f, asfloat(asuint(mad(v5815 - v5797, rcp(mad(6.0f, v5835, 1e-10f)), select(p5527 < v5793, select(v5799, 0.6666667f, -0.33333334f), select(v5799, -1.0f, 0.0f)))) & 0x7fffffffu), -4.0f));
    const float v6088 = abs(mad(asfloat(asuint(mad(v5815 - v5797, rcp(mad(6.0f, v5835, 1e-10f)), select(p5527 < v5793, select(v5799, 0.6666667f, -0.33333334f), select(v5799, -1.0f, 0.0f)))) & 0x7fffffffu), 6.0f, -3.0f)) + (-1.0f);
    const float v6102 = mul0(mad((-1.0f) + saturate(v6082), p6066, 1.0f), p6065);
    const float v6107 = mul0(mad((-1.0f) + saturate(v6085), p6066, 1.0f), p6065);
    const float v6112 = mul0(mad((-1.0f) + saturate(v6088), p6066, 1.0f), p6065);
    float p6861;
    float p6862;
    float p6863;
    float p6864;
    float p6865;
    float p6866;
    float p6867;
    float p6868;
    float p6869;
    float p6870;
    float p6871;
    float p6872;
    float p6873;
    float p6874;
    float p6875;
    float p6876;
    float p6877;
    float p6878;
    float p6879;
    float p6880;
    uint p6881;
    [branch]
    if ((r8 & 4u) != 0u)
    {
        p6861 = v312;
        p6862 = v286;
        p6863 = p2048;
        p6864 = p2049;
        p6865 = p2050;
        p6866 = p2051;
        p6867 = p2052;
        p6868 = v6070;
        p6869 = p3515;
        p6870 = p5505;
        p6871 = p5508;
        p6872 = p5510;
        p6873 = p5512;
        p6874 = v6102;
        p6875 = v6112;
        p6876 = v6107;
        p6877 = v6068;
        p6878 = v6069;
        p6879 = p5524;
        p6880 = p3525;
        p6881 = p5525;
    }
    else
    {
        float p6532;
        float p6533;
        float p6534;
        float p6535;
        float p6536;
        float p6537;
        float p6538;
        float p6539;
        float p6540;
        float p6541;
        float p6542;
        float p6543;
        float p6544;
        float p6545;
        float p6546;
        float p6547;
        [branch]
        if (0.0f < (p3523 + asfloat(p1172)))
        {
            const uint r358 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 480u));
            const uint3 r379 = layerBuf.Load3(raw_off(layerBuf_at, v1287 + 712u));
            const uint4 r382 = layerBuf.Load4(raw_off(layerBuf_at, v1287 + 748u));
            const uint4 r363 = layerBuf.Load4(raw_off(layerBuf_at, v1287 + 592u));
            const uint4 r351 = layerBuf.Load4(raw_off(layerBuf_at, v1287 + 324u));
            const uint4 r371 = layerBuf.Load4(raw_off(layerBuf_at, v1287 + 660u));
            const uint2 r376 = layerBuf.Load2(raw_off(layerBuf_at, v1287 + 692u));
            const uint r390 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 872u));
            const uint2 r387 = layerBuf.Load2(raw_off(layerBuf_at, v1287 + 764u));
            const uint r356 = cbMat.Load(cb_off(cbMat_at, 340u));
            const float v6188 = maxz(p3523, asfloat(p1172));
            const float v6194 = mul0(asfloat(r151), asfloat(r358));
            const uint4 r368 = layerBuf.Load4(raw_off(layerBuf_at, v1287 + 620u));
            const uint3 r347 = layerBuf.Load3(raw_off(layerBuf_at, v1287 + 240u));
            const uint r343 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 40u));
            const uint r345 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 200u));
            const float v6214 = mul0(v6194, i.tc0.z);
            const float v6215 = (float)r379.x;
            const float v6219 = mul0(v6194, i.tc0.w);
            const uint2 r360 = layerBuf.Load2(raw_off(layerBuf_at, v1287 + 556u));
            const bool v6228 = asfloat(r356) >= 0.0f;
            Texture2DArray<float4> tx6235 = ResourceDescriptorHeap[title_slot(r16.x)];
            const float4 v6235 = tx6235.Sample(samp75, float3(v6214, v6219, v6215));
            Texture2DArray<float4> tx6243 = ResourceDescriptorHeap[title_slot(r5.w)];
            const float4 v6243 = tx6243.Sample(samp75, float3(v6214, v6219, round(trunc(select(v6228, asfloat(r356), v6215)))));
            const float v6256 = saturate(mul0(v6188 - asfloat(r390), rcp(1.0f - asfloat(r390))));
            const float v6257 = v6256 * v6256;
            const float v6258 = mad(v6256, -2.0f, 3.0f);
            const float v6270 = saturate(mad(-mul0(asfloat(r343), v6257), v6258, v6068));
            const float v6273 = saturate(mad(mul0(asfloat(r345), v6257), v6258, v6069));
            const float v6286 = saturate(mul0(mad(q16(i.col1.x), 1.0f, -(asfloat(r382.y) - asfloat(r382.z))), rcp(asfloat(r382.z))));
            const float v6293 = saturate(mul0(v6188 - asfloat(r376.x), rcp(asfloat(r376.y) - asfloat(r376.x))));
            const float v6318 = mul0((v6286 * v6286) * mad(v6286, -2.0f, 3.0f), max(asfloat(r382.x), mul0(asfloat(r368.x), asfloat(p1172))));
            const float v6325 = mul0(v6293 * v6293, mad(v6293, -2.0f, 3.0f));
            const float v6327 = mad(-asfloat(r382.w), v6318, 1.0f);
            const float v6330 = mad(mad(v6327, asfloat(r347.x), -v6112), v6325, v6112);
            const float v6336 = mad(mad(v6327, asfloat(r347.y), -v6102), v6325, v6102);
            const float v6338 = mad(mad(v6327, asfloat(r347.z), -v6107), v6325, v6107);
            const float v6349 = saturate(mul0(v6188 - asfloat(r371.x), rcp(asfloat(r371.y) - asfloat(r371.x))));
            const float v6355 = mul0((-0.5f) + v6235.z, asfloat(r363.x) + asfloat(r363.x));
            const float v6366 = mad(mul0(v6349 * v6349, mad(asfloat(r351.w) - asfloat(r351.z), v6355, asfloat(r351.z) - p5505)), mad(v6349, -2.0f, 3.0f), p5505);
            const float v6368 = mad(asfloat(r351.y) - asfloat(r351.x), v6355, asfloat(r351.x));
            const float v6382 = saturate(mul0(v6188 - asfloat(r371.z), rcp(asfloat(r371.w) - asfloat(r371.z))));
            const float v6390 = mad(mul0(v6382 * v6382, mad(v6318, mad(asfloat(r387.y) - asfloat(r387.x), v6355, asfloat(r387.x) - v6368), v6368 - v6070)), mad(v6382, -2.0f, 3.0f), v6070);
            const float v6393 = asfloat(p1172) - asfloat(r360.x);
            const float v6394 = rcp(asfloat(r360.y) - asfloat(r360.x));
            const float v6400 = saturate(mul0(v6393, v6394));
            const float v6407 = saturate(mul0(-v6393, v6394) + 1.0f);
            const float v6411 = mad(-v6400, p2052, p2052);
            const float v6417 = mul0(v6407, v286);
            const float v6422 = mul0(v6407, v312);
            const float v6427 = mul0(v6407, p2050);
            const float v6433 = mul0(v6407, p2051);
            const float v6449 = saturate(mul0(v6188 - asfloat(r363.z), rcp(asfloat(r363.w) - asfloat(r363.z))));
            const float v6455 = mad(mad(mul0(asfloat(r363.y), mad(v6243.x, 2.0f, -1.0f)), v6449, -p2048), v6188, p2048);
            const float v6457 = mad(v6400, 1.0f - p3515, p3515);
            const float v6458 = mad(mad(mul0(asfloat(r363.y), mad(v6243.y, 2.0f, -1.0f)), v6449, -p2049), v6188, p2049);
            const float v6462 = mul0(1.0f - v6188, p3525);
            [branch]
            if (0.0f < asfloat(p1172))
            {
                const uint r395 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 728u));
                const float v6480 = mul0(asfloat(r151), asfloat(r395));
                const uint2 r392 = layerBuf.Load2(raw_off(layerBuf_at, v1287 + 636u));
                Texture2DArray<float4> tx6502 = ResourceDescriptorHeap[title_slot(r5.w)];
                const float4 v6502 = tx6502.Sample(samp75, float3(mul0(v6480, i.tc0.z), mul0(v6480, i.tc0.w), round(trunc(select(v6228, asfloat(r356), (float)r379.z)))));
                const float v6513 = saturate(mul0(asfloat(p1172) - asfloat(r392.x), rcp(asfloat(r392.y) - asfloat(r392.x))));
                const float v6520 = mul0(asfloat(r368.w), mad(v6502.x, 2.0f, -1.0f));
                const float v6524 = mul0(asfloat(r368.w), mad(v6502.y, 2.0f, -1.0f));
                p6532 = mad(v6524, v6513, v6422);
                p6533 = mad(v6520, v6513, v6417);
                p6534 = v6455;
                p6535 = v6458;
                p6536 = mad(v6520, v6513, v6427);
                p6537 = mad(v6524, v6513, v6433);
                p6538 = v6411;
                p6539 = v6390;
                p6540 = v6457;
                p6541 = v6366;
                p6542 = v6336;
                p6543 = v6330;
                p6544 = v6338;
                p6545 = v6270;
                p6546 = v6273;
                p6547 = v6462;
            }
            else
            {
                p6532 = v6422;
                p6533 = v6417;
                p6534 = v6455;
                p6535 = v6458;
                p6536 = v6427;
                p6537 = v6433;
                p6538 = v6411;
                p6539 = v6390;
                p6540 = v6457;
                p6541 = v6366;
                p6542 = v6336;
                p6543 = v6330;
                p6544 = v6338;
                p6545 = v6270;
                p6546 = v6273;
                p6547 = v6462;
            }
        }
        else
        {
            p6532 = v312;
            p6533 = v286;
            p6534 = p2048;
            p6535 = p2049;
            p6536 = p2050;
            p6537 = p2051;
            p6538 = p2052;
            p6539 = v6070;
            p6540 = p3515;
            p6541 = p5505;
            p6542 = v6102;
            p6543 = v6112;
            p6544 = v6107;
            p6545 = v6068;
            p6546 = v6069;
            p6547 = p3525;
        }
        const uint4 r397 = layerBuf.Load4(raw_off(layerBuf_at, v1287 + 272u));
        const float v6561 = saturate(asfloat(r397.w));
        [branch]
        if (0.0f >= v6561)
        {
            p6861 = p6532;
            p6862 = p6533;
            p6863 = p6534;
            p6864 = p6535;
            p6865 = p6536;
            p6866 = p6537;
            p6867 = p6538;
            p6868 = p6539;
            p6869 = p6540;
            p6870 = p6541;
            p6871 = p5508;
            p6872 = p5510;
            p6873 = p5512;
            p6874 = p6542;
            p6875 = p6543;
            p6876 = p6544;
            p6877 = p6545;
            p6878 = p6546;
            p6879 = p5524;
            p6880 = p6547;
            p6881 = p5525;
        }
        else
        {
            const uint r402 = buf_a14.Load(raw_off(buf_a14_at, (v503 << 5u) + 24u));
            uint p6589;
            if ((r402 & 0x20000u) == 0u)
            {
                p6589 = 0u;
            }
            else
            {
                p6589 = select(1u == ((r137.w >> 3u) & 1u), 0xffffffffu, 0u);
            }
            float p6847;
            float p6848;
            float p6849;
            float p6850;
            float p6851;
            float p6852;
            float p6853;
            float p6854;
            float p6855;
            float p6856;
            float p6857;
            float p6858;
            uint p6859;
            [branch]
            if (0xffffffffu == p6589)
            {
                const uint4 r404 = layerBuf.Load4(raw_off(layerBuf_at, v1287 + 288u));
                const float v6601 = i.tc10.y - asfloat(r404.y);
                const float v6602 = i.tc10.x - asfloat(r404.x);
                const float v6603 = i.tc10.z - asfloat(r404.z);
                const float v6619 = mul0(saturate(3.3333333f * mad(-sqrt(mad(v6603, v6603, mad(v6602, v6602, v6601 * v6601))), rcp(asfloat(r404.w)), 1.0f)), v6561);
                [branch]
                if (0.0f < v6619)
                {
                    const uint r421 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 712u));
                    const uint r413 = cbMat.Load(cb_off(cbMat_at, 340u));
                    const uint r415 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 480u));
                    const float v6654 = mul0(asfloat(r151), asfloat(r415));
                    Texture2DArray<float4> tx6671 = ResourceDescriptorHeap[title_slot(r5.w)];
                    const float4 v6671 = tx6671.Sample(samp75, float3(mul0(v6654, i.tc0.z), mul0(v6654, i.tc0.w), round(trunc(select(asfloat(r413) >= 0.0f, asfloat(r413), (float)r421)))));
                    const uint r409 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 116u));
                    const uint r411 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 144u));
                    const float v6708 = exp2(mul0(asfloat(r409), log2(v6619)));
                    float p6739;
                    [branch]
                    if (asfloat(r411) < v6708)
                    {
                        const uint r423 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 172u));
                        p6739 = select(r423 == 0u, v6708, 1.0f);
                    }
                    else
                    {
                        p6739 = 0.0f;
                    }
                    const float v6740 = saturate(p6547 - v6619);
                    const uint v6746 = v5850 * 76u;
                    const uint r425 = buf_a42.Load(raw_off(buf_a42_at, v6746 + 72u));
                    const float v6766 = mul0(0.003921569f * p6739, (float)(r425 & 255u));
                    const uint3 r417 = layerBuf.Load3(raw_off(layerBuf_at, v1287 + 596u));
                    const float v6707 = saturate(mul0(v6619 - asfloat(r417.y), rcp(asfloat(r417.z) - asfloat(r417.y))));
                    const float v6725 = mad(mad(mul0(asfloat(r417.x), mad(v6671.y, 2.0f, -1.0f)), v6707, -p6535), v6619, p6535);
                    const float v6724 = mad(mad(mul0(asfloat(r417.x), mad(v6671.x, 2.0f, -1.0f)), v6707, -p6534), v6619, p6534);
                    const float v6689 = mad(asfloat(r397.y) - p6542, v6619, p6542);
                    const float v6688 = mad(asfloat(r397.x) - p6543, v6619, p6543);
                    const float v6640 = mad(v6619, 1.0f - p6539, p6539);
                    const float v6639 = mad(asfloat(r397.z) - p6544, v6619, p6544);
                    const float v6636 = mad(-v6619, p6541, p6541);
                    [branch]
                    if (0.01f < v6766)
                    {
                        const uint r427 = buf_a42.Load(raw_off(buf_a42_at, v6746 + 32u));
                        const float v6790 = sqrt(v6688);
                        const float v6794 = 0.003921569f * ((float)((r425 >> 8u) & 255u));
                        const float v6795 = sqrt(v6689);
                        const float v6804 = sqrt(v6639);
                        const float v6832 = select(1u == ((r137.w >> 4u) & 1u), 1.0f, 0.0f);
                        p6847 = v6724;
                        p6848 = v6725;
                        p6849 = v6640;
                        p6850 = v6636;
                        p6851 = mad(mad(v6832, mad(0.003921569f, (float)((r427 >> 16u) & 255u), -v6804), v6804), v6766, p5508);
                        p6852 = mad(mad(v6832, mad(0.003921569f, (float)((r427 >> 8u) & 255u), -v6795), v6795), v6766, p5510);
                        p6853 = mad(mad(v6832, mad(0.003921569f, (float)(r427 & 255u), -v6790), v6790), v6766, p5512);
                        p6854 = mul0(v6794, v6689);
                        p6855 = mul0(v6794, v6688);
                        p6856 = mul0(v6794, v6639);
                        p6857 = mad(0.007843138f, (float)((r425 >> 16u) & 255u), -1.0f);
                        p6858 = v6740;
                        p6859 = 8u;
                    }
                    else
                    {
                        p6847 = v6724;
                        p6848 = v6725;
                        p6849 = v6640;
                        p6850 = v6636;
                        p6851 = p5508;
                        p6852 = p5510;
                        p6853 = p5512;
                        p6854 = v6689;
                        p6855 = v6688;
                        p6856 = v6639;
                        p6857 = p5524;
                        p6858 = v6740;
                        p6859 = p5525;
                    }
                }
                else
                {
                    p6847 = p6534;
                    p6848 = p6535;
                    p6849 = p6539;
                    p6850 = p6541;
                    p6851 = p5508;
                    p6852 = p5510;
                    p6853 = p5512;
                    p6854 = p6542;
                    p6855 = p6543;
                    p6856 = p6544;
                    p6857 = p5524;
                    p6858 = p6547;
                    p6859 = p5525;
                }
            }
            else
            {
                p6847 = p6534;
                p6848 = p6535;
                p6849 = p6539;
                p6850 = p6541;
                p6851 = p5508;
                p6852 = p5510;
                p6853 = p5512;
                p6854 = p6542;
                p6855 = p6543;
                p6856 = p6544;
                p6857 = p5524;
                p6858 = p6547;
                p6859 = p5525;
            }
            p6861 = p6532;
            p6862 = p6533;
            p6863 = p6847;
            p6864 = p6848;
            p6865 = p6536;
            p6866 = p6537;
            p6867 = p6538;
            p6868 = p6849;
            p6869 = p6540;
            p6870 = p6850;
            p6871 = p6851;
            p6872 = p6852;
            p6873 = p6853;
            p6874 = p6854;
            p6875 = p6855;
            p6876 = p6856;
            p6877 = p6545;
            p6878 = p6546;
            p6879 = p6857;
            p6880 = p6858;
            p6881 = p6859;
        }
    }
    const uint v6882 = r8 & 1024u;
    uint p6939;
    float p6940;
    float p6941;
    uint p6942;
    [branch]
    if (v6882 != 0u)
    {
        p6939 = 0u;
        p6940 = 1.0f;
        p6941 = 0.0f;
        p6942 = p6881;
    }
    else
    {
        const bool v6886 = 0.0f < p5507;
        uint p6934;
        float p6935;
        float p6936;
        uint p6937;
        [branch]
        if (!or(0.0f < p5506, v6886))
        {
            p6934 = 0u;
            p6935 = 1.0f;
            p6936 = 0.0f;
            p6937 = p6881;
        }
        else
        {
            const uint v6894 = r153 + p5533;
            const uint r429 = buf_a42.Load(raw_off(buf_a42_at, (((v6894 << 1u) + v6894) * 76u) + 44u));
            const float v6908 = mad(asfloat(r151), f16tof32(r429), 0.0f);
            Texture2DArray<float4> tx6923 = ResourceDescriptorHeap[title_slot(r27.w)];
            const float4 v6923 = tx6923.Sample(samp75, float3(mul0(v6908, i.tc0.z), mul0(v6908, i.tc0.w), (float)(r429 >> 24u)));
            p6934 = select(v6886, 1u, 0u);
            p6935 = mad(v6923.x, 2.0f, -1.0f);
            p6936 = mad(v6923.y, 2.0f, -1.0f);
            p6937 = select(v6886, 4u | p6881, p6881);
        }
        p6939 = p6934;
        p6940 = p6935;
        p6941 = p6936;
        p6942 = p6937;
    }
    const uint tabA55 = t_tables.Load(((ud[2].x >> 5u) + 55u) << 2u);
    uint frameBuf_at;
    ByteAddressBuffer frameBuf = open_raw(tabA55, frameBuf_at);
    float p8620;
    float p8621;
    float p8622;
    uint p8623;
    [branch]
    if (!and((r8 & 128u) == 0u, 0.0f < p5530))
    {
        p8620 = p6863;
        p8621 = p6864;
        p8622 = p6868;
        p8623 = p6942;
    }
    else
    {
        const uint r431 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 96u));
        const uint r433 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 124u));
        const float v6969 = exp2(mul0(asfloat(r431), log2(p6880)));
        float p6983;
        [branch]
        if (asfloat(r433) < v6969)
        {
            const uint r435 = layerBuf.Load(raw_off(layerBuf_at, v1287 + 152u));
            p6983 = select(r435 == 0u, v6969, 1.0f);
        }
        else
        {
            p6983 = 0.0f;
        }
        const float v6986 = mad(asfloat(r151), i.tc0.w, 256.0f);
        const float v6988 = mad(asfloat(r151), i.tc0.z, 256.0f);
        const uint3 r437 = frameBuf.Load3(raw_off(frameBuf_at, 1656u));
        const uint v6996 = QuadReadLaneAt(asuint(v6986), 1u);
        const uint v6997 = QuadReadLaneAt(asuint(v6986), 0u);
        const uint v6998 = QuadReadLaneAt(asuint(v6988), 1u);
        const uint v6999 = QuadReadLaneAt(asuint(v6988), 0u);
        const uint v7001 = QuadReadLaneAt(asuint(v6986), 2u);
        const float v7008 = asfloat(v6996) - asfloat(v6997);
        const uint v7014 = QuadReadLaneAt(asuint(v6988), 2u);
        const float v7017 = rcp((float)((uint)ceil(sqrt(max(1.0f, 7698.0044f * rcp(max(0.0001f, p5531 * p5531)))))));
        const float v7026 = rcp(v7017);
        const float v7047 = max(mul0(abs(asfloat(v7014) - asfloat(v6999)) + abs(asfloat(v6998) - asfloat(v6999)), v7026), mul0(abs(asfloat(v7001) - asfloat(v6997)) + abs(v7008), v7026));
        const float v7055 = log2(max(0.0001f, mul0(asfloat(r437.x), v7047)));
        const float v7060 = select((asuint(v7055) & 0x7fffffffu) == 0u, 0.0f, max(0.0f, v7055));
        const float v7066 = (p5530 * p5530) * p5530;
        const float v7069 = p5529 * p5529;
        const bool v7071 = 0.0001f > v7060;
        float p7562;
        float p7563;
        float p7564;
        float p7565;
        float p7566;
        float p7567;
        float p7568;
        uint p7569;
        float p7570;
        float p7571;
        [branch]
        if (v7071)
        {
            const float v7073 = 1.0f / v7017;
            const uint v7076 = (asuint(v7017) & 0x7fffffu) | 0x800000u;
            const float v7091 = ((float)(int)(v7076 * ((asuint(v7073) & 0x7fffffu) | 0x800000u))) * ((asfloat(asuint(v7073) & 0x7fffffffu) * asfloat(asuint(v7017) & 0x7f800000u)) * (1.1920929e-07f));
            const uint v7094 = asuint(v7073) - ((uint)(int)round(v7091));
            const uint v7098 = (v7076 * ((v7094 & 0x7fffffu) | 0x800000u)) << 1u;
            const float v7106 = select((((asuint(v7017) >> 23u) & 255u) - 1u) <= 250u, asfloat((v7094 - select((int)v7098 > (int)v7076, 1u, 0u)) + select((int)v7098 < (int)(0u - v7076), 1u, 0u)), v7073);
            const float v7112 = mul0(v6988, v7106);
            const float v7116 = mul0(v6986, v7106);
            const float v7117 = floor(v7112);
            const float v7118 = floor(v7116);
            const float v7119 = frac(v7112);
            const float v7121 = select(v7119 >= 1.0f, 0.99999994f, v7119);
            const float v7122 = frac(v7116);
            const float v7124 = select(v7122 >= 1.0f, 0.99999994f, v7122);
            const uint v7127 = (uint)((-1.0f) + v7117);
            const uint v7128 = (uint)((-1.0f) + v7118);
            const uint v7131 = (0xc083c5u * (v7127 & 0xffffffu)) + 0x3c6ef35fu;
            const uint v7134 = (0xc083c5u * (v7128 & 0xffffffu)) + 0x3c6ef35fu;
            const uint v7136 = 0xc083c5u * (v7134 & 0xffffffu);
            const uint v7137 = v7136 + v7131;
            const uint v7140 = (0xc083c5u * (v7137 & 0xffffffu)) + v7134;
            const uint v7144 = (v7140 >> 12u) ^ v7140;
            const uint v7147 = (0xc083c5u * (v7144 & 0xffffffu)) + ((v7137 >> 12u) ^ v7137);
            const uint v7148 = v7147 & 0xffffffu;
            const uint v7150 = (0xc083c5u * v7148) + v7144;
            const float v7155 = (-1.0f) - v7121;
            const float v7159 = mad(5.9604645e-08f, (float)(v7148 ^ (v7147 >> 12u)), v7155);
            const float v7160 = (-1.0f) - v7124;
            const float v7161 = mad(5.9604645e-08f, (float)((v7150 & 0xffffffu) ^ (v7150 >> 12u)), v7160);
            const uint v7163 = (uint)v7117;
            const float v7165 = mad(v7159, v7159, v7161 * v7161);
            const uint v7169 = (0xc083c5u * (v7163 & 0xffffffu)) + 0x3c6ef35fu;
            const uint v7170 = (uint)(1.0f + v7117);
            const bool v7171 = 1.0f >= v7165;
            const uint v7172 = v7136 + v7169;
            const float v7173 = select(v7171, v7165, 1.0f);
            const uint v7176 = (0xc083c5u * (v7172 & 0xffffffu)) + v7134;
            const uint v7181 = (v7176 >> 12u) ^ v7176;
            const uint v7184 = (0xc083c5u * (v7181 & 0xffffffu)) + ((v7172 >> 12u) ^ v7172);
            const uint v7185 = v7184 & 0xffffffu;
            const uint v7187 = (0xc083c5u * v7185) + v7181;
            const float v7195 = -v7121;
            const float v7196 = mad(5.9604645e-08f, (float)(v7185 ^ (v7184 >> 12u)), v7195);
            const float v7197 = mad(5.9604645e-08f, (float)((v7187 & 0xffffffu) ^ (v7187 >> 12u)), v7160);
            const float v7199 = mad(v7196, v7196, v7197 * v7197);
            const uint v7203 = (0xc083c5u * (v7170 & 0xffffffu)) + 0x3c6ef35fu;
            const bool v7205 = v7199 <= v7173;
            const float v7206 = select(v7205, v7199, v7173);
            const uint v7207 = v7136 + v7203;
            const uint v7211 = (0xc083c5u * (v7207 & 0xffffffu)) + v7134;
            const uint v7215 = (v7211 >> 12u) ^ v7211;
            const uint v7218 = (0xc083c5u * (v7215 & 0xffffffu)) + ((v7207 >> 12u) ^ v7207);
            const uint v7219 = v7218 & 0xffffffu;
            const uint v7221 = (0xc083c5u * v7219) + v7215;
            const float v7226 = 1.0f - v7121;
            const float v7230 = mad(5.9604645e-08f, (float)(v7219 ^ (v7218 >> 12u)), v7226);
            const float v7231 = mad(5.9604645e-08f, (float)((v7221 & 0xffffffu) ^ (v7221 >> 12u)), v7160);
            const float v7233 = mad(v7230, v7230, v7231 * v7231);
            const bool v7236 = v7233 <= v7206;
            const float v7237 = select(v7236, v7233, v7206);
            const uint v7238 = (uint)v7118;
            const uint v7246 = (0xc083c5u * (v7238 & 0xffffffu)) + 0x3c6ef35fu;
            const uint v7247 = (uint)(1.0f + v7118);
            const uint v7249 = 0xc083c5u * (v7246 & 0xffffffu);
            const uint v7250 = v7249 + v7131;
            const uint v7253 = (0xc083c5u * (v7250 & 0xffffffu)) + v7246;
            const uint v7257 = (v7253 >> 12u) ^ v7253;
            const uint v7260 = (0xc083c5u * (v7257 & 0xffffffu)) + ((v7250 >> 12u) ^ v7250);
            const uint v7261 = v7260 & 0xffffffu;
            const uint v7263 = (0xc083c5u * v7261) + v7257;
            const float v7271 = mad(5.9604645e-08f, (float)(v7261 ^ (v7260 >> 12u)), v7155);
            const float v7272 = -v7124;
            const float v7273 = mad(5.9604645e-08f, (float)((v7263 & 0xffffffu) ^ (v7263 >> 12u)), v7272);
            const float v7275 = mad(v7271, v7271, v7273 * v7273);
            const bool v7278 = v7275 <= v7237;
            const float v7279 = select(v7278, v7275, v7237);
            const uint v7280 = v7249 + v7169;
            const uint v7284 = (0xc083c5u * (v7280 & 0xffffffu)) + v7246;
            const uint v7288 = (v7284 >> 12u) ^ v7284;
            const uint v7291 = (0xc083c5u * (v7288 & 0xffffffu)) + ((v7280 >> 12u) ^ v7280);
            const uint v7292 = v7291 & 0xffffffu;
            const uint v7294 = (0xc083c5u * v7292) + v7288;
            const float v7302 = mad(5.9604645e-08f, (float)(v7292 ^ (v7291 >> 12u)), v7195);
            const float v7303 = mad(5.9604645e-08f, (float)((v7294 & 0xffffffu) ^ (v7294 >> 12u)), v7272);
            const float v7305 = mad(v7302, v7302, v7303 * v7303);
            const uint v7307 = v7249 + v7203;
            const bool v7309 = v7305 <= v7279;
            const uint v7312 = (0xc083c5u * (v7307 & 0xffffffu)) + v7246;
            const float v7313 = select(v7309, v7305, v7279);
            const uint v7318 = (v7312 >> 12u) ^ v7312;
            const uint v7321 = (0xc083c5u * (v7318 & 0xffffffu)) + ((v7307 >> 12u) ^ v7307);
            const uint v7322 = v7321 & 0xffffffu;
            const uint v7324 = (0xc083c5u * v7322) + v7318;
            const float v7332 = mad(5.9604645e-08f, (float)(v7322 ^ (v7321 >> 12u)), v7226);
            const float v7333 = mad(5.9604645e-08f, (float)((v7324 & 0xffffffu) ^ (v7324 >> 12u)), v7272);
            const float v7334 = 1.0f - v7124;
            const float v7336 = mad(v7332, v7332, v7333 * v7333);
            const bool v7339 = v7336 <= v7313;
            const float v7340 = select(v7339, v7336, v7313);
            const uint v7347 = (0xc083c5u * (v7247 & 0xffffffu)) + 0x3c6ef35fu;
            const uint v7349 = 0xc083c5u * (v7347 & 0xffffffu);
            const uint v7350 = v7349 + v7131;
            const uint v7353 = (0xc083c5u * (v7350 & 0xffffffu)) + v7347;
            const uint v7357 = (v7353 >> 12u) ^ v7353;
            const uint v7360 = (0xc083c5u * (v7357 & 0xffffffu)) + ((v7350 >> 12u) ^ v7350);
            const uint v7361 = v7360 & 0xffffffu;
            const uint v7363 = (0xc083c5u * v7361) + v7357;
            const float v7371 = mad(5.9604645e-08f, (float)(v7361 ^ (v7360 >> 12u)), v7155);
            const float v7372 = mad(5.9604645e-08f, (float)((v7363 & 0xffffffu) ^ (v7363 >> 12u)), v7334);
            const float v7374 = mad(v7371, v7371, v7372 * v7372);
            const bool v7377 = v7374 <= v7340;
            const float v7378 = select(v7377, v7374, v7340);
            const uint v7379 = v7349 + v7169;
            const uint v7383 = (0xc083c5u * (v7379 & 0xffffffu)) + v7347;
            const uint v7387 = (v7383 >> 12u) ^ v7383;
            const uint v7390 = (0xc083c5u * (v7387 & 0xffffffu)) + ((v7379 >> 12u) ^ v7379);
            const uint v7391 = v7390 & 0xffffffu;
            const uint v7393 = (0xc083c5u * v7391) + v7387;
            const float v7401 = mad(5.9604645e-08f, (float)(v7391 ^ (v7390 >> 12u)), v7195);
            const float v7402 = mad(5.9604645e-08f, (float)((v7393 & 0xffffffu) ^ (v7393 >> 12u)), v7334);
            const float v7404 = mad(v7401, v7401, v7402 * v7402);
            const bool v7407 = v7404 <= v7378;
            const uint v7409 = v7349 + v7203;
            const uint v7413 = (0xc083c5u * (v7409 & 0xffffffu)) + v7347;
            const uint v7417 = (v7413 >> 12u) ^ v7413;
            const uint v7420 = (0xc083c5u * (v7417 & 0xffffffu)) + ((v7409 >> 12u) ^ v7409);
            const uint v7421 = v7420 & 0xffffffu;
            const uint v7423 = (0xc083c5u * v7421) + v7417;
            const float v7431 = mad(5.9604645e-08f, (float)(v7421 ^ (v7420 >> 12u)), v7226);
            const float v7432 = mad(5.9604645e-08f, (float)((v7423 & 0xffffffu) ^ (v7423 >> 12u)), v7334);
            const bool v7436 = mad(v7431, v7431, v7432 * v7432) <= select(v7407, v7404, v7378);
            const uint v7446 = (0xc083c5u * (select(select(or(v7436, v7407), true, v7377), v7247, select(select(or(v7339, v7309), true, v7278), v7238, select(select(or(v7236, v7205), true, v7171), v7128, 0u))) & 0xffffffu)) + 0x3c6ef35fu;
            const uint v7449 = ((v7446 & 0xffffffu) * 0x4aee8au) + ((0xc083c5u * (select(v7436, v7170, select(v7407, v7163, select(v7377, v7127, select(v7339, v7170, select(v7309, v7163, select(v7278, v7127, select(v7236, v7170, select(v7205, v7163, select(v7171, v7127, 0u))))))))) & 0xffffffu)) + 0x3c6ef35fu);
            const uint v7450 = v7449 & 0xffffffu;
            const uint v7452 = (v7450 * 0x4aee8au) + v7446;
            const uint v7456 = (v7450 * (v7452 & 0xffffffu)) + 0xba4aee8au;
            const uint v7460 = (v7452 >> 12u) ^ v7452;
            const uint v7461 = (v7456 >> 12u) ^ v7456;
            const uint v7463 = v7461 & 0xffffffu;
            const uint v7465 = ((v7460 & 0xffffffu) * v7463) + ((v7449 >> 12u) ^ v7449);
            const uint v7466 = v7465 & 0xffffffu;
            const uint v7468 = (v7466 * v7463) + v7460;
            const float v7470 = (5.9604645e-08f) * ((float)v7466);
            float p7553;
            float p7554;
            float p7555;
            float p7556;
            float p7557;
            float p7558;
            uint p7559;
            float p7560;
            [branch]
            if (v7470 < v7066)
            {
                const uint v7482 = v7468 & 0xffffffu;
                const float v7487 = (float)v7482;
                const float v7491 = (5.9604645e-08f) * v7487;
                const float v7500 = mad(asfloat(r437.y), saturate(mul0(asfloat(r437.z), v7069)), 1.0f - asfloat(r437.y));
                const float v7509 = (float)((((v7465 & 0xffffffu) * v7482) + v7461) & 0xffffffu);
                const float v7511 = mad(-v7491, v7500, 1.0f);
                const float v7518 = mad(5.9604645e-08f, v7509, -trunc((5.9604645e-08f) * v7509));
                const float v7526 = saturate(mul0(-v7511, rcp(mad(mul0(v7491, v7500), (-1.0f) + sqrt(mad(v7069, v7069, -min(0.0037408713f, (v7069 * v7069) * 0.5f))), 1.0f))) + 1.0f);
                const float v7530 = select(v7518 == 0.0f, v7518, v7518 - round(v7518));
                const float v7531 = v7530 * 6.2831855f;
                const float v7533 = abs(v7530);
                const float v7536 = sqrt(v7526);
                const float v7540 = select(v7533 == 0.5f, 0.0f, sin(v7531));
                p7553 = v7536;
                p7554 = v7540;
                p7555 = v7511;
                p7556 = v7487;
                p7557 = v7500;
                p7558 = mul0(v7540, v7536);
                p7559 = 0x3f800000u;
                p7560 = mul0(select(v7533 == 0.25f, 0.0f, cos(v7531)), v7536);
            }
            else
            {
                p7553 = v7066;
                p7554 = v7069;
                p7555 = asfloat(v7465);
                p7556 = v7470;
                p7557 = asfloat(v7460);
                p7558 = 0.0f;
                p7559 = 0u;
                p7560 = 0.0f;
            }
            p7562 = p7553;
            p7563 = p7554;
            p7564 = p7555;
            p7565 = asfloat(v7468);
            p7566 = p7556;
            p7567 = p7557;
            p7568 = p7558;
            p7569 = p7559;
            p7570 = p7560;
            p7571 = asfloat(v7163);
        }
        else
        {
            p7562 = v7066;
            p7563 = v7069;
            p7564 = v6986;
            p7565 = v6988;
            p7566 = v7017;
            p7567 = v7060;
            p7568 = v7008;
            p7569 = v7001;
            p7570 = asfloat(v6997);
            p7571 = p5529;
        }
        float p8606;
        float p8607;
        uint p8608;
        float p8609;
        [branch]
        if (v7071)
        {
            p8606 = p6868;
            p8607 = p7568;
            p8608 = p7569;
            p8609 = p7570;
        }
        else
        {
            const float v7575 = exp2(-p7567);
            const float v7592 = mul0(v7575, p7571);
            const float v7593 = sqrt(mad(mul0(p7563, p7562), 1.0f - v7575, p6868 * p6868));
            const float v7595 = v7592 * v7592;
            [branch]
            if (0.0001f <= v7595)
            {
                const float v7598 = floor(p7567);
                const float v7608 = mul0(exp2(v7598), p7566);
                const float v7610 = 1.0f / v7608;
                const uint v7613 = (asuint(v7608) & 0x7fffffu) | 0x800000u;
                const float v7628 = ((float)(int)(v7613 * ((asuint(v7610) & 0x7fffffu) | 0x800000u))) * ((asfloat(asuint(v7610) & 0x7fffffffu) * asfloat(asuint(v7608) & 0x7f800000u)) * (1.1920929e-07f));
                const uint v7631 = asuint(v7610) - ((uint)(int)round(v7628));
                const uint v7635 = (v7613 * ((v7631 & 0x7fffffu) | 0x800000u)) << 1u;
                const float v7643 = select((((asuint(v7608) >> 23u) & 255u) - 1u) <= 250u, asfloat((v7631 - select((int)v7635 > (int)v7613, 1u, 0u)) + select((int)v7635 < (int)(0u - v7613), 1u, 0u)), v7610);
                const float v7650 = mul0(p7565, v7643);
                const float v7655 = mul0(p7564, v7643);
                const float v7656 = floor(v7650);
                const float v7657 = floor(v7655);
                const float v7658 = frac(v7650);
                const float v7660 = select(v7658 >= 1.0f, 0.99999994f, v7658);
                const float v7661 = frac(v7655);
                const float v7663 = select(v7661 >= 1.0f, 0.99999994f, v7661);
                const uint v7666 = (uint)((-1.0f) + v7656);
                const uint v7667 = (uint)((-1.0f) + v7657);
                const uint v7670 = (0xc083c5u * (v7666 & 0xffffffu)) + 0x3c6ef35fu;
                const uint v7673 = (0xc083c5u * (v7667 & 0xffffffu)) + 0x3c6ef35fu;
                const uint v7675 = 0xc083c5u * (v7673 & 0xffffffu);
                const uint v7676 = v7675 + v7670;
                const uint v7679 = (0xc083c5u * (v7676 & 0xffffffu)) + v7673;
                const uint v7683 = (v7679 >> 12u) ^ v7679;
                const uint v7686 = (0xc083c5u * (v7683 & 0xffffffu)) + ((v7676 >> 12u) ^ v7676);
                const uint v7687 = v7686 & 0xffffffu;
                const uint v7689 = (0xc083c5u * v7687) + v7683;
                const float v7694 = (-1.0f) - v7660;
                const float v7698 = mad(5.9604645e-08f, (float)(v7687 ^ (v7686 >> 12u)), v7694);
                const float v7699 = (-1.0f) - v7663;
                const float v7700 = mad(5.9604645e-08f, (float)((v7689 & 0xffffffu) ^ (v7689 >> 12u)), v7699);
                const uint v7702 = (uint)v7656;
                const float v7704 = mad(v7698, v7698, v7700 * v7700);
                const uint v7708 = (0xc083c5u * (v7702 & 0xffffffu)) + 0x3c6ef35fu;
                const uint v7709 = (uint)(1.0f + v7656);
                const bool v7710 = 1.0f >= v7704;
                const uint v7711 = v7675 + v7708;
                const float v7712 = select(v7710, v7704, 1.0f);
                const uint v7715 = (0xc083c5u * (v7711 & 0xffffffu)) + v7673;
                const uint v7720 = (v7715 >> 12u) ^ v7715;
                const uint v7723 = (0xc083c5u * (v7720 & 0xffffffu)) + ((v7711 >> 12u) ^ v7711);
                const uint v7724 = v7723 & 0xffffffu;
                const uint v7726 = (0xc083c5u * v7724) + v7720;
                const float v7734 = -v7660;
                const float v7735 = mad(5.9604645e-08f, (float)(v7724 ^ (v7723 >> 12u)), v7734);
                const float v7736 = mad(5.9604645e-08f, (float)((v7726 & 0xffffffu) ^ (v7726 >> 12u)), v7699);
                const float v7738 = mad(v7735, v7735, v7736 * v7736);
                const uint v7742 = (0xc083c5u * (v7709 & 0xffffffu)) + 0x3c6ef35fu;
                const bool v7744 = v7738 <= v7712;
                const float v7745 = select(v7744, v7738, v7712);
                const uint v7746 = v7675 + v7742;
                const uint v7750 = (0xc083c5u * (v7746 & 0xffffffu)) + v7673;
                const uint v7754 = (v7750 >> 12u) ^ v7750;
                const uint v7757 = (0xc083c5u * (v7754 & 0xffffffu)) + ((v7746 >> 12u) ^ v7746);
                const uint v7758 = v7757 & 0xffffffu;
                const uint v7760 = (0xc083c5u * v7758) + v7754;
                const float v7765 = 1.0f - v7660;
                const float v7769 = mad(5.9604645e-08f, (float)(v7758 ^ (v7757 >> 12u)), v7765);
                const float v7770 = mad(5.9604645e-08f, (float)((v7760 & 0xffffffu) ^ (v7760 >> 12u)), v7699);
                const float v7772 = mad(v7769, v7769, v7770 * v7770);
                const bool v7775 = v7772 <= v7745;
                const float v7776 = select(v7775, v7772, v7745);
                const uint v7777 = (uint)v7657;
                const uint v7785 = (0xc083c5u * (v7777 & 0xffffffu)) + 0x3c6ef35fu;
                const uint v7786 = (uint)(1.0f + v7657);
                const uint v7788 = 0xc083c5u * (v7785 & 0xffffffu);
                const uint v7789 = v7788 + v7670;
                const uint v7792 = (0xc083c5u * (v7789 & 0xffffffu)) + v7785;
                const uint v7796 = (v7792 >> 12u) ^ v7792;
                const uint v7799 = (0xc083c5u * (v7796 & 0xffffffu)) + ((v7789 >> 12u) ^ v7789);
                const uint v7800 = v7799 & 0xffffffu;
                const uint v7802 = (0xc083c5u * v7800) + v7796;
                const float v7810 = mad(5.9604645e-08f, (float)(v7800 ^ (v7799 >> 12u)), v7694);
                const float v7811 = -v7663;
                const float v7812 = mad(5.9604645e-08f, (float)((v7802 & 0xffffffu) ^ (v7802 >> 12u)), v7811);
                const float v7814 = mad(v7810, v7810, v7812 * v7812);
                const bool v7817 = v7814 <= v7776;
                const float v7818 = select(v7817, v7814, v7776);
                const uint v7819 = v7788 + v7708;
                const uint v7823 = (0xc083c5u * (v7819 & 0xffffffu)) + v7785;
                const uint v7827 = (v7823 >> 12u) ^ v7823;
                const uint v7830 = (0xc083c5u * (v7827 & 0xffffffu)) + ((v7819 >> 12u) ^ v7819);
                const uint v7831 = v7830 & 0xffffffu;
                const uint v7833 = (0xc083c5u * v7831) + v7827;
                const float v7841 = mad(5.9604645e-08f, (float)(v7831 ^ (v7830 >> 12u)), v7734);
                const float v7842 = mad(5.9604645e-08f, (float)((v7833 & 0xffffffu) ^ (v7833 >> 12u)), v7811);
                const float v7844 = mad(v7841, v7841, v7842 * v7842);
                const uint v7846 = v7788 + v7742;
                const bool v7848 = v7844 <= v7818;
                const uint v7851 = (0xc083c5u * (v7846 & 0xffffffu)) + v7785;
                const float v7852 = select(v7848, v7844, v7818);
                const uint v7857 = (v7851 >> 12u) ^ v7851;
                const uint v7860 = (0xc083c5u * (v7857 & 0xffffffu)) + ((v7846 >> 12u) ^ v7846);
                const uint v7861 = v7860 & 0xffffffu;
                const uint v7863 = (0xc083c5u * v7861) + v7857;
                const float v7871 = mad(5.9604645e-08f, (float)(v7861 ^ (v7860 >> 12u)), v7765);
                const float v7872 = mad(5.9604645e-08f, (float)((v7863 & 0xffffffu) ^ (v7863 >> 12u)), v7811);
                const float v7873 = 1.0f - v7663;
                const float v7875 = mad(v7871, v7871, v7872 * v7872);
                const bool v7878 = v7875 <= v7852;
                const float v7879 = select(v7878, v7875, v7852);
                const uint v7886 = (0xc083c5u * (v7786 & 0xffffffu)) + 0x3c6ef35fu;
                const uint v7888 = 0xc083c5u * (v7886 & 0xffffffu);
                const uint v7889 = v7888 + v7670;
                const uint v7892 = (0xc083c5u * (v7889 & 0xffffffu)) + v7886;
                const uint v7896 = (v7892 >> 12u) ^ v7892;
                const uint v7899 = (0xc083c5u * (v7896 & 0xffffffu)) + ((v7889 >> 12u) ^ v7889);
                const uint v7900 = v7899 & 0xffffffu;
                const uint v7902 = (0xc083c5u * v7900) + v7896;
                const float v7910 = mad(5.9604645e-08f, (float)(v7900 ^ (v7899 >> 12u)), v7694);
                const float v7911 = mad(5.9604645e-08f, (float)((v7902 & 0xffffffu) ^ (v7902 >> 12u)), v7873);
                const float v7913 = mad(v7910, v7910, v7911 * v7911);
                const bool v7916 = v7913 <= v7879;
                const float v7917 = select(v7916, v7913, v7879);
                const uint v7918 = v7888 + v7708;
                const uint v7922 = (0xc083c5u * (v7918 & 0xffffffu)) + v7886;
                const uint v7926 = (v7922 >> 12u) ^ v7922;
                const uint v7929 = (0xc083c5u * (v7926 & 0xffffffu)) + ((v7918 >> 12u) ^ v7918);
                const uint v7930 = v7929 & 0xffffffu;
                const uint v7932 = (0xc083c5u * v7930) + v7926;
                const float v7940 = mad(5.9604645e-08f, (float)(v7930 ^ (v7929 >> 12u)), v7734);
                const float v7941 = mad(5.9604645e-08f, (float)((v7932 & 0xffffffu) ^ (v7932 >> 12u)), v7873);
                const float v7943 = mad(v7940, v7940, v7941 * v7941);
                const bool v7946 = v7943 <= v7917;
                const uint v7948 = v7888 + v7742;
                const uint v7952 = (0xc083c5u * (v7948 & 0xffffffu)) + v7886;
                const uint v7956 = (v7952 >> 12u) ^ v7952;
                const uint v7959 = (0xc083c5u * (v7956 & 0xffffffu)) + ((v7948 >> 12u) ^ v7948);
                const uint v7960 = v7959 & 0xffffffu;
                const uint v7962 = (0xc083c5u * v7960) + v7956;
                const float v7970 = mad(5.9604645e-08f, (float)(v7960 ^ (v7959 >> 12u)), v7765);
                const float v7971 = mad(5.9604645e-08f, (float)((v7962 & 0xffffffu) ^ (v7962 >> 12u)), v7873);
                const bool v7975 = mad(v7970, v7970, v7971 * v7971) <= select(v7946, v7943, v7917);
                const uint v7985 = (0xc083c5u * (select(select(or(v7975, v7946), true, v7916), v7786, select(select(or(v7878, v7848), true, v7817), v7777, select(select(or(v7775, v7744), true, v7710), v7667, 0u))) & 0xffffffu)) + 0x3c6ef35fu;
                const uint v7988 = ((v7985 & 0xffffffu) * 0x4aee8au) + ((0xc083c5u * (select(v7975, v7709, select(v7946, v7702, select(v7916, v7666, select(v7878, v7709, select(v7848, v7702, select(v7817, v7666, select(v7775, v7709, select(v7744, v7702, select(v7710, v7666, 0u))))))))) & 0xffffffu)) + 0x3c6ef35fu);
                const uint v7989 = v7988 & 0xffffffu;
                const uint v7991 = (v7989 * 0x4aee8au) + v7985;
                const uint v7995 = (v7989 * (v7991 & 0xffffffu)) + 0xba4aee8au;
                const uint v7999 = (v7991 >> 12u) ^ v7991;
                const uint v8000 = (v7995 >> 12u) ^ v7995;
                const uint v8002 = v8000 & 0xffffffu;
                const uint v8004 = ((v7999 & 0xffffffu) * v8002) + ((v7988 >> 12u) ^ v7988);
                const uint v8005 = v8004 & 0xffffffu;
                uint p8091;
                float p8092;
                float p8093;
                float p8094;
                [branch]
                if (((5.9604645e-08f) * ((float)v8005)) < p7562)
                {
                    const uint v8020 = ((v8005 * v8002) + v7999) & 0xffffffu;
                    const float v8028 = (5.9604645e-08f) * ((float)v8020);
                    const float v8037 = mad(asfloat(r437.y), saturate(mul0(asfloat(r437.z), v7595)), 1.0f - asfloat(r437.y));
                    const float v8045 = (float)((((v8004 & 0xffffffu) * v8020) + v8000) & 0xffffffu);
                    const float v8047 = mad(-v8028, v8037, 1.0f);
                    const float v8050 = rcp(mad(mul0(v8028, v8037), (-1.0f) + sqrt(mad(v7595, v7595, -min(0.0037408713f, (v7595 * v7595) * 0.5f))), 1.0f));
                    const float v8053 = mad(5.9604645e-08f, v8045, -trunc((5.9604645e-08f) * v8045));
                    const float v8070 = select(v8053 == 0.0f, v8053, v8053 - round(v8053));
                    const float v8071 = v8070 * 6.2831855f;
                    const float v8073 = abs(v8070);
                    const float v8076 = sqrt(saturate(mul0(-v8047, v8050) + 1.0f));
                    p8091 = 0x3f800000u;
                    p8092 = sqrt(saturate(mul0(v8047, v8050)));
                    p8093 = mul0(select(v8073 == 0.5f, 0.0f, sin(v8071)), v8076);
                    p8094 = mul0(select(v8073 == 0.25f, 0.0f, cos(v8071)), v8076);
                }
                else
                {
                    p8091 = 0u;
                    p8092 = 1.0f;
                    p8093 = 0.0f;
                    p8094 = 0.0f;
                }
                const float v8100 = mul0(exp2(1.0f + v7598), p7566);
                const float v8102 = 1.0f / v8100;
                const uint v8105 = (asuint(v8100) & 0x7fffffu) | 0x800000u;
                const float v8120 = ((float)(int)(v8105 * ((asuint(v8102) & 0x7fffffu) | 0x800000u))) * ((asfloat(asuint(v8102) & 0x7fffffffu) * asfloat(asuint(v8100) & 0x7f800000u)) * (1.1920929e-07f));
                const uint v8123 = asuint(v8102) - ((uint)(int)round(v8120));
                const uint v8127 = (v8105 * ((v8123 & 0x7fffffu) | 0x800000u)) << 1u;
                const float v8135 = select((((asuint(v8100) >> 23u) & 255u) - 1u) <= 250u, asfloat((v8123 - select((int)v8127 > (int)v8105, 1u, 0u)) + select((int)v8127 < (int)(0u - v8105), 1u, 0u)), v8102);
                const float v8140 = mul0(p7564, v8135);
                const float v8143 = mul0(p7565, v8135);
                const float v8144 = floor(v8140);
                const float v8145 = floor(v8143);
                const float v8146 = frac(v8143);
                const float v8148 = select(v8146 >= 1.0f, 0.99999994f, v8146);
                const float v8149 = frac(v8140);
                const float v8151 = select(v8149 >= 1.0f, 0.99999994f, v8149);
                const uint v8155 = (uint)v8145;
                const uint v8156 = (uint)((-1.0f) + v8144);
                const uint v8157 = (uint)((-1.0f) + v8145);
                const uint v8158 = (uint)(1.0f + v8145);
                const uint v8161 = (0xc083c5u * (v8155 & 0xffffffu)) + 0x3c6ef35fu;
                const uint v8164 = (0xc083c5u * (v8156 & 0xffffffu)) + 0x3c6ef35fu;
                const uint v8167 = (0xc083c5u * (v8157 & 0xffffffu)) + 0x3c6ef35fu;
                const uint v8170 = (0xc083c5u * (v8158 & 0xffffffu)) + 0x3c6ef35fu;
                const uint v8172 = 0xc083c5u * (v8164 & 0xffffffu);
                const uint v8173 = v8172 + v8161;
                const uint v8174 = v8172 + v8167;
                const uint v8175 = v8172 + v8170;
                const uint v8178 = (0xc083c5u * (v8173 & 0xffffffu)) + v8164;
                const uint v8182 = (0xc083c5u * (v8174 & 0xffffffu)) + v8164;
                const uint v8187 = (0xc083c5u * (v8175 & 0xffffffu)) + v8164;
                const uint v8193 = (uint)v8144;
                const uint v8194 = (v8178 >> 12u) ^ v8178;
                const uint v8196 = (v8182 >> 12u) ^ v8182;
                const uint v8200 = (0xc083c5u * (v8193 & 0xffffffu)) + 0x3c6ef35fu;
                const uint v8203 = (0xc083c5u * (v8194 & 0xffffffu)) + ((v8173 >> 12u) ^ v8173);
                const uint v8204 = (uint)(1.0f + v8144);
                const uint v8207 = (0xc083c5u * (v8196 & 0xffffffu)) + ((v8174 >> 12u) ^ v8174);
                const uint v8208 = (v8187 >> 12u) ^ v8187;
                const uint v8210 = 0xc083c5u * (v8200 & 0xffffffu);
                const uint v8211 = v8210 + v8167;
                const uint v8212 = v8203 & 0xffffffu;
                const uint v8214 = (0xc083c5u * v8212) + v8194;
                const uint v8215 = v8207 & 0xffffffu;
                const uint v8217 = (0xc083c5u * v8215) + v8196;
                const uint v8220 = (0xc083c5u * (v8208 & 0xffffffu)) + ((v8175 >> 12u) ^ v8175);
                const uint v8222 = v8220 & 0xffffffu;
                const uint v8224 = (0xc083c5u * v8222) + v8208;
                const uint v8228 = (0xc083c5u * (v8211 & 0xffffffu)) + v8200;
                const uint v8230 = (v8228 >> 12u) ^ v8228;
                const uint v8234 = (0xc083c5u * (v8230 & 0xffffffu)) + ((v8211 >> 12u) ^ v8211);
                const uint v8237 = v8234 & 0xffffffu;
                const uint v8239 = (0xc083c5u * v8237) + v8230;
                const float v8259 = (-1.0f) - v8148;
                const float v8261 = -v8151;
                const float v8262 = mad(5.9604645e-08f, (float)((v8239 & 0xffffffu) ^ (v8239 >> 12u)), v8261);
                const float v8263 = mad(5.9604645e-08f, (float)(v8215 ^ (v8207 >> 12u)), v8259);
                const float v8265 = 1.0f - v8148;
                const float v8267 = mad(5.9604645e-08f, (float)(v8222 ^ (v8220 >> 12u)), v8265);
                const float v8269 = (-1.0f) - v8151;
                const float v8270 = mad(5.9604645e-08f, (float)((v8217 & 0xffffffu) ^ (v8217 >> 12u)), v8269);
                const float v8272 = mad(5.9604645e-08f, (float)((v8224 & 0xffffffu) ^ (v8224 >> 12u)), v8269);
                const float v8274 = mad(5.9604645e-08f, (float)((v8214 & 0xffffffu) ^ (v8214 >> 12u)), v8269);
                const float v8276 = mad(v8263, v8263, v8270 * v8270);
                const float v8279 = -v8148;
                const float v8280 = mad(5.9604645e-08f, (float)(v8212 ^ (v8203 >> 12u)), v8279);
                const bool v8281 = 1.0f >= v8276;
                const float v8282 = mad(v8280, v8280, v8274 * v8274);
                const float v8286 = select(v8281, v8276, 1.0f);
                const float v8287 = mad(v8267, v8267, v8272 * v8272);
                const float v8289 = mad(5.9604645e-08f, (float)(v8237 ^ (v8234 >> 12u)), v8259);
                const uint v8290 = v8210 + v8161;
                const bool v8292 = v8282 <= v8286;
                const float v8293 = mad(v8289, v8289, v8262 * v8262);
                const float v8296 = select(v8292, v8282, v8286);
                const uint v8297 = v8210 + v8170;
                const uint v8301 = (0xc083c5u * (v8290 & 0xffffffu)) + v8200;
                const bool v8303 = v8287 <= v8296;
                const uint v8306 = (0xc083c5u * (v8297 & 0xffffffu)) + v8200;
                const float v8308 = select(v8303, v8287, v8296);
                const uint v8309 = (v8301 >> 12u) ^ v8301;
                const bool v8311 = v8293 <= v8308;
                const uint v8314 = (0xc083c5u * (v8309 & 0xffffffu)) + ((v8290 >> 12u) ^ v8290);
                const float v8315 = select(v8311, v8293, v8308);
                const uint v8316 = v8314 & 0xffffffu;
                const uint v8318 = (0xc083c5u * v8316) + v8309;
                const float v8329 = mad(5.9604645e-08f, (float)(v8316 ^ (v8314 >> 12u)), v8279);
                const uint v8330 = (v8306 >> 12u) ^ v8306;
                const float v8331 = mad(5.9604645e-08f, (float)((v8318 & 0xffffffu) ^ (v8318 >> 12u)), v8261);
                const uint v8334 = (0xc083c5u * (v8330 & 0xffffffu)) + ((v8297 >> 12u) ^ v8297);
                const uint v8336 = v8334 & 0xffffffu;
                const uint v8338 = (0xc083c5u * v8336) + v8330;
                const float v8340 = mad(v8329, v8329, v8331 * v8331);
                const uint v8344 = (0xc083c5u * (v8204 & 0xffffffu)) + 0x3c6ef35fu;
                const uint v8349 = 0xc083c5u * (v8344 & 0xffffffu);
                const uint v8350 = v8349 + v8167;
                const bool v8352 = v8340 <= v8315;
                const uint v8354 = v8349 + v8161;
                const float v8356 = select(v8352, v8340, v8315);
                const uint v8357 = v8349 + v8170;
                const float v8359 = mad(5.9604645e-08f, (float)(v8336 ^ (v8334 >> 12u)), v8265);
                const float v8361 = mad(5.9604645e-08f, (float)((v8338 & 0xffffffu) ^ (v8338 >> 12u)), v8261);
                const float v8362 = 1.0f - v8151;
                const uint v8366 = (0xc083c5u * (v8350 & 0xffffffu)) + v8344;
                const float v8369 = mad(v8359, v8359, v8361 * v8361);
                const uint v8373 = (0xc083c5u * (v8354 & 0xffffffu)) + v8344;
                const uint v8376 = (0xc083c5u * (v8357 & 0xffffffu)) + v8344;
                const uint v8377 = (v8366 >> 12u) ^ v8366;
                const bool v8379 = v8369 <= v8356;
                const uint v8382 = (0xc083c5u * (v8377 & 0xffffffu)) + ((v8350 >> 12u) ^ v8350);
                const float v8383 = select(v8379, v8369, v8356);
                const uint v8385 = v8382 & 0xffffffu;
                const uint v8387 = (0xc083c5u * v8385) + v8377;
                const uint v8392 = (v8373 >> 12u) ^ v8373;
                const uint v8397 = (0xc083c5u * (v8392 & 0xffffffu)) + ((v8354 >> 12u) ^ v8354);
                const uint v8401 = v8397 & 0xffffffu;
                const uint v8403 = (0xc083c5u * v8401) + v8392;
                const float v8404 = mad(5.9604645e-08f, (float)((v8387 & 0xffffffu) ^ (v8387 >> 12u)), v8362);
                const float v8410 = mad(5.9604645e-08f, (float)(v8385 ^ (v8382 >> 12u)), v8259);
                const uint v8412 = (v8376 >> 12u) ^ v8376;
                const uint v8418 = (0xc083c5u * (v8412 & 0xffffffu)) + ((v8357 >> 12u) ^ v8357);
                const float v8419 = mad(v8410, v8410, v8404 * v8404);
                const uint v8423 = v8418 & 0xffffffu;
                const uint v8425 = (0xc083c5u * v8423) + v8412;
                const bool v8429 = v8419 <= v8383;
                const float v8433 = mad(5.9604645e-08f, (float)((v8403 & 0xffffffu) ^ (v8403 >> 12u)), v8362);
                const float v8438 = select(v8429, v8419, v8383);
                const float v8440 = mad(5.9604645e-08f, (float)(v8401 ^ (v8397 >> 12u)), v8279);
                const float v8444 = mad(v8440, v8440, v8433 * v8433);
                const float v8446 = mad(5.9604645e-08f, (float)((v8425 & 0xffffffu) ^ (v8425 >> 12u)), v8362);
                const bool v8449 = v8444 <= v8438;
                const float v8451 = mad(5.9604645e-08f, (float)(v8423 ^ (v8418 >> 12u)), v8265);
                const bool v8460 = mad(v8451, v8451, v8446 * v8446) <= select(v8449, v8444, v8438);
                const uint v8473 = (0xc083c5u * (select(select(or(v8460, v8449), true, v8429), v8204, select(select(or(v8379, v8352), true, v8311), v8193, select(select(or(v8303, v8292), true, v8281), v8156, 0u))) & 0xffffffu)) + 0x3c6ef35fu;
                const uint v8476 = ((v8473 & 0xffffffu) * 0x4aee8au) + ((0xc083c5u * (select(v8460, v8158, select(v8449, v8155, select(v8429, v8157, select(v8379, v8158, select(v8352, v8155, select(v8311, v8157, select(v8303, v8158, select(v8292, v8155, select(v8281, v8157, 0u))))))))) & 0xffffffu)) + 0x3c6ef35fu);
                const uint v8477 = v8476 & 0xffffffu;
                const uint v8479 = (v8477 * 0x4aee8au) + v8473;
                const uint v8483 = (v8477 * (v8479 & 0xffffffu)) + 0xba4aee8au;
                const uint v8487 = (v8479 >> 12u) ^ v8479;
                const uint v8488 = (v8483 >> 12u) ^ v8483;
                const uint v8490 = v8488 & 0xffffffu;
                const uint v8492 = ((v8487 & 0xffffffu) * v8490) + ((v8476 >> 12u) ^ v8476);
                const uint v8493 = v8492 & 0xffffffu;
                uint p8579;
                float p8580;
                float p8581;
                float p8582;
                [branch]
                if (((5.9604645e-08f) * ((float)v8493)) < p7562)
                {
                    const uint v8508 = ((v8493 * v8490) + v8487) & 0xffffffu;
                    const float v8516 = (5.9604645e-08f) * ((float)v8508);
                    const float v8525 = mad(asfloat(r437.y), saturate(mul0(asfloat(r437.z), v7595)), 1.0f - asfloat(r437.y));
                    const float v8533 = (float)((((v8492 & 0xffffffu) * v8508) + v8488) & 0xffffffu);
                    const float v8535 = mad(-v8516, v8525, 1.0f);
                    const float v8538 = rcp(mad(mul0(v8516, v8525), (-1.0f) + sqrt(mad(v7595, v7595, -min(0.0037408713f, (v7595 * v7595) * 0.5f))), 1.0f));
                    const float v8541 = mad(5.9604645e-08f, v8533, -trunc((5.9604645e-08f) * v8533));
                    const float v8558 = select(v8541 == 0.0f, v8541, v8541 - round(v8541));
                    const float v8559 = v8558 * 6.2831855f;
                    const float v8561 = abs(v8558);
                    const float v8564 = sqrt(saturate(mul0(-v8535, v8538) + 1.0f));
                    p8579 = 0x3f800000u;
                    p8580 = sqrt(saturate(mul0(v8535, v8538)));
                    p8581 = mul0(select(v8561 == 0.25f, 0.0f, cos(v8559)), v8564);
                    p8582 = mul0(select(v8561 == 0.5f, 0.0f, sin(v8559)), v8564);
                }
                else
                {
                    p8579 = 0u;
                    p8580 = 1.0f;
                    p8581 = 0.0f;
                    p8582 = 0.0f;
                }
                const float v7599 = frac(p7567);
                const float v7601 = select(v7599 >= 1.0f, 0.99999994f, v7599);
                const float v8586 = mad(p8582 - p8093, v7601, p8093);
                const float v8588 = mad(p8581 - p8094, v7601, p8094);
                const float v8590 = mad(p8580 - p8092, v7601, p8092);
                const float v8593 = rsqrt(mad(v8590, v8590, mad(v8588, v8588, v8586 * v8586)));
                p8606 = v7593;
                p8607 = mul0(v8593, v8586);
                p8608 = select(0.5f > v7601, p8091, p8579);
                p8609 = mul0(v8593, v8588);
            }
            else
            {
                p8606 = v7593;
                p8607 = 0.0f;
                p8608 = 0x3f800000u;
                p8609 = 0.0f;
            }
        }
        const bool v8612 = 0.0f < asfloat(p8608);
        p8620 = select(v8612, mad(p8609, p6983, p6863), p6863);
        p8621 = select(v8612, mad(p8607, p6983, p6864), p6864);
        p8622 = p8606;
        p8623 = 256u | p6942;
    }
    const float v8627 = q16(i.tc5.x);
    const float v8628 = q16(i.tc5.y);
    const float v8629 = q16(i.tc5.z);
    const float v145 = q16(i.tc6.w);
    const float v182 = mad(v145, 0.5f, -trunc(mad(v145, 0.5f, 0.0f)));
    const float v253 = select(v182 == 0.0f, v182, v182 - round(v182));
    const float v256 = abs(v253);
    const float v254 = v253 * 6.2831855f;
    const float v272 = select(v256 == 0.25f, 0.0f, cos(v254));
    const float v258 = select(v256 == 0.5f, 0.0f, sin(v254));
    float p8686;
    float p8687;
    float p8688;
    [branch]
    if (v6882 == 0u)
    {
        float p8682;
        float p8683;
        float p8684;
        [branch]
        if (!or(0.0f < p5506, 0.0f < p5507))
        {
            p8682 = 1.0f;
            p8683 = 0.0f;
            p8684 = 0.0f;
        }
        else
        {
            const float v8641 = mad(p6941, q16(i.tc5.w), 0.0f);
            const float v8652 = mad(v8641, v272, mul0(p6940, v258));
            const float v8654 = mad(p6940, v272, -mul0(v8641, v258));
            const float v8661 = mad(v8654, v8628, mad(v8652, q16(i.tc6.y), 0.0f));
            const float v8662 = mad(v8654, v8627, mad(v8652, q16(i.tc6.x), 0.0f));
            const float v8663 = mad(v8654, v8629, mad(v8652, q16(i.tc6.z), 0.0f));
            const float v8667 = rsqrt(mad(v8663, v8663, mad(v8662, v8662, v8661 * v8661)));
            p8682 = mul0(v8667, v8663);
            p8683 = mul0(v8667, v8661);
            p8684 = mul0(v8667, v8662);
        }
        p8686 = p8682;
        p8687 = p8683;
        p8688 = p8684;
    }
    else
    {
        p8686 = 1.0f;
        p8687 = 0.0f;
        p8688 = 0.0f;
    }
    const float v8689 = q16(i.tc5.w);
    const float v8719 = q16(i.tc4.x);
    const float v8721 = q16(i.tc4.z);
    const bool v8726 = 0.0f < p5502;
    const float v8735 = q16(i.tc6.y);
    const bool v8742 = or(or(0.0f < p5501, 0.0f > p5501), or(or(0.0f < p5503, 0.0f > p5503), or(0.0f < p5500, 0.0f > p5500)));
    const uint v8743 = select(v8742, 0u, 1u ^ select(v8726, 1u, 0u));
    const uint v8744 = select(v8742, 64u, select(v8726, 0x8200u, select(0.0f < p5506, select(32u < p5514, 0x18000u, 0x8000u), select(0.01f >= p5513, select(0u != p6939, p8623, p8623 & 507u), 2u))));
    const float v8746 = q16(i.tc6.x);
    const float v8748 = q16(i.tc6.z);
    const bool v8750 = 0u != v8743;
    const float v8760 = select(v8750, p6877, 0.0f);
    const uint v8768 = select(v8750, v8744, v8744 & 0x183feu);
    uint p8807;
    float p8808;
    float p8809;
    float p8810;
    if (or(!(0.0f < v8760), 0u == v8743))
    {
        p8807 = v8768;
        p8808 = 0.0f;
        p8809 = 1.0f;
        p8810 = 0.0f;
    }
    else
    {
        const float v8774 = mad(p6866, v8689, 0.0f);
        const float v8785 = mad(v8774, v272, mul0(p6865, v258));
        const float v8787 = mad(p6865, v272, -mul0(v8774, v258));
        const float v8799 = sqrt(max(0.0001f, mad(-v8787, v8787, mad(-v8785, v8785, 1.0f))));
        p8807 = 1u | v8768;
        p8808 = mad(v8799, v8719, mad(v8787, v8627, mad(v8785, v8746, 0.0f)));
        p8809 = mad(v8799, v8721, mad(v8787, v8629, mad(v8785, v8748, 0.0f)));
        p8810 = mad(v8799, q16(i.tc4.y), mad(v8787, v8628, mad(v8785, v8735, 0.0f)));
    }
    const uint2 r450 = frameBuf.Load2(raw_off(frameBuf_at, 320u));
    const float v8968 = 1.0f - sqrt(abs(asfloat(r450.x)));
    float p8972;
    if (asfloat(r450.x) > 0.0f)
    {
        p8972 = rcp(v8968);
    }
    else
    {
        p8972 = v8968;
    }
    const uint r54 = cbMat.Load(cb_off(cbMat_at, 244u));
    const float v8979 = saturate((1.0f - asfloat(r54)) - v292.w);
    const uint v9100 = QuadReadAcrossX(asuint(v8979));
    const uint v9102 = QuadReadAcrossX(asuint(p5502));
    const uint v9103 = QuadReadAcrossX(asuint(v8760));
    const float v9105 = asfloat(v9100) + v8979;
    const uint v9108 = QuadReadAcrossX(asuint(p5507) & 0x7fffffffu);
    const float v9110 = asfloat(v9102) + p5502;
    const float v9113 = asfloat(v9103) + v8760;
    const uint v9115 = QuadReadAcrossY(asuint(v9105));
    const float v9120 = asfloat(v9108) + abs(p5507);
    const uint v9122 = QuadReadAcrossY(asuint(v9110));
    const uint v9123 = QuadReadAcrossY(asuint(v9113));
    const uint v9129 = QuadReadAcrossY(asuint(v9120));
    const uint v9132 = QuadReadAcrossX(asuint(p5501));
    const uint v9134 = QuadReadAcrossX(asuint(p5500));
    const float v9140 = asfloat(v9132) + p5501;
    const uint v9144 = QuadReadAcrossX(p5514);
    const uint v9147 = v9144 + p5514;
    const uint v9153 = QuadReadAcrossX(asuint(p5503));
    const uint v9154 = QuadReadAcrossX(asuint(p5513));
    const float v9158 = asfloat(v9134) + p5500;
    const float v9161 = asfloat(v9153) + p5503;
    const uint v9163 = QuadReadAcrossY(asuint(v9140));
    const float v9165 = asfloat(v9154) + p5513;
    const uint v9168 = QuadReadAcrossY(asuint(v9158));
    const uint v9169 = QuadReadAcrossY(asuint(v9161));
    const uint v9172 = QuadReadAcrossY(asuint(v9165));
    const uint v9173 = QuadReadAcrossY(v9147);
    const float v8754 = select(v8750, p6878, 0.0f);
    float p9270;
    float p9271;
    [branch]
    if (1u == (p8807 & 1u))
    {
        const uint v9217 = QuadReadLaneAt(asuint(p8810), 0u);
        const uint v9218 = QuadReadLaneAt(asuint(p8810), 1u);
        const uint v9219 = QuadReadLaneAt(asuint(p8810), 2u);
        const uint v9220 = QuadReadLaneAt(asuint(p8808), 0u);
        const uint v9221 = QuadReadLaneAt(asuint(p8808), 1u);
        const uint v9222 = QuadReadLaneAt(asuint(p8808), 2u);
        const uint v9223 = QuadReadLaneAt(asuint(p8809), 0u);
        const uint v9224 = QuadReadLaneAt(asuint(p8809), 1u);
        const uint v9225 = QuadReadLaneAt(asuint(p8809), 2u);
        const uint r461 = frameBuf.Load(raw_off(frameBuf_at, 1568u));
        const float v9233 = asfloat(v9218) - asfloat(v9217);
        const float v9235 = asfloat(v9219) - asfloat(v9217);
        const float v9238 = asfloat(v9221) - asfloat(v9220);
        const float v9240 = asfloat(v9222) - asfloat(v9220);
        const float v9245 = asfloat(v9224) - asfloat(v9223);
        const float v9247 = asfloat(v9225) - asfloat(v9223);
        const float v9264 = sqrt(min(0.18f, mul0(0.15915494f * (mad(v9247, v9247, mad(v9240, v9240, v9235 * v9235)) + mad(v9245, v9245, mad(v9238, v9238, v9233 * v9233))), asfloat(r461) + 1.0f)));
        p9270 = v9247;
        p9271 = saturate(v9264 + v8754);
    }
    else
    {
        p9270 = asfloat(v9169);
        p9271 = v8754;
    }
    const uint tabA50 = t_tables.Load(((ud[2].x >> 5u) + 50u) << 2u);
    uint wetBuf_at;
    ByteAddressBuffer wetBuf = open_raw(tabA50, wetBuf_at);
    const uint v9278 = p8807 & 8u;
    const bool v9279 = 0u == v9278;
    const float v8690 = mad(p8621, v8689, 0.0f);
    const float v8703 = mad(v8690, v272, mad(p8620, v258, p6861));
    const float v8717 = mad(p8620, v272, -mul0(v8690, v258)) + p6862;
    const float v8745 = sqrt(max(0.0001f, mad(-v8717, v8717, mad(-v8703, v8703, 1.0f))));
    const float v8762 = mad(v8745, q16(i.tc4.z), mad(v8717, v8629, mad(v8703, v8748, 0.0f)));
    const float v8759 = mad(v8745, q16(i.tc4.x), mad(v8717, v8627, mad(v8703, v8746, 0.0f)));
    const float v8756 = q16(i.tc4.y);
    const float v8757 = mad(v8745, v8756, mad(v8717, v8628, mad(v8703, v8735, 0.0f)));
    const uint r56 = wetBuf.Load(raw_off(wetBuf_at, 308u));
    float p9342;
    float p9343;
    [branch]
    if (v9279)
    {
        const uint v9287 = QuadReadLaneAt(asuint(v8757), 0u);
        const uint v9288 = QuadReadLaneAt(asuint(v8757), 1u);
        const uint v9289 = QuadReadLaneAt(asuint(v8757), 2u);
        const uint v9290 = QuadReadLaneAt(asuint(v8759), 0u);
        const uint v9291 = QuadReadLaneAt(asuint(v8759), 1u);
        const uint v9292 = QuadReadLaneAt(asuint(v8759), 2u);
        const uint v9293 = QuadReadLaneAt(asuint(v8762), 0u);
        const uint v9294 = QuadReadLaneAt(asuint(v8762), 1u);
        const uint v9295 = QuadReadLaneAt(asuint(v8762), 2u);
        const float v9305 = asfloat(v9289) - asfloat(v9287);
        const float v9310 = asfloat(v9292) - asfloat(v9290);
        const float v9317 = asfloat(v9295) - asfloat(v9293);
        const float v9303 = asfloat(v9288) - asfloat(v9287);
        const float v9308 = asfloat(v9291) - asfloat(v9290);
        const float v9315 = asfloat(v9294) - asfloat(v9293);
        const uint r463 = frameBuf.Load(raw_off(frameBuf_at, 1568u));
        const float v9333 = sqrt(min(0.18f, mul0(0.15915494f * (mad(v9317, v9317, mad(v9310, v9310, v9305 * v9305)) + mad(v9315, v9315, mad(v9308, v9308, v9303 * v9303))), asfloat(r463) + 1.0f)));
        p9342 = saturate(v9333 + p8622);
        p9343 = asfloat(r56);
    }
    else
    {
        p9342 = p8622;
        p9343 = p9270;
    }
    float p9399;
    [branch]
    if (v9279)
    {
        p9399 = p9343;
    }
    else
    {
        const uint v9348 = QuadReadLaneAt(asuint(v8757), 0u);
        const uint v9349 = QuadReadLaneAt(asuint(v8757), 1u);
        const uint v9350 = QuadReadLaneAt(asuint(v8757), 2u);
        const uint v9351 = QuadReadLaneAt(asuint(v8759), 0u);
        const uint v9352 = QuadReadLaneAt(asuint(v8759), 1u);
        const uint v9353 = QuadReadLaneAt(asuint(v8759), 2u);
        const uint v9354 = QuadReadLaneAt(asuint(v8762), 0u);
        const uint v9355 = QuadReadLaneAt(asuint(v8762), 1u);
        const uint v9356 = QuadReadLaneAt(asuint(v8762), 2u);
        const uint r465 = frameBuf.Load(raw_off(frameBuf_at, 1568u));
        const float v9364 = asfloat(v9349) - asfloat(v9348);
        const float v9366 = asfloat(v9350) - asfloat(v9348);
        const float v9369 = asfloat(v9352) - asfloat(v9351);
        const float v9371 = asfloat(v9353) - asfloat(v9351);
        const float v9376 = asfloat(v9355) - asfloat(v9354);
        const float v9378 = asfloat(v9356) - asfloat(v9354);
        const float v9394 = sqrt(min(0.18f, mul0(0.15915494f * (mad(v9378, v9378, mad(v9371, v9371, v9366 * v9366)) + mad(v9376, v9376, mad(v9369, v9369, v9364 * v9364))), asfloat(r465) + 1.0f)));
        p9399 = saturate(v9394 + asfloat(r56));
    }
    [branch]
    if (!IsHelperLane())
    {
        const bool v9499 = 0u != select(0.0f < (v9105 + asfloat(v9115)), 1u, 0u);
        const uint v9151 = select(0.0f < (v9110 + asfloat(v9122)), 1u, 0u);
        const uint r459 = frameBuf.Load(raw_off(frameBuf_at, 1520u));
        const float v9055 = (float)((r459 + 19u) & 63u);
        const float v9069 = frac(mad(0.06711056f, mad(5.588238f, v9055, i.pos.x), 0.00583715f * mad(5.588238f, v9055, i.pos.y)));
        const float v9077 = frac(mul0(52.982918f, select(v9069 >= 1.0f, 0.99999994f, v9069)));
        const float v9079 = select(v9077 >= 1.0f, 0.99999994f, v9077);
        float p9537;
        uint p9538;
        if (!false)
        {
            const bool v9526 = and(1u == ((p8807 >> 9u) & 1u), 0u != v9151);
            p9537 = select(v9526, p5502, select(v9499, v8979, select(0u == p8807, 0.5f, 0.0f)));
            p9538 = select(v9526, ((p8807 >> 11u) & 16u) | 9u, select(v9499, 5u, 0u));
        }
        else
        {
            p9537 = select(v9499, 0.003921569f * ((float)((((uint)(15.0f * saturate(mad(0.13333334f, v9079, (-0.06666667f) + v8979)))) << 4u) & 255u)), 0.0f);
            p9538 = select(v9499, 27u, 26u);
        }
        const uint v9543 = p8807 & 5u;
        const uint v9167 = select(0.0f < (v9113 + asfloat(v9123)), 1u, 0u);
        const bool v9544 = 0u != v9167;
        const uint v9155 = select(0.0f < (v9120 + asfloat(v9129)), 1u, 0u);
        const bool v9545 = 0u != v9155;
        const bool v9546 = 5u == v9543;
        const bool v9548 = and(v9546, and(v9545, v9544));
        const float v9406 = rcp((abs(v8757) + abs(v8759)) + abs(v8762));
        const float v9422 = saturate(mul0(v8762, -v9406));
        const uint v9426 = asuint(v9422) ^ 0x80000000u;
        const uint v9435 = (uint)mad(2047.5f, mad(v8759, v9406, select(0.0f <= mul0(v8759, v9406), v9422, asfloat(v9426))), 2047.5f);
        const uint v9440 = (((uint)mad(2047.5f, mad(v8757, v9406, select(0.0f <= mul0(v8757, v9406), v9422, asfloat(v9426))), 2047.5f)) << 12u) | v9435;
        const float v9446 = (float)((v9440 >> 16u) & 255u);
        const float v9443 = (float)((v9440 >> 8u) & 255u);
        const float v9438 = (float)(v9435 & 255u);
        const uint v9450 = (((uint)v9443) << 8u) | ((uint)v9438);
        const float v9459 = mad(0.0004884005f, (float)((((((uint)v9446) << 16u) | v9450) >> 12u) & 4095u), -1.0f);
        const float v9458 = mad(0.0004884005f, (float)(v9450 & 4095u), -1.0f);
        const float v9465 = (1.0f - abs(v9458)) - abs(v9459);
        const float v9471 = saturate(-v9465);
        const uint v9473 = asuint(v9471) ^ 0x80000000u;
        const float v9480 = select(0.0f <= v9459, asfloat(v9473), v9471) + v9459;
        const float v9478 = select(0.0f <= v9458, asfloat(v9473), v9471) + v9458;
        const float v9484 = rsqrt(mad(v9465, v9465, mad(v9478, v9478, v9480 * v9480)));
        const float v9497 = mul0(v9484, v9465);
        const float v9493 = mul0(v9480, v9484);
        const float v9489 = mul0(v9478, v9484);
        float p9681;
        float p9682;
        float p9683;
        float p9684;
        float p9685;
        float p9686;
        float p9687;
        float p9688;
        float p9689;
        float p9690;
        float p9691;
        uint p9692;
        [branch]
        if (!v9548)
        {
            p9681 = 1.0f - v304.w;
            p9682 = asfloat(v9543);
            p9683 = p5500;
            p9684 = p5501;
            p9685 = p5502;
            p9686 = p5503;
            p9687 = v9493;
            p9688 = p5506;
            p9689 = p5507;
            p9690 = p6871;
            p9691 = p9537;
            p9692 = select(or(0.0f < (asfloat(v9169) + v9161), or(0.0f < (asfloat(v9168) + v9158), 0.0f < (asfloat(v9163) + v9140))), 1u, 0u);
        }
        else
        {
            const float v9552 = select(0.0f <= v9497, 1.0f, -1.0f);
            const float v9553 = mad(v9079, 0.031746034f, -0.015873017f);
            const float v9558 = select(v9489 == 0.0f, 0.0f, v9489 * v9552);
            const float v9559 = rcp(v9552 + v9497);
            const float v9568 = mul0(v9559, v9493);
            const float v9569 = mad(mul0(v9558, v9489), v9559, -1.0f);
            const float v9573 = mul0(v9568, v9489);
            const float v9575 = mad(v9568, v9493, -v9552);
            const float v9578 = select(v9573 == 0.0f, 0.0f, v9573 * v9552);
            const float v9603 = mad(p8809, v9493, mad(p8808, v9573, mul0(p8810, v9575)));
            const float v9606 = mad(1.4142135f, mad(p8686, v9493, mad(p8688, v9573, mul0(p8687, v9575))), v9553);
            const float v9608 = mad(p8809, v9558, mad(p8808, v9569, mul0(p8810, v9578)));
            const float v9627 = mad(p8809, v9497, mad(p8808, v9489, mul0(p8810, v9493)));
            const float v9630 = 0.015873017f * ((float)(int)((uint)(int)(63.0f * min(1.0f, max(-1.0f, v9606)))));
            const float v9633 = 0.015873017f * ((float)(int)((uint)(int)(63.0f * min(1.0f, max(-1.0f, mad(1.4142135f, mad(p8686, v9558, mad(p8688, v9569, mul0(p8687, v9578))), v9553))))));
            const float v9640 = abs(v9630);
            const float v9641 = abs(v9633);
            const bool v9642 = v9640 < v9641;
            const float v9653 = (v9603 + v9608) * 0.5f;
            const bool v9655 = 0.0f > (v9633 * v9630);
            const float v9665 = select(v9655, 3e-45f, 0.0f);
            const float v9669 = rcp((abs(v9608) + v9627) + abs(v9603));
            const float v9672 = (float)(select(select(v9655, select(v9642, false, true), v9642), 1u, 0u) | asuint(v9665));
            p9681 = mad((v9608 - v9603) * 0.5f, v9669, 0.5f);
            p9682 = mad(v9653, v9669, 0.5f);
            p9683 = v9603;
            p9684 = v9669;
            p9685 = v9672;
            p9686 = v9653;
            p9687 = v9665;
            p9688 = mad(0.2509804f, v9672, mul0(0.24705882f, min(v9640, v9641)));
            p9689 = v9627;
            p9690 = v9606;
            p9691 = mad(0.49803922f, v8760, 0.5019608f * ((float)p5509));
            p9692 = 13u;
        }
        float p12287;
        float p12288;
        float p12289;
        float p12290;
        uint p12291;
        float p12292;
        [branch]
        if (v9548)
        {
            p12287 = p9681;
            p12288 = p9682;
            p12289 = p9688;
            p12290 = p9691;
            p12291 = p9692;
            p12292 = p9271;
        }
        else
        {
            const uint v9694 = p8807 & 0x8001u;
            const bool v9695 = 0x8001u == v9694;
            const bool v9697 = and(v9546, v9545);
            const uint v9181 = 0u - v9173;
            const bool v9185 = v9147 != v9181;
            const bool v9699 = and(v9695, v9185);
            float p9910;
            float p9911;
            float p9912;
            float p9913;
            float p9914;
            float p9915;
            float p9916;
            float p9917;
            float p9918;
            uint p9919;
            float p9920;
            [branch]
            if (select(v9699, or(v9697, 0u == v9167), true))
            {
                p9910 = p9681;
                p9911 = asfloat(v9694);
                p9912 = p9683;
                p9913 = p9684;
                p9914 = p9685;
                p9915 = p9686;
                p9916 = p9689;
                p9917 = p9690;
                p9918 = p9691;
                p9919 = p9692;
                p9920 = p9271;
            }
            else
            {
                const uint v9703 = p8807 & 0x10000u;
                const bool v9706 = and(v9695, and(v9185, select(v9697, false, v9544)));
                const float v9708 = select(and(0.0f <= v9497, v9706), 1.0f, -1.0f);
                const float v9713 = select(v9489 == 0.0f, 0.0f, v9489 * v9708);
                const float v9715 = rcp(v9708 + v9497);
                const float v9727 = mul0(v9715, p9687);
                const uint v9729 = ((p5514 << 3u) + 248u) & 248u;
                const float v9730 = mad(mul0(v9713, v9489), v9715, -1.0f);
                const float v9735 = mul0(v9727, v9489);
                const float v9739 = select(v9735 == 0.0f, 0.0f, v9735 * v9708);
                const float v9742 = mad(v9727, p9687, -v9708);
                const bool v9744 = 0u == v9703;
                float p9815;
                float p9816;
                float p9817;
                float p9818;
                float p9819;
                float p9820;
                float p9821;
                float p9822;
                uint p9823;
                [branch]
                if (select(v9744, v9697, true))
                {
                    p9815 = asfloat(v9729);
                    p9816 = v9713;
                    p9817 = v9735;
                    p9818 = v9730;
                    p9819 = v9739;
                    p9820 = v9742;
                    p9821 = v9727;
                    p9822 = p9691;
                    p9823 = p9692;
                }
                else
                {
                    const float v9757 = mad(v9079, 0.007843138f, -0.003921569f);
                    const float v9763 = mad(1.4142135f, mad(p8686, v9713, mad(p8688, v9730, mul0(p8687, v9739))), v9757);
                    const float v9779 = 0.003921569f * ((float)(int)((uint)(int)(255.0f * min(1.0f, max(-1.0f, mad(1.4142135f, mad(p8686, p9687, mad(p8688, v9735, mul0(p8687, v9742))), v9757))))));
                    const float v9780 = 0.003921569f * ((float)(int)((uint)(int)(255.0f * min(1.0f, max(-1.0f, v9763)))));
                    const float v9781 = abs(v9779);
                    const float v9782 = abs(v9780);
                    const bool v9784 = and(v9744, v9706);
                    const float v9799 = select(and(0.0f > v9779, v9784), 3e-45f, 0.0f);
                    const float v9801 = (float)p5509;
                    const float v9804 = select(and(0.0f > v9780, v9784), 6e-45f, 0.0f);
                    const float v9810 = (float)(((select(and(v9781 < v9782, v9784), 1u, 0u) | v9729) | asuint(v9799)) | asuint(v9804));
                    p9815 = v9810;
                    p9816 = minz(v9781, v9782);
                    p9817 = 0.003921569f * v9810;
                    p9818 = v9801;
                    p9819 = v9799;
                    p9820 = v9804;
                    p9821 = v9763;
                    p9822 = mad(0.49803922f, v8760, 0.5019608f * v9801);
                    p9823 = 14u;
                }
                float p9898;
                float p9899;
                float p9900;
                float p9901;
                float p9902;
                float p9903;
                float p9904;
                float p9905;
                float p9906;
                uint p9907;
                float p9908;
                [branch]
                if (or(v9744, v9697))
                {
                    p9898 = p9815;
                    p9899 = p9816;
                    p9900 = p9817;
                    p9901 = p9818;
                    p9902 = p9819;
                    p9903 = p9820;
                    p9904 = p9821;
                    p9905 = asfloat(v9703);
                    p9906 = p9822;
                    p9907 = p9823;
                    p9908 = p9271;
                }
                else
                {
                    const float v9838 = mad(v9079, 0.13333334f, -0.06666667f);
                    const float v9850 = (float)((asuint(p9815) | p5509) & 255u);
                    const float v9855 = mad(p8809, v9497, mad(p8808, v9489, mul0(p8810, p9687)));
                    const float v9858 = mad(p8809, p9816, mad(p8808, p9818, mul0(p8810, p9819)));
                    const float v9869 = mad(p8809, p9687, mad(p8808, p9817, mul0(p8810, p9820)));
                    const float v9877 = rcp((abs(v9858) + v9855) + abs(v9869));
                    const float v9881 = (v9869 + v9858) * 0.5f;
                    const float v9884 = (v9858 - v9869) * 0.5f;
                    const float v9887 = (float)(((((uint)(15.0f * saturate(p9271 + v9838))) << 4u) | ((uint)(15.0f * saturate(v9838 + v8760)))) & 255u);
                    p9898 = v9850;
                    p9899 = mad(v9881, v9877, 0.5f);
                    p9900 = 0.003921569f * v9850;
                    p9901 = v9884;
                    p9902 = v9887;
                    p9903 = v9881;
                    p9904 = v9855;
                    p9905 = v9838;
                    p9906 = 0.003921569f * v9887;
                    p9907 = 15u;
                    p9908 = mad(v9884, v9877, 0.5f);
                }
                p9910 = p9898;
                p9911 = p9899;
                p9912 = p9900;
                p9913 = p9901;
                p9914 = p9902;
                p9915 = p9903;
                p9916 = p9904;
                p9917 = p9905;
                p9918 = p9906;
                p9919 = p9907;
                p9920 = p9908;
            }
            float p12280;
            float p12281;
            float p12282;
            float p12283;
            uint p12284;
            float p12285;
            [branch]
            if (select(v9699, v9544, false))
            {
                p12280 = p9911;
                p12281 = p9912;
                p12282 = p9688;
                p12283 = p9918;
                p12284 = p9919;
                p12285 = p9920;
            }
            else
            {
                const uint v9923 = p8807 & 3u;
                const bool v9924 = 0u != select(0.0f < (v9165 + asfloat(v9172)), 1u, 0u);
                const bool v9925 = 3u == v9923;
                const bool v9929 = and(v9925, v9924);
                float p10039;
                float p10040;
                float p10041;
                float p10042;
                float p10043;
                float p10044;
                float p10045;
                float p10046;
                float p10047;
                float p10048;
                uint p10049;
                float p10050;
                [branch]
                if (select(v9929, or(v9699, or(v9697, 0u == v9167)), true))
                {
                    p10039 = p9910;
                    p10040 = asfloat(v9923);
                    p10041 = p9912;
                    p10042 = p9913;
                    p10043 = p9914;
                    p10044 = p9915;
                    p10045 = p9687;
                    p10046 = p9688;
                    p10047 = p9916;
                    p10048 = p9918;
                    p10049 = p9919;
                    p10050 = p9920;
                }
                else
                {
                    const float v9945 = select(and(0.0f <= v9497, and(v9925, and(v9924, select(v9699, false, select(v9697, false, v9544))))), 1.0f, -1.0f);
                    const float v9952 = select(v9489 == 0.0f, 0.0f, v9489 * v9945);
                    const float v9954 = mad(p8809, v9497, mad(p8808, v9489, mul0(p8810, p9687)));
                    const float v9956 = rcp(v9945 + v9497);
                    const float v9964 = mul0(v9956, p9687);
                    const float v9969 = mul0(v9964, v9489);
                    const float v9975 = mad(v9079, 0.13333334f, -0.06666667f);
                    const float v9995 = mad(p8809, v9952, mad(p8808, mad(mul0(v9952, v9489), v9956, -1.0f), mul0(p8810, select(v9969 == 0.0f, 0.0f, v9969 * v9945))));
                    const float v10003 = mad(p8809, p9687, mad(p8808, v9969, mul0(p8810, mad(v9964, p9687, -v9945))));
                    const float v10008 = saturate(p5511);
                    const float v10019 = rcp((abs(v9995) + v9954) + abs(v10003));
                    const float v10025 = (v10003 + v9995) * 0.5f;
                    const float v10028 = (v9995 - v10003) * 0.5f;
                    p10039 = v10028;
                    p10040 = mad(v10025, v10019, 0.5f);
                    p10041 = mad(0.49803922f, v10008, 0.5019608f * ((float)p5509));
                    p10042 = v10019;
                    p10043 = v10025;
                    p10044 = v9995;
                    p10045 = v10008;
                    p10046 = mul0(0.33333334f, p5513);
                    p10047 = v9954;
                    p10048 = 0.003921569f * ((float)(((((uint)(15.0f * saturate(p9920 + v9975))) << 4u) | ((uint)(15.0f * saturate(v9975 + v8760)))) & 255u));
                    p10049 = 16u;
                    p10050 = mad(v10028, v10019, 0.5f);
                }
                [branch]
                if (select(v9929, v9544, false))
                {
                    p12280 = p10040;
                    p12281 = p10041;
                    p12282 = p10046;
                    p12283 = p10048;
                    p12284 = p10049;
                    p12285 = p10050;
                }
                else
                {
                    const uint v10154 = p8807 & 12u;
                    const bool v10155 = 12u == v10154;
                    float p10339;
                    float p10340;
                    float p10341;
                    float p10342;
                    float p10343;
                    float p10344;
                    float p10345;
                    float p10346;
                    uint p10347;
                    float p10348;
                    [branch]
                    if (select(v10155, false, true))
                    {
                        p10339 = p10039;
                        p10340 = asfloat(v10154);
                        p10341 = p10041;
                        p10342 = p10042;
                        p10343 = p10043;
                        p10344 = p10044;
                        p10345 = p10045;
                        p10346 = p10046;
                        p10347 = p10049;
                        p10348 = p10050;
                    }
                    else
                    {
                        const bool v10166 = select(v9929, 0u == v9167, !and(v9699, v9544));
                        const bool v10167 = and(v10155, v10166);
                        const float v10169 = select(and(0.0f <= v9497, v10167), 1.0f, -1.0f);
                        const float v10174 = select(v9489 == 0.0f, 0.0f, v9489 * v10169);
                        const float v10175 = rcp(v10169 + v9497);
                        const float v10185 = mul0(v10175, p10045);
                        const float v10187 = mad(v9079, 0.015748031f, -0.007874016f);
                        const float v10191 = mul0(v10185, v9489);
                        const float v10216 = mad(v9079, 0.019354839f, -0.009677419f);
                        const float v10226 = saturate(v10216 + p6872);
                        const float v10230 = (float)(int)((uint)(int)(127.0f * min(1.0f, max(-1.0f, mad(1.4142135f, mad(p8686, v10174, mad(p8688, mad(mul0(v10174, v9489), v10175, -1.0f), mul0(p8687, select(v10191 == 0.0f, 0.0f, v10191 * v10169)))), v10187)))));
                        const float v10231 = 0.007874016f * ((float)(int)((uint)(int)(127.0f * min(1.0f, max(-1.0f, mad(1.4142135f, mad(p8686, p10045, mad(p8688, v10191, mul0(p8687, mad(v10185, p10045, -v10169)))), v10187))))));
                        const float v10233 = 0.007874016f * v10230;
                        const float v10237 = saturate(v10216 + p6873);
                        const float v10243 = abs(v10231);
                        const float v10244 = abs(v10233);
                        const bool v10245 = v10243 < v10244;
                        const bool v10255 = 0.0f > (v10233 * v10231);
                        const float v10262 = select(select(v10255, select(v10245, false, v10167), and(v10245, v10167)), 1.0f, 0.0f);
                        const float v10267 = saturate(v10216 + p9917);
                        const bool v10271 = 0.0031308f < v10237;
                        const float v10279 = select(and(v10271, v10166), mad(exp2(0.41666666f * log2(v10237)), 1.055f, -0.055f), v10237);
                        const bool v10285 = 0.0031308f < v10226;
                        const float v10293 = select(and(v10285, v10166), mad(exp2(0.41666666f * log2(v10226)), 1.055f, -0.055f), v10226);
                        const bool v10299 = 0.0031308f < v10267;
                        const float v10307 = select(and(v10299, v10166), mad(exp2(0.41666666f * log2(v10267)), 1.055f, -0.055f), v10267);
                        const uint v10323 = (uint)(31.0f * select(select(v10285, false, v10166), 12.92f * v10293, v10293));
                        const uint v10326 = (v10323 << 5u) | ((uint)(31.0f * select(select(v10271, false, v10166), 12.92f * v10279, v10279)));
                        p10339 = 0.003921569f * ((float)((((((uint)(31.0f * select(select(v10299, false, v10166), 12.92f * v10307, v10307))) << 10u) | v10326) >> 8u) & 255u));
                        p10340 = 0.003921569f * ((float)(v10326 & 255u));
                        p10341 = asfloat(v10323);
                        p10342 = v10231;
                        p10343 = v10233;
                        p10344 = v10216;
                        p10345 = v10262;
                        p10346 = minz(v10243, v10244);
                        p10347 = 18u;
                        p10348 = mad(0.5019608f, v10262, mad(0.24901961f, select(and(v10255, v10167), asfloat(asuint(p10047) ^ 0x80000000u), p10047), 0.24901961f));
                    }
                    float p12273;
                    float p12274;
                    float p12275;
                    float p12276;
                    uint p12277;
                    float p12278;
                    [branch]
                    if (v10155)
                    {
                        p12273 = p10339;
                        p12274 = p10340;
                        p12275 = p10346;
                        p12276 = p10048;
                        p12277 = p10347;
                        p12278 = p10348;
                    }
                    else
                    {
                        const uint v10350 = p8807 & 10u;
                        const bool v10351 = 10u == v10350;
                        const bool v10353 = and(v9699, v9544);
                        const bool v10360 = and(v10351, select(v9929, 0u == v9167, !v10353));
                        const float v10363 = mul0(0.33333334f, p5513);
                        const float v10365 = select(v10360, v10363, p10348);
                        const float v10373 = select(v10360, saturate(p5511), asfloat(v10350));
                        const float v10375 = select(v10360, 1.0f, p10346);
                        const uint v10376 = select(v10360, 20u, p10347);
                        [branch]
                        if (v10351)
                        {
                            p12273 = p10339;
                            p12274 = v10373;
                            p12275 = v10375;
                            p12276 = p10048;
                            p12277 = v10376;
                            p12278 = v10365;
                        }
                        else
                        {
                            uint buf_a41_at;
                            ByteAddressBuffer buf_a41 = open_raw(tabA41.x, buf_a41_at);
                            const uint v10380 = p8807 & 576u;
                            const bool v10381 = 0u != v10376;
                            const bool v10382 = 0u != v9151;
                            const bool v10383 = 576u == v10380;
                            const bool v10384 = select(v10381, false, true);
                            const bool v10385 = and(v10383, v10382);
                            float p10497;
                            float p10498;
                            float p10499;
                            float p10500;
                            float p10501;
                            uint p10502;
                            float p10503;
                            [branch]
                            if (select(v10385, v10384, true))
                            {
                                p10497 = asfloat(v10380);
                                p10498 = v10373;
                                p10499 = p10341;
                                p10500 = p10342;
                                p10501 = v10375;
                                p10502 = v10376;
                                p10503 = v10365;
                            }
                            else
                            {
                                const uint r467 = buf_a41.Load(raw_off(buf_a41_at, 4u));
                                const float v10408 = min(6.5e+04f, mul0(asfloat(r467), p10341));
                                const float v10410 = min(6.5e+04f, mul0(asfloat(r467), p10342));
                                const float v10412 = min(6.5e+04f, mul0(asfloat(r467), p10344));
                                const float v10414 = min(v10408, 0.0f);
                                const float v10421 = select((asuint(v10408) & 0x7fffffffu) > 0x7f800000u, min(v10414, 65408.0f), max(v10414, min(max(v10408, 0.0f), 65408.0f)));
                                const float v10423 = min(v10410, 0.0f);
                                const float v10430 = select((asuint(v10410) & 0x7fffffffu) > 0x7f800000u, min(v10423, 65408.0f), max(v10423, min(max(v10410, 0.0f), 65408.0f)));
                                const float v10431 = min(v10412, 0.0f);
                                const float v10438 = select((asuint(v10412) & 0x7fffffffu) > 0x7f800000u, min(v10431, 65408.0f), max(v10431, min(max(v10412, 0.0f), 65408.0f)));
                                const uint v10459 = (0x7804000u + asuint(maxz(maxz(max(1.5258789e-05f, v10430), v10421), v10438))) & 0x7f800000u;
                                const uint v10475 = ((((asuint(asfloat(v10459) + v10438) << 18u) | ((v10459 << 4u) + 0x10000000u)) | (asuint(asfloat(v10459) + v10421) << 9u)) & 0xfffbfc00u) | (asuint(asfloat(v10459) + v10430) & 510u);
                                const float v10480 = (float)((v10475 >> 8u) & 255u);
                                const float v10484 = (float)((v10475 >> 16u) & 255u);
                                p10497 = 0.003921569f * ((float)(v10475 >> 24u));
                                p10498 = 0.003921569f * v10484;
                                p10499 = v10480;
                                p10500 = v10484;
                                p10501 = 0.003921569f * ((float)(v10475 & 255u));
                                p10502 = 23u;
                                p10503 = 0.003921569f * v10480;
                            }
                            float p12266;
                            float p12267;
                            float p12268;
                            float p12269;
                            uint p12270;
                            float p12271;
                            [branch]
                            if (select(v10385, v10381, false))
                            {
                                p12266 = p10497;
                                p12267 = p10498;
                                p12268 = p10343;
                                p12269 = p10501;
                                p12270 = p10502;
                                p12271 = p10503;
                            }
                            else
                            {
                                const uint v10506 = p8807 & 0x8040u;
                                const bool v10507 = 0x8040u == v10506;
                                const bool v10508 = select(v9185, v9544, true);
                                const bool v10509 = select(v9695, v9544, false);
                                const bool v10510 = select(v9185, v10509, true);
                                const bool v10516 = and(v10383, and(v10382, v10381));
                                const bool v10517 = or(v10516, select(v9929, v10508, v10510));
                                float p10745;
                                float p10746;
                                float p10747;
                                float p10748;
                                float p10749;
                                float p10750;
                                float p10751;
                                float p10752;
                                float p10753;
                                float p10754;
                                uint p10755;
                                float p10756;
                                uint p10757;
                                float p10758;
                                [branch]
                                if (select(v10507, v10517, true))
                                {
                                    p10745 = asfloat(v10506);
                                    p10746 = p10498;
                                    p10747 = p10499;
                                    p10748 = p10500;
                                    p10749 = p10343;
                                    p10750 = p10344;
                                    p10751 = p10345;
                                    p10752 = p10501;
                                    p10753 = p10047;
                                    p10754 = p9917;
                                    p10755 = p5509;
                                    p10756 = p6872;
                                    p10757 = p10502;
                                    p10758 = p10503;
                                }
                                else
                                {
                                    const uint r469 = buf_a41.Load(raw_off(buf_a41_at, 4u));
                                    const bool v10538 = and(v10507, select(v10516, false, select(v9929, and(v9185, 0u == v9167), and(v9185, !and(v9695, v9544)))));
                                    const float v10540 = select(and(0.0f <= v9497, v10538), 1.0f, -1.0f);
                                    const float v10542 = mad(v9079, 0.06451613f, -0.032258064f);
                                    const float v10547 = select(v9489 == 0.0f, 0.0f, v9489 * v10540);
                                    const float v10549 = rcp(v10540 + v9497);
                                    const uint v10554 = (uint)((float)((0xffffffffu + p5514) & 7u));
                                    const float v10576 = mul0(v10549, p10345);
                                    const float v10577 = min(6.5e+04f, mul0(asfloat(r469), p10500));
                                    const float v10579 = min(6.5e+04f, mul0(asfloat(r469), p10499));
                                    const float v10581 = min(6.5e+04f, mul0(asfloat(r469), p10344));
                                    const float v10587 = mul0(v10576, v9489);
                                    const float v10590 = min(v10577, 0.0f);
                                    const float v10597 = select((asuint(v10577) & 0x7fffffffu) > 0x7f800000u, min(v10590, 65408.0f), max(v10590, min(max(v10577, 0.0f), 65408.0f)));
                                    const float v10598 = min(v10579, 0.0f);
                                    const float v10605 = select((asuint(v10579) & 0x7fffffffu) > 0x7f800000u, min(v10598, 65408.0f), max(v10598, min(max(v10579, 0.0f), 65408.0f)));
                                    const float v10607 = min(v10581, 0.0f);
                                    const float v10614 = select((asuint(v10581) & 0x7fffffffu) > 0x7f800000u, min(v10607, 65408.0f), max(v10607, min(max(v10581, 0.0f), 65408.0f)));
                                    const float v10632 = maxz(max(1.5258789e-05f, v10597), v10605);
                                    const float v10652 = mad(1.4142135f, mad(p8686, p10345, mad(p8688, v10587, mul0(p8687, mad(v10576, p10345, -v10540)))), v10542);
                                    const uint v10656 = (0x7804000u + asuint(maxz(v10632, v10614))) & 0x7f800000u;
                                    const uint v10660 = (v10554 << 8u) & 512u;
                                    const uint v10672 = (v10656 << 4u) + 0x10000000u;
                                    const float v10687 = (float)(int)((uint)(int)(31.0f * min(1.0f, max(-1.0f, mad(1.4142135f, mad(p8686, v10547, mad(p8688, mad(mul0(v10547, v9489), v10549, -1.0f), mul0(p8687, select(v10587 == 0.0f, 0.0f, v10587 * v10540)))), v10542)))));
                                    const float v10690 = 0.032258064f * ((float)(int)((uint)(int)(31.0f * min(1.0f, max(-1.0f, v10652)))));
                                    const float v10692 = 0.032258064f * v10687;
                                    const uint v10695 = (((v10660 | (v10554 & 1u)) | ((v10554 << 16u) & 0x40000u)) | (asuint(asfloat(v10656) + v10597) & 510u)) | ((((asuint(asfloat(v10656) + v10614) << 18u) | v10672) | (asuint(asfloat(v10656) + v10605) << 9u)) & 0xfffbfc00u);
                                    const float v10698 = abs(v10690);
                                    const float v10699 = abs(v10692);
                                    const float v10710 = (float)(v10695 & 255u);
                                    const float v10726 = (float)((v10695 >> 8u) & 255u);
                                    const float v10730 = (float)((v10695 >> 16u) & 255u);
                                    const float v10734 = (float)((select(and(0.0f > v10690, v10538), 2u, 0u) | select(and(v10698 < v10699, v10538), 1u, 0u)) | select(and(0.0f > v10692, v10538), 4u, 0u));
                                    p10745 = 0.003921569f * ((float)(v10695 >> 24u));
                                    p10746 = 0.003921569f * v10730;
                                    p10747 = v10726;
                                    p10748 = v10734;
                                    p10749 = mad(0.1254902f, v10734, mul0(0.12156863f, min(v10698, v10699)));
                                    p10750 = v10730;
                                    p10751 = v10710;
                                    p10752 = 0.003921569f * v10710;
                                    p10753 = asfloat(v10660);
                                    p10754 = asfloat(v10672);
                                    p10755 = asuint(v10632);
                                    p10756 = v10652;
                                    p10757 = 24u;
                                    p10758 = 0.003921569f * v10726;
                                }
                                const bool v10759 = or(v9185, v9544);
                                const bool v10762 = select(v9929, v10759, v9185);
                                [branch]
                                if (select(v10507, or(v10516, v10762), false))
                                {
                                    p12266 = p10745;
                                    p12267 = p10746;
                                    p12268 = p10749;
                                    p12269 = p10752;
                                    p12270 = p10757;
                                    p12271 = p10758;
                                }
                                else
                                {
                                    const bool v10781 = 0u != (p8807 & 1u);
                                    const bool v10783 = or(v9697, 0u == v9167);
                                    const bool v10784 = or(v9185, v10783);
                                    float p10886;
                                    float p10887;
                                    float p10888;
                                    float p10889;
                                    float p10890;
                                    float p10891;
                                    uint p10892;
                                    [branch]
                                    if (select(v10781, or(v10516, select(v10507, or(v9929, v10784), or(v9929, select(v9695, v10784, v10783)))), true))
                                    {
                                        p10886 = 0.0f;
                                        p10887 = 0.0f;
                                        p10888 = p10747;
                                        p10889 = p10748;
                                        p10890 = 0.0f;
                                        p10891 = p10048;
                                        p10892 = 8u;
                                    }
                                    else
                                    {
                                        const float v10810 = rcp((abs(p8810) + abs(p8808)) + abs(p8809));
                                        const float v10822 = saturate(mul0(p8809, -v10810));
                                        const bool v10829 = select(v9697, false, v9544);
                                        const bool v10830 = select(v9185, false, v10829);
                                        const bool v10847 = and(v10781, select(v10516, false, select(v10507, select(v9929, false, v10830), select(v9929, false, select(v9695, v10830, v10829)))));
                                        const uint v10849 = asuint(v10822) ^ 0x80000000u;
                                        const uint v10862 = (uint)mad(2047.5f, mad(p8808, v10810, select(and(0.0f <= mul0(p8808, v10810), v10847), v10822, asfloat(v10849))), 2047.5f);
                                        const uint v10868 = (((uint)mad(2047.5f, mad(p8810, v10810, select(and(0.0f <= mul0(p8810, v10810), v10847), v10822, asfloat(v10849))), 2047.5f)) << 12u) | v10862;
                                        const float v10873 = (float)((v10868 >> 8u) & 255u);
                                        const float v10877 = (float)((v10868 >> 16u) & 255u);
                                        p10886 = 0.003921569f * v10877;
                                        p10887 = 0.003921569f * v10873;
                                        p10888 = v10873;
                                        p10889 = v10877;
                                        p10890 = 0.003921569f * ((float)(v10862 & 255u));
                                        p10891 = mad(0.49803922f, v8760, 0.5019608f * ((float)(p10755 & 255u)));
                                        p10892 = 1u;
                                    }
                                    const bool v10893 = or(v10516, v9544);
                                    const bool v10894 = or(v10516, v10759);
                                    float p12253;
                                    float p12254;
                                    float p12255;
                                    uint p12256;
                                    float p12257;
                                    [branch]
                                    if (select(v10781, select(v10507, v10894, v10893), false))
                                    {
                                        p12253 = p10886;
                                        p12254 = p10887;
                                        p12255 = p10890;
                                        p12256 = p10892;
                                        p12257 = p10758;
                                    }
                                    else
                                    {
                                        const bool v10902 = 0u != v9278;
                                        const bool v10903 = or(v9544, v10902);
                                        const bool v10904 = select(v9697, v10903, v10902);
                                        const bool v10913 = or(v9185, v10903);
                                        float p12247;
                                        float p12248;
                                        uint p12249;
                                        float p12250;
                                        float p12251;
                                        [branch]
                                        if (or(v10516, select(v10781, select(v10507, v10913, v10903), select(v10507, select(v9929, v10913, or(v9185, v10904)), select(v9929, v10903, select(v9699, v10903, v10904))))))
                                        {
                                            p12247 = p10754;
                                            p12248 = p10756;
                                            p12249 = 7u;
                                            p12250 = p6873;
                                            p12251 = p9399;
                                        }
                                        else
                                        {
                                            const bool v10935 = 1u == ((p8807 >> 2u) & 1u);
                                            const bool v10937 = select(v9545, v9544, true);
                                            const bool v10938 = select(v9546, v10937, 0u == v9155);
                                            const bool v10946 = or(v9185, v10937);
                                            float p11096;
                                            float p11097;
                                            float p11098;
                                            float p11099;
                                            float p11100;
                                            uint p11101;
                                            float p11102;
                                            float p11103;
                                            [branch]
                                            if (select(v10935, select(v10781, select(v10507, v10946, v10937), select(v10507, select(v9929, v10946, or(v9185, v10938)), select(v9929, v10937, select(v9699, v10937, v10938)))), true))
                                            {
                                                p11096 = p10888;
                                                p11097 = p10889;
                                                p11098 = p10750;
                                                p11099 = p10754;
                                                p11100 = p10756;
                                                p11101 = 7u;
                                                p11102 = p6873;
                                                p11103 = p9399;
                                            }
                                            else
                                            {
                                                const bool v10968 = select(v9544, false, v9279);
                                                const bool v10969 = and(v9545, v10968);
                                                const bool v10971 = and(v9545, select(v9546, v10968, v9279));
                                                const bool v10981 = select(v9185, false, v10969);
                                                const bool v11001 = and(v10935, select(v10781, select(v10507, v10981, v10969), select(v10507, select(v9929, v10981, select(v9185, false, v10971)), select(v9929, v10969, select(v9699, v10969, v10971)))));
                                                const float v11003 = select(and(0.0f <= v9497, v11001), 1.0f, -1.0f);
                                                const float v11008 = select(v9489 == 0.0f, 0.0f, v9489 * v11003);
                                                const float v11009 = rcp(v11003 + v9497);
                                                const float v11019 = mul0(v11009, p10751);
                                                const float v11024 = mul0(v11019, v9489);
                                                const float v11028 = select(v11024 == 0.0f, 0.0f, v11024 * v11003);
                                                const float v11043 = mad(v9079, 0.015748031f, -0.007874016f);
                                                const float v11062 = 0.007874016f * ((float)(int)((uint)(int)(127.0f * min(1.0f, max(-1.0f, mad(1.4142135f, mad(p8686, v11008, mad(p8688, mad(mul0(v11008, v9489), v11009, -1.0f), mul0(p8687, v11028))), v11043))))));
                                                const float v11063 = 0.007874016f * ((float)(int)((uint)(int)(127.0f * min(1.0f, max(-1.0f, mad(1.4142135f, mad(p8686, p10751, mad(p8688, v11024, mul0(p8687, mad(v11019, p10751, -v11003)))), v11043))))));
                                                const float v11068 = v11062 * v11063;
                                                const float v11070 = abs(v11063);
                                                const float v11071 = abs(v11062);
                                                const bool v11072 = v11070 < v11071;
                                                const bool v11082 = 0.0f > v11068;
                                                p11096 = v11068;
                                                p11097 = v11024;
                                                p11098 = v11028;
                                                p11099 = 0.0f;
                                                p11100 = mad(0.5019608f, select(select(v11082, select(v11072, false, v11001), and(v11072, v11001)), 1.0f, 0.0f), mad(0.24901961f, select(and(v11082, v11001), asfloat(asuint(p10753) ^ 0x80000000u), p10753), 0.24901961f));
                                                p11101 = 2u;
                                                p11102 = minz(v11070, v11071);
                                                p11103 = 0.0f;
                                            }
                                            const bool v11104 = or(v9545, v9544);
                                            const bool v11105 = select(v9699, v11104, v9545);
                                            const bool v11109 = select(v9929, v11104, v11105);
                                            const bool v11110 = or(v9185, v9545);
                                            const bool v11111 = or(v9185, v11104);
                                            const bool v11114 = select(v9929, v11111, v11110);
                                            [branch]
                                            if (select(v10935, select(v10781, select(v10507, v11111, v11104), select(v10507, v11114, v11109)), false))
                                            {
                                                p12247 = p11099;
                                                p12248 = p11100;
                                                p12249 = p11101;
                                                p12250 = p11102;
                                                p12251 = p11103;
                                            }
                                            else
                                            {
                                                const bool v11134 = 1u == ((p8807 >> 1u) & 1u);
                                                const bool v11135 = 0u == v9167;
                                                const bool v11207 = select(v10781, select(v10507, and(v9924, !v11111), and(v9924, !v11104)), select(v10507, and(v9924, select(v9925, !v11111, !v11110)), and(v9924, select(v9925, !v11104, select(v9699, !v11104, 0u == v9155)))));
                                                const bool v11208 = select(v10935, v11207, select(v10781, select(v10507, and(v9924, !v10759), and(v9924, v11135)), select(v10507, and(v9924, select(v9925, !v10759, v9147 == v9181)), and(v9924, select(v9925, v11135, !v10353)))));
                                                const bool v11209 = and(v11134, v11208);
                                                const float v11210 = select(v11209, 1.0f, p11103);
                                                const float v11212 = select(v11209, v10363, p11100);
                                                const float v11219 = select(v11209, saturate(p5511), p11099);
                                                const uint v11221 = select(v11209, 3u, p11101);
                                                const bool v11225 = or(v9924, v9185);
                                                const bool v11231 = or(v9924, v9544);
                                                const bool v11232 = or(v9924, v10759);
                                                const bool v11239 = or(v9924, v11105);
                                                const bool v11240 = or(v9924, v11110);
                                                const bool v11246 = or(v9924, v11104);
                                                const bool v11247 = or(v9924, v11111);
                                                [branch]
                                                if (select(v11134, select(v10935, select(v10781, select(v10507, v11247, v11246), select(v10507, v11240, v11239)), select(v10781, select(v10507, v11232, v11231), select(v10507, v11225, v9924))), false))
                                                {
                                                    p12247 = v11219;
                                                    p12248 = v11212;
                                                    p12249 = v11221;
                                                    p12250 = select(v11209, 1.0f, p11102);
                                                    p12251 = v11210;
                                                }
                                                else
                                                {
                                                    const bool v11257 = or(v10381, v9544);
                                                    const bool v11259 = or(v10381, v11104);
                                                    const bool v11261 = or(v10381, v11231);
                                                    const bool v11263 = or(v10381, v11246);
                                                    const bool v11267 = 1u == ((p8807 >> 15u) & 1u);
                                                    const bool v11275 = select(v9185, v11104, true);
                                                    const bool v11276 = select(v9695, v11104, v9545);
                                                    const bool v11277 = select(v9185, v11276, true);
                                                    const bool v11307 = select(v11267, or(v10507, select(v11134, select(v10935, select(v10781, or(v9924, v11275), or(v9924, v11277)), select(v10781, or(v9924, v10508), or(v9924, v10510))), select(v10935, select(v10781, v11275, select(v9929, v11275, v11277)), select(v10781, v10508, v10517)))), true);
                                                    float p11567;
                                                    float p11568;
                                                    float p11569;
                                                    float p11570;
                                                    float p11571;
                                                    uint p11572;
                                                    [branch]
                                                    if (v11307)
                                                    {
                                                        p11567 = p11096;
                                                        p11568 = p11097;
                                                        p11569 = p11098;
                                                        p11570 = v11219;
                                                        p11571 = v11212;
                                                        p11572 = v11221;
                                                    }
                                                    else
                                                    {
                                                        const uint v11312 = ((p5514 << 3u) + 248u) & 248u;
                                                        const bool v11313 = 0u == (p8807 & 0x10000u);
                                                        uint p11490;
                                                        float p11491;
                                                        float p11492;
                                                        float p11493;
                                                        float p11494;
                                                        float p11495;
                                                        uint p11496;
                                                        [branch]
                                                        if (select(v11313, select(v11134, select(v10935, select(v10781, v11246, or(v9924, v11276)), select(v10781, v11231, or(v9924, v10509))), select(v10935, select(v10781, v11104, select(v9929, v11104, v11276)), select(v10781, v10893, select(v9929, v9544, v10509)))), true))
                                                        {
                                                            p11490 = v11312;
                                                            p11491 = p11096;
                                                            p11492 = p11097;
                                                            p11493 = p11098;
                                                            p11494 = v11219;
                                                            p11495 = v11212;
                                                            p11496 = v11221;
                                                        }
                                                        else
                                                        {
                                                            const bool v11342 = select(v9544, false, v9279);
                                                            const bool v11344 = and(v9185, v11342);
                                                            const bool v11346 = and(v9185, select(v9695, v11342, select(v9697, v11342, v9279)));
                                                            const bool v11364 = select(v9545, false, v11342);
                                                            const bool v11365 = and(v9185, v11364);
                                                            const bool v11367 = and(v9185, select(v9695, v11364, select(v9545, false, v9279)));
                                                            const bool v11399 = select(v10507, false, select(v11134, select(v10935, select(v10781, select(v9924, false, v11365), select(v9924, false, v11367)), select(v10781, select(v9924, false, v11344), select(v9924, false, v11346))), select(v10935, select(v10781, v11365, select(v9929, v11365, v11367)), select(v10781, v11344, select(v9929, v11344, v11346)))));
                                                            const bool v11401 = and(v11313, and(v11267, v11399));
                                                            const float v11403 = select(and(0.0f <= v9497, v11401), 1.0f, -1.0f);
                                                            const float v11408 = select(v9489 == 0.0f, 0.0f, v9489 * v11403);
                                                            const float v11409 = rcp(v11403 + v9497);
                                                            const float v11419 = mul0(v11409, p10751);
                                                            const float v11421 = mad(v9079, 0.007843138f, -0.003921569f);
                                                            const float v11425 = mul0(v11419, v9489);
                                                            const float v11459 = (float)(int)((uint)(int)(255.0f * min(1.0f, max(-1.0f, mad(1.4142135f, mad(p8686, v11408, mad(p8688, mad(mul0(v11408, v9489), v11409, -1.0f), mul0(p8687, select(v11425 == 0.0f, 0.0f, v11425 * v11403)))), v11421)))));
                                                            const float v11460 = 0.003921569f * ((float)(int)((uint)(int)(255.0f * min(1.0f, max(-1.0f, mad(1.4142135f, mad(p8686, p10751, mad(p8688, v11425, mul0(p8687, mad(v11419, p10751, -v11403)))), v11421))))));
                                                            const float v11461 = 0.003921569f * v11459;
                                                            const float v11463 = abs(v11460);
                                                            const float v11464 = abs(v11461);
                                                            const float v11476 = select(and(v11463 < v11464, v11401), 1e-45f, 0.0f);
                                                            const float v11483 = select(and(0.0f > v11461, v11401), 6e-45f, 0.0f);
                                                            const float v11486 = (float)(((asuint(v11476) | v11312) | select(and(0.0f > v11460, v11401), 2u, 0u)) | asuint(v11483));
                                                            p11490 = asuint(v11486);
                                                            p11491 = v11461;
                                                            p11492 = v11476;
                                                            p11493 = v11483;
                                                            p11494 = minz(v11463, v11464);
                                                            p11495 = 0.003921569f * v11486;
                                                            p11496 = 11u;
                                                        }
                                                        const bool v11497 = 0u == v9167;
                                                        const bool v11518 = select(v9695, !v11104, 0u == v9155);
                                                        const bool v11558 = select(v11134, select(v10935, select(v10781, select(v10385, !v11263, !v11246), select(v9924, false, v11518)), select(v10781, select(v10385, !v11261, !v11231), select(v9924, false, !and(v9695, v9544)))), select(v10935, select(v10781, select(v10385, !v11259, !v11104), select(v9929, !v11104, v11518)), select(v10781, select(v10385, !v11257, v11497), select(v9929, v11497, !and(v9695, v9544)))));
                                                        const bool v11559 = select(v11313, false, v11558);
                                                        p11567 = p11491;
                                                        p11568 = p11492;
                                                        p11569 = p11493;
                                                        p11570 = p11494;
                                                        p11571 = select(v11559, 0.003921569f * ((float)(p11490 & 255u)), p11495);
                                                        p11572 = select(v11559, 12u, p11496);
                                                    }
                                                    float p12241;
                                                    float p12242;
                                                    float p12243;
                                                    uint p12244;
                                                    float p12245;
                                                    [branch]
                                                    if (select(v11267, select(v11134, select(v10935, select(v10781, v11247, v11240), select(v10781, v11232, v11225)), select(v10935, select(v10781, v11111, v11114), select(v10781, v10894, v10762))), false))
                                                    {
                                                        p12241 = p10752;
                                                        p12242 = p11570;
                                                        p12243 = p11571;
                                                        p12244 = p11572;
                                                        p12245 = v11210;
                                                    }
                                                    else
                                                    {
                                                        const bool v11592 = 1u == ((p8807 >> 6u) & 1u);
                                                        const bool v11593 = select(v10381, v10762, true);
                                                        const bool v11600 = select(v10381, v10759, true);
                                                        const bool v11608 = select(v10381, v11114, true);
                                                        const bool v11615 = select(v10381, v11111, true);
                                                        const bool v11624 = select(v10381, v11225, true);
                                                        const bool v11631 = select(v10381, v11232, true);
                                                        const bool v11639 = select(v10381, v11240, true);
                                                        const bool v11646 = select(v10381, v11247, true);
                                                        const bool v11654 = select(v11134, select(v10935, select(v10781, select(v10507, v11646, select(v10381, v11246, true)), select(v10507, v11639, select(v10381, v11239, true))), select(v10781, select(v10507, v11631, select(v10381, v11231, true)), select(v10507, v11624, select(v10381, v9924, true)))), select(v10935, select(v10781, select(v10507, v11615, select(v10381, v11104, true)), select(v10507, v11608, select(v10381, v11109, true))), select(v10781, select(v10507, v11600, select(v10381, v9544, true)), select(v10507, v11593, v10384))));
                                                        float p11781;
                                                        float p11782;
                                                        float p11783;
                                                        uint p11784;
                                                        float p11785;
                                                        [branch]
                                                        if (select(v11592, or(v10385, select(v11267, select(v11134, select(v10935, select(v10781, v11646, v11639), select(v10781, v11631, v11624)), select(v10935, select(v10781, v11615, v11608), select(v10781, v11600, v11593))), v11654)), true))
                                                        {
                                                            p11781 = p10752;
                                                            p11782 = p11570;
                                                            p11783 = p11571;
                                                            p11784 = p11572;
                                                            p11785 = v11210;
                                                        }
                                                        else
                                                        {
                                                            const uint r471 = buf_a41.Load(raw_off(buf_a41_at, 4u));
                                                            const float v11694 = min(6.5e+04f, mul0(asfloat(r471), p11567));
                                                            const float v11696 = min(6.5e+04f, mul0(asfloat(r471), p11568));
                                                            const float v11698 = min(6.5e+04f, mul0(asfloat(r471), p11569));
                                                            const float v11700 = min(v11694, 0.0f);
                                                            const float v11707 = select((asuint(v11694) & 0x7fffffffu) > 0x7f800000u, min(v11700, 65408.0f), max(v11700, min(max(v11694, 0.0f), 65408.0f)));
                                                            const float v11709 = min(v11696, 0.0f);
                                                            const float v11716 = select((asuint(v11696) & 0x7fffffffu) > 0x7f800000u, min(v11709, 65408.0f), max(v11709, min(max(v11696, 0.0f), 65408.0f)));
                                                            const float v11717 = min(v11698, 0.0f);
                                                            const float v11724 = select((asuint(v11698) & 0x7fffffffu) > 0x7f800000u, min(v11717, 65408.0f), max(v11717, min(max(v11698, 0.0f), 65408.0f)));
                                                            const uint v11745 = (0x7804000u + asuint(maxz(maxz(max(1.5258789e-05f, v11716), v11707), v11724))) & 0x7f800000u;
                                                            const uint v11761 = ((((asuint(asfloat(v11745) + v11724) << 18u) | ((v11745 << 4u) + 0x10000000u)) | (asuint(asfloat(v11745) + v11707) << 9u)) & 0xfffbfc00u) | (asuint(asfloat(v11745) + v11716) & 510u);
                                                            p11781 = 0.003921569f * ((float)(v11761 & 255u));
                                                            p11782 = 0.003921569f * ((float)((v11761 >> 16u) & 255u));
                                                            p11783 = 0.003921569f * ((float)((v11761 >> 8u) & 255u));
                                                            p11784 = 4u;
                                                            p11785 = 0.003921569f * ((float)(v11761 >> 24u));
                                                        }
                                                        const bool v11798 = 0u == v9167;
                                                        const bool v11805 = select(v9929, v11798, !v10353);
                                                        const bool v11806 = select(v10381, false, v11805);
                                                        const bool v11812 = select(v9929, !v10759, v9147 == v9181);
                                                        const bool v11813 = select(v10381, false, v11812);
                                                        const bool v11814 = select(v10385, v11813, v11812);
                                                        const bool v11832 = select(v10385, !or(v10381, v10759), !v10759);
                                                        const bool v11843 = select(v9699, !v11104, 0u == v9155);
                                                        const bool v11847 = select(v9929, !v11104, v11843);
                                                        const bool v11848 = select(v10381, false, v11847);
                                                        const bool v11854 = select(v9929, !v11111, !v11110);
                                                        const bool v11855 = select(v10381, false, v11854);
                                                        const bool v11856 = select(v10385, v11855, v11854);
                                                        const bool v11874 = select(v10385, !or(v10381, v11111), !v11111);
                                                        const bool v11883 = select(v10935, select(v10781, select(v10507, v11874, select(v10385, !v11259, !v11104)), select(v10507, v11856, select(v10385, v11848, v11847))), select(v10781, select(v10507, v11832, select(v10385, !v11257, v11798)), select(v10507, v11814, select(v10385, v11806, v11805))));
                                                        const bool v11884 = select(v9924, false, !v10353);
                                                        const bool v11885 = select(v10381, false, v11884);
                                                        const bool v11890 = select(v10381, false, !or(v9924, v9185));
                                                        const bool v11891 = select(v10385, v11890, !or(v9924, v9185));
                                                        const bool v11906 = select(v10385, !or(v10381, v11232), !v11232);
                                                        const bool v11917 = select(v9924, false, v11843);
                                                        const bool v11918 = select(v10381, false, v11917);
                                                        const bool v11923 = select(v10381, false, !or(v9924, v11110));
                                                        const bool v11924 = select(v10385, v11923, !or(v9924, v11110));
                                                        const bool v11939 = select(v10385, !or(v10381, v11247), !v11247);
                                                        const bool v11950 = select(v10935, select(v10781, select(v10507, v11939, select(v10385, !v11263, !v11246)), select(v10507, v11924, select(v10385, v11918, v11917))), select(v10781, select(v10507, v11906, select(v10385, !v11261, !v11231)), select(v10507, v11891, select(v10385, v11885, v11884))));
                                                        const bool v11998 = select(v11134, select(v10935, select(v10781, select(v10507, !or(v10381, v11247), !v11263), select(v10507, v11923, v11918)), select(v10781, select(v10507, !or(v10381, v11232), !v11261), select(v10507, v11890, v11885))), select(v10935, select(v10781, select(v10507, !or(v10381, v11111), !v11259), select(v10507, v11855, v11848)), select(v10781, select(v10507, !or(v10381, v10759), !v11257), select(v10507, v11813, v11806))));
                                                        const bool v12013 = select(v11134, select(v10935, select(v10781, !or(v10381, v11247), v11923), select(v10781, !or(v10381, v11232), v11890)), select(v10935, select(v10781, !or(v10381, v11111), v11855), select(v10781, !or(v10381, v10759), v11813)));
                                                        const bool v12015 = select(v11592, select(v11267, v12013, v11998), select(v11267, select(v11134, select(v10935, select(v10781, v11939, v11924), select(v10781, v11906, v11891)), select(v10935, select(v10781, v11874, v11856), select(v10781, v11832, v11814))), select(v11134, v11950, v11883)));
                                                        const bool v12022 = select(v9544, false, v9279);
                                                        const bool v12023 = select(v9697, v12022, v9279);
                                                        const bool v12024 = select(v9699, v12022, v12023);
                                                        const bool v12030 = select(v9929, v12022, v12024);
                                                        const bool v12031 = select(v10381, false, v12030);
                                                        const bool v12033 = select(v9185, false, v12023);
                                                        const bool v12034 = select(v9185, false, v12022);
                                                        const bool v12037 = select(v9929, v12034, v12033);
                                                        const bool v12038 = select(v10381, false, v12037);
                                                        const bool v12039 = select(v10385, v12038, v12037);
                                                        const bool v12054 = select(v10381, false, v12022);
                                                        const bool v12056 = select(v10381, false, v12034);
                                                        const bool v12057 = select(v10385, v12056, v12034);
                                                        const bool v12066 = select(v9545, false, v9279);
                                                        const bool v12067 = select(v9545, false, v12022);
                                                        const bool v12068 = select(v9699, v12067, v12066);
                                                        const bool v12072 = select(v9929, v12067, v12068);
                                                        const bool v12073 = select(v10381, false, v12072);
                                                        const bool v12075 = select(v9185, false, v12066);
                                                        const bool v12076 = select(v9185, false, v12067);
                                                        const bool v12079 = select(v9929, v12076, v12075);
                                                        const bool v12080 = select(v10381, false, v12079);
                                                        const bool v12081 = select(v10385, v12080, v12079);
                                                        const bool v12096 = select(v10381, false, v12067);
                                                        const bool v12098 = select(v10381, false, v12076);
                                                        const bool v12099 = select(v10385, v12098, v12076);
                                                        const bool v12109 = select(v9924, false, v12024);
                                                        const bool v12110 = select(v10381, false, v12109);
                                                        const bool v12112 = select(v9924, false, v12033);
                                                        const bool v12113 = select(v10381, false, v12112);
                                                        const bool v12114 = select(v10385, v12113, v12112);
                                                        const bool v12124 = select(v9924, false, v12022);
                                                        const bool v12125 = select(v10381, false, v12124);
                                                        const bool v12127 = select(v9924, false, v12034);
                                                        const bool v12128 = select(v10381, false, v12127);
                                                        const bool v12129 = select(v10385, v12128, v12127);
                                                        const bool v12140 = select(v9924, false, v12068);
                                                        const bool v12141 = select(v10381, false, v12140);
                                                        const bool v12143 = select(v9924, false, v12075);
                                                        const bool v12144 = select(v10381, false, v12143);
                                                        const bool v12145 = select(v10385, v12144, v12143);
                                                        const bool v12155 = select(v9924, false, v12067);
                                                        const bool v12156 = select(v10381, false, v12155);
                                                        const bool v12158 = select(v9924, false, v12076);
                                                        const bool v12159 = select(v10381, false, v12158);
                                                        const bool v12160 = select(v10385, v12159, v12158);
                                                        const bool v12172 = select(v11134, select(v10935, select(v10781, select(v10507, v12160, select(v10385, v12156, v12155)), select(v10507, v12145, select(v10385, v12141, v12140))), select(v10781, select(v10507, v12129, select(v10385, v12125, v12124)), select(v10507, v12114, select(v10385, v12110, v12109)))), select(v10935, select(v10781, select(v10507, v12099, select(v10385, v12096, v12067)), select(v10507, v12081, select(v10385, v12073, v12072))), select(v10781, select(v10507, v12057, select(v10385, v12054, v12022)), select(v10507, v12039, select(v10385, v12031, v12030)))));
                                                        const bool v12219 = select(v11134, select(v10935, select(v10781, select(v10507, v12159, v12156), select(v10507, v12144, v12141)), select(v10781, select(v10507, v12128, v12125), select(v10507, v12113, v12110))), select(v10935, select(v10781, select(v10507, v12098, v12096), select(v10507, v12080, v12073)), select(v10781, select(v10507, v12056, v12054), select(v10507, v12038, v12031))));
                                                        const bool v12236 = select(v11592, select(v11267, select(v11134, select(v10935, select(v10781, v12159, v12144), select(v10781, v12128, v12113)), select(v10935, select(v10781, v12098, v12080), select(v10781, v12056, v12038))), v12219), select(v11267, select(v11134, select(v10935, select(v10781, v12160, v12145), select(v10781, v12129, v12114)), select(v10935, select(v10781, v12099, v12081), select(v10781, v12057, v12039))), v12172));
                                                        p12241 = select(v12015, 0.0f, p11781);
                                                        p12242 = select(v12015, 0.0f, p11782);
                                                        p12243 = select(v12015, 0.0f, p11783);
                                                        p12244 = select(v12015, select(v12236, p9538, 28u), p11784);
                                                        p12245 = select(v12015, 0.0f, p11785);
                                                    }
                                                    p12247 = p12242;
                                                    p12248 = p12243;
                                                    p12249 = p12244;
                                                    p12250 = p12241;
                                                    p12251 = p12245;
                                                }
                                            }
                                        }
                                        p12253 = p12251;
                                        p12254 = p12247;
                                        p12255 = p12248;
                                        p12256 = p12249;
                                        p12257 = p12250;
                                    }
                                    p12266 = p12253;
                                    p12267 = p12254;
                                    p12268 = p10891;
                                    p12269 = p12257;
                                    p12270 = p12256;
                                    p12271 = p12255;
                                }
                            }
                            p12273 = p12266;
                            p12274 = p12267;
                            p12275 = p12269;
                            p12276 = p12268;
                            p12277 = p12270;
                            p12278 = p12271;
                        }
                    }
                    p12280 = p12274;
                    p12281 = p12278;
                    p12282 = p12275;
                    p12283 = p12276;
                    p12284 = p12277;
                    p12285 = p12273;
                }
            }
            p12287 = p12285;
            p12288 = p12280;
            p12289 = p12282;
            p12290 = p12283;
            p12291 = p12284;
            p12292 = p12281;
        }
        const uint2 r453 = frameBuf.Load2(raw_off(frameBuf_at, 1728u));
        const float v8848 = rcp(asfloat(r453.y) - asfloat(r453.x));
        const uint v8854 = asuint(v8848) & 0x7fffffffu;
        const float v8866 = saturate(mul0(select(v8854 == 0x7f800000u, asfloat(v8854), v8848), max(max(p6875, p6874), p6876) - asfloat(r453.x)));
        const float v8872 = -v8866;
        const float v8847 = saturate(mad(0.04f, p6879, 0.04f));
        const float v8871 = v8866 * v8847;
        const float v8880 = mad(mad(v8847, v8872, p6876), p6870, v8871);
        const bool v8882 = or(or(0.0f < asfloat(p5517), 0.0f > asfloat(p5517)), or(or(0.0f < asfloat(p5518), 0.0f > asfloat(p5518)), or(0.0f < asfloat(p5519), 0.0f > asfloat(p5519))));
        const bool v8883 = or(or(0.0f < p5516, 0.0f > p5516), v8882);
        const float v8950 = mul0(select(v8883, mad(asfloat(p5517) - v8880, p5516, v8880), v8880), p6869);
        const float v8877 = saturate(1.0f - p6870);
        const float v8912 = select(v8883, mad(saturate(1.0f - max(max(asfloat(p5519), asfloat(p5518)), asfloat(p5517))) - v8877, p5516, v8877), v8877);
        const float v8946 = mul0(v8912 * p6875, p6869);
        const float v8942 = mul0(v8912 * p6874, p6869);
        const float v8938 = mul0(v8912 * p6876, p6869);
        const float v8878 = mad(mad(v8847, v8872, p6874), p6870, v8871);
        const float v8934 = mul0(select(v8883, mad(asfloat(p5518) - v8878, p5516, v8878), v8878), p6869);
        const float v8879 = mad(mad(v8847, v8872, p6875), p6870, v8871);
        const float v8930 = mul0(select(v8883, mad(asfloat(p5519) - v8879, p5516, v8879), v8879), p6869);
        float p12344;
        float p12345;
        float p12346;
        float p12347;
        float p12348;
        float p12349;
        [branch]
        if (!and(0u != (p8807 & 1u), v9544))
        {
            p12344 = v8946;
            p12345 = v8942;
            p12346 = v8938;
            p12347 = v8950;
            p12348 = v8934;
            p12349 = v8930;
        }
        else
        {
            const float v12302 = mad(v9079, 2.0f, -1.0f);
            const float v8764 = select(v8750, p5523, 1.0f);
            const float v8755 = select(v8750, p5522, 1.0f);
            const float v8767 = select(v8750, p5521, 1.0f);
            const float v12322 = mul0(0.003921569f * (1.0f - v8764), v12302);
            const float v12326 = mul0(0.003921569f * (1.0f - v8755), v12302);
            const float v12330 = mul0(0.003921569f * (1.0f - v8767), v12302);
            p12344 = saturate(mad(v8764, v8946, v12322));
            p12345 = saturate(mad(v8755, v8942, v12326));
            p12346 = saturate(mad(v8767, v8938, v12330));
            p12347 = saturate(mad(v8950, v8767, v12330));
            p12348 = saturate(mad(v8934, v8755, v12326));
            p12349 = saturate(mad(v8930, v8764, v12322));
        }
        const uint r473 = frameBuf.Load(raw_off(frameBuf_at, 1804u));
        const float v12371 = (float)(p12291 & 255u);
        float p12425;
        [branch]
        if ((r473 & 0x200000u) == 0u)
        {
            p12425 = v12371;
        }
        else
        {
            const uint r475 = buf_a14.Load(raw_off(buf_a14_at, (v503 << 5u) + 24u));
            uint p12419;
            if ((r475 & 0x20000u) == 0u)
            {
                p12419 = 0u;
            }
            else
            {
                p12419 = (r137.w << 4u) & 128u;
            }
            p12425 = (float)((((uint)v12371) & 127u) | p12419);
        }
        uint jitterBuf_at;
        ByteAddressBuffer jitterBuf = open_raw(tabB6.x, jitterBuf_at);
        const float v12368 = mad(v9079, 0.007843138f, -0.003921569f);
        const float v8976 = q16(i.tc3.z);
        const float v8974 = q16(i.tc3.x);
        const float v8983 = rsqrt(mad(v8976, v8976, mad(v8974, v8974, mad(v3578, v3578, 0.0f))));
        const uint4 r445 = frameBuf.Load4(raw_off(frameBuf_at, 304u));
        const float v12364 = mul0(asfloat(r445.y), 2.879521f * max(0.17364f, mad(-v8721, mad(v8976, v8983, 0.0f), mad(v8719, -mad(v8974, v8983, 0.0f), -mad(v8756, mad(v3578, v8983, 0.0f), 0.0f)))));
        const float v8955 = rcp(asfloat(r445.w) - asfloat(r445.z));
        const uint v8957 = asuint(v8955) & 0x7fffffffu;
        const float v8985 = saturate(mul0(select(v8957 == 0x7f800000u, asfloat(v8957), v8955), i.pos.w - asfloat(r445.z)));
        const float v8991 = mul0(asfloat(r450.y) - v8985, p8972);
        const float v9016 = select(asfloat(r450.y) > v8985, mul0(mul0(asfloat(r450.y), v8985), rcp(v8991 + v8985)), mad(mul0(1.0f - asfloat(r450.y), (-1.0f) + v8985), rcp((1.000001f - v8985) - v8991), 1.0f));
        const float v12377 = mul0(mul0(mad(asfloat(r445.y) - asfloat(r445.x), saturate(v9016), asfloat(r445.x)), (-0.49411765f) + ((p6867 + 1.0f) * 0.5f)), rcp(v12364));
        o.rt0.x = p12344;
        o.rt0.y = p12345;
        o.rt0.z = p12346;
        o.rt0.w = 0.003921569f * p12425;
        o.rt1.x = 1.0f - p9342;
        o.rt1.y = 0.003921569f * v9438;
        o.rt1.z = 0.003921569f * v9443;
        o.rt1.w = 0.003921569f * v9446;
        o.rt2.x = sqrt(1.0f - sqrt(1.0f - p12349));
        o.rt2.y = sqrt(1.0f - sqrt(1.0f - p12348));
        o.rt2.z = sqrt(1.0f - sqrt(1.0f - p12347));
        o.rt2.w = select(and(0u != p8807, 0u == p12291), 0.5f, p12290);
        o.rt3.x = saturate(saturate(mad(asfloat((asuint(v12377) & 0x80000000u) | (asuint(sqrt(abs(v12377))) & 0x7fffffffu)), 0.5f, 0.5f)) + v12368);
        o.rt3.y = saturate(v12368);
        o.rt3.z = 0.003921569f * ((float)(r19 & 255u));
        o.rt3.w = 0.003921569f * ((float)((r19 >> 8u) & 255u));
        const float v9076 = rcp(i.tc19.w);
        const uint2 r456 = jitterBuf.Load2(raw_off(jitterBuf_at, 68u));
        o.rt4.x = (mul0(i.tc19.x, v9076) - i.pos.x) + mul0(asfloat(r456.x), 0.5f);
        o.rt4.y = (mul0(i.tc19.y, v9076) - i.pos.y) + mul0(asfloat(r456.y), 0.5f);
        o.rt5.x = p12289;
        o.rt5.y = p12292;
        o.rt5.z = p12288;
        o.rt5.w = p12287;
    }
    return o;
}
