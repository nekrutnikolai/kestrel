import Foundation

/// Embedded Metal Shading Language (MSL) compute kernels for Kestrel's Phase 2
/// memory-bounded streaming focus-stacking engine (ADR-003).
///
/// Compiled asynchronously via `MTLDevice.makeLibrary(source:options:)` off the main actor.
/// All kernels operate in top-left image pixel coordinates on Display P3 `.rgba16Float`
/// textures and `.r32Float` focus-energy / weight maps.
public enum FocusStackShaders {
    /// Complete MSL source implementing:
    /// - Anti-ringing Catmull-Rom bicubic slice warping with feathered border validity masks.
    /// - Symmetric 4-tap Gaussian pyramid downsampling.
    /// - Multi-cue Modified-Laplacian + Tenengrad + band-magnitude level-0 focus energy extraction
    ///   with max-preserving fine-to-coarse energy propagation across all pyramid levels.
    /// - Separable 9-tap Gaussian spatial-consistency smoothing.
    /// - Peak-forgetting, sub-peak bokeh-gated online weighted Laplacian pyramid accumulation
    ///   and winner tracking.
    /// - Exact Burt-Adelson pyramid collapse reconstruction.
    /// - 16-bit Display P3 master finalization and perceptually distinct Source Coverage Map rendering.
    public static let source: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct WarpUniforms {
        float3x3 invTransform;   // Maps destination anchor pixel (x, y) -> source slice pixel (sx, sy)
        uint2 dstSize;
        uint2 srcSize;
        float exposureGain;      // Photometric equalization multiplier relative to anchor
        uint isIdentity;         // Non-zero for anchor slice (bit-exact copy without resampling)
        uint2 _pad;
    };

    struct LevelSizeUniforms {
        uint2 levelSize;
        uint2 coarseSize;
    };

    struct AccumulateUniforms {
        uint2 levelSize;
        uint2 coarseSize;
        uint sliceIndex;
        uint updateWinner;       // Non-zero on level 0 to maintain Coverage Map winner buffers
        uint isBaseLevel;        // Non-zero on coarsest level (accumulates Gaussian base directly)
        uint _pad0;
        float weightPower;
        float energyEpsilon;
        float2 _pad1;
    };

    struct CoverageUniforms {
        uint2 dstSize;
        uint2 srcSize;
        uint sliceCount;
        uint _pad;
    };

    static inline float luma(float3 rgb) {
        return dot(rgb, float3(0.2126, 0.7152, 0.0722));
    }

    static inline float3 sanitizeRGB(float3 v) {
        return select(float3(0.0), v, isfinite(v));
    }

    static inline float readClampedLuma(
        texture2d<float, access::read> tex,
        int px,
        int py,
        int maxX,
        int maxY
    ) {
        uint2 coord = uint2(uint(clamp(px, 0, maxX)), uint(clamp(py, 0, maxY)));
        return luma(sanitizeRGB(tex.read(coord).rgb));
    }

    static inline float4 catmullRomWeights(float t) {
        float t2 = t * t;
        float t3 = t2 * t;
        return float4(
            -0.5 * t + t2 - 0.5 * t3,
             1.0 - 2.5 * t2 + 1.5 * t3,
             0.5 * t + 2.0 * t2 - 1.5 * t3,
            -0.5 * t2 + 0.5 * t3
        );
    }

    static inline float3 sampleCatmullRomAntiRinging(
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

        float3 sum = float3(0.0);
        float3 min2x2 = float3(1e9);
        float3 max2x2 = float3(-1e9);

        for (int dy = -1; dy <= 2; ++dy) {
            int sy = clamp(iy + dy, 0, maxY);
            float w_y = wy[dy + 1];
            float3 rowSum = float3(0.0);
            for (int dx = -1; dx <= 2; ++dx) {
                int sx = clamp(ix + dx, 0, maxX);
                float3 s = sanitizeRGB(tex.read(uint2(uint(sx), uint(sy))).rgb);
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
        float2 uv = (float2(gid) + 0.5) / float2(levelSize);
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
        accumBand.write(float4(0.0, 0.0, 0.0, 0.0), gid);
        accumWeight.write(float4(0.0, 0.0, 0.0, 0.0), gid);
        bestEnergy.write(float4(-1.0, 0.0, 0.0, 0.0), gid);
    }

    /// Clears level-0 winner tracking buffers (`bestEnergy = -1`, `winnerIndex = 0`).
    kernel void focusStackClearWinners(
        texture2d<float, access::write> bestEnergy [[texture(0)]],
        texture2d<uint, access::write> winnerIndex [[texture(1)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;
        bestEnergy.write(float4(-1.0, 0.0, 0.0, 0.0), gid);
        winnerIndex.write(uint4(0, 0, 0, 0), gid);
    }

    /// Warps a decoded slice into the anchor canvas using anti-ringing Catmull-Rom interpolation
    /// and writes a feathered border validity mask into `.a`.
    kernel void focusStackWarpSlice(
        texture2d<float, access::read> srcTex [[texture(0)]],
        texture2d<float, access::write> dstTex [[texture(1)]],
        constant WarpUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.dstSize.x || gid.y >= u.dstSize.y) return;

        if (u.isIdentity != 0 && u.dstSize.x == u.srcSize.x && u.dstSize.y == u.srcSize.y) {
            float3 rgb = sanitizeRGB(srcTex.read(gid).rgb) * u.exposureGain;
            dstTex.write(float4(max(rgb, float3(0.0)), 1.0), gid);
            return;
        }

        float3 p = u.invTransform * float3(float(gid.x), float(gid.y), 1.0);
        float invZ = (abs(p.z) > 1e-6) ? (1.0 / p.z) : 1.0;
        float2 srcCoord = p.xy * invZ;

        float edgeDist = min(
            min(srcCoord.x, float(u.srcSize.x - 1) - srcCoord.x),
            min(srcCoord.y, float(u.srcSize.y - 1) - srcCoord.y)
        );
        float validMask = smoothstep(-0.5, 8.0, edgeDist);

        float3 rgb = sampleCatmullRomAntiRinging(srcTex, srcCoord, u.srcSize) * u.exposureGain;
        dstTex.write(float4(max(rgb, float3(0.0)), validMask), gid);
    }

    /// Symmetric 4x4 binomial Gaussian downsample (`[1, 3, 3, 1] / 8`) aligned to pixel centers
    /// so zero half-pixel drift accumulates across pyramid levels.
    kernel void focusStackDownsample(
        texture2d<float, access::read> srcTex [[texture(0)]],
        texture2d<float, access::write> dstTex [[texture(1)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        // Note: u.levelSize is dstSize, u.coarseSize is srcSize for this kernel.
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;

        constexpr float w[4] = { 0.125, 0.375, 0.375, 0.125 };
        float2 scale = float2(u.coarseSize) / float2(u.levelSize);
        float2 center = (float2(gid) + 0.5) * scale - 0.5;
        int baseX = int(floor(center.x)) - 1;
        int baseY = int(floor(center.y)) - 1;
        int maxX = int(u.coarseSize.x) - 1;
        int maxY = int(u.coarseSize.y) - 1;

        float4 accum = float4(0.0);
        for (int dy = 0; dy < 4; ++dy) {
            int sy = clamp(baseY + dy, 0, maxY);
            float wy = w[dy];
            float4 row = float4(0.0);
            for (int dx = 0; dx < 4; ++dx) {
                int sx = clamp(baseX + dx, 0, maxX);
                row += srcTex.read(uint2(uint(sx), uint(sy))) * w[dx];
            }
            accum += row * wy;
        }
        dstTex.write(accum, gid);
    }

    /// Computes multi-cue local focus energy (8-neighbor Modified Laplacian + Tenengrad Sobel +
    /// Laplacian band magnitude) on a single pyramid level.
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
        float valid = clamp(centerPx.a, 0.0, 1.0);
        if (valid <= 1e-5) {
            outEnergy.write(float4(0.0), gid);
            return;
        }

        float c  = luma(sanitizeRGB(centerPx.rgb));
        float l  = readClampedLuma(currLevel, x - 1, y, maxX, maxY);
        float r  = readClampedLuma(currLevel, x + 1, y, maxX, maxY);
        float t  = readClampedLuma(currLevel, x, y - 1, maxX, maxY);
        float b  = readClampedLuma(currLevel, x, y + 1, maxX, maxY);
        float tl = readClampedLuma(currLevel, x - 1, y - 1, maxX, maxY);
        float tr = readClampedLuma(currLevel, x + 1, y - 1, maxX, maxY);
        float bl = readClampedLuma(currLevel, x - 1, y + 1, maxX, maxY);
        float br = readClampedLuma(currLevel, x + 1, y + 1, maxX, maxY);

        // Nayar's Modified Laplacian (cardinal + diagonal isotropy)
        float mlCard = abs(2.0 * c - l - r) + abs(2.0 * c - t - b);
        float mlDiag = 0.5 * (abs(2.0 * c - tl - br) + abs(2.0 * c - tr - bl));

        // Tenengrad Sobel gradient magnitude
        float gx = -tl - 2.0 * l - bl + tr + 2.0 * r + br;
        float gy = -tl - 2.0 * t - tr + bl + 2.0 * b + br;
        float tenengrad = sqrt(gx * gx + gy * gy) * 0.25;

        float bandMag = 0.0;
        if (u.isBaseLevel == 0) {
            float3 coarseRGB = expandSample(coarseLevel, gid, u.levelSize);
            float3 lap = sanitizeRGB(centerPx.rgb) - coarseRGB;
            bandMag = length(lap);
        }

        float energy = (0.50 * (mlCard + mlDiag) + 0.35 * tenengrad + 0.55 * bandMag) * valid;
        outEnergy.write(float4(max(energy, 0.0), 0.0, 0.0, 0.0), gid);
    }

    /// Propagates fine-scale smoothed focus energy down to a coarser pyramid level using a
    /// max-preserving hybrid (55% inner 2x2 maximum + 45% symmetric 4x4 binomial average)
    /// weighted by the coarser level's feathered validity mask.
    kernel void focusStackDownsampleEnergy(
        texture2d<float, access::read> srcEnergy [[texture(0)]],
        texture2d<float, access::read> currLevel [[texture(1)]],
        texture2d<float, access::write> dstEnergy [[texture(2)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        // Note: u.levelSize is dstSize, u.coarseSize is srcSize for this kernel.
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;

        float valid = clamp(currLevel.read(gid).a, 0.0, 1.0);
        if (valid <= 1e-5) {
            dstEnergy.write(float4(0.0, 0.0, 0.0, 0.0), gid);
            return;
        }

        constexpr float w[4] = { 0.125, 0.375, 0.375, 0.125 };
        float2 scale = float2(u.coarseSize) / float2(u.levelSize);
        float2 center = (float2(gid) + 0.5) * scale - 0.5;
        int baseX = int(floor(center.x)) - 1;
        int baseY = int(floor(center.y)) - 1;
        int maxX = int(u.coarseSize.x) - 1;
        int maxY = int(u.coarseSize.y) - 1;

        float avgE = 0.0;
        float maxE = 0.0;
        for (int dy = 0; dy < 4; ++dy) {
            int sy = clamp(baseY + dy, 0, maxY);
            float wy = w[dy];
            float rowAvg = 0.0;
            for (int dx = 0; dx < 4; ++dx) {
                int sx = clamp(baseX + dx, 0, maxX);
                float e = max(srcEnergy.read(uint2(uint(sx), uint(sy))).r, 0.0);
                rowAvg += e * w[dx];
                if ((dx == 1 || dx == 2) && (dy == 1 || dy == 2)) {
                    maxE = max(maxE, e);
                }
            }
            avgE += rowAvg * wy;
        }

        float propagated = (0.55 * maxE + 0.45 * avgE) * valid;
        dstEnergy.write(float4(max(propagated, 0.0), 0.0, 0.0, 0.0), gid);
    }

    /// Separable 9-tap horizontal Gaussian blur for spatial focus-weight consistency.
    kernel void focusStackBlurEnergyH(
        texture2d<float, access::read> srcEnergy [[texture(0)]],
        texture2d<float, access::write> dstEnergy [[texture(1)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;

        constexpr float k[9] = {
            0.028532, 0.067234, 0.124009, 0.179044, 0.202360,
            0.179044, 0.124009, 0.067234, 0.028532
        };
        int maxX = int(u.levelSize.x) - 1;
        int x = int(gid.x);
        float sum = 0.0;
        for (int i = -4; i <= 4; ++i) {
            int sx = clamp(x + i, 0, maxX);
            sum += srcEnergy.read(uint2(uint(sx), gid.y)).r * k[i + 4];
        }
        dstEnergy.write(float4(sum, 0.0, 0.0, 0.0), gid);
    }

    /// Separable 9-tap vertical Gaussian blur for spatial focus-weight consistency.
    kernel void focusStackBlurEnergyV(
        texture2d<float, access::read> srcEnergy [[texture(0)]],
        texture2d<float, access::write> dstEnergy [[texture(1)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;

        constexpr float k[9] = {
            0.028532, 0.067234, 0.124009, 0.179044, 0.202360,
            0.179044, 0.124009, 0.067234, 0.028532
        };
        int maxY = int(u.levelSize.y) - 1;
        int y = int(gid.y);
        float sum = 0.0;
        for (int i = -4; i <= 4; ++i) {
            int sy = clamp(y + i, 0, maxY);
            sum += srcEnergy.read(uint2(gid.x, uint(sy))).r * k[i + 4];
        }
        dstEnergy.write(float4(sum, 0.0, 0.0, 0.0), gid);
    }

    /// Accumulates one slice's Laplacian band (computed on the fly) or base level into the
    /// running weighted-mean pyramid using peak-forgetting decay, sub-peak bokeh gating, and
    /// online Welford-style normalization so deep stacks (100+ slices) preserve single-slice
    /// contrast and chromaticity without `.rgba16Float` overflow/underflow.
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
        float valid = clamp(curr.a, 0.0, 1.0);
        if (valid <= 1e-5) return;

        float3 bandValue = sanitizeRGB(curr.rgb);
        if (u.isBaseLevel == 0) {
            float3 coarseRGB = expandSample(coarseLevel, gid, u.levelSize);
            bandValue -= coarseRGB;
        }

        float e = max(smoothedEnergy.read(gid).r, 0.0);
        float best = bestEnergy.read(gid).r;
        float oldW = accumWeight.read(gid).r;
        // Scale (e + epsilon) by 1000.0 so pow(..., 4.5) stays squarely within Float32 normal
        // range even in completely uniform regions (e == 0); the constant factor cancels in alpha.
        float w = valid * pow((e + u.energyEpsilon) * 1000.0, u.weightPower);

        if (best < 0.0) {
            // Case A: First valid slice at this pixel. Feathered border pixels seed a conservative
            // energy so a clean interior slice naturally supersedes them.
            float initBest = (valid > 0.5) ? e : (e * valid);
            bestEnergy.write(float4(initBest, 0.0, 0.0, 0.0), gid);
            if (u.updateWinner != 0) {
                winnerIndex.write(uint4(u.sliceIndex, 0, 0, 0), gid);
            }
            oldW = 0.0;
        } else if (e > best && valid > 0.5) {
            // Case B: A sharper slice arrived — exponentially decay previously accumulated blurrier
            // weight (ratio^6) so pre-peak bokeh slices are forgotten immediately.
            float ratio = clamp((best + u.energyEpsilon) / (e + u.energyEpsilon), 0.0, 1.0);
            float r2 = ratio * ratio;
            float decay = r2 * r2 * r2;
            oldW *= decay;
            bestEnergy.write(float4(e, 0.0, 0.0, 0.0), gid);
            if (u.updateWinner != 0) {
                winnerIndex.write(uint4(u.sliceIndex, 0, 0, 0), gid);
            }
        } else {
            // Case C: Less-sharp or equally flat slice — gate out trailing bokeh below 22% of peak
            // while smoothly blending adjacent focal planes (>= 50%) and uniform areas (ratio == 1).
            float ratio = clamp((e + u.energyEpsilon) / (best + u.energyEpsilon), 0.0, 1.0);
            float gate = smoothstep(0.22, 0.50, ratio);
            w *= gate;
        }

        if (w <= 1e-20 && oldW > 0.0) {
            return;
        }

        float newW = oldW + w;
        float alpha = (newW > 1e-25) ? (w / newW) : 0.0;
        float3 oldVal = sanitizeRGB(accumBand.read(gid).rgb);
        float3 newVal = (oldW <= 1e-25) ? bandValue : (oldVal + alpha * (bandValue - oldVal));

        accumBand.write(float4(newVal, 1.0), gid);
        accumWeight.write(float4(newW, 0.0, 0.0, 0.0), gid);
    }

    /// Reconstructs one pyramid level by expanding the coarser reconstructed level and adding
    /// the fused Laplacian detail band.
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
        dstRecon.write(float4(expanded + band, 1.0), gid);
    }

    /// Clamps and packs the reconstructed Display P3 `.rgba16Float` image into `.rgba16Unorm`
    /// for lossless 16-bit `CGImage` export.
    kernel void focusStackFinalize16Bit(
        texture2d<float, access::read> srcTex [[texture(0)]],
        texture2d<float, access::write> dstTex [[texture(1)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;
        float3 rgb = clamp(sanitizeRGB(srcTex.read(gid).rgb), float3(0.0), float3(1.0));
        dstTex.write(float4(rgb, 1.0), gid);
    }

    /// Converts `.rgba16Float` image to `.rgba8Unorm` for lightweight preview readback.
    kernel void focusStackFinalize8Bit(
        texture2d<float, access::read> srcTex [[texture(0)]],
        texture2d<float, access::write> dstTex [[texture(1)]],
        constant LevelSizeUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.levelSize.x || gid.y >= u.levelSize.y) return;
        float3 rgb = clamp(sanitizeRGB(srcTex.read(gid).rgb), float3(0.0), float3(1.0));
        dstTex.write(float4(rgb, 1.0), gid);
    }

    /// Downscales `.rgba16Float` slice directly on GPU into a compact `<= 640 px` `.rgba8Unorm`
    /// proxy for O(1)-memory alignment without full-resolution CPU readback.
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
        float2 uv = (float2(gid) + 0.5) / float2(u.levelSize);
        float3 rgb = clamp(sanitizeRGB(srcTex.sample(linearClamp, uv).rgb), float3(0.0), float3(1.0));
        dstTex.write(float4(rgb, 1.0), gid);
    }

    /// Evaluates a perceptually distinct Turbo-inspired spectral palette color for slice `idx`.
    static inline float3 turboPalette(float t) {
        float x = clamp(t, 0.0, 1.0);
        float3 c0 = float3(0.11408901, 0.06288341, 0.22483372);
        float3 c1 = float3(6.71641950, 3.18228675, 7.57158159);
        float3 c2 = float3(-66.0940236, -4.9279827, -10.0943937);
        float3 c3 = float3(228.766079, 25.0498669, -91.5410533);
        float3 c4 = float3(-334.835156, -69.3174971, 288.585885);
        float3 c5 = float3(218.763722, 67.5215057, -305.204578);
        float3 c6 = float3(-52.8890348, -21.5452736, 110.517464);
        float3 col = c0 + x * (c1 + x * (c2 + x * (c3 + x * (c4 + x * (c5 + x * c6)))));
        return clamp(col, float3(0.0), float3(1.0));
    }

    /// Renders a color-coded Focus Coverage Map showing which slice won each spatial pixel,
    /// subtly shaded by the fused luminance so subject anatomy stays readable.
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
            uint sx = min(uint((float(gid.x) + 0.5) * scale.x), u.srcSize.x - 1u);
            uint sy = min(uint((float(gid.y) + 0.5) * scale.y), u.srcSize.y - 1u);
            srcCoord = uint2(sx, sy);
        }
        uint idx = winnerIndex.read(srcCoord).r;
        float denom = float(max(u.sliceCount, 2u) - 1u);
        float t = (u.sliceCount <= 1u) ? 0.5 : (0.06 + 0.88 * (float(idx) / denom));
        float3 palette = turboPalette(t);

        float y = clamp(luma(sanitizeRGB(fusedTex.read(srcCoord).rgb)), 0.0, 1.0);
        float3 shaded = palette * (0.50 + 0.50 * y);
        dstMap.write(float4(clamp(shaded, float3(0.0), float3(1.0)), 1.0), gid);
    }
    """
}
