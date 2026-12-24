const vertex = `#version 300 es
out vec2 uv;
void main() {
  vec2 p = vec2((gl_VertexID << 1) & 2, gl_VertexID & 2);
  uv = vec2(p.x, 1.0 - p.y);
  gl_Position = vec4(2.0 * p - 1.0, 0.0, 1.0);
}`;

const fragment = `#version 300 es
precision highp float;
in vec2 uv;
uniform sampler2D typeMap;
uniform float time;
uniform float pitch;
out vec4 color;

float hash(float x) {
  x = fract(x * 0.1031);
  x *= x + 33.33;
  return fract(x * (x + x));
}

float trail(vec2 p, float period, float velocity, float thickness) {
  float row = floor(p.y);
  float seed = hash(row + 13.9);
  float track = (p.x + time * velocity * (0.85 + 0.3 * seed)) / period + seed;
  float u = fract(track);
  float lane = hash(floor(track) + row * 89.73);
  float v = abs(fract(p.y) - 0.5 - (lane - 0.5) * (1.0 - 2.0 * thickness));
  return smoothstep(0.0, 0.08, u) * (1.0 - smoothstep(0.08, 0.47, u))
         * (1.0 - smoothstep(0.0, thickness, v)) * seed * seed;
}

void main() {
  vec2 p = uv * vec2(textureSize(typeMap, 0));
  vec4 field = texture(typeMap, uv);
  // Warm obsidian night + Oars burnished brass-gold palette
  vec3 night = vec3(0.07843, 0.07843, 0.07059);
  vec3 flame = vec3(0.84, 0.61, 0.23);
  vec3 hot = vec3(1.0, 0.91, 0.66);
  float fade = smoothstep(0.0, 0.12, min(uv.y, 1.0 - uv.y));
  float far = trail(vec2(p.x, p.y / 7.0), 830.0, 740.0, 0.24);
  float mid = trail(vec2(p.x, p.y / 17.0), 1740.0, 2350.0, 0.16);
  vec3 scene = night + flame * fade * (0.3 * far + 0.56 * mid);

  float d = field.g * 765.0;
  float flow = p.x + time * 1130.0;
  float air = sin(flow * 0.007 + p.y * 0.047) + 0.45 * sin(flow * 0.014 - p.y * 0.029);
  float y = p.y + 9.0 * air * smoothstep(0.0, 320.0, d);
  float row = floor(y / pitch);
  float jet = 0.5 + 0.5 * cos(flow * 0.011 + row * 0.91);
  float density = exp(-d / (46.0 + 58.0 * jet));
  vec2 cell = fract(vec2(p.x / pitch + time * 12.0 + mod(row, 2.0) * 0.5, y / pitch)) - 0.5;
  float pixel = fwidth(p.x);
  float aa = max(0.06, pixel * 0.58 / pitch);
  float dots = 1.0 - smoothstep(-aa, aa, length(cell) - 0.45 * sqrt(density));
  float line = trail(vec2(p.x, y / 4.0), 900.0, 1630.0, 0.46);
  line *= min(1.0, 2.0 / pixel);
  float wake = density * 0.13 + dots * (0.1 + 0.65 * density) + line * exp(-d / 190.0);
  scene += vec3(0.68, 0.46, 0.13) * wake * (1.0 - smoothstep(245.0, 465.0, d));

  float side = field.b * 255.0;
  float nose = field.a * 255.0;
  float passing = p.x + p.y * 0.34 + time * 2060.0;
  float beam = abs(fract(passing / 2600.0) - 0.5) * 2600.0;
  float light = exp(-beam / 108.0);
  float rim = exp(-nose / 5.0);
  vec3 paint = mix(vec3(0.71, 0.48, 0.14), flame, smoothstep(0.0, 74.0, side));
  paint = mix(paint, hot, 0.58 * rim + 0.08 * exp(-nose / 33.0));
  paint += light * vec3(0.22, 0.18, 0.1) * (0.65 + rim);
  float drag = line * (1.0 - smoothstep(0.0, 50.0, side));
  scene = mix(scene, paint * (1.0 - drag * 0.63), field.r);

  float corona = (1.0 - field.r) * exp(-nose / 12.0);
  scene += (0.12 + 0.65 * light) * corona * flame;

  float near = trail(vec2(p.x, (p.y + 6.0) / 54.0), 4400.0, 5200.0, 0.16);
  float post = abs(fract((p.x + p.y * 0.34 + time * 6150.0 + 800.0) / 8600.0) - 0.5);
  scene *= 1.0 - 0.12 * (1.0 - smoothstep(0.0, 0.024, post));
  float ray = near * near * near;
  scene += (hot * ray * 0.62 + flame * near * 0.36) * fade;
  color = vec4(scene, 1.0);
}`;

function typeMap(title: string, font: string) {
  const face = document.createElement("canvas");
  const width = (face.width = 2100);
  const height = (face.height = 505);
  const ink = face.getContext("2d")!;
  ink.font = font;
  ink.letterSpacing = "-20px";
  const box = ink.measureText(title);
  const cap = box.actualBoundingBoxAscent + box.actualBoundingBoxDescent;
  const span = box.actualBoundingBoxLeft + box.actualBoundingBoxRight;
  const scale = Math.min((height - 36) / cap, (width * 0.785) / span);
  ink.translate(width * 0.545, height / 2);
  ink.transform(scale, 0, -0.15 * scale, scale, 0, 0);
  ink.fillStyle = "#cf993c";
  ink.fillText(title, box.actualBoundingBoxLeft - span / 2, box.actualBoundingBoxAscent - cap / 2);
  return face;
}

function distances(face: HTMLCanvasElement) {
  const { width, height } = face;
  const { data } = face.getContext("2d")!.getImageData(0, 0, width, height);
  for (let row = 0; row < height; row++) {
    let start = width;
    let end = width;
    for (let x = width - 1; x >= 0; x--) {
      const i = (row * width + x) * 4;
      const alpha = data[i + 3];
      if (alpha >= 128) start = x;
      else end = x;
      data[i] = alpha;
      data[i + 1] = start === width ? 255 : (start - x) / 3;
      data[i + 3] = end - x;
    }
    let left = -1;
    let front = -255;
    for (let x = 0; x < width; x++) {
      const i = (row * width + x) * 4;
      if (data[i] < 128) {
        left = x;
        data[i + 3] = x - front;
      } else front = x;
      data[i + 2] = x - left;
    }
  }
  return data;
}

export function speedArt(canvas: HTMLCanvasElement, title: string, font: string) {
  const gl = canvas.getContext("webgl2", { alpha: false, antialias: false, depth: false });
  if (!gl) return null;
  const face = typeMap(title, font);
  const program = gl.createProgram()!;
  for (const [kind, source] of [
    [gl.VERTEX_SHADER, vertex],
    [gl.FRAGMENT_SHADER, fragment],
  ] as const) {
    const shader = gl.createShader(kind)!;
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    gl.attachShader(program, shader);
    gl.deleteShader(shader);
  }
  gl.linkProgram(program);
  if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
    gl.deleteProgram(program);
    return null;
  }
  gl.useProgram(program);
  const texture = gl.createTexture();
  gl.bindTexture(gl.TEXTURE_2D, texture);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, face.width, face.height, 0, gl.RGBA, gl.UNSIGNED_BYTE, distances(face));
  const time = gl.getUniformLocation(program, "time");
  const pitch = gl.getUniformLocation(program, "pitch");
  return {
    resize() {
      gl.viewport(0, 0, canvas.width, canvas.height);
      gl.uniform1f(pitch, canvas.clientWidth <= 760 ? 17 : 10);
    },
    draw(ms: number) {
      gl.uniform1f(time, ms / 1000);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
    },
    dispose() {
      gl.deleteTexture(texture);
      gl.useProgram(null);
      gl.deleteProgram(program);
    },
  };
}
