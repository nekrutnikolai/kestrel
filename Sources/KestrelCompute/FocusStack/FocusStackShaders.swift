import Foundation

/// Embedded Metal Shading Language (MSL) compute kernels for Kestrel's Phase 2+
/// memory-bounded linear-light streaming focus-stacking engine (ADR-003).
///
/// Compiled asynchronously via `MTLDevice.makeLibrary(source:options:)` off the main actor.
/// All pyramid operations execute in true linear light on Display P3 `.rgba16Float`
/// textures and `.r32Float` focus-energy / weight maps, with sRGB transfer conversion at
/// warp ingress and finalization egress.
public enum FocusStackShaders {
    /// Complete MSL source implementing:
    /// - Linear-light anti-ringing Catmull-Rom bicubic slice warping with per-channel RGB gain
    ///   and feathered border validity masks.
    /// - Symmetric 4-tap linear-light Gaussian pyramid downsampling.
    /// - Perceptual-luma Modified-Laplacian + Tenengrad + band-magnitude level-0 focus energy
    ///   extraction with MAD noise-floor bokeh gating and mode-aware fine-to-coarse propagation.
    /// - Edge-stopping bilateral 9-tap separable spatial energy smoothing (guided by `sliceGaussian`).
    /// - Order-symmetric running-max power + smoothstep gated online Laplacian pyramid accumulation
    ///   supporting both `.detailed` (Method C / PMax) and `.natural` (Method B / DMap) modes.
    /// - Exact Burt-Adelson linear-light pyramid collapse reconstruction.
    /// - Display P3 sRGB-encoded 16-bit master finalization and Source Coverage Map rendering.
    public static let source: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct WarpUniforms {
        float3x3 invTransform;   // Maps destination anchor pixel (x, y) -> source slice pixel (sx, sy)
        float3 rgbGain;          // Per-channel linear RGB photometric equalization relative to anchor
        uint2 dstSize;
        uint2 srcSize;
        uint isIdentity;         // Non-zero for anchor slice (exact copy without resampling)
        uint _pad0;
        uint2 _pad1;
    };

    struct LevelSizeUniforms {
        uint2 levelSize;
        uint2 coarseSize;
        uint flags;              // Bit 0: encodeSRGB (finalize/proxy) or naturalMode (downsampleEnergy)
        uint _pad0;
        float param0;            // Edge-stopping range parameter invTwoSigmaSq for blurEnergyH/V
        float _pad1;
    };

    struct AccumulateUniforms {
        uint2 levelSize;
        uint2 coarseSize;
        uint sliceIndex;
        uint updateWinner;       // Non-zero on level 0 to maintain Coverage Map winner buffers
        uint isBaseLevel;        // Non-zero on coarsest level (accumulates Gaussian base directly)
        uint modeFlags;          // Bit 0: naturalMode, Bit 1: isAnchorSlice
        float weightPower;
        float energyEpsilon;
        float noiseFloor;
        float _pad0;
    };

    struct CoverageUniforms {
        uint2 dstSize;
        uint2 srcSize;
        uint sliceCount;
        uint _pad;
    };

    static inline float3 sanitizeRGB(float3 v) {
        return select(float3(0.0), v, isfinite(v));
    }

    static inline float srgbToLinear1(float c) {
        float x = max(c, 0.0f);
        return (x <= 0.04045f) ? (x / 12.92f) : pow((x + 0.055f) / 1.055f, 2.4f);
    }

    static inline float3 srgbToLinear(float3 rgb) {
        return float3(srgbToLinear1(rgb.r), srgbToLinear1(rgb.g), srgbToLinear1(rgb.b));
    }

    static inline float linearToSRGB1(float c) {
        float x = clamp(c, 0.0f, 1.0f);
        return (x <= 0.0031308f) ? (12.92f * x) : (1.055f * pow(x, 1.0f / 2.4f) - 0.055f);
    }

    static inline float3 linearToSRGB(float3 rgb) {
        return float3(linearToSRGB1(rgb.r), linearToSRGB1(rgb.g), linearToSRGB1(rgb.b));
    }

    static inline float luma(float3 rgb) {
        return dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
    }

    static inline float perceptualLuma(float3 linearRGB) {
        return sqrt(max(luma(linearRGB), 0.0f));
    }

    static inline float readClampedPerceptualLuma(
        texture2d<float, access::read> tex,
        int px,
        int py,
        int maxX,
        int maxY
    ) {
        uint2 coord = uint2(uint(clamp(px, 0, maxX)), uint(clamp(py, 0, maxY)));
        return perceptualLuma(sanitizeRGB(tex.read(coord).rgb));
    }

    static inline float4 catmullRomWeights(float t) {
        float t2 = t * t;
        float t3 = t2 * t;
        return float4(
            -0.5f * t + t2 - 0.5f * t3,
             1.0f - 2.5f * t2 + 1.5f * t3,
             0.5f * t + 2.0f * t2 - 1.5f * t3,
            -0.5f * t2 + 0.5f * t3
        );
    }

    static inline float3 sampleCatmullRomLinearAntiRinging(
        texture2d<float, access::read> tex,
        float2 coord,
        uint2 size
    ) {
        int maxX = int(size.x) - 1;
        int maxY = int(size.y) - 1;
        float2 fl = floor(coord);
        float2 frac = coord - fl;
        int ix = int(fl.x);
        int iy = int(fl.y);

        float4 wx = catmullRomWeights(frac.x);
        float4 wy = catmullRomWeights(frac.y);

        float3 sum = float3(0.0f);
        float3 min2x2 = float3(1e9f);
        float3 max2x2 = float3(-1e9f);

        for (int dy = -1; dy <= 2; ++dy) {
            int sy = clamp(iy + dy, 0, maxY);
            float w_y = wy[dy + 1];
            float3 rowSum = float3(0.0f);
            for (int dx = -1; dx <= 2; ++dx) {
                int sx = clamp(ix + dx, 0, maxX);
                float3 s = srgbToLinear(sanitizeRGB(tex.read(uint2(uint(sx), uint(sy))).rgb));
                rowSum += s * wx[dx + 1];
                if ((dx == 0 || dx == 1) && (dy == 0 || dy == 1)) {
                    min2x2 = min(min2x2, s);
                    max2x2 = max(max2x2, s);
                }
            }
            sum += rowSum * w_y;
        }
        return clamp(sum, min2x2, max2x2);
    }

    static inline float3 expandSample(
        texture2d<float, access::sample> coarseTex,
        uint2 gid,
        uint2 levelSize
    ) {
        constexpr sampler linearClamp(
            coord::normalized,
            address::clamp_to_edge,
            filter::linear
        );
        float2 uv = (float2(gid) + 0.5f) / float2(levelSize);
        return sanitizeRGB(coarseTex.sample(linearClamp, uv).rgb);
    }

    /// Clears running pyramid accumulator textures and per-level peak focus energy (`bestEnergy = -1`)
    /// before streaming.
    kernel void focusStackClearLevel(
        texture2d<float, access::write> accumBand [[texture(0)]],
        texture2d<float, access::write> accumWeight [[texture(1)]],
        texture2d<float, access::write> bestEnergy [[texture(2)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;
        accumBand.write(float4(0.0f, 0.0f, 0.0f, 0.0f), gid);
        accumWeight.write(float4(0.0f, 0.0f, 0.0f, 0.0f), gid);
        bestEnergy.write(float4(-1.0f, 0.0f, 0.0f, 0.0f), gid);
    }

    /// Clears level-0 winner tracking buffers (`bestEnergy = -1`, `winnerIndex = 0`).
    kernel void focusStackClearWinners(
        texture2d<float, access::write> bestEnergy [[texture(0)]],
        texture2d<uint, access::write> winnerIndex [[texture(1)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;
        bestEnergy.write(float4(-1.0f, 0.0f, 0.0f, 0.0f), gid);
        winnerIndex.write(uint4(0u, 0u, 0u, 0u), gid);
    }

    /// Converts Display P3 sRGB-transfer source pixels to true linear light, warps into the anchor
    /// canvas using anti-ringing Catmull-Rom interpolation, applies per-channel RGB photometric gain,
    /// and writes a feathered border validity mask into `.a`.
    kernel void focusStackWarpSlice(
        texture2d<float, access::read> srcTex [[texture(0)]],
        texture2d<float, access::write> dstTex [[texture(1)]],
        constant WarpUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.dstSize.x || gid.y >= u.dstSize.y) return;

        if (u.isIdentity != 0u && u.dstSize.x == u.srcSize.x && u.dstSize.y == u.srcSize.y) {
            float3 rgb = srgbToLinear(sanitizeRGB(srcTex.read(gid).rgb)) * u.rgbGain;
            dstTex.write(float4(max(rgb, float3(0.0f)), 1.0f), gid);
            return;
        }

        float3 p = u.invTransform * float3(float(gid.x), float(gid.y), 1.0f);
        float invZ = (abs(p.z) > 1e-6f) ? (1.0f / p.z) : 1.0f;
        float2 srcCoord = p.xy * invZ;

        float edgeDist = min(
            min(srcCoord.x, float(u.srcSize.x - 1u) - srcCoord.x),
            min(srcCoord.y, float(u.srcSize.y - 1u) - srcCoord.y)
        );
        float validMask = smoothstep(-0.5f, 8.0f, edgeDist);

        float3 rgb = sampleCatmullRomLinearAntiRinging(srcTex, srcCoord, u.srcSize) * u.rgbGain;
        dstTex.write(float4(max(rgb, float3(0.0f)), validMask), gid);
    }

    /// Symmetric 4x4 binomial linear-light Gaussian downsample (`[1, 3, 3, 1] / 8`) aligned to
    /// pixel centers so zero half-pixel drift accumulates across pyramid levels.
    kernel void focusStackDownsample(
        texture2d<float, access::read> srcTex [[texture(0)]],
        texture2d<float, access::write> dstTex [[texture(1)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        // Note: u.levelSize is dstSize, u.coarseSize is srcSize for this kernel.
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;

        constexpr float w[4] = { 0.125f, 0.375f, 0.375f, 0.125f };
        float2 scale = float2(u.coarseSize) / float2(u.levelSize);
        float2 center = (float2(gid) + 0.5f) * scale - 0.5f;
        int baseX = int(floor(center.x)) - 1;
        int baseY = int(floor(center.y)) - 1;
        int maxX = int(u.coarseSize.x) - 1;
        int maxY = int(u.coarseSize.y) - 1;

        float4 accum = float4(0.0f);
        for (int dy = 0; dy < 4; ++dy) {
            int sy = clamp(baseY + dy, 0, maxY);
            float wy = w[dy];
            float4 row = float4(0.0f);
            for (int dx = 0; dx < 4; ++dx) {
                int sx = clamp(baseX + dx, 0, maxX);
                row += srcTex.read(uint2(uint(sx), uint(sy))) * w[dx];
            }
            accum += row * wy;
        }
        dstTex.write(accum, gid);
    }

    /// Computes multi-cue local focus energy (8-neighbor Modified Laplacian + Tenengrad Sobel +
    /// perceptual band magnitude) on perceptual luma `sqrt(max(luma(linearRGB), 0))` and applies
    /// the automatic MAD sensor noise-floor bokeh gate.
    kernel void focusStackComputeEnergy(
        texture2d<float, access::read> currLevel [[texture(0)]],
        texture2d<float, access::sample> coarseLevel [[texture(1)]],
        texture2d<float, access::write> outEnergy [[texture(2)]],
        constant AccumulateUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;

        int maxX = int(u.levelSize.x) - 1;
        int maxY = int(u.levelSize.y) - 1;
        int x = int(gid.x);
        int y = int(gid.y);

        float4 centerPx = currLevel.read(gid);
        float valid = clamp(centerPx.a, 0.0f, 1.0f);
        if (valid <= 1e-5f) {
            outEnergy.write(float4(0.0f), gid);
            return;
        }

        float3 centerLin = sanitizeRGB(centerPx.rgb);
        float c  = perceptualLuma(centerLin);
        float l  = readClampedPerceptualLuma(currLevel, x - 1, y, maxX, maxY);
        float r  = readClampedPerceptualLuma(currLevel, x + 1, y, maxX, maxY);
        float t  = readClampedPerceptualLuma(currLevel, x, y - 1, maxX, maxY);
        float b  = readClampedPerceptualLuma(currLevel, x, y + 1, maxX, maxY);
        float tl = readClampedPerceptualLuma(currLevel, x - 1, y - 1, maxX, maxY);
        float tr = readClampedPerceptualLuma(currLevel, x + 1, y - 1, maxX, maxY);
        float bl = readClampedPerceptualLuma(currLevel, x - 1, y + 1, maxX, maxY);
        float br = readClampedPerceptualLuma(currLevel, x + 1, y + 1, maxX, maxY);

        // Nayar's Modified Laplacian (cardinal + diagonal isotropy) on perceptual luma
        float mlCard = abs(2.0f * c - l - r) + abs(2.0f * c - t - b);
        float mlDiag = 0.5f * (abs(2.0f * c - tl - br) + abs(2.0f * c - tr - bl));

        // Tenengrad Sobel gradient magnitude on perceptual luma
        float gx = -tl - 2.0f * l - bl + tr + 2.0f * r + br;
        float gy = -tl - 2.0f * t - tr + bl + 2.0f * b + br;
        float tenengrad = sqrt(gx * gx + gy * gy) * 0.25f;

        float bandMag = 0.0f;
        if (u.isBaseLevel == 0u) {
            float3 coarseLin = expandSample(coarseLevel, gid, u.levelSize);
            float3 pCurr = sqrt(max(centerLin, float3(0.0f)));
            float3 pCoarse = sqrt(max(coarseLin, float3(0.0f)));
            bandMag = length(pCurr - pCoarse);
        }

        float rawEnergy = 0.50f * (mlCard + mlDiag) + 0.35f * tenengrad + 0.55f * bandMag;
        float energy = max(0.0f, rawEnergy - u.noiseFloor) * valid;
        outEnergy.write(float4(energy, 0.0f, 0.0f, 0.0f), gid);
    }

    /// Propagates fine-scale smoothed focus energy down to a coarser pyramid level.
    /// In Detailed mode (`flags == 0`), uses a tightened 35% inner-2x2 max + 65% binomial average
    /// hybrid; in Natural Depth Map mode (`flags & 1`), uses pure average propagation so coarse
    /// bands inherit the exact downsampled Level-0 depth surface without silhouette dilation.
    kernel void focusStackDownsampleEnergy(
        texture2d<float, access::read> srcEnergy [[texture(0)]],
        texture2d<float, access::read> currLevel [[texture(1)]],
        texture2d<float, access::write> dstEnergy [[texture(2)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        // Note: u.levelSize is dstSize, u.coarseSize is srcSize for this kernel.
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;

        float valid = clamp(currLevel.read(gid).a, 0.0f, 1.0f);
        if (valid <= 1e-5f) {
            dstEnergy.write(float4(0.0f, 0.0f, 0.0f, 0.0f), gid);
            return;
        }

        constexpr float w[4] = { 0.125f, 0.375f, 0.375f, 0.125f };
        float2 scale = float2(u.coarseSize) / float2(u.levelSize);
        float2 center = (float2(gid) + 0.5f) * scale - 0.5f;
        int baseX = int(floor(center.x)) - 1;
        int baseY = int(floor(center.y)) - 1;
        int maxX = int(u.coarseSize.x) - 1;
        int maxY = int(u.coarseSize.y) - 1;

        float avgE = 0.0f;
        float maxE = 0.0f;
        for (int dy = 0; dy < 4; ++dy) {
            int sy = clamp(baseY + dy, 0, maxY);
            float wy = w[dy];
            float rowAvg = 0.0f;
            for (int dx = 0; dx < 4; ++dx) {
                int sx = clamp(baseX + dx, 0, maxX);
                float e = max(srcEnergy.read(uint2(uint(sx), uint(sy))).r, 0.0f);
                rowAvg += e * w[dx];
                if ((dx == 1 || dx == 2) && (dy == 1 || dy == 2)) {
                    maxE = max(maxE, e);
                }
            }
            avgE += rowAvg * wy;
        }

        float combined = ((u.flags & 1u) != 0u) ? avgE : (0.35f * maxE + 0.65f * avgE);
        float propagated = combined * valid;
        dstEnergy.write(float4(max(propagated, 0.0f), 0.0f, 0.0f, 0.0f), gid);
    }

    /// Edge-stopping separable 9-tap horizontal bilateral Gaussian energy blur guided by
    /// `guideLevel` perceptual luma so foreground sharpness stops cleanly at silhouette edges.
    kernel void focusStackBlurEnergyH(
        texture2d<float, access::read> srcEnergy [[texture(0)]],
        texture2d<float, access::write> dstEnergy [[texture(1)]],
        texture2d<float, access::read> guideLevel [[texture(2)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;

        constexpr float k[9] = {
            0.028532f, 0.067234f, 0.124009f, 0.179044f, 0.202360f,
            0.179044f, 0.124009f, 0.067234f, 0.028532f
        };
        int maxX = int(u.levelSize.x) - 1;
        int x = int(gid.x);
        float invTwoSigmaSq = (u.param0 > 0.0f) ? u.param0 : 78.125f; // sigmaRange = 0.08
        float centerL = perceptualLuma(sanitizeRGB(guideLevel.read(gid).rgb));

        float sum = 0.0f;
        float wSum = 0.0f;
        for (int i = -4; i <= 4; ++i) {
            int sx = clamp(x + i, 0, maxX);
            uint2 coord = uint2(uint(sx), gid.y);
            float sampleL = perceptualLuma(sanitizeRGB(guideLevel.read(coord).rgb));
            float dl = sampleL - centerL;
            float w = k[i + 4] * exp(-(dl * dl) * invTwoSigmaSq);
            sum += srcEnergy.read(coord).r * w;
            wSum += w;
        }
        dstEnergy.write(float4((wSum > 1e-6f) ? (sum / wSum) : 0.0f, 0.0f, 0.0f, 0.0f), gid);
    }

    /// Edge-stopping separable 9-tap vertical bilateral Gaussian energy blur guided by
    /// `guideLevel` perceptual luma so foreground sharpness stops cleanly at silhouette edges.
    kernel void focusStackBlurEnergyV(
        texture2d<float, access::read> srcEnergy [[texture(0)]],
        texture2d<float, access::write> dstEnergy [[texture(1)]],
        texture2d<float, access::read> guideLevel [[texture(2)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;

        constexpr float k[9] = {
            0.028532f, 0.067234f, 0.124009f, 0.179044f, 0.202360f,
            0.179044f, 0.124009f, 0.067234f, 0.028532f
        };
        int maxY = int(u.levelSize.y) - 1;
        int y = int(gid.y);
        float invTwoSigmaSq = (u.param0 > 0.0f) ? u.param0 : 78.125f; // sigmaRange = 0.08
        float centerL = perceptualLuma(sanitizeRGB(guideLevel.read(gid).rgb));

        float sum = 0.0f;
        float wSum = 0.0f;
        for (int i = -4; i <= 4; ++i) {
            int sy = clamp(y + i, 0, maxY);
            uint2 coord = uint2(gid.x, uint(sy));
            float sampleL = perceptualLuma(sanitizeRGB(guideLevel.read(coord).rgb));
            float dl = sampleL - centerL;
            float w = k[i + 4] * exp(-(dl * dl) * invTwoSigmaSq);
            sum += srcEnergy.read(coord).r * w;
            wSum += w;
        }
        dstEnergy.write(float4((wSum > 1e-6f) ? (sum / wSum) : 0.0f, 0.0f, 0.0f, 0.0f), gid);
    }

    /// Accumulates one slice's linear-light Laplacian band or base level into the running
    /// weighted-mean pyramid using a strictly order-symmetric running-max power + smoothstep
    /// weight law so weights remain bounded in `[0, N]` with zero Float32 overflow/underflow.
    kernel void focusStackAccumulateLevel(
        texture2d<float, access::read> currLevel [[texture(0)]],
        texture2d<float, access::sample> coarseLevel [[texture(1)]],
        texture2d<float, access::read> smoothedEnergy [[texture(2)]],
        texture2d<float, access::read_write> accumBand [[texture(3)]],
        texture2d<float, access::read_write> accumWeight [[texture(4)]],
        texture2d<float, access::read_write> bestEnergy [[texture(5)]],
        texture2d<uint, access::read_write> winnerIndex [[texture(6)]],
        constant AccumulateUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;

        float4 curr = currLevel.read(gid);
        float valid = clamp(curr.a, 0.0f, 1.0f);
        if (valid <= 1e-5f) return;

        float3 bandValue = sanitizeRGB(curr.rgb);
        if (u.isBaseLevel == 0u) {
            float3 coarseRGB = expandSample(coarseLevel, gid, u.levelSize);
            bandValue -= coarseRGB;
        }

        float e = max(smoothedEnergy.read(gid).r, 0.0f);
        float eEff = e + u.energyEpsilon;
        float best = bestEnergy.read(gid).r;
        float oldW = accumWeight.read(gid).r;
        float w = 0.0f;
        bool isNatural = (u.modeFlags & 1u) != 0u;
        bool isAnchor = (u.modeFlags & 2u) != 0u;

        if (best < 0.0f) {
            // First valid slice at this pixel.
            float initBest = (valid > 0.5f) ? e : (e * valid);
            bestEnergy.write(float4(initBest, 0.0f, 0.0f, 0.0f), gid);
            if (u.updateWinner != 0u) {
                winnerIndex.write(uint4(u.sliceIndex, 0u, 0u, 0u), gid);
            }
            oldW = 0.0f;
            w = valid;
        } else if (e > best && valid > 0.5f) {
            // Sharper slice arrived: rescale prior accumulated weight symmetrically by
            // pow(invRel, weightPower) * smoothstep(0.18, 0.42, invRel).
            float invRel = clamp((best + u.energyEpsilon) / eEff, 0.0f, 1.0f);
            float decay = pow(invRel, u.weightPower) * smoothstep(0.18f, 0.42f, invRel);
            oldW *= decay;
            bestEnergy.write(float4(e, 0.0f, 0.0f, 0.0f), gid);
            if (u.updateWinner != 0u) {
                winnerIndex.write(uint4(u.sliceIndex, 0u, 0u, 0u), gid);
            }
            w = valid;
        } else {
            // Equal or blurrier slice: apply identical symmetric power + gate law.
            float rel = clamp(eEff / (best + u.energyEpsilon), 0.0f, 1.0f);
            w = valid * pow(rel, u.weightPower) * smoothstep(0.18f, 0.42f, rel);
            if (isNatural && !isAnchor && best <= 1e-7f && e <= 1e-7f && oldW > 0.5f) {
                // Natural Depth Map mode anchors pure zero-energy bokeh strongly toward
                // the reference/anchor slice for creamy single-frame background smoothness.
                w *= 0.002f;
            }
        }

        if (w <= 1e-20f && oldW > 0.0f) {
            return;
        }

        float newW = oldW + w;
        float alpha = (newW > 1e-25f) ? (w / newW) : 0.0f;
        float3 oldVal = sanitizeRGB(accumBand.read(gid).rgb);
        float3 newVal = (oldW <= 1e-25f) ? bandValue : (oldVal + alpha * (bandValue - oldVal));

        accumBand.write(float4(newVal, 1.0f), gid);
        accumWeight.write(float4(newW, 0.0f, 0.0f, 0.0f), gid);
    }

    /// Reconstructs one linear-light pyramid level by expanding the coarser reconstructed level
    /// and adding the fused Laplacian detail band.
    kernel void focusStackCollapseLevel(
        texture2d<float, access::sample> coarseRecon [[texture(0)]],
        texture2d<float, access::read> fusedBand [[texture(1)]],
        texture2d<float, access::write> dstRecon [[texture(2)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;
        float3 expanded = expandSample(coarseRecon, gid, u.levelSize);
        float3 band = sanitizeRGB(fusedBand.read(gid).rgb);
        dstRecon.write(float4(expanded + band, 1.0f), gid);
    }

    /// Encodes the reconstructed linear-light Display P3 `.rgba16Float` image via `linearToSRGB`
    /// into `.rgba16Unorm` for lossless 16-bit Display P3 `CGImage` export.
    kernel void focusStackFinalize16Bit(
        texture2d<float, access::read> srcTex [[texture(0)]],
        texture2d<float, access::write> dstTex [[texture(1)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;
        float3 rgb = linearToSRGB(sanitizeRGB(srcTex.read(gid).rgb));
        dstTex.write(float4(rgb, 1.0f), gid);
    }

    /// Converts `.rgba16Float` image to `.rgba8Unorm` for lightweight preview readback,
    /// applying `linearToSRGB` when `(u.flags & 1u) != 0u`.
    kernel void focusStackFinalize8Bit(
        texture2d<float, access::read> srcTex [[texture(0)]],
        texture2d<float, access::write> dstTex [[texture(1)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;
        float3 raw = sanitizeRGB(srcTex.read(gid).rgb);
        float3 rgb = ((u.flags & 1u) != 0u) ? linearToSRGB(raw) : clamp(raw, float3(0.0f), float3(1.0f));
        dstTex.write(float4(rgb, 1.0f), gid);
    }

    /// Downscales `.rgba16Float` slice directly on GPU into a compact `.rgba8Unorm`
    /// proxy for O(1)-memory alignment without full-resolution CPU readback, applying
    /// `linearToSRGB` when `(u.flags & 1u) != 0u`.
    kernel void focusStackMakeProxy8Bit(
        texture2d<float, access::sample> srcTex [[texture(0)]],
        texture2d<float, access::write> dstTex [[texture(1)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;
        constexpr sampler linearClamp(
            coord::normalized,
            address::clamp_to_edge,
            filter::linear
        );
        float2 uv = (float2(gid) + 0.5f) / float2(u.levelSize);
        float3 raw = sanitizeRGB(srcTex.sample(linearClamp, uv).rgb);
        float3 rgb = ((u.flags & 1u) != 0u) ? linearToSRGB(raw) : clamp(raw, float3(0.0f), float3(1.0f));
        dstTex.write(float4(rgb, 1.0f), gid);
    }

    /// Evaluates a perceptually distinct Turbo-inspired spectral palette color for slice `idx`.
    static inline float3 turboPalette(float t) {
        float x = clamp(t, 0.0f, 1.0f);
        float3 c0 = float3(0.11408901f, 0.06288341f, 0.22483372f);
        float3 c1 = float3(6.71641950f, 3.18228675f, 7.57158159f);
        float3 c2 = float3(-66.0940236f, -4.9279827f, -10.0943937f);
        float3 c3 = float3(228.766079f, 25.0498669f, -91.5410533f);
        float3 c4 = float3(-334.835156f, -69.3174971f, 288.585885f);
        float3 c5 = float3(218.763722f, 67.5215057f, -305.204578f);
        float3 c6 = float3(-52.8890348f, -21.5452736f, 110.517464f);
        float3 col = c0 + x * (c1 + x * (c2 + x * (c3 + x * (c4 + x * (c5 + x * c6)))));
        return clamp(col, float3(0.0f), float3(1.0f));
    }

    /// Renders a color-coded Focus Coverage Map showing which slice won each spatial pixel,
    /// subtly shaded by display-encoded fused luminance so subject anatomy stays readable.
    kernel void focusStackRenderCoverageMap(
        texture2d<uint, access::read> winnerIndex [[texture(0)]],
        texture2d<float, access::read> fusedTex [[texture(1)]],
        texture2d<float, access::write> dstMap [[texture(2)]],
        constant CoverageUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.dstSize.x || gid.y >= u.dstSize.y) return;
        uint2 srcCoord = gid;
        if (u.dstSize.x != u.srcSize.x || u.dstSize.y != u.srcSize.y) {
            float2 scale = float2(u.srcSize) / float2(u.dstSize);
            uint sx = min(uint((float(gid.x) + 0.5f) * scale.x), u.srcSize.x - 1u);
            uint sy = min(uint((float(gid.y) + 0.5f) * scale.y), u.srcSize.y - 1u);
            srcCoord = uint2(sx, sy);
        }
        uint idx = winnerIndex.read(srcCoord).r;
        float denom = float(max(u.sliceCount, 2u) - 1u);
        float t = (u.sliceCount <= 1u) ? 0.5f : (0.06f + 0.88f * (float(idx) / denom));
        float3 palette = turboPalette(t);

        float y = linearToSRGB1(clamp(luma(sanitizeRGB(fusedTex.read(srcCoord).rgb)), 0.0f, 1.0f));
        float3 shaded = palette * (0.50f + 0.50f * y);
        dstMap.write(float4(clamp(shaded, float3(0.0f), float3(1.0f)), 1.0f), gid);
    }
    """
}
