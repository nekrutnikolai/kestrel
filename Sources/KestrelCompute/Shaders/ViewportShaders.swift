import Foundation

/// Embedded Metal Shading Language (MSL) source for Kestrel's Display P3 120Hz viewport.
///
/// Compiled asynchronously off the main actor in SwiftPM builds and precompilable to `.metallib` in Xcode.
public enum ViewportShaders {
    /// Metal vertex and fragment shader source implementing aspect-correct pan/zoom,
    /// linear EV exposure preview, and mip-aware Sobel focus peaking.
    public static let source: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct ViewportUniforms {
        float2 scale;          // Effective NDC scale (accounts for aspect ratio + zoom)
        float2 pan;            // Pan offset in NDC space
        float exposureEV;      // Exposure preview offset in stops
        float focusPeaking;    // 0.0 = off, >0.0 = peaking overlay intensity
        float2 texelSize;      // 1.0 / float2(texWidth, texHeight)
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut kestrelViewportVertex(
        uint vertexID [[vertex_id]],
        constant ViewportUniforms &u [[buffer(0)]]
    ) {
        constexpr float2 quadPos[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        constexpr float2 quadUV[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };

        float2 pos = quadPos[vertexID] * u.scale + u.pan;
        VertexOut out;
        out.position = float4(pos, 0.0, 1.0);
        out.uv = quadUV[vertexID];
        return out;
    }

    static inline float luma(float3 rgb) {
        return dot(rgb, float3(0.2126, 0.7152, 0.0722));
    }

    static inline float srgbToLinear1(float c) {
        float s = sign(c);
        float v = fabs(c);
        float lin = (v <= 0.04045f) ? (v / 12.92f) : pow((v + 0.055f) / 1.055f, 2.4f);
        return s * lin;
    }

    static inline float3 srgbToLinear(float3 rgb) {
        return float3(srgbToLinear1(rgb.r), srgbToLinear1(rgb.g), srgbToLinear1(rgb.b));
    }

    static inline float linearToSRGB1(float c) {
        float s = sign(c);
        float v = fabs(c);
        float enc = (v <= 0.0031308f) ? (v * 12.92f) : (1.055f * pow(v, 1.0f / 2.4f) - 0.055f);
        return s * enc;
    }

    static inline float3 linearToSRGB(float3 rgb) {
        return float3(linearToSRGB1(rgb.r), linearToSRGB1(rgb.g), linearToSRGB1(rgb.b));
    }

    static inline float3 applyLinearExposure(float3 encodedRGB, float expGain, bool hasExposure) {
        if (!hasExposure) {
            return encodedRGB;
        }
        return linearToSRGB(srgbToLinear(encodedRGB) * expGain);
    }

    fragment float4 kestrelViewportFragment(
        VertexOut in [[stage_in]],
        texture2d<float, access::sample> imageTex [[texture(0)]],
        constant ViewportUniforms &u [[buffer(0)]]
    ) {
        constexpr sampler mipSampler(
            coord::normalized,
            address::clamp_to_edge,
            filter::linear,
            mip_filter::linear
        );

        bool hasExposure = abs(u.exposureEV) > 0.001f;
        float expGain = hasExposure ? exp2(u.exposureEV) : 1.0f;
        float4 color = imageTex.sample(mipSampler, in.uv);
        color.rgb = applyLinearExposure(color.rgb, expGain, hasExposure);

        if (u.focusPeaking > 0.01) {
            float2 fw = fwidth(in.uv);
            float2 t = max(u.texelSize, fw);

            float tl = luma(applyLinearExposure(imageTex.sample(mipSampler, in.uv + float2(-t.x, -t.y)).rgb, expGain, hasExposure));
            float tc = luma(applyLinearExposure(imageTex.sample(mipSampler, in.uv + float2( 0.0, -t.y)).rgb, expGain, hasExposure));
            float tr = luma(applyLinearExposure(imageTex.sample(mipSampler, in.uv + float2( t.x, -t.y)).rgb, expGain, hasExposure));
            float ml = luma(applyLinearExposure(imageTex.sample(mipSampler, in.uv + float2(-t.x,  0.0)).rgb, expGain, hasExposure));
            float mr = luma(applyLinearExposure(imageTex.sample(mipSampler, in.uv + float2( t.x,  0.0)).rgb, expGain, hasExposure));
            float bl = luma(applyLinearExposure(imageTex.sample(mipSampler, in.uv + float2(-t.x,  t.y)).rgb, expGain, hasExposure));
            float bc = luma(applyLinearExposure(imageTex.sample(mipSampler, in.uv + float2( 0.0,  t.y)).rgb, expGain, hasExposure));
            float br = luma(applyLinearExposure(imageTex.sample(mipSampler, in.uv + float2( t.x,  t.y)).rgb, expGain, hasExposure));

            float gx = -tl - 2.0 * ml - bl + tr + 2.0 * mr + br;
            float gy = -tl - 2.0 * tc - tr + bl + 2.0 * bc + br;
            float mag = sqrt(gx * gx + gy * gy);
            float mask = smoothstep(0.20, 0.48, mag) * u.focusPeaking;
            float3 peakColor = float3(0.18, 0.94, 0.86);
            color.rgb = mix(color.rgb, peakColor, clamp(mask, 0.0, 0.85));
        }

        return float4(color.rgb, 1.0);
    }
    """
}
