#include <material_vertex.glsl>

uniform FrameInfo {
  mat4 camera_transform;
  vec3 camera_position;
  float depth_bias;
}
frame_info;

uniform VoxelTransform {
  mat4 model_transform;
  vec4 params;
}
voxel;

#include <depth_bias.glsl>

in uint corner_code;
in uvec3 quad_record;

const vec3 kFaceNormals[6] = vec3[6](
    vec3(0.0, 1.0, 0.0),
    vec3(0.0, -1.0, 0.0),
    vec3(1.0, 0.0, 0.0),
    vec3(-1.0, 0.0, 0.0),
    vec3(0.0, 0.0, 1.0),
    vec3(0.0, 0.0, -1.0));

const float kFaceTints[6] = float[6](1.0, 0.55, 0.82, 0.82, 0.70, 0.70);

const float kAoFactors[4] = float[4](0.50, 0.68, 0.84, 1.0);

const vec3 kFaceVerts[24] = vec3[24](
    // Face 0 (+Y)
    vec3(0.0, 1.0, 0.0), vec3(1.0, 1.0, 0.0), vec3(1.0, 1.0, 1.0), vec3(0.0, 1.0, 1.0),
    // Face 1 (-Y)
    vec3(0.0, 0.0, 0.0), vec3(0.0, 0.0, 1.0), vec3(1.0, 0.0, 1.0), vec3(1.0, 0.0, 0.0),
    // Face 2 (+X)
    vec3(1.0, 0.0, 0.0), vec3(1.0, 0.0, 1.0), vec3(1.0, 1.0, 1.0), vec3(1.0, 1.0, 0.0),
    // Face 3 (-X)
    vec3(0.0, 0.0, 0.0), vec3(0.0, 1.0, 0.0), vec3(0.0, 1.0, 1.0), vec3(0.0, 0.0, 1.0),
    // Face 4 (+Z)
    vec3(0.0, 0.0, 1.0), vec3(0.0, 1.0, 1.0), vec3(1.0, 1.0, 1.0), vec3(1.0, 0.0, 1.0),
    // Face 5 (-Z)
    vec3(0.0, 0.0, 0.0), vec3(1.0, 0.0, 0.0), vec3(1.0, 1.0, 0.0), vec3(0.0, 1.0, 0.0));

void main() {
  uint w0 = quad_record.x;
  uint w1 = quad_record.y;
  uint w2 = quad_record.z;

  float x = float(w0 & 63u);
  float z = float((w0 >> 6u) & 63u);
  float y = float((w0 >> 12u) & 255u);
  bool is_sub = (w0 & 0x80000000u) != 0u;

  uint face = w1 & 7u;
  uint ao0 = (w1 >> 11u) & 3u;
  uint ao1 = (w1 >> 13u) & 3u;
  uint ao2 = (w1 >> 15u) & 3u;
  uint ao3 = (w1 >> 17u) & 3u;
  uint quad_flip = (ao0 + ao2 < ao1 + ao3) ? 1u : 0u;
  uint corner = (corner_code + quad_flip) & 3u;
  uint corner_ao = (w1 >> (11u + corner * 2u)) & 3u;

  bool flag19 = (w1 & (1u << 19u)) != 0u;
  bool no_face_tint = (w1 & (1u << 20u)) != 0u;
  bool no_voxel_tint = (w1 & (1u << 21u)) != 0u;

  vec3 sqrt_rgb = vec3(float(w2 & 255u), float((w2 >> 8u) & 255u), float((w2 >> 16u) & 255u)) / 255.0;
  vec3 base_rgb = sqrt_rgb * sqrt_rgb;
  float alpha = float((w2 >> 24u) & 255u) / 255.0;

  vec3 local_pos;
  vec3 normal;
  float shade;

  if (!is_sub) {
    vec3 fv = kFaceVerts[face * 4u + corner];
    normal = kFaceNormals[face];
    float du = float(((w0 >> 20u) & 31u) + 1u);
    float dv = float(((w0 >> 25u) & 63u) + 1u);
    float top = flag19 ? 0.875 : 1.0;
    vec3 size = face < 2u
        ? vec3(du, top, dv)
        : (face < 4u ? vec3(1.0, dv - 1.0 + top, du) : vec3(du, dv - 1.0 + top, 1.0));
    local_pos = vec3(x, y, z) + fv * size;
    shade = (no_face_tint ? 1.0 : kFaceTints[face]) * kAoFactors[corner_ao];
  } else if (face <= 5u) {
    vec3 fv = kFaceVerts[face * 4u + corner];
    normal = kFaceNormals[face];
    float u0 = float((w0 >> 20u) & 15u);
    float v0 = float((w0 >> 24u) & 15u);
    float du = float(((((w1 >> 22u) & 1u) << 3u) | ((w0 >> 28u) & 7u)) + 1u);
    float dv = float(((w1 >> 23u) & 15u) + 1u);
    float w16 = float((w1 >> 27u) & 31u) - 1.0;
    if (face < 2u) {
      local_pos = vec3(x + (u0 + fv.x * du) / 16.0, y + w16 / 16.0, z + (v0 + fv.z * dv) / 16.0);
    } else if (face < 4u) {
      local_pos = vec3(x + w16 / 16.0, y + (v0 + fv.y * dv) / 16.0, z + (u0 + fv.z * du) / 16.0);
    } else {
      local_pos = vec3(x + (u0 + fv.x * du) / 16.0, y + (v0 + fv.y * dv) / 16.0, z + w16 / 16.0);
    }
    shade = (no_face_tint ? 1.0 : kFaceTints[face]) * kAoFactors[corner_ao];
  } else {
    float half_w = float((w0 >> 20u) & 31u) / 100.0;
    float height = float(((w0 >> 25u) & 63u) + 16u) / 100.0;
    float jz = (float((w1 >> 22u) & 7u) - 2.0) * 0.06;
    float back_sign = (w1 & (1u << 25u)) != 0u ? -1.0 : 1.0;
    float jx = (float((w1 >> 27u) & 7u) - 2.0) * 0.06;

    float cx = x + 0.5 + jx;
    float cz = z + 0.5 + jz;
    float dx = half_w;
    float dz = face == 6u ? half_w : -half_w;
    float ax = cx - dx * back_sign;
    float az = cz - dz * back_sign;
    float bx = cx + dx * back_sign;
    float bz = cz + dz * back_sign;

    if (corner == 0u) {
      local_pos = vec3(ax, y, az);
    } else if (corner == 1u) {
      local_pos = vec3(ax, y + height, az);
    } else if (corner == 2u) {
      local_pos = vec3(bx, y + height, bz);
    } else {
      local_pos = vec3(bx, y, bz);
    }
    normal = normalize(vec3(back_sign, 0.0, (face == 6u ? -1.0 : 1.0) * back_sign));
    bool is_bottom = corner == 0u || corner == 3u;
    shade = (flag19 && is_bottom) ? 0.70 : 1.0;
  }

  vec3 world_position = (voxel.model_transform * vec4(local_pos, 1.0)).xyz;
  v_position = world_position;
  vec3 draw_position = ApplyDepthBias(
      world_position, frame_info.camera_transform, frame_info.camera_position, frame_info.depth_bias);
  gl_Position = frame_info.camera_transform * vec4(draw_position, 1.0);
  v_viewvector = frame_info.camera_position - world_position;
  v_normal = mat3(voxel.model_transform) * normal;
  v_texture_coords = vec2(no_voxel_tint ? 1.0 : 0.0, 0.0);
  v_texture_coords_1 = vec2(float((w1 >> 3u) & 15u), float((w1 >> 7u) & 15u)) / 15.0;
  v_color = vec4(base_rgb * shade, alpha);
  v_tangent = vec4(0.0);
}
