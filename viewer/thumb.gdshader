shader_type canvas_item;
// Round corners for pictures, and a soft shadow at the lower edge for text on top.
uniform vec2 size = vec2(280.0, 180.0);
uniform float radius = 22.0;
uniform float shade = 0.0;

void fragment() {
	vec4 c = texture(TEXTURE, UV);
	c.rgb *= 1.0 - shade * smoothstep(0.35, 1.0, UV.y);
	vec2 q = abs(UV - 0.5) * size - size * 0.5 + radius;
	float d = length(max(q, 0.0)) - radius;
	COLOR = vec4(c.rgb, c.a * clamp(0.5 - d, 0.0, 1.0));
}
