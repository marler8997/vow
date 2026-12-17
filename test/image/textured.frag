#version 460
#extension GL_EXT_nonuniform_qualifier : require

layout(set = 0, binding = 0) uniform texture2D textures[];
layout(set = 0, binding = 1) uniform sampler samplers[];

layout(push_constant) uniform Push {
    vec2 positions[3];
    vec2 uvs[3];
    uint texture_index;
    uint sampler_index;
};

layout(location = 0) in vec2 in_uv;
layout(location = 0) out vec4 out_color;

void main() {
    out_color = texture(sampler2D(textures[texture_index], samplers[sampler_index]), in_uv);
}
