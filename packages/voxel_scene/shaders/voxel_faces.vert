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
  uint rgb = uint(face_record.z);
  uint axis = face / 2u;
  float s = (face & 1u) == 0u ? 1.0 : -1.0;
  vec3 normal = vec3(axis == 0u ? s : 0.0, axis == 1u ? s : 0.0,
                     axis == 2u ? s : 0.0);
  vec4 world_position = voxel.model_transform * vec4(position, 1.0);
  v_position = world_position.xyz;
  v_normal = normalize(mat3(voxel.model_transform) * normal);
  v_viewvector = frame_info.camera_position - world_position.xyz;
  v_texture_coords = position.xy;
  v_texture_coords_1 = vec2(position.z, float(face));
  vec3 srgb = vec3(float((rgb >> 16u) & 255u),
                   float((rgb >> 8u) & 255u), float(rgb & 255u)) / 255.0;
  vec3 linear_rgb = mix(srgb / 12.92, pow((srgb + 0.055) / 1.055, vec3(2.4)),
                         step(vec3(0.04045), srgb));
  v_color = vec4(linear_rgb, 1.0);
  v_tangent = vec4(0.0);
  vec3 draw_position = ApplyDepthBias(
      world_position.xyz, frame_info.camera_transform, frame_info.camera_position, frame_info.depth_bias);
  gl_Position = frame_info.camera_transform * vec4(draw_position, 1.0);
}
