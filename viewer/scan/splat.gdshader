shader_type spatial;
// Splat colours are display colours, so blending has to happen in display space. The
// Compatibility renderer does that; the other Godot renderers blend linearly.
render_mode unshaded, blend_mix, depth_draw_never, cull_disabled, skip_vertex_transform, shadows_disabled, ambient_light_disabled, fog_disabled;

uniform highp sampler2D order_tex : filter_nearest;    // the bytes of a number, lowest first
uniform highp sampler2D position_tex : filter_nearest; // xyz, opacity
uniform highp sampler2D rest_tex : filter_nearest;     // added to it, as each of them has only 16 bits
uniform highp sampler2D rotation_tex : filter_nearest; // quaternion xyzw
uniform highp sampler2D scale_tex : filter_nearest;    // standard deviations, level
uniform highp sampler2D color_tex : filter_nearest;
uniform float reach = 0.0;     // width of the ring of each level in metres, see splat_cloud.gd. 0: there is only one level
uniform int last_level = 0;
uniform float gain = 1.0;      // brightness
uniform float ceiling = 1e9;   // splats above this height are left out, to look into a room from outside

// Half the edge of a quad in standard deviations, the root of 5. What is cut off there is at most 8% of a splat, and it is 36%
// less to fill than with 2.8. Not cut round: the corners hold a part of what is missing, a circle is 4 dB further off.
const float REACH = 2.236;

varying vec2 corner;
varying flat vec4 tint;

ivec2 texel(int i, int w) {
	return ivec2(i % w, i / w);
}

// How much of a level can be seen so far away. Where two rings meet both are there in full, and beyond that the one that ends
// fades, so nothing jumps while somebody walks and there are no holes.
float share_of(float level, float away) {
	if (reach <= 0.0) {
		return 1.0;
	}
	float fade = reach * 0.15; // FADE
	float begins = level < 0.5 ? 1.0 : clamp((away - level * reach) / fade + 1.0, 0.0, 1.0);
	float ends = int(level + 0.5) == last_level ? 1.0 : clamp(((level + 1.0) * reach - away) / fade + 1.0, 0.0, 1.0);
	return min(begins, ends);
}

mat3 to_mat(vec4 q) {
	vec3 a = q.xyz * 2.0;
	float xx = q.x * a.x, yy = q.y * a.y, zz = q.z * a.z;
	float xy = q.x * a.y, xz = q.x * a.z, yz = q.y * a.z;
	float wx = q.w * a.x, wy = q.w * a.y, wz = q.w * a.z;
	return mat3(vec3(1.0 - yy - zz, xy + wz, xz - wy),
			vec3(xy - wz, 1.0 - xx - zz, yz + wx),
			vec3(xz + wy, yz - wx, 1.0 - xx - yy));
}

void vertex() {
	int w = textureSize(position_tex, 0).x;
	ivec3 bytes = ivec3(texelFetch(order_tex, texel(INSTANCE_ID, w), 0).rgb * 255.0 + 0.5);
	int id = bytes.r | bytes.g << 8 | bytes.b << 16;
	ivec2 at = texel(id, w);
	vec4 center = texelFetch(position_tex, at, 0) + texelFetch(rest_tex, at, 0);
	vec3 v = (MODELVIEW_MATRIX * vec4(center.xyz, 1.0)).xyz;
	vec4 clip = PROJECTION_MATRIX * vec4(v, 1.0);
	POSITION = vec4(0.0, 0.0, 2.0, 1.0); // outside: culled
	if (v.z < -0.05 && center.y < ceiling && abs(clip.x) < clip.w * 1.3 && abs(clip.y) < clip.w * 1.3) {
		mat3 m = mat3(MODELVIEW_MATRIX) * to_mat(texelFetch(rotation_tex, at, 0));
		vec4 s = texelFetch(scale_tex, at, 0);
		mat3 ms = mat3(m[0] * s.x, m[1] * s.y, m[2] * s.z);
		mat3 cov = ms * transpose(ms);
		// Project the covariance to pixels with the Jacobian of the perspective division.
		vec2 f = vec2(PROJECTION_MATRIX[0][0], PROJECTION_MATRIX[1][1]) * VIEWPORT_SIZE * 0.5;
		vec3 jx = vec3(f.x / -v.z, 0.0, f.x * v.x / (v.z * v.z));
		vec3 jy = vec3(0.0, f.y / -v.z, f.y * v.y / (v.z * v.z));
		float a = dot(jx, cov * jx) + 0.3;
		float b = dot(jx, cov * jy);
		float d = dot(jy, cov * jy) + 0.3;
		float mid = 0.5 * (a + d);
		float r = length(vec2(0.5 * (a - d), b));
		vec2 dir = abs(b) < 1e-5 ? (a >= d ? vec2(1.0, 0.0) : vec2(0.0, 1.0)) : normalize(vec2(b, mid + r - a));
		vec2 major = dir * min(sqrt(mid + r), 512.0);
		vec2 minor = vec2(-dir.y, dir.x) * min(sqrt(max(mid - r, 0.1)), 512.0);
		corner = VERTEX.xy * REACH;
		vec2 px = major * corner.x + minor * corner.y;
		POSITION = vec4(clip.xy + px / VIEWPORT_SIZE * 2.0 * clip.w, clip.zw);
		tint = vec4(texelFetch(color_tex, at, 0).rgb * gain, center.w * share_of(s.w, length(v)));
	}
}

void fragment() {
	float g = tint.a * exp(-0.5 * dot(corner, corner));
	if (g < 0.004) {
		discard;
	}
	ALBEDO = tint.rgb;
	ALPHA = g;
}
