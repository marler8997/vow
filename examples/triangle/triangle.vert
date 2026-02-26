#version 460

layout(push_constant) uniform Push {
    vec4 colors[3];
    vec2 positions[3];
};

layout(location = 0) out vec4 out_color;

void main() {
    gl_Position = vec4(positions[gl_VertexIndex], 0, 1);
    out_color = colors[gl_VertexIndex];
}
