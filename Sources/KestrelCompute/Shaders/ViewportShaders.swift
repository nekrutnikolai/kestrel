import Foundation

/// Embedded Metal Shading Language (MSL) source for Kestrel's Display P3 120Hz viewport.
/// Compiled at runtime in SwiftPM dev builds and trivially precompilable to `.metallib` in Xcode.
public enum ViewportShaders {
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

    fragment float4 kestrelViewportFragment(
        VertexOut in [[stage_in]],
        texture2d<float, access::sample> imageTex [[texture(0)]],
        constant ViewportUniforms &u [[buffer(0)]]
    ) {
        constexpr sampler linearSampler(
            coord::normalized,
            address::clamp_to_edge,
            filter::linear,
            mip_filter::linear
        );

        float4 color = imageTex.sample(linearSampler, in.uv);
        if (abs(u.exposureEV) > 0.001) {
            color.rgb *= exp2(u.exposureEV);
        }

        if (u.focusPeaking > 0.01) {
            float2 t = u.texelSize;
            float tl = luma(imageTex.sample(linearSampler, in.uv + float2(-t.x, -t.y)).rgb);
            float tc = luma(imageTex.sample(linearSampler, in.uv + float2( 0.0, -t.y)).rgb);
            float tr = luma(imageTex.sample(linearSampler, in.uv + float2( t.x, -t.y)).rgb);
            float ml = luma(imageTex.sample(linearSampler, in.uv + float2(-t.x,  0.0)).rgb);
            float mr = luma(imageTex.sample(linearSampler, in.uv + float2( t.x,  0.0)).rgb);
            float bl = luma(imageTex.sample(linearSampler, in.uv + float2(-t.x,  t.y)).rgb);
            float bc = luma(imageTex.sample(linearSampler, in.uv + float2( 0.0,  t.y)).rgb);
            float br = luma(imageTex.sample(linearSampler, in.uv + float2( t.x,  t.y)).rgb);

            float gx = -tl - 2.0 * ml - bl + tr + 2.0 * mr + br;
            float gy = -tl - 2.0 * tc - tr + bl + 2.0 * bc + br;
            float mag = sqrt(gx * gx + gy * gy);
            float mask = smoothstep(0.18, 0.42, mag) * u.focusPeaking;
            float3 peakColor = float3(0.20, 0.92, 0.85);
            color.rgb = mix(color.rgb, peakColor, clamp(mask, 0.0, 0.85));
        }

        return float4(color.rgb, 1.0);
    }
    """
}
