// Lightweight depth-only instanced rounded-box vertex shader for shadow cascades
// and depth prepass. Unpacks only geometry position (preserving radius for
// proxy/prepass fidelity) and skips RGB colour unpack, sRGB conversion, and
// normal transform.
#include <material_vertex.glsl>

uniform FrameInfo {
  mat4 camera_transform;
  vec3 camera_position;
  float depth_bias;
} frame_info;

uniform VoxelTransform {
  mat4 model_transform;
  vec4 shape;
} voxel;

#include <depth_bias.glsl>

in vec3 box_anchor;
in vec3 box_normal;
in vec3 face_record;

void main() {
  uint code = uint(face_record.x), size = uint(face_record.y);
  vec3 cell = vec3(float(code & 31u), float((code >> 5u) & 31u),
                   float((code >> 10u) & 31u));
  vec3 cells = vec3(float(size & 63u), float((size >> 6u) & 63u),
                    float((size >> 12u) & 63u));
  float radius = voxel.shape.x;
  vec3 center = cell + cells * 0.5;
  vec3 position = center + box_anchor * (cells * 0.5 - vec3(radius)) +
                  box_normal * radius;
  vec4 world_position = voxel.model_transform * vec4(position, 1.0);
  v_position = world_position.xyz;
  vec3 draw_position = ApplyDepthBias(
      world_position.xyz, frame_info.camera_transform, frame_info.camera_position, frame_info.depth_bias);
  gl_Position = frame_info.camera_transform * vec4(draw_position, 1.0);
  v_viewvector = frame_info.camera_position - world_position.xyz;
  v_normal = vec3(0.0);
  v_texture_coords = vec2(0.0);
  v_texture_coords_1 = vec2(0.0);
  v_color = vec4(0.0);
  v_tangent = vec4(0.0);
}
