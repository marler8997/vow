#version 460
#extension GL_EXT_buffer_reference : require

layout(buffer_reference, std430) readonly buffer Vertices {
    float vertices[];
};
layout(buffer_reference, std430) readonly buffer Indices {
    uint indices[];
};
layout(buffer_reference, std430) readonly buffer Ubo {
    mat4 projection_matrix;
    mat4 model_matrix;
    mat4 view_matrix;
};

layout(push_constant) uniform Push {
    Vertices vertex_buffer;
    Indices index_buffer;
    Ubo ubo;
};

layout(location = 0) out vec3 out_color;

void main() {
    // Each vertex is a position and a color, three floats each.
    uint base = index_buffer.indices[gl_VertexIndex] * 6;
    vec3 position = vec3(vertex_buffer.vertices[base], vertex_buffer.vertices[base + 1], vertex_buffer.vertices[base + 2]);
    out_color = vec3(vertex_buffer.vertices[base + 3], vertex_buffer.vertices[base + 4], vertex_buffer.vertices[base + 5]);
    gl_Position = ubo.projection_matrix * ubo.view_matrix * ubo.model_matrix * vec4(position, 1.0);
}
