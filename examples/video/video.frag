#version 460
#extension GL_EXT_nonuniform_qualifier : require

layout(set = 0, binding = 0) uniform texture2D textures[];
layout(set = 0, binding = 1) uniform sampler samplers[];

layout(push_constant) uniform Push {
    uint y_plane;
    uint u_plane;
    uint v_plane;
    uint plane_sampler;
};

layout(location = 0) in vec2 in_uv;
layout(location = 0) out vec4 out_color;

float plane(uint index) {
    return texture(sampler2D(textures[index], samplers[plane_sampler]), in_uv).r;
}

void main() {
    // BT.709, limited range.
    float y = (plane(y_plane) - 16.0 / 255.0) * (255.0 / 219.0);
    float u = (plane(u_plane) - 128.0 / 255.0) * (255.0 / 224.0);
    float v = (plane(v_plane) - 128.0 / 255.0) * (255.0 / 224.0);
    out_color = vec4(
        y + 1.5748 * v,
        y - 0.1873 * u - 0.4681 * v,
        y + 1.8556 * u,
        1
    );
}
