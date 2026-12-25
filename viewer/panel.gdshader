shader_type spatial;
render_mode unshaded, cull_disabled, depth_test_disabled, depth_draw_never, blend_premul_alpha;
// Shows a transparent 2D viewport, whose colours are already multiplied with their alpha.
uniform sampler2D tex : filter_linear, repeat_disable;

void fragment() {
	vec4 c = texture(tex, UV);
	ALBEDO = c.rgb;
	ALPHA = c.a;
}
