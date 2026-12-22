#include <metal_stdlib>
using namespace metal;

// Muss zu `SpectrumRenderer.Uniforms` und `.Row` passen.
struct Uniforms {
    float2 size;            // Pixel
    float curveHeight;      // Höhe der Spektrumkurve
    float waterfallTop;
    float rowHeight;
    float viewSpan;         // Hz
    float low;              // dBFS
    float high;
    float bins;
    float pixelsPerPoint;
    uint rows;
    uint newest;
    uint filled;
};

struct Row {
    float offset;           // Mitte der Zeile gegenüber der Mitte der Anzeige, Hz
    float span;             // Hz
};

struct Vertex { float4 position [[position]]; };

vertex Vertex spectrumVertex(uint id [[vertex_id]]) {
    // Ein Dreieck, das die ganze Fläche überdeckt.
    float2 corner = float2((id << 1) & 2, id & 2);
    return { float4(corner * float2(2, -2) + float2(-1, 1), 0, 1) };
}

constant float3 background = float3(0.035, 0.04, 0.055);

static float3 waterfall(float2 p, constant Uniforms &u, const device Row *rows,
                        texture2d<float, access::read> history, texture2d<float> colors) {
    uint age = uint((p.y - u.waterfallTop) / u.rowHeight);
    if (age >= u.filled) { return background; }
    uint index = (u.newest + u.rows - age) % u.rows;
    Row row = rows[index];
    float perPixel = u.viewSpan / u.size.x / row.span * u.bins;
    float middle = ((p.x / u.size.x - 0.5) * u.viewSpan - row.offset) / row.span * u.bins + 0.5 * u.bins;
    if (middle < 0 || middle > u.bins - 1) { return background; }

    float level;
    if (perPixel > 1) {
        // Spitze aller Werte unter diesem Pixel, damit nichts verschwindet.
        int first = max(int(floor(middle - 0.5 * perPixel)), 0);
        int last = min(first + min(int(ceil(perPixel)), 24), int(u.bins) - 1);
        level = -300;
        for (int n = first; n <= last; ++n) { level = max(level, history.read(uint2(n, index)).r); }
    } else {
        uint n = min(uint(middle), uint(u.bins) - 2);
        level = mix(history.read(uint2(n, index)).r, history.read(uint2(n + 1, index)).r, middle - float(n));
    }
    constexpr sampler smooth(filter::linear, address::clamp_to_edge);
    float t = saturate((level - u.low) / (u.high - u.low));
    return colors.sample(smooth, float2((t * 255 + 0.5) / 256, 0.5)).rgb;
}

static float3 curve(float2 p, constant Uniforms &u, const device float *levels) {
    int last = int(u.size.x) - 1;
    int x = clamp(int(p.x), 0, last);
    float scale = u.curveHeight / (u.high - u.low);
    float y = (u.high - levels[x]) * scale;
    // Linie bis zur halben Höhe der Nachbarn ziehen: ergibt einen Linienzug.
    float a = 0.5 * (y + (u.high - levels[max(x - 1, 0)]) * scale);
    float b = 0.5 * (y + (u.high - levels[min(x + 1, last)]) * scale);
    float top = min(y, min(a, b)), bottom = max(y, max(a, b));
    float distance = max(max(top - p.y, p.y - bottom), 0.0);
    float line = 1 - smoothstep(0.35 * u.pixelsPerPoint, 0.35 * u.pixelsPerPoint + 1, distance);

    float height = saturate(1 - p.y / u.curveHeight);
    float3 color = background;
    if (p.y > y) { color = mix(color, float3(0.16, 0.45, 0.78), 0.18 + 0.42 * height); }
    return mix(color, float3(0.80, 0.92, 1.0), line * step(-299.0, levels[x]));
}

fragment float4 spectrumFragment(Vertex in [[stage_in]],
                                 constant Uniforms &u [[buffer(0)]],
                                 const device Row *rows [[buffer(1)]],
                                 const device float *levels [[buffer(2)]],
                                 texture2d<float, access::read> history [[texture(0)]],
                                 texture2d<float> colors [[texture(1)]]) {
    float2 p = in.position.xy;
    float3 color = background * 0.7;
    if (p.y < u.curveHeight) {
        color = curve(p, u, levels);
    } else if (p.y >= u.waterfallTop) {
        color = waterfall(p, u, rows, history, colors);
    }
    return float4(color, 1);
}
