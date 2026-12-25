shader_type canvas_item;
render_mode unshaded, blend_disabled;
// Copies the depth map into plain colours, 16 bits per pixel in red and green. The last row
// carries the matrices that belong to exactly this map, so picture and pose cannot drift apart.
global uniform highp sampler2DArray META_ENVIRONMENT_DEPTH_TEXTURE : filter_nearest, repeat_disable, hint_default_black;
global uniform highp mat4 META_ENVIRONMENT_DEPTH_PROJECTION_VIEW_LEFT;
global uniform highp mat4 META_ENVIRONMENT_DEPTH_INV_PROJECTION_VIEW_LEFT;

const int SIZE = 320;

void fragment() {
	ivec2 at = ivec2(UV * vec2(float(SIZE), float(SIZE + 1)));
	uint bits;
	if (at.y < SIZE) {
		bits = uint(texelFetch(META_ENVIRONMENT_DEPTH_TEXTURE, ivec3(at, 0), 0).r * 65535.0 + 0.5);
	} else {
		int i = (at.x / 2) % 32;
		highp mat4 m = i < 16 ? META_ENVIRONMENT_DEPTH_PROJECTION_VIEW_LEFT : META_ENVIRONMENT_DEPTH_INV_PROJECTION_VIEW_LEFT;
		uint raw = floatBitsToUint(m[(i % 16) / 4][i % 4]);
		bits = at.x % 2 == 0 ? (raw & 0xffffu) : (raw >> 16u);
	}
	COLOR = vec4(float(bits & 255u) / 255.0, float((bits >> 8u) & 255u) / 255.0, 0.0, 1.0);
}
