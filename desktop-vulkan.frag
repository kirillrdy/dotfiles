#version 450
// Premultiplied colour, faded by opacity; formats without alpha are opaque.
layout(push_constant) uniform Draw {
    vec4 rect;
    vec4 out_x;
    vec4 out_y;
    vec2 viewport;
    vec2 uv_origin;
    vec2 uv_x;
    vec2 uv_y;
    float opacity;
    float opaque_alpha;
} draw;
layout(set = 0, binding = 0) uniform sampler2D picture;
layout(location = 0) in vec2 uv;
layout(location = 0) out vec4 color;
void main() {
    vec4 texel = texture(picture, uv);
    if (draw.opaque_alpha > 0.5) texel.a = 1.0;
    color = texel * draw.opacity;
}
