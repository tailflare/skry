// Reads every field of both buffers, so each target lays them out.
#include "shaders.gen.slang"

[[vk::binding(0)]]
ConstantBuffer<Draw.Frame> frame : register(b0);
[[vk::binding(1)]]
StructuredBuffer<Draw.Item> items : register(t0);

float4 of(Draw.Light l)
{
    return float4(l.at, l.reach) * l.color * l.uniform_ + l.spread.xyxy;
}

[shader("pixel")]
float4 main(float4 at: SV_Position, nointerpolation uint i: ITEM) : SV_Target
{
    Draw.Item item = items[i];
    float4 c = frame.view[i & 3] * frame.white + frame.size.xyxy + of(frame.lights[i & 1]) + frame.planes[i % 6] + frame.normal.xyzx + frame.tail + frame._pad0;
    c += item.turn[i & 1].xyxy * item.weights[i % 5] + of(item.light) + float4(item.at, item.last);
    bool hdr = frame.output == Draw.usual || item.on == Draw.Output.hdr10;
    return hdr && i != uint(Draw.Blend.add) ? c * Draw.half_ + Draw.tiny : min(c, Draw.most);
}

[shader("vertex")]
float4 vertex(Draw.Vertex v) : SV_Position
{
    return float4(v.at + Draw.up, 1) * v.color + float4(v.uv, v.bones.x, Draw.block.y);
}
