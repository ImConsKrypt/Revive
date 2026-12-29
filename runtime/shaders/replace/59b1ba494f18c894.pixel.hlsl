// 59b1ba494f18c894, pixel: three-frame atlas blend into a G-buffer (3 render targets, depth output).
//
// Derived from the translator's own output: every operation below comes from that DXIL, and only
// rewrites that keep the exact result were applied.
//
// Interface (the translation's, element for element):
// - b0, space0: user data; ud[2].z = packed raw SRV shifts (.srvs), ud[0].x = a dword the host sends as 0
// - Bn / An: entry n of table B (user data 9) / table A (user data 8), promoted by the sidecars
// - s0, s1, space0: immediate samplers
// - Inputs keep the translation's registers, masks and interpolation, the unread ones with them.
//
// What changed against the translation:
// - The console computes most of this in 16-bit floats. The translation packs each result into a half
//   and unpacks it at the next read. Here a half is a 32-bit float that already has its value, so only
//   the rounding is left (near_half).
// - Rounding is most of the work, and most of it guards Inf, NaN and -0. Where a pixel's inputs are
//   tame (weights and texels in [0, 1], the rest within the bounds checked in main), no rounded value
//   can overflow and no output shows the sign of a zero, so the guards are left out. Any other pixel
//   takes the same functions with every guard: the result is the same for all inputs.
// - The products of the normal's turn are rounded before they are added, as v_mul_f16 and v_add_f16
//   do. Of the translation's native halves an RDNA 4 driver makes one fused operation there.
// - The sum of absolute normal components is compared without rounding: below the threshold it is a
//   multiple of 2^-24, which both formats hold, and above it rounding cannot cross the threshold.
// - A saturate or clamp is moved in front of a rounding: both bounds are halves and rounding is monotone.
// - v_mul_legacy_f32 keeps its zero guard only where the other operand can be Inf or NaN.
// - The first-lane read of the metalness scale is gone: it is one value for the whole draw.
// - Neighbouring words are read together.
//
// Killed lanes leave at the kill, as this program's translation has them do on AMD cards. There the
// form that keeps them running to the export removes the device (emit::kills_leave_at_kill), so do not
// turn the two exits into a discard at the end. The console keeps the killed lanes of a live quad
// running, so what a live lane takes from its quad (the detail texels, the layers' coordinates) is
// ready before the first exit. Hosts whose translation keeps those lanes running do not take this
// file (shader_replace::kills_match).

cbuffer UserData : register(b0, space0)
{
    uint4 ud[3];
};

cbuffer Constants_B7 : register(b128, space1) { float4 B7[11]; };
cbuffer Constants_A190 : register(b129, space1) { float4 A190[4]; };

ByteAddressBuffer A55 : register(t128, space1);
ByteAddressBuffer B4 : register(t129, space1);
ByteAddressBuffer B0 : register(t130, space1);

ByteAddressBuffer A0 : register(t0, space2);
ByteAddressBuffer A15 : register(t1, space2);
Texture2D<float4> B6 : register(t2, space2);

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);

static const uint RAW_MAX_OFFSET = 2147483584u;

// Index root constants through the host zero, as in the NVIDIA graphics translation.
// Two bits per 4-byte bias. Root t128 grows up from bit 0, table t0 down from bit 30.
uint srv_shifts() { return ud[2u + ud[0].x].z; }
uint srv_bias(uint shifts, uint bit) { return ((shifts >> bit) & 3u) << 2u; }

uint raw_off(uint bias, uint off)
{
    return min(off, RAW_MAX_OFFSET - bias) + bias;
}

// The half 0x068e.
static const float HALF_EPS = 0.000100016593933105469f;
static const float INFINITY = asfloat(0x7f800000u);
static const uint ONE = 0x3f800000u;

// x rounded to a half's 11 bits, to nearest even: x's power of two times 1.5 * 2^13 pushes the other bits
// out. Halves below 2^-14 are 2^-24 apart. NaN and Inf stay, -0 becomes +0, and what no half holds
// becomes 65536 or more.
float near_half(float x)
{
    const float unit = min(max(asfloat(asuint(x) & 0x7f800000u), 6.103515625e-05f), 32768.0f);
    return mad(unit, -12288.0f, mad(unit, 12288.0f, x));
}

// near_half where x is finite and below 65520.
float near_finite(float x)
{
    const float unit = max(asfloat(asuint(x) & 0x7f800000u), 6.103515625e-05f);
    return mad(unit, -12288.0f, mad(unit, 12288.0f, x));
}

float half_range(float r)
{
    return select(abs(r) >= 65536.0f, INFINITY, r);
}

float with_sign(float r, float x)
{
    return asfloat(asuint(r) | (asuint(x) & 0x80000000u));
}

// x rounded to a half, whatever x is.
float q16(float x) { return with_sign(half_range(near_half(x)), x); }

// x rounded to a half. Tame: x is finite, below 65520, and no output shows the sign of its zero.
float q16(float x, bool tame)
{
    if (tame)
    {
        return near_finite(x);
    }
    return q16(x);
}

float2 q16(float2 v) { return float2(q16(v.x), q16(v.y)); }
float3 q16(float3 v) { return float3(q16(v.x), q16(v.y), q16(v.z)); }
float2 q16(float2 v, bool tame) { return float2(q16(v.x, tame), q16(v.y, tame)); }
float3 q16(float3 v, bool tame) { return float3(q16(v.x, tame), q16(v.y, tame), q16(v.z, tame)); }
float4 q16(float4 v, bool tame) { return float4(q16(v.x, tame), q16(v.y, tame), q16(v.z, tame), q16(v.w, tame)); }

// Twice the half reciprocal of a half: rounded once, at the doubled value's step.
float twice_rcp16(float x, bool tame)
{
    const float r = 1.0f / x;
    const float y = r + r;
    const float unit = min(max(asfloat(asuint(y) & 0x7f800000u), 1.220703125e-04f), 32768.0f);
    const float h = mad(unit, -12288.0f, mad(unit, 12288.0f, y));
    if (tame)
    {
        return h;
    }
    return with_sign(half_range(h), y);
}

// The largest of the components' bits: at most 1.0's when each is in [+0, 1].
uint top(float2 v) { return max(asuint(v.x), asuint(v.y)); }
uint top(float3 v) { return max(top(v.xy), asuint(v.z)); }
uint top(float4 v) { return max(top(v.xyz), asuint(v.w)); }
float top_abs(float3 v) { return max(max(abs(v.x), abs(v.y)), abs(v.z)); }

// v_mul_legacy_f32: 0 * anything is +0, including 0 * Inf and 0 * NaN.
float mul_legacy(float a, float b)
{
    return select(or(a == 0.0f, b == 0.0f), 0.0f, a * b);
}

// One of the 8 x 8 frames of the atlas.
float2 atlas_uv(uint frame, float2 uv)
{
    return (float2((float)(frame & 7u), (float)(frame >> 3u)) + uv) * 0.125f;
}

// The same for a frame number that went through a 32-bit float, one parallax shift along its direction.
float2 shifted_uv(uint frame, float shift, float4 uv)
{
    return atlas_uv((uint)(float)frame, saturate(mad(shift, uv.zw - uv.xy, uv.xy)));
}

// A 3 x 3 dither pattern, one step on each frame.
float dither(float2 pos, uint frame_number)
{
    const float2 cell = frac(floor(pos) * 0.333333343f);
    const uint phase = (uint)(int)mad(9.0f, cell.y, cell.x * 3.0f) + frame_number;
    const uint step9 = phase - (phase / 9u) * 9u;
    return select(step9 != 0u, (float)((0x18476352u >> ((step9 * 4u + 28u) & 28u)) & 15u) * 0.1f, 0.9f);
}

// Sine and cosine of the instance's angle.
float2 turn(float angle)
{
    const float whole = mad(angle, 0.159154937f, -trunc(angle * 0.159154937f));
    const float turns = whole - round(whole);
    const float radians = turns * 6.28318548f;
    return float2(near_half(select(abs(turns) == 0.5f, 0.0f, sin(radians))),
                  near_half(select(abs(turns) == 0.25f, 0.0f, cos(radians))));
}

// What the alpha texels (x height, y coverage) of the three frames give together.
struct Relief
{
    float coverage;
    float height;
};

Relief make_relief(float2 a0, float2 a1, float2 a2, float3 w, bool tame)
{
    a0 = q16(a0, tame);
    a1 = q16(a1, tame);
    a2 = q16(a2, tame);
    float3 h;
    if (tame)
    {
        // Up to 0.25 the halves of 0.5 - a are 2^-12 apart, like the floats at 3072; above it is one already.
        // The host zero keeps a compiler from adding the two constants up.
        h = (asfloat(0x45400800u + ud[0].x) - float3(a0.x, a1.x, a2.x)) - asfloat(0x45400000u + ud[0].x);
    }
    else
    {
        h = q16(0.5f - float3(a0.x, a1.x, a2.x));
    }
    h = q16(h * float3(a0.y, a1.y, a2.y), tame);

    Relief r;
    r.coverage = q16(mad(w.z, a2.y, q16(mad(w.x, a0.y, q16(w.y * a1.y, tame)), tame)), tame);
    r.height = q16(mad(w.z, h.z, q16(mad(w.x, h.x, q16(w.y * h.y, tame)), tame)), tame);
    return r;
}

Relief relief_of(float2 a0, float2 a1, float2 a2, float3 w, bool tame)
{
    [branch]
    if (tame)
    {
        return make_relief(a0, a1, a2, w, true);
    }
    else
    {
        return make_relief(a0, a1, a2, w, false);
    }
}

struct Texels
{
    float4 alpha;
    float3 normal;
    float4 colour;
};

struct Layer
{
    float3 normal;
    float4 surface; // colour, metalness
    float3 extra;   // colour texture zw, alpha texture w
    float rough;    // alpha texture x
};

Texels sample_texels(Texture2D<float4> alpha_tex, Texture2D<float4> normal_tex, Texture2D<float4> colour_tex, float2 uv)
{
    Texels t;
    t.alpha = alpha_tex.Sample(s0, uv);
    t.normal = normal_tex.Sample(s0, uv).xyz;
    t.colour = colour_tex.Sample(s0, uv);
    return t;
}

bool in_unit_range(Texels t)
{
    return max(max(top(t.alpha), top(t.normal)), top(t.colour)) <= ONE;
}

Layer make_layer(Texels texels, float metal_scale, bool tame)
{
    const float4 a = q16(texels.alpha, tame);
    const float3 t = q16(texels.normal, tame);
    const float4 c = q16(texels.colour, tame);

    float3 n;
    if (tame)
    {
        // As in make_relief: up to t = 0.25 the halves of 2t - 1 are 2^-11 apart, like the floats at 6144.
        n = mad(t, 2.0f, asfloat(0x45bff800u + ud[0].x)) - asfloat(0x45c00000u + ud[0].x);
    }
    else
    {
        n = q16(mad(t, 2.0f, -1.0f));
    }
    const float length2 = q16(mad(n.z, n.z, q16(mad(n.x, n.x, q16(n.y * n.y, tame)), tame)), tame);

    Layer l;
    l.normal = q16(n * q16(rsqrt(length2), tame), tame);
    [branch]
    if (HALF_EPS > ((abs(n.y) + abs(n.x)) + abs(n.z)))
    {
        l.normal = q16(B7[10].xyz);
    }

    const float co = c.x - 0.501960814f;
    const float cg = c.y - 0.501960814f;
    l.surface = q16(saturate(float4(
        mad(cg, 1.4f, a.z),
        mad(cg, -0.711f, mad(co, -0.343f, a.z)),
        mad(co, 1.765f, a.z),
        metal_scale * a.y)), true);
    l.extra = float3(c.zw, a.w);
    l.rough = a.x;
    return l;
}

Layer first_layer(Texels t, float rough, float metal_scale, bool tame)
{
    Layer l = make_layer(t, metal_scale, tame);
    l.rough = q16(q16(rough + l.rough, tame) * l.surface.w, tame);
    return l;
}

// The second frame's layer blended with the first's.
Layer add_second(Layer l, Texels t, float3 w, float rough, float metal_scale, bool tame)
{
    const Layer k = make_layer(t, metal_scale, tame);
    const float weighted_rough = q16(w.y * q16(rough + k.rough, tame), tame);
    l.normal = q16(float3(mad(w.x, l.normal.xy, q16(w.y * k.normal.xy, tame)),
                          mad(k.normal.z, w.y, q16(w.x * l.normal.z, tame))), tame);
    l.surface = q16(mad(w.x, l.surface, q16(w.y * k.surface, tame)), tame);
    l.extra = q16(mad(k.extra, w.y, q16(w.x * l.extra, tame)), tame);
    l.rough = q16(mad(weighted_rough, k.surface.w, q16(w.x * l.rough, tame)), tame);
    return l;
}

// The third's on both.
Layer add_third(Layer l, Texels t, float3 w, float rough, float metal_scale, bool tame)
{
    const Layer k = make_layer(t, metal_scale, tame);
    const float weighted_rough = q16(w.z * q16(rough + k.rough, tame), tame);
    l.normal = q16(mad(w.z, k.normal, l.normal), tame);
    l.surface = q16(mad(w.z, k.surface, l.surface), tame);
    l.extra = q16(mad(k.extra, w.z, l.extra), tame);
    l.rough = q16(mad(weighted_rough, k.surface.w, l.rough), tame);
    return l;
}

struct Surface
{
    float3 normal;
    float3 colour;
    float rough;
};

// The detail texture's texel here and at the quad's first three lanes, and the instance's scales for it.
struct Detail
{
    bool on;
    float2 texel;
    float2 lane0;
    float2 lane1;
    float2 lane2;
    float2 scale; // roughness, normal
    float weight;
};

// The blended layer turned by the instance's angle, scaled by distance, with its detail and tint.
Surface finish(Layer l, float rough, float2 sin_cos, float distance, float extra, Detail d, bool tinted, float3 tint,
               bool tame)
{
    Surface s;
    s.normal = float3(q16(q16(l.normal.y * -sin_cos.x, tame) + q16(l.normal.x * sin_cos.y, tame), tame),
                      q16(q16(l.normal.x * sin_cos.x, tame) + q16(l.normal.y * sin_cos.y, tame), tame),
                      l.normal.z);
    const float3 scale = q16(mad(q16(q16(A190[2].xyz, tame) - 1.0f, tame), distance, 1.0f), tame);
    s.colour = q16(l.surface.xyz * scale, tame);
    s.rough = rough;

    [branch]
    if (d.on)
    {
        const float2 lane0 = q16(d.lane0, tame);
        const float2 slope = q16(q16(q16(d.lane1, tame) - lane0, tame) + q16(q16(d.lane2, tame) - lane0, tame), tame);
        s.normal.xy = q16(mad(slope, q16(d.scale.y, tame), s.normal.xy), tame);
        const float2 weighted = q16(saturate(q16(extra, tame) * 4.0f) * q16(q16(d.weight, tame) * q16(d.texel, tame), tame), tame);
        s.rough = q16(mad(q16(weighted.x - weighted.y, tame), q16(d.scale.x, tame), rough));

        const float3 n = s.normal;
        const float length2 = q16(mad(n.z, n.z, q16(mad(n.x, n.x, q16(n.y * n.y, tame)), tame)), tame);
        // A zero length gives Inf here, and Inf or NaN in the normal.
        const float3 unit = n * near_half(rsqrt(length2));
        s.normal = float3(near_half(unit.x), near_half(unit.y), near_half(unit.z));
    }

    [branch]
    if (tinted)
    {
        const float3 c = s.colour;
        const float luma = q16(mad(c.z, 0.0721f, mad(c.x, 0.2125f, mad(c.y, 0.7154f, 0.0f))), tame);
        s.colour = q16(mad(q16(mad(luma, q16(tint, tame), -c), tame), l.extra.z, c));
    }
    return s;
}

struct PSInput
{
    noperspective centroid float4 pos : SV_Position;
    linear float4 clip : TEXCOORD1;
    linear float4 tint : COLOR1;
    linear float4 misc : TEXCOORD2;
    linear float4 uv0 : TEXCOORD3;
    linear float4 uv1 : TEXCOORD4;
    linear float4 uv2 : TEXCOORD5;
    linear float3 rough : TEXCOORD6;
    nointerpolation float4 weight : TEXCOORD7;
    nointerpolation uint3 frame : TEXCOORD8;
    nointerpolation float4 instance : TEXCOORD9;
};

struct PSOutput
{
    float4 target0 : SV_Target0;
    float4 target1 : SV_Target1;
    float2 target2 : SV_Target2;
    float depth : SV_DepthLessEqual;
};

PSOutput main(PSInput i)
{
    PSOutput o = (PSOutput)0;

    const uint shifts = srv_shifts();
    const uint A0_bias = srv_bias(shifts, 30u);
    const uint A15_bias = srv_bias(shifts, 28u);
    const uint A55_bias = srv_bias(shifts, 0u);
    const uint B4_bias = srv_bias(shifts, 2u);
    const uint B0_bias = srv_bias(shifts, 4u);

    const uint record = (uint)i.instance.x * 64u;
    const uint3 slots = A15.Load3(raw_off(A15_bias, (uint)(int)(i.instance.x * 5.0f) * 4u)) & 0x07ffffffu;
    Texture2D<float4> alpha_tex = ResourceDescriptorHeap[NonUniformResourceIndex(slots.x)];

    // What the short roundings need. The distance is in it because 1 / -0 would show a zero's sign.
    bool tame = top(i.weight.xyz) <= ONE;
    tame = and(tame, top_abs(i.rough) <= 1024.0f);
    tame = and(tame, top_abs(i.tint.xyz) <= 16.0f);
    tame = and(tame, asuint(i.misc.x) != 0x80000000u);
    tame = and(tame, top_abs(B7[10].xyz) <= 2.0f);
    tame = and(tame, top(A190[2].xyz) <= asuint(16.0f));
    tame = and(tame, abs(A190[2].w) <= 16.0f);

    // The detail texels of the quad, read while all its lanes run.
    Detail d = (Detail)0;
    d.weight = asfloat(A0.Load(raw_off(A0_bias, record + 44u)));
    d.on = 0.0f < d.weight;
    [branch]
    if (d.on)
    {
        d.texel = B6.SampleLevel(s1, i.misc.zw, 0.0f).xy;
        d.lane0 = QuadReadLaneAt(d.texel, 0u);
        d.lane1 = QuadReadLaneAt(d.texel, 1u);
        d.lane2 = QuadReadLaneAt(d.texel, 2u);
    }

    const float3 w = q16(i.weight.xyz);
    // The height and coverage of the three frames.
    const float2 a0 = alpha_tex.SampleBias(s0, atlas_uv(i.frame.x, saturate(i.uv0.xy)), mad(near_half(1.0f - w.x), 3.0f, 1.0f)).xy;
    float2 a1 = 0.0f;
    float2 a2 = 0.0f;
    [branch]
    if (0.0f < w.y)
    {
        a1 = alpha_tex.SampleBias(s0, atlas_uv(i.frame.y, saturate(i.uv1.xy)), mad(near_half(1.0f - w.y), 3.0f, 1.0f)).xy;
    }
    [branch]
    if (0.0f < w.z)
    {
        a2 = alpha_tex.SampleBias(s0, atlas_uv(i.frame.z, saturate(i.uv2.xy)), mad(near_half(1.0f - w.z), 3.0f, 1.0f)).xy;
    }
    tame = and(tame, max(max(top(a0), top(a1)), top(a2)) <= ONE);
    const Relief relief = relief_of(a0, a1, a2, w, tame);

    // One parallax step along each frame's own direction.
    const float shift = near_half(min(max(relief.height * twice_rcp16(q16(relief.coverage + HALF_EPS), tame), -1.0f), 1.0f));
    const float2 at0 = shifted_uv(i.frame.x, shift, i.uv0);
    const float2 at1 = shifted_uv(i.frame.y, shift, i.uv1);
    const float2 at2 = shifted_uv(i.frame.z, shift, i.uv2);

    [branch]
    if (relief.coverage == 0.0f)
    {
        discard;
        return o;
    }

    const float metal_scale = q16(asfloat(B0.Load(B0_bias)));
    Texture2D<float4> normal_tex = ResourceDescriptorHeap[NonUniformResourceIndex(slots.y)];
    Texture2D<float4> colour_tex = ResourceDescriptorHeap[NonUniformResourceIndex(slots.z)];
    const float3 rough_add = q16(i.rough);

    Layer l;
    {
        const Texels t = sample_texels(alpha_tex, normal_tex, colour_tex, at0);
        tame = and(tame, in_unit_range(t));
        [branch]
        if (tame)
        {
            l = first_layer(t, rough_add.x, metal_scale, true);
        }
        else
        {
            l = first_layer(t, rough_add.x, metal_scale, false);
        }
    }
    [branch]
    if (0.0f < i.weight.y)
    {
        const Texels t = sample_texels(alpha_tex, normal_tex, colour_tex, at1);
        tame = and(tame, in_unit_range(t));
        [branch]
        if (tame)
        {
            l = add_second(l, t, w, rough_add.y, metal_scale, true);
        }
        else
        {
            l = add_second(l, t, w, rough_add.y, metal_scale, false);
        }
    }
    [branch]
    if (0.0f < i.weight.z)
    {
        const Texels t = sample_texels(alpha_tex, normal_tex, colour_tex, at2);
        tame = and(tame, in_unit_range(t));
        [branch]
        if (tame)
        {
            l = add_third(l, t, w, rough_add.z, metal_scale, true);
        }
        else
        {
            l = add_third(l, t, w, rough_add.z, metal_scale, false);
        }
    }

    [branch]
    if (d.on)
    {
        d.scale = asfloat(A0.Load2(raw_off(A0_bias, record + 48u)));
        tame = and(tame, max(max(top(d.texel), top(d.lane0)), max(top(d.lane1), top(d.lane2))) <= ONE);
        tame = and(tame, top_abs(float3(d.scale, d.weight)) <= 16.0f);
    }

    const float2 fade = asfloat(A0.Load2(raw_off(A0_bias, record + 36u)));
    const float metal = l.surface.w;
    const float presence = near_half(saturate(metal - q16(fade.x)));
    const float opacity = mul_legacy(1.0f - i.tint.w, mad(q16(fade.y), presence + presence, 0.0f));
    [branch]
    if ((1.0f - dither(i.pos.xy, A55.Load(raw_off(A55_bias, 1520u)))) > opacity)
    {
        discard;
        return o;
    }

    const float rough = q16(l.rough * q16(1.0f / q16(metal + HALF_EPS)));
    const float2 sin_cos = turn(i.misc.y);
    const float distance = near_half(saturate(mad(i.misc.x - A190[3].x, A190[3].y, 0.0f)));
    const float extra = mad(q16(A190[2].w), distance, l.extra.y);
    const bool tinted = A0.Load(raw_off(A0_bias, record + 24u)) > 0x00ffffffu;
    Surface s;
    [branch]
    if (tame)
    {
        s = finish(l, rough, sin_cos, distance, extra, d, tinted, i.tint.xyz, true);
    }
    else
    {
        s = finish(l, rough, sin_cos, distance, extra, d, tinted, i.tint.xyz, false);
    }

    // Octahedral normal.
    const float3 n = s.normal;
    const float unit = 1.0f / ((abs(n.y) + abs(n.x)) + abs(n.z));
    // The host zero: with a plain 0 an RDNA 2 driver fuses this product into 1 - abs(oct).
    const float2 oct = mad(unit, n.xy, asfloat(ud[0].x));
    const float2 folded = (1.0f - abs(oct.yx)) * select(0.0f <= oct, 1.0f, -1.0f);

    // The surface's depth from the blended height, and this frame's motion.
    const float2 depth_scale = asfloat(B4.Load2(raw_off(B4_bias, 8u)));
    const float2 jitter = asfloat(B4.Load2(raw_off(B4_bias, 68u)));
    const float depth_range = asfloat(A55.Load(raw_off(A55_bias, 1324u)));
    const float view = 1.0f / mad(s.rough, i.weight.w, i.misc.x);
    const float rcp_w = 1.0f / i.clip.w;

    o.target0 = float4(s.colour, l.extra.x);
    o.target1 = float4(mad(select(0.0f >= n.z, folded, oct), 0.5f, 0.5f), extra, 0.0f);
    o.target2 = mad(jitter, 0.5f, mad(i.clip.xy, rcp_w, -i.pos.xy));
    o.depth = min(mul_legacy(depth_range, mad(-depth_scale.x, view, depth_scale.y + 1.0f)), i.pos.z);
    return o;
}
