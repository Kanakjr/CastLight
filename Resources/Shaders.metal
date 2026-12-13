#include <metal_stdlib>
using namespace metal;

struct VOut {
    float4 pos [[position]];
    float2 uv;
};

// Full-screen triangle.
vertex VOut fullscreen_vertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VOut o;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv = float2(p.x, 1.0 - p.y);
    return o;
}

struct YUVParams {
    float3x3 matrix;   // YCbCr -> RGB
    float3 offset;     // subtracted before the matrix
    float3 scale;      // range expansion
    float4 chroma;     // xy: siting offset (NV12) or format flags (YUY2: x=1 if 2vuy), z: 1 = luma-guided upsampling, w: 1 / sigma
};

// Joint bilateral chroma tap for 4:2:0 NV12.
static float3 guided_chroma(texture2d<float> yTex, texture2d<float> uvTex, float2 texel, float2 size,
                            float bilinear, float y, float4 chroma) {
    constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
    constexpr sampler linear(filter::linear, address::clamp_to_edge);
    float2 centre = (clamp(texel, float2(0.0), size - 1.0) + 0.5) / size;
    float d = (yTex.sample(linear, centre - chroma.xy).r - y) * chroma.w;
    float w = bilinear * (exp(-d * d) + 1e-3);
    return float3(uvTex.sample(nearest, centre).rg * w, w);
}

// NV12 / 420v / 420f / x420 / xf20 -> RGB.
fragment float4 nv12_fragment(VOut in [[stage_in]],
                              texture2d<float> yTex [[texture(0)]],
                              texture2d<float> uvTex [[texture(1)]],
                              constant YUVParams &p [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float y = yTex.sample(s, in.uv).r;
    float2 uv;
    if (p.chroma.z < 0.5) {
        uv = uvTex.sample(s, in.uv + p.chroma.xy).rg;
    } else {
        float2 size = float2(uvTex.get_width(), uvTex.get_height());
        float2 st = (in.uv + p.chroma.xy) * size - 0.5;
        float2 i = floor(st), f = st - i;
        float3 sum = guided_chroma(yTex, uvTex, i, size, (1.0 - f.x) * (1.0 - f.y), y, p.chroma)
                   + guided_chroma(yTex, uvTex, i + float2(1, 0), size, f.x * (1.0 - f.y), y, p.chroma)
                   + guided_chroma(yTex, uvTex, i + float2(0, 1), size, (1.0 - f.x) * f.y, y, p.chroma)
                   + guided_chroma(yTex, uvTex, i + float2(1, 1), size, f.x * f.y, y, p.chroma);
        uv = sum.xy / sum.z;
    }
    float3 ycc = (float3(y, uv) - p.offset) * p.scale;
    return float4(saturate(p.matrix * ycc), 1.0);
}

// Packed 4:2:2 YUY2 (`yuvs`: [Y0, Cb, Y1, Cr]) or UYVY (`2vuy`: [Cb, Y0, Cr, Y1]) mapped as rgba8Unorm at (width/2, height).
// Even pixels have exact chroma; odd pixels blend left and right pair chroma using luma-guided weights so colored text stays sharp.
fragment float4 yuy2_fragment(VOut in [[stage_in]],
                              texture2d<float> packedTex [[texture(0)]],
                              constant YUVParams &p [[buffer(0)]]) {
    int pairW = int(packedTex.get_width());
    int h = int(packedTex.get_height());
    int fullW = pairW * 2;
    int px = clamp(int(floor(in.uv.x * float(fullW))), 0, fullW - 1);
    int py = clamp(int(floor(in.uv.y * float(h))), 0, h - 1);
    int pairX = px >> 1;
    bool isOdd = (px & 1) == 1;
    bool isUYVY = p.chroma.x > 0.5;

    float4 curr = packedTex.read(uint2(pairX, py));
    // Unpack curr -> (Y0, Y1, Cb, Cr)
    float y0 = isUYVY ? curr.g : curr.r;
    float y1 = isUYVY ? curr.a : curr.b;
    float2 cbcr0 = isUYVY ? float2(curr.r, curr.b) : float2(curr.g, curr.a);

    float y = isOdd ? y1 : y0;
    float2 uv = cbcr0;

    if (isOdd) {
        int nextPairX = min(pairX + 1, pairW - 1);
        float4 next = packedTex.read(uint2(nextPairX, py));
        float ny0 = isUYVY ? next.g : next.r;
        float2 cbcr1 = isUYVY ? float2(next.r, next.b) : float2(next.g, next.a);

        if (p.chroma.z > 0.5) {
            float d0 = (y0 - y) * p.chroma.w;
            float d1 = (ny0 - y) * p.chroma.w;
            float w0 = exp(-d0 * d0) + 1e-3;
            float w1 = exp(-d1 * d1) + 1e-3;
            uv = (cbcr0 * w0 + cbcr1 * w1) / (w0 + w1);
        } else {
            uv = 0.5 * (cbcr0 + cbcr1);
        }
    }

    float3 ycc = (float3(y, uv) - p.offset) * p.scale;
    return float4(saturate(p.matrix * ycc), 1.0);
}

// Direct BGRA/RGBA passthrough to 10-bit intermediate texture.
fragment float4 bgra_fragment(VOut in [[stage_in]],
                              texture2d<float> srcTex [[texture(0)]]) {
    constexpr sampler s(filter::nearest, address::clamp_to_edge);
    return float4(srcTex.sample(s, in.uv).rgb, 1.0);
}

// Downsample for ambient bars.
fragment float4 downsample_fragment(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 t = 1.0 / float2(tex.get_width(), tex.get_height());
    return (tex.sample(s, in.uv + t * float2(-1, -1)) + tex.sample(s, in.uv + t * float2(1, -1)) +
            tex.sample(s, in.uv + t * float2(-1, 1)) + tex.sample(s, in.uv + t * float2(1, 1))) * 0.25;
}

struct AmbientParams {
    float4 blend; // x: weight of new frame
};

fragment float4 ambient_fragment(VOut in [[stage_in]],
                                 texture2d<float> tex [[texture(0)]],
                                 constant AmbientParams &p [[buffer(0)]]) {
    constexpr sampler s(filter::linear, mip_filter::linear, address::clamp_to_edge);
    return float4(tex.sample(s, in.uv).rgb, p.blend.x);
}

struct PresentParams {
    float4 uv;         // xy: scale, zw: offset — maps rotated drawable uv -> content uv
    float4 deband;     // xy: sampling radius in content uv, z: threshold (0 = off), w: grain amplitude
    float4 edr;        // x: peak (1 = no expansion), y: knee (linear), z: frame seed, w: 1 = linear extended-sRGB
    float4 ambient;    // x: 1 = fill bars, y: edge brightness, z: falloff length, w: saturation
    float4 sharpen;    // x: RCAS lobe (0..0.18), y: overscan inset (0..0.1), z: rotation (0..3), w: unused
    float4 extras;     // x: lutIntensity, y: splitEnabled, z: splitPos, w: 1 if lutTex bound
};

static float hash12(float2 p) {
    float3 p3 = fract(float3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

static float3 ambient_sample(texture2d<float> t, float2 uv, float lod) {
    constexpr sampler s(filter::linear, mip_filter::nearest, address::clamp_to_edge);
    float2 size = float2(t.get_width(uint(lod)), t.get_height(uint(lod)));
    float2 st = uv * size - 0.5;
    float2 i = floor(st), f = st - i;
    float2 w0 = (1.0 - f) * (1.0 - f) * (1.0 - f) / 6.0, w1 = (4.0 - 6.0 * f * f + 3.0 * f * f * f) / 6.0;
    float2 w2 = (1.0 + 3.0 * f + 3.0 * f * f - 3.0 * f * f * f) / 6.0, w3 = f * f * f / 6.0;
    float2 g0 = w0 + w1, g1 = w2 + w3;
    float2 p0 = (i - 0.5 + w1 / g0) / size, p1 = (i + 1.5 + w3 / g1) / size;
    return (t.sample(s, float2(p0.x, p0.y), level(lod)).rgb * g0.x + t.sample(s, float2(p1.x, p0.y), level(lod)).rgb * g1.x) * g0.y +
           (t.sample(s, float2(p0.x, p1.y), level(lod)).rgb * g0.x + t.sample(s, float2(p1.x, p1.y), level(lod)).rgb * g1.x) * g1.y;
}

static float3 srgb_to_linear(float3 c) {
    return mix(c / 12.92, pow((c + 0.055) / 1.055, float3(2.4)), step(0.04045, c));
}

static float2 rotate_uv(float2 uv, int rotQuarter) {
    if (rotQuarter == 1) return float2(uv.y, 1.0 - uv.x);
    if (rotQuarter == 2) return float2(1.0 - uv.x, 1.0 - uv.y);
    if (rotQuarter == 3) return float2(1.0 - uv.y, uv.x);
    return uv;
}

fragment float4 present_fragment(VOut in [[stage_in]],
                                 texture2d<float> tex [[texture(0)]],
                                 texture2d<float> ambientTex [[texture(1)]],
                                 texture2d<float> rawTex [[texture(2)]],
                                 texture3d<float> lutTex [[texture(3)]],
                                 constant PresentParams &p [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_zero);
    constexpr sampler rawSampler(filter::linear, address::clamp_to_edge);
    constexpr sampler lutSampler(filter::linear, address::clamp_to_edge);

    float screenX = in.uv.x;
    float2 ruv = rotate_uv(in.uv, int(round(p.sharpen.z)));
    float2 uv = ruv * p.uv.xy + p.uv.zw;

    bool bar = any(uv < 0.0) || any(uv > 1.0);
    // Apply overscan inset inside content area
    float overscan = p.sharpen.y;
    float2 contentUV = uv * (1.0 - 2.0 * overscan) + overscan;

    if (bar && p.ambient.x < 0.5) return float4(0, 0, 0, 1);

    // Split-screen comparison: left side shows raw unprocessed capture; right side shows full enhanced pipeline.
    bool splitActive = p.extras.y > 0.5;
    float splitPos = p.extras.z;
    if (splitActive && abs(screenX - splitPos) < 0.0014) {
        return float4(0.95, 0.95, 0.98, 1.0);
    }
    bool showRawSide = splitActive && (screenX < splitPos);

    float3 c;
    if (bar) {
        float2 d = max(max(-uv, uv - 1.0), 0.0);
        float dist = length(d * float2(float(tex.get_width()) / float(tex.get_height()), 1.0));
        float2 m = clamp(uv, 0.02, 0.98);
        float coarse = float(min(2u, ambientTex.get_num_mip_levels() - 1u));
        c = mix(ambient_sample(ambientTex, m, 0.0), ambient_sample(ambientTex, m, coarse), saturate(dist / p.ambient.z));
        float luma = dot(c, float3(0.2126, 0.7152, 0.0722));
        c = mix(float3(luma), c, p.ambient.w) * p.ambient.y * exp(-dist / p.ambient.z);
        c = saturate(c + (hash12(in.pos.xy + p.edr.z + 71.0) - 0.5) * p.deband.w);
        if (p.edr.w > 0.5) return float4(srgb_to_linear(c), 1.0);
        return float4(c, 1.0);
    }

    if (showRawSide) {
        c = rawTex.sample(rawSampler, contentUV).rgb;
        if (p.edr.w > 0.5) return float4(srgb_to_linear(c), 1.0);
        return float4(c, 1.0);
    }

    c = tex.sample(s, contentUV).rgb;
    float3 raw = c;
    float2 texel = 1.0 / float2(tex.get_width(), tex.get_height());

    // 1. FidelityFX RCAS sharpening (edge-aware single-radius)
    if (p.sharpen.x > 0.0) {
        float3 n = tex.sample(s, contentUV - float2(0, texel.y)).rgb;
        float3 d = tex.sample(s, contentUV + float2(0, texel.y)).rgb;
        float3 l = tex.sample(s, contentUV - float2(texel.x, 0)).rgb;
        float3 r = tex.sample(s, contentUV + float2(texel.x, 0)).rgb;
        float3 mn = min(c, min(min(n, d), min(l, r)));
        float3 mx = max(c, max(max(n, d), max(l, r)));
        float3 w = -p.sharpen.x * sqrt(saturate(min(mn, 1.0 - mx) / max(mx, 1e-4)));
        c = saturate((c + (n + d + l + r) * w) / (1.0 + 4.0 * w));
    }

    // 2. Debanding
    if (p.deband.z > 0.0) {
        float2 seed = in.pos.xy + p.edr.z;
        float dist = hash12(seed) * 0.75 + 0.25;
        float ang = hash12(seed + 17.0) * 6.2831853;
        float2 o = float2(cos(ang), sin(ang)) * dist * p.deband.xy;
        float2 q = float2(-sin(ang), cos(ang)) * dist * p.deband.xy;
        float3 avg = (tex.sample(s, contentUV + o).rgb + tex.sample(s, contentUV - o).rgb +
                      tex.sample(s, contentUV + q).rgb + tex.sample(s, contentUV - q).rgb) * 0.25;
        float3 keep = step(float3(p.deband.z), abs(raw - avg));
        c = mix(avg, c, keep);
        c = saturate(c + (hash12(seed + 71.0) - 0.5) * p.deband.w);
    }

    // 3. Optional 3D .cube LUT
    if (p.extras.w > 0.5 && p.extras.x > 0.001) {
        float lutDim = float(lutTex.get_width());
        float3 coord = (c * (lutDim - 1.0) + 0.5) / lutDim;
        float3 graded = lutTex.sample(lutSampler, coord).rgb;
        c = saturate(mix(c, graded, p.extras.x));
    }

    if (p.edr.w > 0.5) {
        float3 lin = srgb_to_linear(c);
        if (p.edr.x > 1.0) {
            float m = max(lin.r, max(lin.g, lin.b));
            float t = saturate((m - p.edr.y) / (1.0 - p.edr.y));
            lin *= 1.0 + (p.edr.x - 1.0) * t * t;
        }
        return float4(lin, 1.0);
    }
    return float4(c, 1.0);
}

// MARK: - GPU Pyramidal Optical Flow & Frame Synthesis

kernel void rgb_to_luma(texture2d<float, access::read> rgbTex [[texture(0)]],
                        texture2d<float, access::write> lumaTex [[texture(1)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= lumaTex.get_width() || gid.y >= lumaTex.get_height()) return;
    float3 c = rgbTex.read(gid).rgb;
    float y = dot(c, float3(0.2126, 0.7152, 0.0722));
    lumaTex.write(float4(y, 0, 0, 1), gid);
}

kernel void luma_downsample_2x(texture2d<float, access::read> src [[texture(0)]],
                               texture2d<float, access::write> dst [[texture(1)]],
                               uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= dst.get_width() || gid.y >= dst.get_height()) return;
    uint2 base = gid * 2;
    uint maxX = src.get_width() - 1;
    uint maxY = src.get_height() - 1;
    float s0 = src.read(min(base, uint2(maxX, maxY))).r;
    float s1 = src.read(min(base + uint2(1, 0), uint2(maxX, maxY))).r;
    float s2 = src.read(min(base + uint2(0, 1), uint2(maxX, maxY))).r;
    float s3 = src.read(min(base + uint2(1, 1), uint2(maxX, maxY))).r;
    dst.write(float4((s0 + s1 + s2 + s3) * 0.25, 0, 0, 1), gid);
}

struct FlowParams {
    int searchRadius;
    int hasPrior;
    float zeroBias;
    float pad;
};

static inline float sample_luma(texture2d<float, access::sample> t, float2 px, float2 invSize) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return t.sample(s, (px + 0.5) * invSize).r;
}

// Coarse-to-fine block SAD matching at pyramid level `L` with parabolic sub-pixel refinement.
// Estimates flow from `srcTex` -> `refTex`: vector (dx, dy) in pixels of level `L` pointing from pixel p in `srcTex`
// to its matching location in `refTex`.
kernel void optical_flow_match(texture2d<float, access::sample> srcLuma [[texture(0)]],
                               texture2d<float, access::sample> refLuma [[texture(1)]],
                               texture2d<float, access::read> priorFlow [[texture(2)]],
                               texture2d<float, access::write> outFlow [[texture(3)]],
                               constant FlowParams &fp [[buffer(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
    uint w = outFlow.get_width();
    uint h = outFlow.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float2 invSize = 1.0 / float2(float(w), float(h));
    float2 prior = float2(0.0);
    if (fp.hasPrior != 0) {
        uint pw = priorFlow.get_width(), ph = priorFlow.get_height();
        uint2 pcoord = uint2(min(gid.x >> 1, pw - 1), min(gid.y >> 1, ph - 1));
        prior = priorFlow.read(pcoord).xy * 2.0;
    }

    // 3x3 patch around gid in srcLuma
    float patch[9];
    int idx = 0;
    for (int oy = -1; oy <= 1; oy++) {
        for (int ox = -1; ox <= 1; ox++) {
            patch[idx++] = sample_luma(srcLuma, float2(gid) + float2(ox, oy), invSize);
        }
    }

    int R = fp.searchRadius;
    float2 bestOffset = prior;
    float bestCost = 1e9;
    int bestDx = 0, bestDy = 0;

    // Evaluate integer grid around prior; store 3x3 neighborhood around best integer for subpixel fit if needed.
    for (int dy = -R; dy <= R; dy++) {
        for (int dx = -R; dx <= R; dx++) {
            float2 cand = prior + float2(dx, dy);
            float sad = 0.0;
            int k = 0;
            for (int oy = -1; oy <= 1; oy++) {
                for (int ox = -1; ox <= 1; ox++) {
                    float r = sample_luma(refLuma, float2(gid) + cand + float2(ox, oy), invSize);
                    sad += abs(patch[k++] - r);
                }
            }
            // Tiny preference against spurious jitter on flat textures (HUD / sky)
            float cost = sad + fp.zeroBias * length(cand);
            if (cost < bestCost) {
                bestCost = cost;
                bestDx = dx;
                bestDy = dy;
                bestOffset = cand;
            }
        }
    }

    // Sub-pixel parabolic refinement along X and Y around (bestDx, bestDy).
    auto evalCost = [&](float2 cand) -> float {
        float sad = 0.0;
        int k = 0;
        for (int oy = -1; oy <= 1; oy++) {
            for (int ox = -1; ox <= 1; ox++) {
                float r = sample_luma(refLuma, float2(gid) + cand + float2(ox, oy), invSize);
                sad += abs(patch[k++] - r);
            }
        }
        return sad + fp.zeroBias * length(cand);
    };

    float cL = evalCost(bestOffset + float2(-1, 0));
    float cR = evalCost(bestOffset + float2(1, 0));
    float cU = evalCost(bestOffset + float2(0, -1));
    float cD = evalCost(bestOffset + float2(0, 1));
    float denomX = 2.0 * (cL + cR - 2.0 * bestCost);
    float denomY = 2.0 * (cU + cD - 2.0 * bestCost);
    float subX = (denomX > 1e-4) ? clamp((cL - cR) / denomX, -0.5, 0.5) : 0.0;
    float subY = (denomY > 1e-4) ? clamp((cU - cD) / denomY, -0.5, 0.5) : 0.0;

    outFlow.write(float4(bestOffset + float2(subX, subY), 0, 1), gid);
}

// Smooth flow with edge-preserving luma weights and upscale to full-res pixel units (for MTLFXFrameInterpolator or synthesis).
kernel void optical_flow_smooth_upscale(texture2d<float, access::sample> coarseFlow [[texture(0)]],
                                        texture2d<float, access::sample> guideLuma [[texture(1)]],
                                        texture2d<float, access::write> fullFlow [[texture(2)]],
                                        constant float2 &flowScale [[buffer(0)]],
                                        uint2 gid [[thread_position_in_grid]]) {
    uint w = fullFlow.get_width(), h = fullFlow.get_height();
    if (gid.x >= w || gid.y >= h) return;

    constexpr sampler sFlow(filter::linear, address::clamp_to_edge);
    constexpr sampler sLuma(filter::linear, address::clamp_to_edge);
    float2 uv = (float2(gid) + 0.5) / float2(float(w), float(h));
    float2 texel = 1.0 / float2(float(coarseFlow.get_width()), float(coarseFlow.get_height()));
    float yc = guideLuma.sample(sLuma, uv).r;

    float2 sum = float2(0.0);
    float wSum = 0.0;
    for (int oy = -1; oy <= 1; oy++) {
        for (int ox = -1; ox <= 1; ox++) {
            float2 suv = uv + float2(ox, oy) * texel;
            float dy = (guideLuma.sample(sLuma, suv).r - yc) * 14.0;
            float wt = exp(-dy * dy) * ((ox == 0 && oy == 0) ? 2.0 : 1.0);
            sum += coarseFlow.sample(sFlow, suv).xy * wt;
            wSum += wt;
        }
    }
    float2 vec = (sum / max(wSum, 1e-4)) * flowScale;
    fullFlow.write(float4(vec, 0, 1), gid);
}

// Fill uniform depth (0.5) for MetalFX Frame Interpolator when game depth isn't exposed over HDMI.
kernel void fill_uniform_depth(texture2d<float, access::write> depthTex [[texture(0)]],
                               uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= depthTex.get_width() || gid.y >= depthTex.get_height()) return;
    depthTex.write(float4(0.5, 0, 0, 1), gid);
}

// Fast bidirectional occlusion-aware frame synthesis at phase t (typically 0.5) between prevTex and currTex.
// `flowCurrToPrev` maps pixel p in currTex -> location in prevTex; `flowPrevToCurr` maps prevTex -> currTex.
kernel void fast_optical_flow_interpolate(texture2d<float, access::sample> prevTex [[texture(0)]],
                                          texture2d<float, access::sample> currTex [[texture(1)]],
                                          texture2d<float, access::sample> flowCurrToPrev [[texture(2)]],
                                          texture2d<float, access::sample> flowPrevToCurr [[texture(3)]],
                                          texture2d<float, access::write> outTex [[texture(4)]],
                                          constant float &phase [[buffer(0)]],
                                          uint2 gid [[thread_position_in_grid]]) {
    uint w = outTex.get_width(), h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 size = float2(float(w), float(h));
    float2 invSize = 1.0 / size;
    float2 px = float2(gid);
    float2 uv = (px + 0.5) * invSize;

    // Estimate midpoint motion iteratively (2 steps) from bidirectional flow
    float2 fBack = flowCurrToPrev.sample(s, uv).xy;   // curr -> prev
    float2 fFwd  = flowPrevToCurr.sample(s, uv).xy;   // prev -> curr
    // Combine opposite half-vectors at midpoint uv
    float2 vHalf = 0.5 * (fFwd - fBack);

    // Refine at warped endpoints
    float2 uvPrev = (px - phase * vHalf + 0.5) * invSize;
    float2 uvCurr = (px + (1.0 - phase) * vHalf + 0.5) * invSize;

    float2 fBackR = flowCurrToPrev.sample(s, uvCurr).xy;
    float2 fFwdR  = flowPrevToCurr.sample(s, uvPrev).xy;
    float2 consistency = abs(fBackR + fFwdR);
    float disocclusion = saturate((consistency.x + consistency.y - 2.0) * 0.25);

    float3 cPrev = prevTex.sample(s, uvPrev).rgb;
    float3 cCurr = currTex.sample(s, uvCurr).rgb;

    // Color-difference occlusion guard + static fallback
    float colorDiff = length(cCurr - cPrev);
    float staticFallback = smoothstep(0.35, 0.75, colorDiff) * disocclusion;
    float3 warped = mix(cPrev, cCurr, phase);
    float3 direct = mix(prevTex.sample(s, uv).rgb, currTex.sample(s, uv).rgb, phase);
    float3 finalRGB = mix(warped, direct, staticFallback * 0.65);

    outTex.write(float4(saturate(finalRGB), 1.0), gid);
}
