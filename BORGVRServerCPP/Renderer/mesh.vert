#version 450
layout(location=0) in vec3 position;
layout(location=1) in vec3 normal;
layout(location=2) in vec2 uv;
layout(location=3) in vec3 color;

layout(push_constant) uniform Transform {
  vec4 orientation, rotation;
  vec3 offset; float zoom;
  vec3 scale; float invMeters;
  vec2 pan; float height, aspect;
  float eye, nearZ, farZ; uint parallel;
  vec3 base; uint kind;
  vec2 viewport;
} p;
layout(location=0) out vec3 toEye;
layout(location=1) out vec3 worldNormal;
layout(location=2) out vec2 texcoord;
layout(location=3) out vec3 tint;
layout(location=4) flat out uint kind;

vec3 rotate(vec3 v,vec4 q) { return v+2.0*cross(q.xyz,cross(q.xyz,v)+v*q.w); }
void main() {
  vec3 local=rotate(position*p.scale,p.rotation)+p.offset;
  vec3 model=rotate(local*p.invMeters,p.orientation);
  vec3 world=model*p.zoom+vec3(p.pan,0);
  toEye=vec3(0,0,p.eye)-world;
  vec3 n=rotate(rotate(normal/p.scale,p.rotation),p.orientation);
  worldNormal=dot(n,n)>0.0?normalize(n):vec3(0);
  texcoord=uv;
  tint=color*p.base;
  kind=p.kind;
  // Reverse Z, with the same central plane for both projections.
  float w=p.parallel!=0u?1.0:toEye.z/p.eye;
  float z=(p.farZ-toEye.z)/(p.farZ-p.nearZ)*(p.parallel!=0u?1.0:p.nearZ/p.eye);
  gl_Position=vec4(world.xy*vec2(2.0/p.aspect,-2.0)/p.height,z,w);
  if (kind==2u) gl_Position.xy+=uv*normal.z*2.0/p.viewport*w;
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
