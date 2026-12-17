#version 460

layout(push_constant) uniform Push {
    vec2 positions[3];
    uint texture_index;
    uint sampler_index;
};

layout(location = 0) out vec2 out_uv;

void main() {
    gl_Position = vec4(positions[gl_VertexIndex], 0, 1);
    out_uv = positions[gl_VertexIndex] * 0.5 + 0.5;
}
