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

// MARK: - AMD FidelityFX FSR 1.0 EASU (MIT License, clean-room Metal compute implementation)

struct FSR1EASUParams {
    float4 con0; // xy: inSize / outSize, zw: 0.5 * (inSize / outSize) - 0.5
};

static inline void fsr_easu_tap(thread float3 &aC,
                                thread float &aW,
                                float2 off,
                                float2 dir,
                                float2 len2,
                                float lob,
                                float clp,
                                float3 c) {
    float2 v = float2(off.x * dir.x + off.y * dir.y,
                      off.x * (-dir.y) + off.y * dir.x) * len2;
    float d2 = min(dot(v, v), clp);
    float wB = 0.4 * d2 - 1.0;
    float wA = lob * d2 - 1.0;
    wB *= wB;
    wA *= wA;
    wB = (25.0 / 16.0) * wB - (25.0 / 16.0 - 1.0);
    float w = wB * wA;
    aC += c * w;
    aW += w;
}

static inline void fsr_easu_set(thread float2 &dir,
                                thread float &len,
                                float2 pp,
                                float w,
                                float lA, float lB, float lC, float lD, float lE) {
    float dc = lD - lC;
    float cb = lC - lB;
    float lenX = max(abs(dc), abs(cb));
    float invLenX = (lenX > 1e-6) ? (1.0 / lenX) : 0.0;
    float dirX = lD - lB;
    dir.x += dirX * w;
    float lx = saturate(abs(dirX) * invLenX);
    len += (lx * lx) * w;

    float ec = lE - lC;
    float ca = lC - lA;
    float lenY = max(abs(ec), abs(ca));
    float invLenY = (lenY > 1e-6) ? (1.0 / lenY) : 0.0;
    float dirY = lE - lA;
    dir.y += dirY * w;
    float ly = saturate(abs(dirY) * invLenY);
    len += (ly * ly) * w;
}

kernel void fsr1_easu(texture2d<float, access::read> inTex [[texture(0)]],
                      texture2d<float, access::write> outTex [[texture(1)]],
                      constant FSR1EASUParams &params [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    uint outW = outTex.get_width();
    uint outH = outTex.get_height();
    if (gid.x >= outW || gid.y >= outH) return;

    int2 maxCoord = int2(int(inTex.get_width()) - 1, int(inTex.get_height()) - 1);
    float2 pp = float2(gid) * params.con0.xy + params.con0.zw;
    float2 fp = floor(pp);
    pp -= fp;
    int2 base = int2(fp);

    auto readRGB = [&](int ox, int oy) -> float3 {
        return inTex.read(uint2(clamp(base + int2(ox, oy), int2(0), maxCoord))).rgb;
    };

    // 12-tap neighborhood:
    //     b c
    //   e f g h
    //   i j k l
    //     n o
    float3 b = readRGB( 0, -1);
    float3 c = readRGB( 1, -1);
    float3 e = readRGB(-1,  0);
    float3 f = readRGB( 0,  0);
    float3 g = readRGB( 1,  0);
    float3 h = readRGB( 2,  0);
    float3 i = readRGB(-1,  1);
    float3 j = readRGB( 0,  1);
    float3 k = readRGB( 1,  1);
    float3 l = readRGB( 2,  1);
    float3 n = readRGB( 0,  2);
    float3 o = readRGB( 1,  2);

    auto luma2 = [](float3 rgb) -> float { return rgb.b * 0.5 + (rgb.r * 0.5 + rgb.g); };
    float bL = luma2(b), cL = luma2(c);
    float eL = luma2(e), fL = luma2(f), gL = luma2(g), hL = luma2(h);
    float iL = luma2(i), jL = luma2(j), kL = luma2(k), lL = luma2(l);
    float nL = luma2(n), oL = luma2(o);

    float2 dir = float2(0.0);
    float len = 0.0;
    fsr_easu_set(dir, len, pp, (1.0 - pp.x) * (1.0 - pp.y), bL, eL, fL, gL, jL);
    fsr_easu_set(dir, len, pp,        pp.x  * (1.0 - pp.y), cL, fL, gL, hL, kL);
    fsr_easu_set(dir, len, pp, (1.0 - pp.x) *        pp.y , fL, iL, jL, kL, nL);
    fsr_easu_set(dir, len, pp,        pp.x  *        pp.y , gL, jL, kL, lL, oL);

    float dir2 = dot(dir, dir);
    if (dir2 < (1.0 / 32768.0)) {
        dir = float2(1.0, 0.0);
    } else {
        dir *= rsqrt(dir2);
    }

    len *= 0.5;
    len *= len;
    float stretch = dot(dir, dir) / max(1e-6, max(abs(dir.x), abs(dir.y)));
    float2 len2 = float2(1.0 + (stretch - 1.0) * len, 1.0 - 0.5 * len);
    float lob = 0.5 + ((1.0 / 4.0 - 0.04) - 0.5) * len;
    float clp = 1.0 / lob;

    float3 min4 = min(min(f, g), min(j, k));
    float3 max4 = max(max(f, g), max(j, k));

    float3 aC = float3(0.0);
    float aW = 0.0;
    fsr_easu_tap(aC, aW, float2( 0.0, -1.0) - pp, dir, len2, lob, clp, b);
    fsr_easu_tap(aC, aW, float2( 1.0, -1.0) - pp, dir, len2, lob, clp, c);
    fsr_easu_tap(aC, aW, float2(-1.0,  1.0) - pp, dir, len2, lob, clp, i);
    fsr_easu_tap(aC, aW, float2( 0.0,  1.0) - pp, dir, len2, lob, clp, j);
    fsr_easu_tap(aC, aW, float2( 0.0,  0.0) - pp, dir, len2, lob, clp, f);
    fsr_easu_tap(aC, aW, float2(-1.0,  0.0) - pp, dir, len2, lob, clp, e);
    fsr_easu_tap(aC, aW, float2( 1.0,  1.0) - pp, dir, len2, lob, clp, k);
    fsr_easu_tap(aC, aW, float2( 2.0,  1.0) - pp, dir, len2, lob, clp, l);
    fsr_easu_tap(aC, aW, float2( 2.0,  0.0) - pp, dir, len2, lob, clp, h);
    fsr_easu_tap(aC, aW, float2( 1.0,  0.0) - pp, dir, len2, lob, clp, g);
    fsr_easu_tap(aC, aW, float2( 1.0,  2.0) - pp, dir, len2, lob, clp, o);
    fsr_easu_tap(aC, aW, float2( 0.0,  2.0) - pp, dir, len2, lob, clp, n);

    float3 pix = clamp(aC / max(aW, 1e-6), min4, max4);
    outTex.write(float4(saturate(pix), 1.0), gid);
}

// MARK: - NVIDIA Image Scaling (NIS v1.0.3, MIT License, clean-room Metal compute implementation)

constant float nis_coef_scale[64][6] = {
    {0.0f, 0.0f, 1.0000f, 0.0f, 0.0f, 0.0f},
    {0.0029f, -0.0127f, 1.0000f, 0.0132f, -0.0034f, 0.0f},
    {0.0063f, -0.0249f, 0.9985f, 0.0269f, -0.0068f, 0.0f},
    {0.0088f, -0.0361f, 0.9956f, 0.0415f, -0.0103f, 0.0005f},
    {0.0117f, -0.0474f, 0.9932f, 0.0562f, -0.0142f, 0.0005f},
    {0.0142f, -0.0576f, 0.9897f, 0.0713f, -0.0181f, 0.0005f},
    {0.0166f, -0.0674f, 0.9844f, 0.0874f, -0.0220f, 0.0010f},
    {0.0186f, -0.0762f, 0.9785f, 0.1040f, -0.0264f, 0.0015f},
    {0.0205f, -0.0850f, 0.9727f, 0.1206f, -0.0308f, 0.0020f},
    {0.0225f, -0.0928f, 0.9648f, 0.1382f, -0.0352f, 0.0024f},
    {0.0239f, -0.1006f, 0.9575f, 0.1558f, -0.0396f, 0.0029f},
    {0.0254f, -0.1074f, 0.9487f, 0.1738f, -0.0439f, 0.0034f},
    {0.0264f, -0.1138f, 0.9390f, 0.1929f, -0.0488f, 0.0044f},
    {0.0278f, -0.1191f, 0.9282f, 0.2119f, -0.0537f, 0.0049f},
    {0.0288f, -0.1245f, 0.9170f, 0.2310f, -0.0581f, 0.0059f},
    {0.0293f, -0.1294f, 0.9058f, 0.2510f, -0.0630f, 0.0063f},
    {0.0303f, -0.1333f, 0.8926f, 0.2710f, -0.0679f, 0.0073f},
    {0.0308f, -0.1367f, 0.8789f, 0.2915f, -0.0728f, 0.0083f},
    {0.0308f, -0.1401f, 0.8657f, 0.3120f, -0.0776f, 0.0093f},
    {0.0313f, -0.1426f, 0.8506f, 0.3330f, -0.0825f, 0.0103f},
    {0.0313f, -0.1445f, 0.8354f, 0.3540f, -0.0874f, 0.0112f},
    {0.0313f, -0.1460f, 0.8193f, 0.3755f, -0.0923f, 0.0122f},
    {0.0313f, -0.1470f, 0.8022f, 0.3965f, -0.0967f, 0.0137f},
    {0.0308f, -0.1479f, 0.7856f, 0.4185f, -0.1016f, 0.0146f},
    {0.0303f, -0.1479f, 0.7681f, 0.4399f, -0.1060f, 0.0156f},
    {0.0298f, -0.1479f, 0.7505f, 0.4614f, -0.1104f, 0.0166f},
    {0.0293f, -0.1470f, 0.7314f, 0.4829f, -0.1147f, 0.0181f},
    {0.0288f, -0.1460f, 0.7119f, 0.5049f, -0.1187f, 0.0190f},
    {0.0278f, -0.1445f, 0.6929f, 0.5264f, -0.1226f, 0.0200f},
    {0.0273f, -0.1431f, 0.6724f, 0.5479f, -0.1260f, 0.0215f},
    {0.0264f, -0.1411f, 0.6528f, 0.5693f, -0.1299f, 0.0225f},
    {0.0254f, -0.1387f, 0.6323f, 0.5903f, -0.1328f, 0.0234f},
    {0.0244f, -0.1357f, 0.6113f, 0.6113f, -0.1357f, 0.0244f},
    {0.0234f, -0.1328f, 0.5903f, 0.6323f, -0.1387f, 0.0254f},
    {0.0225f, -0.1299f, 0.5693f, 0.6528f, -0.1411f, 0.0264f},
    {0.0215f, -0.1260f, 0.5479f, 0.6724f, -0.1431f, 0.0273f},
    {0.0200f, -0.1226f, 0.5264f, 0.6929f, -0.1445f, 0.0278f},
    {0.0190f, -0.1187f, 0.5049f, 0.7119f, -0.1460f, 0.0288f},
    {0.0181f, -0.1147f, 0.4829f, 0.7314f, -0.1470f, 0.0293f},
    {0.0166f, -0.1104f, 0.4614f, 0.7505f, -0.1479f, 0.0298f},
    {0.0156f, -0.1060f, 0.4399f, 0.7681f, -0.1479f, 0.0303f},
    {0.0146f, -0.1016f, 0.4185f, 0.7856f, -0.1479f, 0.0308f},
    {0.0137f, -0.0967f, 0.3965f, 0.8022f, -0.1470f, 0.0313f},
    {0.0122f, -0.0923f, 0.3755f, 0.8193f, -0.1460f, 0.0313f},
    {0.0112f, -0.0874f, 0.3540f, 0.8354f, -0.1445f, 0.0313f},
    {0.0103f, -0.0825f, 0.3330f, 0.8506f, -0.1426f, 0.0313f},
    {0.0093f, -0.0776f, 0.3120f, 0.8657f, -0.1401f, 0.0308f},
    {0.0083f, -0.0728f, 0.2915f, 0.8789f, -0.1367f, 0.0308f},
    {0.0073f, -0.0679f, 0.2710f, 0.8926f, -0.1333f, 0.0303f},
    {0.0063f, -0.0630f, 0.2510f, 0.9058f, -0.1294f, 0.0293f},
    {0.0059f, -0.0581f, 0.2310f, 0.9170f, -0.1245f, 0.0288f},
    {0.0049f, -0.0537f, 0.2119f, 0.9282f, -0.1191f, 0.0278f},
    {0.0044f, -0.0488f, 0.1929f, 0.9390f, -0.1138f, 0.0264f},
    {0.0034f, -0.0439f, 0.1738f, 0.9487f, -0.1074f, 0.0254f},
    {0.0029f, -0.0396f, 0.1558f, 0.9575f, -0.1006f, 0.0239f},
    {0.0024f, -0.0352f, 0.1382f, 0.9648f, -0.0928f, 0.0225f},
    {0.0020f, -0.0308f, 0.1206f, 0.9727f, -0.0850f, 0.0205f},
    {0.0015f, -0.0264f, 0.1040f, 0.9785f, -0.0762f, 0.0186f},
    {0.0010f, -0.0220f, 0.0874f, 0.9844f, -0.0674f, 0.0166f},
    {0.0005f, -0.0181f, 0.0713f, 0.9897f, -0.0576f, 0.0142f},
    {0.0005f, -0.0142f, 0.0562f, 0.9932f, -0.0474f, 0.0117f},
    {0.0005f, -0.0103f, 0.0415f, 0.9956f, -0.0361f, 0.0088f},
    {0.0f, -0.0068f, 0.0269f, 0.9985f, -0.0249f, 0.0063f},
    {0.0f, -0.0034f, 0.0132f, 1.0000f, -0.0127f, 0.0029f}
};

constant float nis_coef_usm[64][6] = {
    {0.0f, -0.6001f, 1.2002f, -0.6001f, 0.0f, 0.0f},
    {0.0029f, -0.6084f, 1.1987f, -0.5903f, -0.0029f, 0.0f},
    {0.0049f, -0.6147f, 1.1958f, -0.5791f, -0.0068f, 0.0005f},
    {0.0073f, -0.6196f, 1.1890f, -0.5659f, -0.0103f, 0.0f},
    {0.0093f, -0.6235f, 1.1802f, -0.5513f, -0.0151f, 0.0f},
    {0.0112f, -0.6265f, 1.1699f, -0.5352f, -0.0195f, 0.0005f},
    {0.0122f, -0.6270f, 1.1582f, -0.5181f, -0.0259f, 0.0005f},
    {0.0142f, -0.6284f, 1.1455f, -0.5005f, -0.0317f, 0.0005f},
    {0.0156f, -0.6265f, 1.1274f, -0.4790f, -0.0386f, 0.0005f},
    {0.0166f, -0.6235f, 1.1089f, -0.4570f, -0.0454f, 0.0010f},
    {0.0176f, -0.6187f, 1.0879f, -0.4346f, -0.0532f, 0.0010f},
    {0.0181f, -0.6138f, 1.0659f, -0.4102f, -0.0615f, 0.0015f},
    {0.0190f, -0.6069f, 1.0405f, -0.3843f, -0.0698f, 0.0015f},
    {0.0195f, -0.6006f, 1.0161f, -0.3574f, -0.0796f, 0.0020f},
    {0.0200f, -0.5928f, 0.9893f, -0.3286f, -0.0898f, 0.0024f},
    {0.0200f, -0.5820f, 0.9580f, -0.2988f, -0.1001f, 0.0029f},
    {0.0200f, -0.5728f, 0.9292f, -0.2690f, -0.1104f, 0.0034f},
    {0.0200f, -0.5620f, 0.8975f, -0.2368f, -0.1226f, 0.0039f},
    {0.0205f, -0.5498f, 0.8643f, -0.2046f, -0.1343f, 0.0044f},
    {0.0200f, -0.5371f, 0.8301f, -0.1709f, -0.1465f, 0.0049f},
    {0.0195f, -0.5239f, 0.7944f, -0.1367f, -0.1587f, 0.0054f},
    {0.0195f, -0.5107f, 0.7598f, -0.1021f, -0.1724f, 0.0059f},
    {0.0190f, -0.4966f, 0.7231f, -0.0649f, -0.1865f, 0.0063f},
    {0.0186f, -0.4819f, 0.6846f, -0.0288f, -0.1997f, 0.0068f},
    {0.0186f, -0.4668f, 0.6460f, 0.0093f, -0.2144f, 0.0073f},
    {0.0176f, -0.4507f, 0.6055f, 0.0479f, -0.2290f, 0.0083f},
    {0.0171f, -0.4370f, 0.5693f, 0.0859f, -0.2446f, 0.0088f},
    {0.0161f, -0.4199f, 0.5283f, 0.1255f, -0.2598f, 0.0098f},
    {0.0161f, -0.4048f, 0.4883f, 0.1655f, -0.2754f, 0.0103f},
    {0.0151f, -0.3887f, 0.4497f, 0.2041f, -0.2910f, 0.0107f},
    {0.0142f, -0.3711f, 0.4072f, 0.2446f, -0.3066f, 0.0117f},
    {0.0137f, -0.3555f, 0.3672f, 0.2852f, -0.3228f, 0.0122f},
    {0.0132f, -0.3394f, 0.3262f, 0.3262f, -0.3394f, 0.0132f},
    {0.0122f, -0.3228f, 0.2852f, 0.3672f, -0.3555f, 0.0137f},
    {0.0117f, -0.3066f, 0.2446f, 0.4072f, -0.3711f, 0.0142f},
    {0.0107f, -0.2910f, 0.2041f, 0.4497f, -0.3887f, 0.0151f},
    {0.0103f, -0.2754f, 0.1655f, 0.4883f, -0.4048f, 0.0161f},
    {0.0098f, -0.2598f, 0.1255f, 0.5283f, -0.4199f, 0.0161f},
    {0.0088f, -0.2446f, 0.0859f, 0.5693f, -0.4370f, 0.0171f},
    {0.0083f, -0.2290f, 0.0479f, 0.6055f, -0.4507f, 0.0176f},
    {0.0073f, -0.2144f, 0.0093f, 0.6460f, -0.4668f, 0.0186f},
    {0.0068f, -0.1997f, -0.0288f, 0.6846f, -0.4819f, 0.0186f},
    {0.0063f, -0.1865f, -0.0649f, 0.7231f, -0.4966f, 0.0190f},
    {0.0059f, -0.1724f, -0.1021f, 0.7598f, -0.5107f, 0.0195f},
    {0.0054f, -0.1587f, -0.1367f, 0.7944f, -0.5239f, 0.0195f},
    {0.0049f, -0.1465f, -0.1709f, 0.8301f, -0.5371f, 0.0200f},
    {0.0044f, -0.1343f, -0.2046f, 0.8643f, -0.5498f, 0.0205f},
    {0.0039f, -0.1226f, -0.2368f, 0.8975f, -0.5620f, 0.0200f},
    {0.0034f, -0.1104f, -0.2690f, 0.9292f, -0.5728f, 0.0200f},
    {0.0029f, -0.1001f, -0.2988f, 0.9580f, -0.5820f, 0.0200f},
    {0.0024f, -0.0898f, -0.3286f, 0.9893f, -0.5928f, 0.0200f},
    {0.0020f, -0.0796f, -0.3574f, 1.0161f, -0.6006f, 0.0195f},
    {0.0015f, -0.0698f, -0.3843f, 1.0405f, -0.6069f, 0.0190f},
    {0.0015f, -0.0615f, -0.4102f, 1.0659f, -0.6138f, 0.0181f},
    {0.0010f, -0.0532f, -0.4346f, 1.0879f, -0.6187f, 0.0176f},
    {0.0010f, -0.0454f, -0.4570f, 1.1089f, -0.6235f, 0.0166f},
    {0.0005f, -0.0386f, -0.4790f, 1.1274f, -0.6265f, 0.0156f},
    {0.0005f, -0.0317f, -0.5005f, 1.1455f, -0.6284f, 0.0142f},
    {0.0005f, -0.0259f, -0.5181f, 1.1582f, -0.6270f, 0.0122f},
    {0.0005f, -0.0195f, -0.5352f, 1.1699f, -0.6265f, 0.0112f},
    {0.0f, -0.0151f, -0.5513f, 1.1802f, -0.6235f, 0.0093f},
    {0.0f, -0.0103f, -0.5659f, 1.1890f, -0.6196f, 0.0073f},
    {0.0005f, -0.0068f, -0.5791f, 1.1958f, -0.6147f, 0.0049f},
    {0.0f, -0.0029f, -0.5903f, 1.1987f, -0.6084f, 0.0029f}
};

struct NISParams {
    float kDetectRatio;
    float kDetectThres;
    float kMinContrastRatio;
    float kRatioNorm;

    float kContrastBoost;
    float kEps;
    float kSharpStartY;
    float kSharpScaleY;

    float kSharpStrengthMin;
    float kSharpStrengthScale;
    float kSharpLimitMin;
    float kSharpLimitScale;

    float kScaleX;
    float kScaleY;
    float kSrcNormX;
    float kSrcNormY;

    int inW;
    int inH;
    int outW;
    int outH;
};

#define NIS_BW 32
#define NIS_BH 24
#define NIS_TG 256
#define NIS_TILE_PITCH (NIS_BW + 8)
#define NIS_TILE_HEIGHT (NIS_BH + 8)
#define NIS_EDGE_PITCH (NIS_BW + 4)
#define NIS_EDGE_HEIGHT (NIS_BH + 4)

static inline float4 nis_edge_map(thread float p[4][4], int i, int j, float detectRatio, float detectThres) {
    float g0   = abs(p[0 + i][0 + j] + p[0 + i][1 + j] + p[0 + i][2 + j] - p[2 + i][0 + j] - p[2 + i][1 + j] - p[2 + i][2 + j]);
    float g45  = abs(p[1 + i][0 + j] + p[0 + i][0 + j] + p[0 + i][1 + j] - p[2 + i][1 + j] - p[2 + i][2 + j] - p[1 + i][2 + j]);
    float g90  = abs(p[0 + i][0 + j] + p[1 + i][0 + j] + p[2 + i][0 + j] - p[0 + i][2 + j] - p[1 + i][2 + j] - p[2 + i][2 + j]);
    float g135 = abs(p[1 + i][0 + j] + p[2 + i][0 + j] + p[2 + i][1 + j] - p[0 + i][1 + j] - p[0 + i][2 + j] - p[1 + i][2 + j]);

    float g0_90_max = max(g0, g90);
    float g0_90_min = min(g0, g90);
    float g45_135_max = max(g45, g135);
    float g45_135_min = min(g45, g135);
    if (g0_90_max + g45_135_max == 0.0f) return float4(0.0f);

    float e0_90 = min(g0_90_max / (g0_90_max + g45_135_max), 1.0f);
    float e45_135 = 1.0f - e0_90;

    bool c0_90   = (g0_90_max > (g0_90_min * detectRatio)) && (g0_90_max > detectThres) && (g0_90_max > g45_135_min);
    bool c45_135 = (g45_135_max > (g45_135_min * detectRatio)) && (g45_135_max > detectThres) && (g45_135_max > g0_90_min);
    float f0_90   = (c0_90 && c45_135) ? e0_90 : 1.0f;
    float f45_135 = (c0_90 && c45_135) ? e45_135 : 1.0f;

    float w0   = (c0_90 && (g0_90_max == g0))     ? f0_90   : 0.0f;
    float w90  = (c0_90 && (g0_90_max != g0))     ? f0_90   : 0.0f;
    float w45  = (c45_135 && (g45_135_max == g45)) ? f45_135 : 0.0f;
    float w135 = (c45_135 && (g45_135_max != g45)) ? f45_135 : 0.0f;
    return float4(w0, w90, w45, w135);
}

static inline float nis_calc_lti(float p0, float p1, float p2, float p3, float p4, float p5, int phase_idx, constant NISParams &par) {
    bool selLow = (phase_idx <= 32);
    float s0 = selLow ? p0 : p3;
    float aMin = min(min(p1, p2), s0);
    float aMax = max(max(p1, p2), s0);
    float s1 = selLow ? p2 : p5;
    float bMin = min(min(p3, p4), s1);
    float bMax = max(max(p3, p4), s1);
    float aCont = aMax - aMin;
    float bCont = bMax - bMin;
    float contRatio = max(aCont, bCont) / (min(aCont, bCont) + par.kEps);
    return (1.0f - saturate((contRatio - par.kMinContrastRatio) * par.kRatioNorm)) * par.kContrastBoost;
}

static inline float nis_eval_poly6(thread const float pxl[6], int phase_idx, constant NISParams &par) {
    float y = 0.0f;
    float yUSM = 0.0f;
    for (int i = 0; i < 6; ++i) {
        y += nis_coef_scale[phase_idx][i] * pxl[i];
        yUSM += nis_coef_usm[phase_idx][i] * pxl[i];
    }
    float yScale = 1.0f - saturate((y - par.kSharpStartY) * par.kSharpScaleY);
    float ySharpness = yScale * par.kSharpStrengthScale + par.kSharpStrengthMin;
    yUSM *= ySharpness;
    float yLimit = (yScale * par.kSharpLimitScale + par.kSharpLimitMin) * y;
    yUSM = clamp(yUSM, -yLimit, yLimit);
    yUSM *= nis_calc_lti(pxl[0], pxl[1], pxl[2], pxl[3], pxl[4], pxl[5], phase_idx, par);
    return y + yUSM;
}

static inline float nis_filter_normal(thread const float p[6][6], int fx_int, int fy_int) {
    float hAcc = 0.0f;
    for (int j = 0; j < 6; ++j) {
        float vAcc = 0.0f;
        for (int i = 0; i < 6; ++i) {
            vAcc += p[i][j] * nis_coef_scale[fy_int][i];
        }
        hAcc += vAcc * nis_coef_scale[fx_int][j];
    }
    return hAcc;
}

static inline float nis_add_dir_filters(thread const float p[6][6], float fx, float fy, int fx_int, int fy_int, float4 w, constant NISParams &par) {
    float f = 0.0f;
    if (w.x > 0.0f) {
        float interp0[6];
        for (int i = 0; i < 6; ++i) interp0[i] = mix(p[i][2], p[i][3], fx);
        f += nis_eval_poly6(interp0, fy_int, par) * w.x;
    }
    if (w.y > 0.0f) {
        float interp90[6];
        for (int i = 0; i < 6; ++i) interp90[i] = mix(p[2][i], p[3][i], fy);
        f += nis_eval_poly6(interp90, fx_int, par) * w.y;
    }
    if (w.z > 0.0f) {
        float pb45 = 0.5f + 0.5f * (fx - fy);
        float t45[7];
        t45[1] = mix(p[2][1], p[1][2], pb45);
        t45[3] = mix(p[3][2], p[2][3], pb45);
        t45[5] = mix(p[4][3], p[3][4], pb45);
        pb45 -= 0.5f;
        float a = (pb45 >= 0.0f) ? p[0][2] : p[2][0];
        float b = (pb45 >= 0.0f) ? p[1][3] : p[3][1];
        float c = (pb45 >= 0.0f) ? p[2][4] : p[4][2];
        float d = (pb45 >= 0.0f) ? p[3][5] : p[5][3];
        t45[0] = mix(p[1][1], a, abs(pb45));
        t45[2] = mix(p[2][2], b, abs(pb45));
        t45[4] = mix(p[3][3], c, abs(pb45));
        t45[6] = mix(p[4][4], d, abs(pb45));
        float i45[6];
        float pp45 = fx + fy;
        int sh = (pp45 >= 1.0f) ? 1 : 0;
        if (sh != 0) pp45 -= 1.0f;
        for (int i = 0; i < 6; ++i) i45[i] = t45[i + sh];
        f += nis_eval_poly6(i45, clamp(int(pp45 * 64.0f), 0, 63), par) * w.z;
    }
    if (w.w > 0.0f) {
        float pb135 = 0.5f * (fx + fy);
        float t135[7];
        t135[1] = mix(p[3][1], p[4][2], pb135);
        t135[3] = mix(p[2][2], p[3][3], pb135);
        t135[5] = mix(p[1][3], p[2][4], pb135);
        pb135 -= 0.5f;
        float a = (pb135 >= 0.0f) ? p[5][2] : p[3][0];
        float b = (pb135 >= 0.0f) ? p[4][3] : p[2][1];
        float c = (pb135 >= 0.0f) ? p[3][4] : p[1][2];
        float d = (pb135 >= 0.0f) ? p[2][5] : p[0][3];
        t135[0] = mix(p[4][1], a, abs(pb135));
        t135[2] = mix(p[3][2], b, abs(pb135));
        t135[4] = mix(p[2][3], c, abs(pb135));
        t135[6] = mix(p[1][4], d, abs(pb135));
        float i135[6];
        float pp135 = 1.0f + (fx - fy);
        int sh = (pp135 >= 1.0f) ? 1 : 0;
        if (sh != 0) pp135 -= 1.0f;
        for (int i = 0; i < 6; ++i) i135[i] = t135[i + sh];
        f += nis_eval_poly6(i135, clamp(int(pp135 * 64.0f), 0, 63), par) * w.w;
    }
    return f;
}

kernel void nvidia_nis_scaler(texture2d<float, access::sample> inTex [[texture(0)]],
                              texture2d<float, access::write> outTex [[texture(1)]],
                              constant NISParams &par [[buffer(0)]],
                              uint2 blockIdx [[threadgroup_position_in_grid]],
                              uint tid [[thread_index_in_threadgroup]]) {
    threadgroup float shPixelsY[NIS_TILE_PITCH * NIS_TILE_HEIGHT];
    threadgroup half4 shEdgeMap[NIS_EDGE_PITCH * NIS_EDGE_HEIGHT];

    int dstBlockX = int(blockIdx.x) * NIS_BW;
    int dstBlockY = int(blockIdx.y) * NIS_BH;
    int srcBlockStartX = int(floor((float(dstBlockX) + 0.5f) * par.kScaleX - 0.5f));
    int srcBlockStartY = int(floor((float(dstBlockY) + 0.5f) * par.kScaleY - 0.5f));
    int srcBlockEndX = int(ceil((float(dstBlockX + NIS_BW) + 0.5f) * par.kScaleX - 0.5f));
    int srcBlockEndY = int(ceil((float(dstBlockY + NIS_BH) + 0.5f) * par.kScaleY - 0.5f));

    int numTilePixelsX = min(NIS_TILE_PITCH, (srcBlockEndX - srcBlockStartX + 5) + ((srcBlockEndX - srcBlockStartX + 5) & 1));
    int numTilePixelsY = min(NIS_TILE_HEIGHT, (srcBlockEndY - srcBlockStartY + 5) + ((srcBlockEndY - srcBlockStartY + 5) & 1));
    int numTilePixels = numTilePixelsX * numTilePixelsY;

    int numEdgeMapPixelsX = max(2, numTilePixelsX - 4);
    int numEdgeMapPixelsY = max(2, numTilePixelsY - 4);
    int numEdgeMapPixels = numEdgeMapPixelsX * numEdgeMapPixelsY;

    int2 maxSrc = int2(par.inW - 1, par.inH - 1);
    auto luma709 = [](float3 rgb) -> float {
        return dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
    };

    for (uint i = tid * 2; i < uint(numTilePixels >> 1); i += NIS_TG * 2) {
        int py = (int(i) / numTilePixelsX) * 2;
        int px = int(i) % numTilePixelsX;
        if (px + 1 < NIS_TILE_PITCH && py + 1 < NIS_TILE_HEIGHT) {
            int2 bc = int2(srcBlockStartX + px - 2, srcBlockStartY + py - 2);
            int idx = py * NIS_TILE_PITCH + px;
            shPixelsY[idx]                      = luma709(inTex.read(uint2(clamp(bc + int2(0, 0), int2(0), maxSrc))).rgb);
            shPixelsY[idx + 1]                  = luma709(inTex.read(uint2(clamp(bc + int2(1, 0), int2(0), maxSrc))).rgb);
            shPixelsY[idx + NIS_TILE_PITCH]     = luma709(inTex.read(uint2(clamp(bc + int2(0, 1), int2(0), maxSrc))).rgb);
            shPixelsY[idx + NIS_TILE_PITCH + 1] = luma709(inTex.read(uint2(clamp(bc + int2(1, 1), int2(0), maxSrc))).rgb);
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint i = tid * 2; i < uint(numEdgeMapPixels >> 1); i += NIS_TG * 2) {
        int py = (int(i) / numEdgeMapPixelsX) * 2;
        int px = int(i) % numEdgeMapPixelsX;
        if (px + 1 < NIS_EDGE_PITCH && py + 1 < NIS_EDGE_HEIGHT) {
            int tileCornerIdx = (py + 1) * NIS_TILE_PITCH + px + 1;
            float p4[4][4];
            for (int j = 0; j < 4; ++j) {
                for (int k = 0; k < 4; ++k) {
                    p4[j][k] = shPixelsY[tileCornerIdx + j * NIS_TILE_PITCH + k];
                }
            }
            int eIdx = py * NIS_EDGE_PITCH + px;
            shEdgeMap[eIdx]                      = half4(nis_edge_map(p4, 0, 0, par.kDetectRatio, par.kDetectThres));
            shEdgeMap[eIdx + 1]                  = half4(nis_edge_map(p4, 0, 1, par.kDetectRatio, par.kDetectThres));
            shEdgeMap[eIdx + NIS_EDGE_PITCH]     = half4(nis_edge_map(p4, 1, 0, par.kDetectRatio, par.kDetectThres));
            shEdgeMap[eIdx + NIS_EDGE_PITCH + 1] = half4(nis_edge_map(p4, 1, 1, par.kDetectRatio, par.kDetectThres));
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    int posX = int(tid % uint(NIS_BW));
    int posY = int(tid / uint(NIS_BW));
    int dstX = dstBlockX + posX;
    if (dstX >= par.outW) return;

    float srcX = (0.5f + float(dstX)) * par.kScaleX - 0.5f;
    float srcXF = floor(srcX);
    int px = int(srcXF) - srcBlockStartX;
    float fx = srcX - srcXF;
    int fx_int = clamp(int(fx * 64.0f), 0, 63);

    constexpr sampler sLinear(filter::linear, address::clamp_to_edge);

    for (int k = 0; k < (NIS_BW * NIS_BH) / NIS_TG; ++k) {
        int dstY = dstBlockY + posY + k * (NIS_TG / NIS_BW);
        if (dstY >= par.outH) continue;

        float srcY = (0.5f + float(dstY)) * par.kScaleY - 0.5f;
        float srcYF = floor(srcY);
        int py = int(srcYF) - srcBlockStartY;
        float fy = srcY - srcYF;
        int fy_int = clamp(int(fy * 64.0f), 0, 63);

        int eIdx = py * NIS_EDGE_PITCH + px;
        float4 h0 = mix(float4(shEdgeMap[eIdx]), float4(shEdgeMap[eIdx + 1]), fx);
        float4 h1 = mix(float4(shEdgeMap[eIdx + NIS_EDGE_PITCH]), float4(shEdgeMap[eIdx + NIS_EDGE_PITCH + 1]), fx);
        float4 w = mix(h0, h1, fy);

        int tIdx = py * NIS_TILE_PITCH + px;
        float p6[6][6];
        for (int i = 0; i < 6; ++i) {
            for (int j = 0; j < 6; ++j) {
                p6[i][j] = shPixelsY[tIdx + i * NIS_TILE_PITCH + j];
            }
        }

        float baseWeight = 1.0f - w.x - w.y - w.z - w.w;
        float opY = nis_filter_normal(p6, fx_int, fy_int) * baseWeight;
        opY += nis_add_dir_filters(p6, fx, fy, fx_int, fy_int, w, par);

        float2 coord = float2((srcX + 0.5f) * par.kSrcNormX, (srcY + 0.5f) * par.kSrcNormY);
        float3 op = inTex.sample(sLinear, coord).rgb;
        float corr = opY - luma709(op);
        outTex.write(float4(saturate(op + corr), 1.0f), uint2(dstX, dstY));
    }
}
