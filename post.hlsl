cbuffer PostCB : register(b2)
{
    float2 texelSize;   // 1 / размер источника
    float2 dir;         // (1,0) или (0,1)
    float  threshold;
    float  knee;
    float  intensity;
    float  exposure;
};

cbuffer TaaCB : register(b1)
{
    float2 taaTexel;   // 1 / renderW, 1 / renderH
    float  taaBlend;   // напр. 0.1
    float  taaReset;   // > 0.5 → сброс истории
};

Texture2D<float4> g_taaCur  : register(t5);   // текущий кадр (resolve/msaa)
Texture2D<float2> g_taaVel  : register(t6);   // velocity (R16G16_FLOAT)
Texture2D<float4> g_taaHist : register(t7);   // история

Texture2D<float4> g_src : register(t0);   // источник (в tonemap: HDR-сцена)
Texture2D<float4> g_b0  : register(t1);   // bloom, уровни 0..3
Texture2D<float4> g_b1  : register(t2);
Texture2D<float4> g_b2  : register(t3);
Texture2D<float4> g_b3  : register(t4);
SamplerState g_clamp    : register(s0);

struct VOut { float4 pos : SV_POSITION; float2 uv : TEXCOORD0; };

VOut VSFull(uint id : SV_VertexID)
{
    float2 t = float2((id << 1) & 2, id & 2);
    VOut o;
    o.uv  = t;
    o.pos = float4(t * float2(2, -2) + float2(-1, 1), 0, 1);
    return o;
}

float4 PSBright(VOut i) : SV_TARGET
{
    float3 c = min(g_src.Sample(g_clamp, i.uv).rgb, 10.0f);   // защита от fireflies
    float br = max(c.r, max(c.g, c.b));
    float soft = saturate((br - threshold + knee) / (2.0f * knee));
    float w = max(br - threshold, soft * soft * knee) / max(br, 1e-4f);
    return float4(c * w, 1);
}

float4 PSBlur(VOut i) : SV_TARGET
{
    const float off[3] = { 0.0f, 1.3846154f, 3.2307692f };
    const float wgt[3] = { 0.2270270f, 0.3162162f, 0.0702703f };
    float3 sum = g_src.Sample(g_clamp, i.uv).rgb * wgt[0];
    [unroll] for (int k = 1; k < 3; ++k)
    {
        float2 o = dir * texelSize * off[k];
        sum += g_src.Sample(g_clamp, i.uv + o).rgb * wgt[k];
        sum += g_src.Sample(g_clamp, i.uv - o).rgb * wgt[k];
    }
    return float4(sum, 1);
}

float4 PSCopy(VOut i) : SV_TARGET { return float4(g_src.Sample(g_clamp, i.uv).rgb, 1); }

float3 ACES(float3 x)
{
    return saturate((x * (2.51f * x + 0.03f)) / (x * (2.43f * x + 0.59f) + 0.14f));
}

float4 PSTonemap(VOut i) : SV_TARGET
{
    float3 c = g_src.Sample(g_clamp, i.uv).rgb;
    float3 b = g_b0.Sample(g_clamp, i.uv).rgb + g_b1.Sample(g_clamp, i.uv).rgb
             + g_b2.Sample(g_clamp, i.uv).rgb + g_b3.Sample(g_clamp, i.uv).rgb;
    c += b * intensity;
    return float4(ACES(c * exposure), 1);   // sRGB-кодирование делает RTV
}

float4 PSTaa(VOut i) : SV_TARGET
{
    float2 uv = i.uv;

    float3 cur = g_taaCur.Sample(g_clamp, uv).rgb;

    if (taaReset > 0.5f)
        return float4(cur, 1);

    float3 mn = cur;
    float3 mx = cur;

    [unroll]
    for (int y = -1; y <= 1; ++y)
    {
        [unroll]
        for (int x = -1; x <= 1; ++x)
        {
            float3 n = g_taaCur.Sample(
                g_clamp,
                uv + float2(x, y) * taaTexel
            ).rgb;

            mn = min(mn, n);
            mx = max(mx, n);
        }
    }

    float2 vel = g_taaVel.Sample(g_clamp, uv).rg;

    float2 huv = uv - vel;

    bool outside = any(huv < 0.0f) || any(huv > 1.0f);

    if (outside)
        return float4(cur, 1);

    float3 hist = g_taaHist.Sample(g_clamp, huv).rgb;

    hist = clamp(hist, mn, mx);

    float a = saturate(
        taaBlend + length(vel / taaTexel) * 0.02f
    );

    return float4(lerp(hist, cur, a), 1);
}