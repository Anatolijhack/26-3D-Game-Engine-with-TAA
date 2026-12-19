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

    // минимальная резкость по сцене до bloom
    float3 n = g_src.Sample(g_clamp, i.uv + float2( texelSize.x, 0)).rgb
             + g_src.Sample(g_clamp, i.uv + float2(-texelSize.x, 0)).rgb
             + g_src.Sample(g_clamp, i.uv + float2(0,  texelSize.y)).rgb
             + g_src.Sample(g_clamp, i.uv + float2(0, -texelSize.y)).rgb;
    n *= 0.25;
    c += (c - n) * 0.01;   // <-- сила резкости (было 0.03)
    c = max(c, 0.0);

    float3 b = g_b0.Sample(g_clamp, i.uv).rgb + g_b1.Sample(g_clamp, i.uv).rgb
             + g_b2.Sample(g_clamp, i.uv).rgb + g_b3.Sample(g_clamp, i.uv).rgb;
    c += b * intensity;

    return float4(ACES(c * exposure), 1);
}
float3 SampleHistory(float2 uv, float2 size)
{
	float2 pos = uv * size;
	float2 c = floor(pos - 0.5) + 0.5;
	float2 f = pos - c;
	float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
	float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
	float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
	float2 w3 = f * f * (-0.5 + 0.5 * f);
	float2 w12 = w1 + w2, t12 = w2 / w12;
	float2 p0 = (c - 1.0) / size, p3 = (c + 2.0) / size, p12 = (c + t12) / size;
    float3 r = g_taaHist.SampleLevel(g_clamp, float2(p12.x, p0.y), 0).rgb * (w12.x * w0.y)
             + g_taaHist.SampleLevel(g_clamp, float2(p0.x, p12.y), 0).rgb * (w0.x * w12.y)
             + g_taaHist.SampleLevel(g_clamp, p12, 0).rgb                * (w12.x * w12.y)
             + g_taaHist.SampleLevel(g_clamp, float2(p3.x, p12.y), 0).rgb * (w3.x * w12.y)
             + g_taaHist.SampleLevel(g_clamp, float2(p12.x, p3.y), 0).rgb * (w12.x * w3.y);
    return max(r, 0.0);
}
float Luma(float3 c)
{
    return dot(c, float3(0.2126, 0.7152, 0.0722));
}

float4 PSTaa(VOut i) : SV_TARGET
{
    float2 uv = i.uv;
    float3 cur = g_taaCur.Sample(g_clamp, uv).rgb;

    if (taaReset > 0.5f)
        return float4(cur, 1);

    // --- variance clipping (п.2.2) ---
    float3 m1 = 0, m2 = 0;
    [unroll]
    for (int y = -1; y <= 1; ++y)
    {
        [unroll]
        for (int x = -1; x <= 1; ++x)
        {
            float3 n = g_taaCur.Sample(g_clamp, uv + float2(x, y) * taaTexel).rgb;
            m1 += n;
            m2 += n * n;
        }
    }
    m1 /= 9.0;
    float3 sigma = sqrt(max(m2 / 9.0 - m1 * m1, 0.0));
    float3 mn = m1 - 1.25 * sigma;
    float3 mx = m1 + 1.25 * sigma;

    // --- скорость и сброс на быстром движении ---
    float2 vel = g_taaVel.Sample(g_clamp, uv).rg;
    float speedPx = length(vel / taaTexel);   // скорость в пикселях рендера

    // при быстром движении — берём только текущий кадр
    if (speedPx > 24.0)                       // порог: 16–32, подбери
        return float4(cur, 1);

    float2 huv = uv - vel;
    if (any(huv < 0.0f) || any(huv > 1.0f))
        return float4(cur, 1);

    // --- бикубическая история (п.1.1) ---
    float3 hist = SampleHistory(huv, 1.0 / taaTexel);
    hist = clamp(hist, mn, mx);

    // --- мягкий рост веса нового кадра ---
    float a = saturate(taaBlend + speedPx * 0.08);  // было 0.05

    // --- вес по обратной яркости (п.3) ---
    float wc = a / (1.0 + Luma(cur));
    float wh = (1.0 - a) / (1.0 + Luma(hist));
    float3 result = (cur * wc + hist * wh) / max(wc + wh, 1e-5f);

    return float4(result, 1);
}

float4 PSDown(VOut i) : SV_TARGET
{
    float2 h = texelSize;
    float3 c = g_src.Sample(g_clamp, i.uv).rgb * 4.0;
    c += g_src.Sample(g_clamp, i.uv + float2(-h.x, -h.y)).rgb;
    c += g_src.Sample(g_clamp, i.uv + float2( h.x, -h.y)).rgb;
    c += g_src.Sample(g_clamp, i.uv + float2(-h.x,  h.y)).rgb;
    c += g_src.Sample(g_clamp, i.uv + float2( h.x,  h.y)).rgb;
    return float4(c / 8.0, 1);
}

float4 PSUp(VOut i) : SV_TARGET
{
    float2 h = texelSize;
    float3 c = g_src.Sample(g_clamp, i.uv + float2(-2*h.x, 0)).rgb;
    c += g_src.Sample(g_clamp, i.uv + float2(-h.x,  h.y)).rgb * 2.0;
    c += g_src.Sample(g_clamp, i.uv + float2(0,  2*h.y)).rgb;
    c += g_src.Sample(g_clamp, i.uv + float2( h.x,  h.y)).rgb * 2.0;
    c += g_src.Sample(g_clamp, i.uv + float2( 2*h.x, 0)).rgb;
    c += g_src.Sample(g_clamp, i.uv + float2( h.x, -h.y)).rgb * 2.0;
    c += g_src.Sample(g_clamp, i.uv + float2(0, -2*h.y)).rgb;
    c += g_src.Sample(g_clamp, i.uv + float2(-h.x, -h.y)).rgb * 2.0;
    return float4(c / 12.0, 1);
}