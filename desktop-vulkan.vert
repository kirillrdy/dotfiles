#version 450
// A textured quad over `rect` (scene pixels), turned into the buffer by out_x
// and out_y; the corners come from the vertex index, so no vertex buffer.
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
layout(location = 0) out vec2 uv;
void main() {
    vec2 position = vec2(gl_VertexIndex & 1, gl_VertexIndex >> 1);
    vec2 pixel = draw.rect.xy + position * draw.rect.zw;
    vec3 scene = vec3(pixel / draw.viewport, 1.0);
    vec2 shown = vec2(dot(draw.out_x.xyz, scene), dot(draw.out_y.xyz, scene));
    // Buffer row 0 is the top of the picture.
    gl_Position = vec4(shown * 2.0 - 1.0, 0.0, 1.0);
    uv = draw.uv_origin + position.x * draw.uv_x + position.y * draw.uv_y;
}
