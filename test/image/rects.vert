#version 460
#extension GL_EXT_buffer_reference : require

struct Rect {
    vec2 min;
    vec2 max;
    vec4 color;
};

layout(buffer_reference, std430, buffer_reference_align = 16) readonly buffer Rects {
    Rect rects[];
};

layout(push_constant) uniform Push {
    Rects rects;
};

layout(location = 0) out vec4 out_color;

// two triangles over each rect
const vec2 corners[6] = vec2[](
    vec2(0, 0), vec2(1, 0), vec2(0, 1),
    vec2(0, 1), vec2(1, 0), vec2(1, 1)
);

void main() {
    Rect rect = rects.rects[gl_InstanceIndex];
    gl_Position = vec4(mix(rect.min, rect.max, corners[gl_VertexIndex]), 0, 1);
    out_color = rect.color;
}
