import Foundation

/// Embedded Metal Shading Language (MSL) compute kernels for Kestrel's Phase 3 panorama engine.
///
/// Implements inverse geometric projection warping (planar, cylindrical, spherical) with horizon
/// leveling and linear RGB gain compensation, seam-weight sampling, mask-normalized Burt–Adelson
/// Gaussian/Laplacian pyramid construction, streaming pyramid accumulation, collapse, and
/// linear-to-Display P3 output encoding.
public enum PanoramaShaders {
    /// Complete MSL source compiled at runtime against the active Apple Silicon `MTLDevice`.
    public static let source: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct PanoramaWarpUniforms {
        float4 invHCol0;       // xyz = col 0 of inverse homography
        float4 invHCol1;       // xyz = col 1 of inverse homography
        float4 invHCol2;       // xyz = col 2 of inverse homography
        float4 gainAndScale;   // (gainR, gainG, gainB, frameScale)
        float4 projParams;     // (offsetX, offsetY, focalLength, rollCos)
        float4 rollAndHorizon; // (rollSin, horizonCos, horizonSin, 0)
        float4 canvasCenters;  // (canvasCenterX, canvasCenterY, unrotatedCenterX, unrotatedCenterY)
        int4   tileAndSrc;     // (tileOriginX, tileOriginY, srcWidth, srcHeight)
        int4   modeAndFlags;   // (projectionMode: 0=planar,1=cyl,2=sph; tileW; tileH; srcIsLinear)
    };

    struct PanoramaSeamMaskUniforms {
        int4   tileOriginAndSize; // (tileOriginX, tileOriginY, tileW, tileH)
        int4   seamSizeAndFrame;  // (seamW, seamH, frameIndex, 0)
        float4 canvasToSeamScale; // (scaleX, scaleY, 0, 0)
    };

    static inline float srgbToLinear(float c) {
        float v = clamp(c, 0.0f, 1.0f);
        return (v <= 0.04045f) ? (v / 12.92f) : pow((v + 0.055f) / 1.055f, 2.4f);
    }

    static inline float3 srgbToLinear3(float3 rgb) {
        return float3(srgbToLinear(rgb.r), srgbToLinear(rgb.g), srgbToLinear(rgb.b));
    }

    static inline float linearToSRGB(float c) {
        float v = clamp(c, 0.0f, 1.0f);
        return (v <= 0.0031308f) ? (v * 12.92f) : (1.055f * pow(v, 1.0f / 2.4f) - 0.055f);
    }

    static inline float3 linearToSRGB3(float3 rgb) {
        return float3(linearToSRGB(rgb.r), linearToSRGB(rgb.g), linearToSRGB(rgb.b));
    }

    // Warps a single source frame into a tile in linear light with projection, horizon leveling, and RGB gain.
    kernel void panoWarpFrame(
        texture2d<float, access::sample> srcTex [[texture(0)]],
        texture2d<float, access::write> dstColor [[texture(1)]],
        constant PanoramaWarpUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        int tileW = u.modeAndFlags.y;
        int tileH = u.modeAndFlags.z;
        if (int(gid.x) >= tileW || int(gid.y) >= tileH) {
            return;
        }

        float canvasX = float(u.tileAndSrc.x + int(gid.x)) + 0.5f;
        float canvasY = float(u.tileAndSrc.y + int(gid.y)) + 0.5f;

        float dx = canvasX - u.canvasCenters.x;
        float dy = canvasY - u.canvasCenters.y;

        float cosH = u.rollAndHorizon.y;
        float sinH = u.rollAndHorizon.z;
        float ux =  dx * cosH + dy * sinH + u.canvasCenters.z;
        float vy = -dx * sinH + dy * cosH + u.canvasCenters.w;

        float sx = -1.0f;
        float sy = -1.0f;
        bool valid = false;

        int mode = u.modeAndFlags.x;
        float srcW = float(u.tileAndSrc.z);
        float srcH = float(u.tileAndSrc.w);

        if (mode == 0) {
            // Planar inverse homography
            float3 p = u.invHCol0.xyz * ux + u.invHCol1.xyz * vy + u.invHCol2.xyz;
            if (p.z > 1e-5f) {
                sx = p.x / p.z;
                sy = p.y / p.z;
                valid = true;
            }
        } else {
            float du = ux - u.projParams.x;
            float dv = vy - u.projParams.y;
            float f = max(1.0f, u.projParams.z);
            float cosR = u.projParams.w;
            float sinR = u.rollAndHorizon.x;

            float rx =  du * cosR + dv * sinR;
            float ry = -du * sinR + dv * cosR;
            float frameScale = max(1e-5f, u.gainAndScale.w);

            if (mode == 1) {
                // Cylindrical inverse warp
                float theta = rx / f;
                if (fabs(theta) < 1.36f) {
                    float cosT = cos(theta);
                    if (cosT > 0.15f) {
                        float px = f * tan(theta);
                        float py = ry / cosT;
                        sx = px / frameScale + srcW * 0.5f;
                        sy = py / frameScale + srcH * 0.5f;
                        valid = true;
                    }
                }
            } else {
                // Spherical inverse warp
                float theta = rx / f;
                float phi = ry / f;
                if (fabs(theta) < 1.36f && fabs(phi) < 1.36f) {
                    float cosPhi = cos(phi);
                    float sinPhi = sin(phi);
                    float cosTheta = cos(theta);
                    float sinTheta = sin(theta);
                    float rayX = cosPhi * sinTheta;
                    float rayY = sinPhi;
                    float rayZ = cosPhi * cosTheta;
                    if (rayZ > 0.15f) {
                        float px = f * (rayX / rayZ);
                        float py = f * (rayY / rayZ);
                        sx = px / frameScale + srcW * 0.5f;
                        sy = py / frameScale + srcH * 0.5f;
                        valid = true;
                    }
                }
            }
        }

        if (!valid || sx < 0.5f || sy < 0.5f || sx > (srcW - 0.5f) || sy > (srcH - 0.5f)) {
            dstColor.write(float4(0.0f, 0.0f, 0.0f, 0.0f), gid);
            return;
        }

        constexpr sampler linearSampler(
            coord::normalized,
            address::clamp_to_edge,
            filter::linear
        );
        float2 uv = float2(sx / srcW, sy / srcH);
        float4 sampled = srcTex.sample(linearSampler, uv);
        float alpha = sampled.a;
        if (alpha < 0.01f) {
            dstColor.write(float4(0.0f, 0.0f, 0.0f, 0.0f), gid);
            return;
        }

        float3 rgb = sampled.rgb / max(alpha, 1e-4f);
        if (u.modeAndFlags.w == 0) {
            rgb = srgbToLinear3(rgb);
        }
        rgb *= u.gainAndScale.xyz;
        rgb = max(rgb, float3(0.0f));

        dstColor.write(float4(rgb, 1.0f), gid);
    }

    // Samples the global seam ownership map into a binary/soft frame weight texture for this tile.
    kernel void panoBuildSeamWeight(
        texture2d<float, access::read> warpedColor [[texture(0)]],
        texture2d<int, access::read> seamOwnerTex [[texture(1)]],
        texture2d<float, access::write> weightOut [[texture(2)]],
        constant PanoramaSeamMaskUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        int tileW = u.tileOriginAndSize.z;
        int tileH = u.tileOriginAndSize.w;
        if (int(gid.x) >= tileW || int(gid.y) >= tileH) {
            return;
        }

        float valid = warpedColor.read(gid).a;
        if (valid < 0.5f) {
            weightOut.write(float4(0.0f), gid);
            return;
        }

        int canvasX = u.tileOriginAndSize.x + int(gid.x);
        int canvasY = u.tileOriginAndSize.y + int(gid.y);
        int seamW = u.seamSizeAndFrame.x;
        int seamH = u.seamSizeAndFrame.y;
        int targetFrame = u.seamSizeAndFrame.z;

        int sx = clamp(int(floor((float(canvasX) + 0.5f) * u.canvasToSeamScale.x)), 0, seamW - 1);
        int sy = clamp(int(floor((float(canvasY) + 0.5f) * u.canvasToSeamScale.y)), 0, seamH - 1);
        int owner = seamOwnerTex.read(uint2(uint(sx), uint(sy))).r;

        float w = (owner == targetFrame) ? 1.0f : 0.0f;
        // Fallback when a valid pixel lies at a coarse seam-grid edge labeled empty: give tiny fallback weight.
        if (owner < 0) {
            w = 0.05f;
        }
        weightOut.write(float4(w, 0.0f, 0.0f, 0.0f), gid);
    }

    // 5x5 Burt-Adelson mask-normalized Gaussian downsample for linear RGBA color textures.
    kernel void panoGaussianDownsampleColor(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint dstW = dst.get_width();
        uint dstH = dst.get_height();
        if (gid.x >= dstW || gid.y >= dstH) {
            return;
        }

        int srcW = int(src.get_width());
        int srcH = int(src.get_height());
        int cx = int(gid.x) * 2;
        int cy = int(gid.y) * 2;

        constexpr float k[5] = { 1.0f, 4.0f, 6.0f, 4.0f, 1.0f };
        float3 sumRGB = float3(0.0f);
        float sumW = 0.0f;

        for (int dy = -2; dy <= 2; ++dy) {
            int yy = clamp(cy + dy, 0, srcH - 1);
            float wy = k[dy + 2];
            for (int dx = -2; dx <= 2; ++dx) {
                int xx = clamp(cx + dx, 0, srcW - 1);
                float4 s = src.read(uint2(uint(xx), uint(yy)));
                if (s.a > 0.5f) {
                    float w = wy * k[dx + 2];
                    sumRGB += s.rgb * w;
                    sumW += w;
                }
            }
        }

        if (sumW > 1e-4f) {
            dst.write(float4(sumRGB / sumW, 1.0f), gid);
        } else {
            dst.write(float4(0.0f, 0.0f, 0.0f, 0.0f), gid);
        }
    }

    // 5x5 Burt-Adelson Gaussian downsample for scalar blending weights.
    kernel void panoGaussianDownsampleWeight(
        texture2d<float, access::read> src [[texture(0)]],
        texture2d<float, access::write> dst [[texture(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint dstW = dst.get_width();
        uint dstH = dst.get_height();
        if (gid.x >= dstW || gid.y >= dstH) {
            return;
        }

        int srcW = int(src.get_width());
        int srcH = int(src.get_height());
        int cx = int(gid.x) * 2;
        int cy = int(gid.y) * 2;

        constexpr float k[5] = { 1.0f, 4.0f, 6.0f, 4.0f, 1.0f };
        float sumV = 0.0f;
        float sumK = 0.0f;

        for (int dy = -2; dy <= 2; ++dy) {
            int yy = clamp(cy + dy, 0, srcH - 1);
            float wy = k[dy + 2];
            for (int dx = -2; dx <= 2; ++dx) {
                int xx = clamp(cx + dx, 0, srcW - 1);
                float w = wy * k[dx + 2];
                sumV += src.read(uint2(uint(xx), uint(yy))).r * w;
                sumK += w;
            }
        }

        dst.write(float4(sumV / max(sumK, 1e-4f), 0.0f, 0.0f, 0.0f), gid);
    }

    // Computes Laplacian band L = fine - upsample(coarse) while preserving validity in alpha.
    kernel void panoLaplacianSub(
        texture2d<float, access::read> fineTex [[texture(0)]],
        texture2d<float, access::sample> coarseTex [[texture(1)]],
        texture2d<float, access::write> lapOut [[texture(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = lapOut.get_width();
        uint h = lapOut.get_height();
        if (gid.x >= w || gid.y >= h) {
            return;
        }

        float4 fine = fineTex.read(gid);
        if (fine.a < 0.5f) {
            lapOut.write(float4(0.0f, 0.0f, 0.0f, 0.0f), gid);
            return;
        }

        constexpr sampler upSampler(
            coord::normalized,
            address::clamp_to_edge,
            filter::linear
        );
        float2 uv = (float2(gid) + 0.5f) / float2(float(w), float(h));
        float4 coarse = coarseTex.sample(upSampler, uv);
        float3 base = (coarse.a > 1e-3f) ? (coarse.rgb / max(coarse.a, 1e-3f)) : fine.rgb;
        // Note: coarseTex already stores unpremultiplied valid color when a==1; guard edge interpolation:
        if (coarse.a >= 0.999f) {
            base = coarse.rgb;
        }
        lapOut.write(float4(fine.rgb - base, 1.0f), gid);
    }

    // Clears RGBA accumulator texture to zero.
    kernel void panoClearRGBA(
        texture2d<float, access::write> tex [[texture(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= tex.get_width() || gid.y >= tex.get_height()) {
            return;
        }
        tex.write(float4(0.0f), gid);
    }

    // Accumulates weighted Laplacian band into running tile pyramid accumulator (ping-pong safe).
    kernel void panoPyramidAccumulate(
        texture2d<float, access::read> bandTex [[texture(0)]],
        texture2d<float, access::read> weightTex [[texture(1)]],
        texture2d<float, access::read> prevAccumColor [[texture(2)]],
        texture2d<float, access::read> prevAccumWeight [[texture(3)]],
        texture2d<float, access::write> nextAccumColor [[texture(4)]],
        texture2d<float, access::write> nextAccumWeight [[texture(5)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= nextAccumColor.get_width() || gid.y >= nextAccumColor.get_height()) {
            return;
        }

        float4 prevC = prevAccumColor.read(gid);
        float prevW = prevAccumWeight.read(gid).r;
        float4 band = bandTex.read(gid);

        if (band.a < 0.5f) {
            nextAccumColor.write(prevC, gid);
            nextAccumWeight.write(float4(prevW, 0.0f, 0.0f, 0.0f), gid);
            return;
        }

        float w = max(0.0f, weightTex.read(gid).r);
        // Ensure any valid pixel receives a tiny epsilon fallback weight so valid borders never turn black.
        float effW = max(w, 1e-4f);
        nextAccumColor.write(float4(prevC.rgb + band.rgb * effW, 1.0f), gid);
        nextAccumWeight.write(float4(prevW + effW, 0.0f, 0.0f, 0.0f), gid);
    }

    // Normalizes accumulated pyramid band by accumulated weights.
    kernel void panoPyramidNormalize(
        texture2d<float, access::read> accumColor [[texture(0)]],
        texture2d<float, access::read> accumWeight [[texture(1)]],
        texture2d<float, access::write> normOut [[texture(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= normOut.get_width() || gid.y >= normOut.get_height()) {
            return;
        }
        float w = accumWeight.read(gid).r;
        if (w > 1e-5f) {
            float4 c = accumColor.read(gid);
            normOut.write(float4(c.rgb / w, 1.0f), gid);
        } else {
            normOut.write(float4(0.0f, 0.0f, 0.0f, 0.0f), gid);
        }
    }

    // Collapses coarsest-to-finest normalized Laplacian pyramid: out = fine + upsample(coarse).
    kernel void panoPyramidCollapse(
        texture2d<float, access::read> fineTex [[texture(0)]],
        texture2d<float, access::sample> coarseTex [[texture(1)]],
        texture2d<float, access::write> outTex [[texture(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = outTex.get_width();
        uint h = outTex.get_height();
        if (gid.x >= w || gid.y >= h) {
            return;
        }

        float4 fine = fineTex.read(gid);
        if (fine.a < 0.5f) {
            outTex.write(float4(0.0f, 0.0f, 0.0f, 0.0f), gid);
            return;
        }

        constexpr sampler upSampler(
            coord::normalized,
            address::clamp_to_edge,
            filter::linear
        );
        float2 uv = (float2(gid) + 0.5f) / float2(float(w), float(h));
        float4 coarse = coarseTex.sample(upSampler, uv);
        float3 upRGB = (coarse.a > 1e-3f) ? ((coarse.a >= 0.999f) ? coarse.rgb : (coarse.rgb / coarse.a)) : float3(0.0f);
        outTex.write(float4(fine.rgb + upRGB, 1.0f), gid);
    }

    // Converts reconstructed linear Display P3 tile to gamma-encoded RGBA8 (alpha = 1 valid, 0 empty).
    kernel void panoLinearToDisplayRGBA8(
        texture2d<float, access::read> linearTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
            return;
        }
        float4 px = linearTex.read(gid);
        if (px.a < 0.5f) {
            outTex.write(float4(0.0f, 0.0f, 0.0f, 0.0f), gid);
            return;
        }
        float3 srgb = linearToSRGB3(px.rgb);
        outTex.write(float4(srgb, 1.0f), gid);
    }

    // Computes per-pixel photometric + gradient mismatch energy between two overlapping warped frames.
    kernel void panoSeamEnergy(
        texture2d<float, access::read> frameA [[texture(0)]],
        texture2d<float, access::read> frameB [[texture(1)]],
        texture2d<float, access::write> energyOut [[texture(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = energyOut.get_width();
        uint h = energyOut.get_height();
        if (gid.x >= w || gid.y >= h) {
            return;
        }

        float4 a = frameA.read(gid);
        float4 b = frameB.read(gid);
        if (a.a < 0.5f || b.a < 0.5f) {
            energyOut.write(float4(1e4f, 0.0f, 0.0f, 0.0f), gid);
            return;
        }

        float colorDiff = length(a.rgb - b.rgb);
        uint rx = min(gid.x + 1, w - 1);
        uint by = min(gid.y + 1, h - 1);
        float3 gradAx = frameA.read(uint2(rx, gid.y)).rgb - a.rgb;
        float3 gradAy = frameA.read(uint2(gid.x, by)).rgb - a.rgb;
        float3 gradBx = frameB.read(uint2(rx, gid.y)).rgb - b.rgb;
        float3 gradBy = frameB.read(uint2(gid.x, by)).rgb - b.rgb;
        float gradDiff = length(gradAx - gradBx) + length(gradAy - gradBy);

        energyOut.write(float4(colorDiff + 0.5f * gradDiff, 0.0f, 0.0f, 0.0f), gid);
    }
    """
}
