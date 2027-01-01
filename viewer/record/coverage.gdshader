shader_type spatial;
// Flat round dots on the surfaces of the real room. coverage.gd fills the third column of each transform,
// which a flat quad does not need, with the state, the state before and the time of the change.
render_mode unshaded, blend_mix, depth_draw_never, depth_test_disabled, cull_disabled, skip_vertex_transform, shadows_disabled, ambient_light_disabled, fog_disabled;

uniform highp float now; // seconds, on the clock of coverage.gd

#ifdef ROOM
global uniform highp sampler2DArray META_ENVIRONMENT_DEPTH_TEXTURE : filter_nearest, repeat_disable, hint_default_black;
global uniform highp mat4 META_ENVIRONMENT_DEPTH_PROJECTION_VIEW_LEFT;
global uniform highp mat4 META_ENVIRONMENT_DEPTH_INV_PROJECTION_VIEW_LEFT;
#endif

const float RADIUS = 0.015; // metres
const float QUAD = 1.7; // of the radius, room for the soft shadow
const vec3 COLORS[4] = { vec3(1.0, 0.365, 0.365), vec3(1.0, 0.365, 0.365), vec3(1.0, 0.757, 0.302), vec3(0.329, 0.816, 0.706) };

varying vec2 at;
varying flat vec4 tint;

// 0 where the real room is in front of the point.
float in_sight(vec3 p) {
#ifdef ROOM
	vec4 c = META_ENVIRONMENT_DEPTH_PROJECTION_VIEW_LEFT * vec4(p, 1.0); // w is the distance
	vec2 uv = c.xy / c.w * 0.5 + 0.5;
	if (c.w > 0.1 && all(greaterThan(uv, vec2(0.0))) && all(lessThan(uv, vec2(1.0)))) {
		float d = textureLod(META_ENVIRONMENT_DEPTH_TEXTURE, vec3(uv, 0.0), 0.0).r;
		if (d > 0.0 && d < 1.0) {
			float room = 1.0 / (META_ENVIRONMENT_DEPTH_INV_PROJECTION_VIEW_LEFT * vec4(vec3(uv, d) * 2.0 - 1.0, 1.0)).w;
			return 1.0 - smoothstep(0.08, 0.2, c.w - room - 0.02 * c.w);
		}
	}
#endif
	return 1.0;
}

void vertex() {
	vec3 center = MODEL_MATRIX[3].xyz;
	int state = int(MODEL_MATRIX[2].x + 0.5);
	int before = int(MODEL_MATRIX[2].y + 0.5);
	float t = now - MODEL_MATRIX[2].z;
	vec3 to_eye = CAMERA_POSITION_WORLD - center;
	float far = length(to_eye);
	vec3 normal = cross(MODEL_MATRIX[0].xyz, MODEL_MATRIX[1].xyz);

	float size = clamp(far * 0.5, 0.8, 1.4) * (before == 0 ? smoothstep(0.0, 0.35, t) : 1.0); // far ones stay visible
	float alpha = 0.9 * smoothstep(0.35, 0.6, far) * (1.0 - smoothstep(3.0, 4.5, far)) * smoothstep(0.1, 0.35, dot(normal, to_eye) / far);
	if (state == 3) {
		size *= 1.0 + 0.8 * smoothstep(0.0, 0.9, t);
		alpha *= 1.0 - smoothstep(0.25, 0.9, t);
	}
	if (alpha > 0.01) {
		alpha *= in_sight(center);
	}
	tint = vec4(mix(COLORS[before], COLORS[state], smoothstep(0.0, 0.25, t)), alpha);
	at = VERTEX.xy * QUAD;
	vec2 corner = alpha > 0.01 ? at * RADIUS * size : vec2(0.0); // without a size nothing is drawn
	VERTEX = (VIEW_MATRIX * vec4(center + MODEL_MATRIX[0].xyz * corner.x + MODEL_MATRIX[1].xyz * corner.y, 1.0)).xyz;
}

void fragment() {
	float r = length(at);
	float soft = max(fwidth(r), 0.08);
	float disc = 1.0 - smoothstep(1.0 - soft, 1.0 + soft * 0.5, r);
	float shadow = 0.35 * (1.0 - smoothstep(0.7, QUAD, r)); // keeps yellow visible on white walls
	float a = mix(shadow, 1.0, disc);
	ALBEDO = tint.rgb * disc / max(a, 0.001);
	ALPHA = a * tint.a;
}
