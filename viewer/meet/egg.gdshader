shader_type spatial;
// Shaded by itself, because nothing else in a scan needs lights.
render_mode unshaded, shadows_disabled, ambient_light_disabled, fog_disabled;

uniform vec3 color : source_color = vec3(0.8);
uniform float voice = 0.0; // how loud the person speaks, 0 to 1
uniform float phase = 0.0;
uniform float size = 0.18; // half the height in metres

varying vec3 up;

// `d` points from the middle to the surface.
vec3 egg(vec3 d) {
	float wide = 0.76 * (1.0 - 0.16 * d.y);
	float stretch = 0.18 * voice * sin(phase * 1.7);
	vec3 p = d * vec3(wide * (1.0 - 0.6 * stretch), 1.0 + stretch, wide * (1.0 - 0.6 * stretch));
	float waves = sin(d.x * 3.7 + phase * 2.1) * sin(d.y * 4.6 - phase * 2.9) + sin(d.z * 4.1 + phase * 1.6) * sin(d.y * 2.7 + phase * 2.3);
	return p * (1.0 + (0.012 + 0.16 * voice) * waves);
}

void vertex() {
	vec3 d = normalize(VERTEX);
	vec3 a = normalize(cross(d, abs(d.y) < 0.9 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0)));
	vec3 b = cross(d, a);
	vec3 p = egg(d);
	vec3 n = cross(egg(normalize(d + a * 0.02)) - p, egg(normalize(d + b * 0.02)) - p);
	VERTEX = p * size;
	NORMAL = normalize(n) * sign(dot(n, d));
	up = (MODEL_NORMAL_MATRIX * NORMAL);
}

void fragment() {
	float light = 0.62 + 0.38 * normalize(up).y;
	float edge = pow(1.0 - clamp(dot(normalize(NORMAL), normalize(VIEW)), 0.0, 1.0), 3.0);
	ALBEDO = color * light + vec3(0.25 * edge);
}
