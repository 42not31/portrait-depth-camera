#include <metal_stdlib>
using namespace metal;

constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);

float3 readPixel(texture2d<float> y, texture2d<float> uv, float2 p, bool rec709) {
    float l = y.sample(linearSampler, p).r;
    float2 c = uv.sample(linearSampler, p).rg - 128.0f / 255.0f;
    float3 red = rec709 ? float3(1.5748, -0.4681, 0) : float3(1.402, -0.7141, 0);
    float3 blue = rec709 ? float3(0, -0.1873, 1.8556) : float3(0, -0.3441, 1.772);
    return saturate(l + c.x * blue + c.y * red);
}

// The camera delivers display-oriented, full-range bi-planar frames.
// All parameters change independently of the compiled pipeline.
kernel void cameraPreview(texture2d<float> y [[texture(0)]],
                          texture2d<float> uv [[texture(1)]],
                          texture2d<float, access::write> outImage [[texture(2)]],
                          texture3d<float> lut [[texture(3)]],
                          constant float4 *args [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    float2 dst(outImage.get_width(), outImage.get_height());
    if (any(gid >= uint2(dst))) return;
    float2 src(y.get_width(), y.get_height());
    float2 view = (float2(gid) + 0.5f) / dst - 0.5f;
    float2 span = dst / src;
    span /= max(span.x, span.y) * args[0].x;
    float2 p = view * span + 0.5f;
    bool hd = args[0].w > 0;
    int lens = int(args[0].y);
    int textureMode = int(args[2].x);
    float3 rgb = readPixel(y, uv, p, hd);
    float3 weights(0.2126, 0.7152, 0.0722);
    float luma = dot(rgb, weights);
    float3 nearby = rgb;
    if (textureMode == 1 || textureMode == 2 || lens == 4 || lens == 5 || lens == 6) {
        float2 d = (lens == 5 || textureMode == 1 ? 1.2f : 4.0f) * span / dst;
        float mean = 0;
        for (int i = -1; i <= 1; ++i)
            for (int j = -1; j <= 1; ++j)
                mean += y.sample(linearSampler, p + float2(i,j) * d).r;
        nearby = rgb + (mean / 9.0f - luma);
    }
    float r = smoothstep(0.04f, 0.48f, dot(view, view));
    float3 optical = rgb;
    switch (lens) {
        case 1: optical = (mix(float3(luma), rgb, 0.87f) - 0.5f) * 1.065f + 0.5f - r * 0.065f; break;
        case 2: optical *= float3(1.05,1,0.94) * (1 - r * 0.13f); break;
        case 3: {
            float3 cool = mix(float3(luma), rgb, 0.86f);
            optical = sqrt(cool * cool * float3(1.02,0.99,0.96) + float3(0,0.004,0.012)) * (1 - r * 0.13f);
            for (int i = 4; i < 6; ++i) {
                if (args[i].z <= 0) continue;
                float2 delta = (view + 0.5f - args[i].xy) * dst;
                float core = saturate(1.0f - length(delta / float2(dst.x * 0.36f, max(1.0f, dst.x * 0.0019f))));
                float halo = saturate(1.0f - length(delta / (dst.x * float2(0.21, 0.008))));
                float3 streak = float3(0.035,0.25,0.92) * args[i].z * (0.78f * core + 0.16f * halo);
                optical = sqrt(saturate(optical * optical + streak * (1 - optical * optical)));
            }
            break;
        }
        case 4: optical += max(nearby - 0.32f, 0.0f) * 0.36f; break;
        case 5: optical += (rgb - nearby) * 0.39f - r * 0.09f; break;
        case 6: optical += float3(0.23,0.14,0.09) * smoothstep(0.64f,1.0f,nearby.g); break;
        case 7: optical = mix(float3(luma), rgb, 0.82f) * (1 - r * 0.35f); break;
    }
    rgb = mix(rgb, optical, args[0].z);
    float tone = args[1].x;
    rgb += tone * (0.08f - 0.16f * abs(rgb - 0.5f));
    rgb *= 1 + args[1].y * float3(0.08,0,-0.095);
    if (args[1].z == 0) rgb = float3(dot(rgb,weights));
    else {
        float shift = (args[1].z - 50) * 0.001f;
        rgb = sqrt(max(rgb * rgb + shift * float3(0.6,0.25,-0.6), 0.0f));
    }
    rgb -= args[1].w * 0.18f * rgb * rgb;
    float spread = max(rgb.r,max(rgb.g,rgb.b)) - min(rgb.r,min(rgb.g,rgb.b));
    rgb += args[2].w * (rgb - dot(rgb,weights)) * (1 - saturate(spread));
    float n = float(lut.get_width());
    if (n > 1 && args[3].x > 0) {
        float3 coords = (saturate(rgb) * (n - 1) + 0.5f) / n;
        rgb = mix(rgb, lut.sample(linearSampler, coords).rgb, args[3].x);
    }
    float amount = args[2].y;
    if (textureMode == 1) rgb += (dot(nearby,weights) - luma) * (0.48f * amount);
    if (textureMode == 2) rgb += max(nearby - 0.45f,0.0f) * (0.4f * amount);
    if (textureMode == 3)
        rgb = (mix(rgb,float3(dot(rgb,weights)),amount * 0.28f) - 0.5f) * (1 + amount * 0.22f) + 0.5f;
    // Smooth preview approximates the five-point print curve in this same pass.
    if (args[3].z > 0) {
        float4 stops = args[6];
        float3 u = saturate(rgb) * 4.0f;
        float3 c = stops.x + saturate(u) * (stops.y - stops.x)
                 + saturate(u - 1.0f) * (stops.z - stops.y)
                 + saturate(u - 2.0f) * (stops.w - stops.z)
                 + saturate(u - 3.0f) * (args[7].w - stops.w);
        float3 linearRGB = c * c;
        linearRGB = mix(float3(dot(linearRGB, weights)), linearRGB, args[8].w);
        rgb = sqrt(saturate(linearRGB * args[7].xyz + args[8].xyz));
    }
    if (args[2].z > 0) {
        float noise = fract(52.982f * fract(dot(float2(gid), float2(0.06711,0.00584)))) - 0.5f;
        rgb += noise * args[2].z * 0.085f * (1 - abs(2 * luma - 1));
    }
    if (args[3].y > 0) {
        float2 stepUV = span / dst;
        float dx = y.sample(linearSampler, p + float2(stepUV.x,0)).r - y.sample(linearSampler, p - float2(stepUV.x,0)).r;
        float dy = y.sample(linearSampler, p + float2(0,stepUV.y)).r - y.sample(linearSampler, p - float2(0,stepUV.y)).r;
        rgb = mix(rgb, float3(1), smoothstep(0.16f, 0.38f, length(float2(dx,dy))));
    }
    outImage.write(float4(saturate(rgb),1),gid);
}
