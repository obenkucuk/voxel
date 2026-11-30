// Lightweight depth-only instanced vertex shader for shadow cascades and depth
// prepass. Unpacks only local geometry position from face_record.xy and skips
// RGB colour unpack, sRGB conversion, and normal calculation.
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

in float corner_code;
in vec3 face_record;

// Every integer code fits exactly within float32's 24 significant bits.
void main() {
  uint code = uint(face_record.x);
  uint extents = uint(face_record.y);
  uint face = (code >> 21u) & 7u;
  uint face_axis = face / 2u;
  uint u = (face_axis + 1u) % 3u, v = (face_axis + 2u) % 3u;
  uint vertex = uint(corner_code);
  float cu = vertex == 1u || vertex == 2u ? 1.0 : 0.0;
  float cv = vertex == 2u || vertex == 3u ? 1.0 : 0.0;
  if ((face & 1u) != 0u) cu = 1.0 - cu;
  vec3 position = vec3(float(code & 127u), float((code >> 7u) & 127u),
                        float((code >> 14u) & 127u));
  position[int(u)] += cu * float(extents & 127u);
  position[int(v)] += cv * float((extents >> 7u) & 127u);
  // Subcell coordinates encode even (-face) and odd (+face) cell boundaries;
  // decode them to unit-cell coordinates independent of model_transform scale.
  position = floor((position + 1.0) * 0.5);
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
