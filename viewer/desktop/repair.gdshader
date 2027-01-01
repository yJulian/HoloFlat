shader_type canvas_item;
render_mode blend_disabled;
// Lays only what Fixer changed over the picture on the screen. That one has more pixels than Fixer works with, and keeps
// them this way. Fixer also shifts the brightness of whole areas a little, which is left out.

uniform sampler2D screen : hint_screen_texture, filter_nearest;
uniform sampler2D before : filter_linear, repeat_disable;
uniform sampler2D after : filter_linear, repeat_disable;
uniform sampler2D tone : filter_linear, repeat_disable; // after - before, averaged over large squares
uniform float strength = 0.0;

void fragment() {
	vec3 repair = texture(after, UV).rgb - texture(before, UV).rgb - texture(tone, UV).rgb;
	COLOR = vec4(textureLod(screen, SCREEN_UV, 0.0).rgb + repair * strength, 1.0);
}
