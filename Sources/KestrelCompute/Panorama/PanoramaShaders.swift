import Foundation

/// Embedded Metal Shading Language (MSL) compute kernels for Kestrel's Panorama Pro engine.
///
/// Implements exact 3D rotation (`R_i^T`) cylindrical/spherical and planar inverse projection
/// warping with anti-ringing Catmull-Rom bicubic sampling, joint radial lens vignetting + RGB
/// linear gain compensation, smooth bilinear sub-pixel seam-weight upsampling, mask-normalized
/// Burt–Adelson 5×5 `REDUCE` and `EXPAND` Laplacian pyramid operators, streaming pyramid
/// accumulation, collapse, and 16-bit Display P3 `.rgba16Unorm` output encoding.
public enum PanoramaShaders {
    /// Complete MSL source compiled at runtime against the active Apple Silicon `MTLDevice`.
    public static let source: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct PanoramaWarpUniforms {
        float4 invHCol0;       // col 0 of inverse homography (planar) or R_i^T (cyl/sph)
        float4 invHCol1;       // col 1 of inverse homography (planar) or R_i^T (cyl/sph)
        float4 invHCol2;       // col 2 of inverse homography (planar) or R_i^T (cyl/sph)
        float4 gainAndScale;   // (gainR, gainG, gainB, frameScale)
        float4 projParams;     // (canvasFocalLength, sourceFocalLengthX, sourceFocalLengthY, 0)
        float4 rollAndHorizon; // (0, horizonCos, horizonSin, 0)
        float4 canvasCenters;  // (canvasCenterX, canvasCenterY, unrotatedCenterX, unrotatedCenterY)
        float4 vignetteParams; // (vignetteC1, vignetteC2, invHalfDiagSq, 0)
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

    // Anti-ringing 16-tap Catmull-Rom bicubic sampler clamped gently to local 2x2 neighborhood.
    static inline float4 sampleCatmullRom(
        texture2d<float, access::read> tex,
        float sx,
        float sy,
        int srcW,
        int srcH
    ) {
        float px = sx - 0.5f;
        float py = sy - 0.5f;
        int ix = int(floor(px));
        int iy = int(floor(py));
        float fx = px - float(ix);
        float fy = py - float(iy);

        float4 wx = catmullRomWeights(fx);
        float4 wy = catmullRomWeights(fy);

        float3 sumRGB = float3(0.0f);
        float sumA = 0.0f;
        float3 minRGB = float3(1e6f);
        float3 maxRGB = float3(-1e6f);

        for (int j = 0; j < 4; ++j) {
            int yy = clamp(iy + j - 1, 0, srcH - 1);
            float wyj = wy[j];
            for (int i = 0; i < 4; ++i) {
                int xx = clamp(ix + i - 1, 0, srcW - 1);
                float4 tap = tex.read(uint2(uint(xx), uint(yy)));
                float a = tap.a;
                float3 unpremul = (a > 1e-4f) ? (tap.rgb / a) : float3(0.0f);
                float w = wx[i] * wyj;
                sumRGB += unpremul * w;
                sumA += a * w;
                if ((i == 1 || i == 2) && (j == 1 || j == 2)) {
                    minRGB = min(minRGB, unpremul);
                    maxRGB = max(maxRGB, unpremul);
                }
            }
        }

        float3 margin = (maxRGB - minRGB) * 0.02f;
        float3 clampedRGB = clamp(sumRGB, max(float3(0.0f), minRGB - margin), maxRGB + margin);
        return float4(clampedRGB, clamp(sumA, 0.0f, 1.0f));
    }

    // Separable mask-normalized Burt-Adelson 5x5 EXPAND operator aligned exactly with 5x5 REDUCE.
    static inline float4 expandBurtAdelson5x5(
        texture2d<float, access::read> coarseTex,
        uint2 fineGid
    ) {
        int coarseW = int(coarseTex.get_width());
        int coarseH = int(coarseTex.get_height());
        int gx = int(fineGid.x);
        int gy = int(fineGid.y);

        int cxBase;
        int countX;
        float wx[3];
        if ((gx & 1) == 0) {
            cxBase = (gx >> 1) - 1;
            countX = 3;
            wx[0] = 0.125f;
            wx[1] = 0.750f;
            wx[2] = 0.125f;
        } else {
            cxBase = (gx >> 1);
            countX = 2;
            wx[0] = 0.500f;
            wx[1] = 0.500f;
            wx[2] = 0.0f;
        }

        int cyBase;
        int countY;
        float wy[3];
        if ((gy & 1) == 0) {
            cyBase = (gy >> 1) - 1;
            countY = 3;
            wy[0] = 0.125f;
            wy[1] = 0.750f;
            wy[2] = 0.125f;
        } else {
            cyBase = (gy >> 1);
            countY = 2;
            wy[0] = 0.500f;
            wy[1] = 0.500f;
            wy[2] = 0.0f;
        }

        float3 sumRGB = float3(0.0f);
        float sumW = 0.0f;
        for (int j = 0; j < countY; ++j) {
            int yy = clamp(cyBase + j, 0, coarseH - 1);
            float wyj = wy[j];
            for (int i = 0; i < countX; ++i) {
                int xx = clamp(cxBase + i, 0, coarseW - 1);
                float4 s = coarseTex.read(uint2(uint(xx), uint(yy)));
                if (s.a > 0.5f) {
                    float w = wyj * wx[i];
                    sumRGB += s.rgb * w;
                    sumW += w;
                }
            }
        }

        if (sumW > 1e-4f) {
            return float4(sumRGB / sumW, 1.0f);
        }
        return float4(0.0f, 0.0f, 0.0f, 0.0f);
    }

    // Warps a single 16-bit source frame into a tile in linear light using exact 3D rotation
    // projection, anti-ringing Catmull-Rom bicubic sampling, radial vignetting, and RGB gain.
    kernel void panoWarpFrame(
        texture2d<float, access::read> srcTex [[texture(0)]],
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
        int srcWi = u.tileAndSrc.z;
        int srcHi = u.tileAndSrc.w;
        float srcW = float(srcWi);
        float srcH = float(srcHi);

        if (mode == 0) {
            // Planar inverse homography
            float3 p = u.invHCol0.xyz * ux + u.invHCol1.xyz * vy + u.invHCol2.xyz;
            if (p.z > 1e-5f) {
                sx = p.x / p.z;
                sy = p.y / p.z;
                valid = true;
            }
        } else {
            float invF = 1.0f / max(1.0f, u.projParams.x);
            float fSrcX = max(1.0f, u.projParams.y);
            float fSrcY = (u.projParams.z > 0.5f) ? u.projParams.z : fSrcX;
            float theta = ux * invF;

            if (mode == 1) {
                // True 3D spherical-rotation cylindrical inverse warp
                if (fabs(theta) <= 3.14159265f) {
                    float h = vy * invF;
                    float3 worldRay = float3(sin(theta), h, cos(theta));
                    float3 camRay = u.invHCol0.xyz * worldRay.x
                                  + u.invHCol1.xyz * worldRay.y
                                  + u.invHCol2.xyz * worldRay.z;
                    float camLen = length(camRay);
                    if (camLen > 1e-6f && camRay.z > 0.15f * camLen) {
                        float invZ = 1.0f / camRay.z;
                        sx = camRay.x * (fSrcX * invZ) + srcW * 0.5f;
                        sy = camRay.y * (fSrcY * invZ) + srcH * 0.5f;
                        valid = true;
                    }
                }
            } else {
                // True 3D spherical-rotation equirectangular inverse warp
                float phi = vy * invF;
                if (fabs(theta) <= 3.14159265f && fabs(phi) < 1.555f) {
                    float cosPhi = cos(phi);
                    float3 worldRay = float3(cosPhi * sin(theta), sin(phi), cosPhi * cos(theta));
                    float3 camRay = u.invHCol0.xyz * worldRay.x
                                  + u.invHCol1.xyz * worldRay.y
                                  + u.invHCol2.xyz * worldRay.z;
                    if (camRay.z > 0.15f) {
                        float invZ = 1.0f / camRay.z;
                        sx = camRay.x * (fSrcX * invZ) + srcW * 0.5f;
                        sy = camRay.y * (fSrcY * invZ) + srcH * 0.5f;
                        valid = true;
                    }
                }
            }
        }

        if (!valid || sx < 0.5f || sy < 0.5f || sx > (srcW - 0.5f) || sy > (srcH - 0.5f)) {
            dstColor.write(float4(0.0f, 0.0f, 0.0f, 0.0f), gid);
            return;
        }

        float4 sampled = sampleCatmullRom(srcTex, sx, sy, srcWi, srcHi);
        if (sampled.a < 0.01f) {
            dstColor.write(float4(0.0f, 0.0f, 0.0f, 0.0f), gid);
            return;
        }

        float3 rgb = sampled.rgb;
        if (u.modeAndFlags.w == 0) {
            rgb = srgbToLinear3(rgb);
        }

        // Apply smooth shared radial lens vignetting compensation 1 / V(r) clamped to [0.80, 1.45].
        float rdx = sx - srcW * 0.5f;
        float rdy = sy - srcH * 0.5f;
        float r2 = clamp((rdx * rdx + rdy * rdy) * u.vignetteParams.z, 0.0f, 1.0f);
        float v = 1.0f + u.vignetteParams.x * r2 + u.vignetteParams.y * (r2 * r2);
        float invV = clamp(1.0f / max(v, 0.25f), 0.80f, 1.45f);

        rgb *= (u.gainAndScale.xyz * invV);
        rgb = max(rgb, float3(0.0f));

        dstColor.write(float4(rgb, 1.0f), gid);
    }

    // Smooth bilinear sub-pixel upsampling of the global seam ownership map into a tile weight mask,
    // eliminating stair-step transitions at L0 across upscaled seam boundaries.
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

        float fx = (float(canvasX) + 0.5f) * u.canvasToSeamScale.x - 0.5f;
        float fy = (float(canvasY) + 0.5f) * u.canvasToSeamScale.y - 0.5f;
        int x0 = clamp(int(floor(fx)), 0, seamW - 1);
        int y0 = clamp(int(floor(fy)), 0, seamH - 1);
        int x1 = min(x0 + 1, seamW - 1);
        int y1 = min(y0 + 1, seamH - 1);
        float tx = clamp(fx - float(x0), 0.0f, 1.0f);
        float ty = clamp(fy - float(y0), 0.0f, 1.0f);

        int o00 = seamOwnerTex.read(uint2(uint(x0), uint(y0))).r;
        int o10 = seamOwnerTex.read(uint2(uint(x1), uint(y0))).r;
        int o01 = seamOwnerTex.read(uint2(uint(x0), uint(y1))).r;
        int o11 = seamOwnerTex.read(uint2(uint(x1), uint(y1))).r;

        float w00 = (o00 == targetFrame) ? 1.0f : ((o00 < 0) ? 0.05f : 0.0f);
        float w10 = (o10 == targetFrame) ? 1.0f : ((o10 < 0) ? 0.05f : 0.0f);
        float w01 = (o01 == targetFrame) ? 1.0f : ((o01 < 0) ? 0.05f : 0.0f);
        float w11 = (o11 == targetFrame) ? 1.0f : ((o11 < 0) ? 0.05f : 0.0f);

        float w = mix(mix(w00, w10, tx), mix(w01, w11, tx), ty);
        weightOut.write(float4(w, 0.0f, 0.0f, 0.0f), gid);
    }

    // 5x5 Burt-Adelson mask-normalized Gaussian REDUCE for linear RGBA color textures.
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

    // 5x5 Burt-Adelson Gaussian REDUCE for scalar blending weights.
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

    // Computes Laplacian band L = fine - EXPAND_5x5(coarse) while preserving validity in alpha.
    kernel void panoLaplacianSub(
        texture2d<float, access::read> fineTex [[texture(0)]],
        texture2d<float, access::read> coarseTex [[texture(1)]],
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

        float4 coarse = expandBurtAdelson5x5(coarseTex, gid);
        float3 base = (coarse.a > 0.5f) ? coarse.rgb : fine.rgb;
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

    // Collapses coarsest-to-finest normalized Laplacian pyramid: out = fine + EXPAND_5x5(coarse).
    kernel void panoPyramidCollapse(
        texture2d<float, access::read> fineTex [[texture(0)]],
        texture2d<float, access::read> coarseTex [[texture(1)]],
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

        float4 coarse = expandBurtAdelson5x5(coarseTex, gid);
        float3 upRGB = (coarse.a > 0.5f) ? coarse.rgb : float3(0.0f);
        outTex.write(float4(fine.rgb + upRGB, 1.0f), gid);
    }

    // Converts reconstructed linear Display P3 tile to full 16-bit gamma-encoded Display P3 RGBA16Unorm.
    kernel void panoLinearToDisplayRGBA16(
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
