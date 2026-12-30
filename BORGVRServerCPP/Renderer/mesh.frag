#version 450
layout(location=0) in vec3 toEye;
layout(location=1) in vec3 worldNormal;
layout(location=2) in vec2 texcoord;
layout(location=3) in vec3 tint;
layout(location=4) flat in uint kind;
layout(binding=0) uniform sampler2D assetTexture;
layout(location=0) out vec4 hit;

void main() {
  if (kind==4u) {
    hit=vec4(tint,1);
    return;
  }
  if (kind==2u) {
    float r=length(texcoord),w=max(fwidth(r),0.015);
    float ring=smoothstep(0.68-w,0.68+w,r)*(1.0-smoothstep(0.94-w,0.94+w,r));
    float alpha=max(ring,1.0-smoothstep(0.20-w,0.20+w,r));
    if (alpha<0.01) discard;
    hit=vec4(tint,alpha);
    return;
  }
  vec3 n=dot(worldNormal,worldNormal)>0.0?normalize(worldNormal):vec3(0);
  float diffuse=max(dot(n,normalize(toEye)),0.0);
  if (kind==3u) {
    // Identical for front and back faces and stable across frames.
    if (texelFetch(assetTexture,ivec2(gl_FragCoord.xy)&127,0).r>=texcoord.x) discard;
    hit=vec4(tint*(0.28+0.72*diffuse),1.0);
  }
  else if (kind==1u) hit=vec4(tint*(0.28+0.72*diffuse),texcoord.x);
  else hit=vec4(clamp(tint*texture(assetTexture,texcoord).rgb*(0.22+0.78*diffuse),0.0,1.0),1);
}
/*
 Copyright (c) 2026 Computer Graphics and Visualization Group, University of Duisburg-Essen

 Permission is hereby granted, free of charge, to any person obtaining a copy of this
 software and associated documentation files (the "Software"), to deal in the Software
 without restriction, including without limitation the rights to use, copy, modify,
 merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
 permit persons to whom the Software is furnished to do so, subject to the following
 conditions:

 The above copyright notice and this permission notice shall be included in all copies or
 substantial portions of the Software.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
 INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
 PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS
 BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
 OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
 IN THE SOFTWARE.
 */
