shader_type spatial;
// The two marks of directions.gd: a ring that breathes, and an arrow that points along +X.
render_mode unshaded, blend_mix, depth_draw_never, depth_test_disabled, cull_disabled, shadows_disabled, ambient_light_disabled, fog_disabled;

uniform bool arrow = false;

const vec3 TINT = vec3(1.0);

float line(vec2 p, vec2 a, vec2 b) {
	vec2 d = b - a;
	return length(p - a - d * clamp(dot(p - a, d) / dot(d, d), 0.0, 1.0));
}

void fragment() {
	vec2 p = vec2(UV.x * 2.0 - 1.0, 1.0 - UV.y * 2.0);
	float d;
	float wave = 0.5 + 0.5 * sin(TIME * 4.0);
	if (arrow) {
		p.x -= 0.12 * wave;
		d = min(line(p, vec2(-0.25, 0.55), vec2(0.35, 0.0)), line(p, vec2(-0.25, -0.55), vec2(0.35, 0.0))) - 0.13;
	} else {
		float r = length(p);
		d = min(abs(r - 0.66 - 0.08 * wave) - 0.05, r - 0.12);
	}
	float edge = max(fwidth(d), 0.01);
	float shape = 1.0 - smoothstep(-edge, edge, d);
	float shadow = (1.0 - smoothstep(0.0, 0.16, d)) * 0.45; // keeps it visible in front of a white wall
	ALBEDO = mix(vec3(0.0), TINT, shape);
	ALPHA = max(shape * 0.95, shadow);
}
