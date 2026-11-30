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
  v_normal = normalize(mat3(voxel.model_transform) * box_normal);
  v_viewvector = frame_info.camera_position - world_position.xyz;
  v_texture_coords = vec2(0.0);
  // Per-geometry marker remains correct while old/new region batches coexist.
  v_texture_coords_1 = vec2(0.0, -1.0);
  uint rgb = uint(face_record.z);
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
