shader_type spatial;
render_mode unshaded, cull_disabled, depth_test_disabled, depth_draw_never, blend_mix;
// A window into the recorded room: each eye gets the photo of its own camera, see stereo_photo.gd.
uniform sampler2D left_photo : source_color, filter_linear_mipmap, repeat_disable;
uniform sampler2D right_photo : source_color, filter_linear_mipmap, repeat_disable;
uniform mat3 left_turn; // from the direction seen through the window to the camera
uniform mat3 right_turn;
uniform vec4 left_lens; // focal length and centre, as shares of the picture
uniform vec4 right_lens;
uniform float shift; // sideways, so that things at a certain distance lie on the window
uniform vec2 half_view; // tangents of half the angle that is shown
uniform vec2 size = vec2(640.0, 420.0); // in pixels of the page, for the round corners
uniform float radius = 20.0;

void fragment() {
	bool right = VIEW_INDEX == VIEW_RIGHT;
	vec2 p = vec2(UV.x * 2.0 - 1.0, 1.0 - UV.y * 2.0) * half_view;
	vec3 ray = vec3(p.x + (right ? -shift : shift), p.y, -1.0);
	vec3 c = right ? right_turn * ray : left_turn * ray;
	vec4 lens = right ? right_lens : left_lens;
	vec2 at = lens.zw + lens.xy * vec2(c.x, -c.y) / -c.z;
	ALBEDO = right ? texture(right_photo, at).rgb : texture(left_photo, at).rgb;
	vec2 q = abs(UV - 0.5) * size - size * 0.5 + radius;
	ALPHA = clamp(0.5 - length(max(q, 0.0)) + radius, 0.0, 1.0);
}
