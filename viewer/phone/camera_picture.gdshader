shader_type spatial;
render_mode unshaded, cull_disabled, depth_test_disabled, depth_draw_never, blend_mix, skip_vertex_transform, shadows_disabled, ambient_light_disabled, fog_disabled;
// The picture of the camera over the whole screen, see camera_picture.gd. Cameras deliver brightness and colour apart.
uniform sampler2D y_part : filter_linear, repeat_disable;
uniform sampler2D u_part : filter_linear, repeat_disable;
uniform sampler2D v_part : filter_linear, repeat_disable;
uniform mat3 turn;
uniform vec4 lens; // focal length and centre, as shares of the picture
uniform vec2 half_view;
varying vec2 p;

// Through the same projection as the dots: SCREEN_UV is upside down if the picture is drawn smaller than the screen.
void vertex() {
	p = VERTEX.xy * half_view * 1.1;
	VERTEX = vec3(p, -1.0);
}

void fragment() {
	vec3 c = turn * vec3(p, -1.0);
	vec2 at = lens.zw + lens.xy * vec2(c.x, -c.y) / -c.z;
	float y = texture(y_part, at).r;
	float u = texture(u_part, at).r - 0.5;
	float v = texture(v_part, at).r - 0.5;
	ALBEDO = clamp(vec3(y + 1.402 * v, y - 0.344 * u - 0.714 * v, y + 1.772 * u), 0.0, 1.0); // as it is, like the splats
	ALPHA = 1.0;
}
