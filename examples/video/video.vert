#version 460

layout(location = 0) out vec2 out_uv;

void main() {
    // One triangle that covers the whole target.
    vec2 uv = vec2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    gl_Position = vec4(uv * 2 - 1, 0, 1);
    out_uv = uv;
}
