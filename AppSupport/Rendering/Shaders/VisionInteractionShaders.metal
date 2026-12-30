struct VolumeMarkerVaryings {
  float4 position [[position]];
  float3 localPosition;
  float3 worldPosition;
  float3 worldNormal;
  float3 eyePosition;
};

struct VisionSceneMeshVertex {
  packed_float3 position;
  float positionPadding;
  packed_float3 normal;
  float normalPadding;
  float2 texcoord;
  float2 texcoordPadding;
  packed_float3 color;
  float colorPadding;
};

struct VisionSceneMeshVaryings {
  float4 position [[position]];
  float3 worldPosition;
  float3 worldNormal;
  float3 eyePosition;
  float2 texcoord;
  float3 color;
};

struct MarkerCompositeVaryings {
  float4 position [[position]];
};

struct MarkerCompositeOut {
  float4 color [[color(0)]];
  float depth [[depth(any)]];
};

struct ScreenViewLabelVaryings {
  float4 position [[position]];
  float2 uv;
};

struct MeasurementLineInstance {
  float4 startAndWidth;
  float4 end;
  float4 color;
};

struct MeasurementLineVaryings {
  float4 position [[position]];
  float4 color;
};

struct MeasurementPointInstance {
  float4 centerAndRadius;
  float4 color;
};

struct MeasurementPointVaryings {
  float4 position [[position]];
  float2 localPosition;
  float4 color;
};

vertex VolumeMarkerVaryings vertexShaderVolumeMarker(
  uint vertexId [[vertex_id]],
  ushort ampId [[amplification_id]],
  device const Vertex* in [[buffer(VertexBufferIndexMeshPositions)]],
  device const Vertex* normals [[buffer(24)]],
  constant float4x4 *mvpPerView [[buffer(20)]],
  constant float4x4 &modelMatrix [[buffer(21)]],
  constant float3 *eyePositionPerView [[buffer(22)]])
{
  float3 local = in[vertexId].position;
  float4 world = modelMatrix * float4(local, 1.0);

  VolumeMarkerVaryings out;
  out.position = mvpPerView[ampId] * world;
  out.localPosition = local;
  out.worldPosition = world.xyz;
  out.worldNormal = normalize((modelMatrix * float4(normals[vertexId].position, 0.0)).xyz);
  out.eyePosition = eyePositionPerView[ampId];
  return out;
}

fragment float4 fragmentShaderVolumeMarker(
  VolumeMarkerVaryings in [[stage_in]],
  constant VolumeMarkerStyle &style [[buffer(23)]],
  texture2d<float, access::read> noise [[texture(TextureIndexBlueNoise)]])
{
  if (style.boundingBoxExtent.x > 0.0) {
    return float4(saturate(in.localPosition / style.boundingBoxExtent + 0.5), 1.0);
  }
  if (style.screenDoorCoverage > 0.0 && !measurementPixel(noise, uint2(in.position.xy), style.screenDoorCoverage)) {
    discard_fragment();
  }
  float3 normal = normalize(in.worldNormal);
  float3 lightDirection = normalize(in.eyePosition - in.worldPosition);
  float diffuse = max(dot(normal, lightDirection), 0.0);
  return float4(style.color.rgb * (0.28 + 0.72 * diffuse), style.screenDoorCoverage > 0.0 ? 1.0 : style.color.a);
}

vertex VisionSceneMeshVaryings vertexShaderSceneMesh(
  uint vertexId [[vertex_id]],
  ushort ampId [[amplification_id]],
  device const VisionSceneMeshVertex *vertices [[buffer(VertexBufferIndexMeshPositions)]],
  constant float4x4 *mvpPerView [[buffer(20)]],
  constant float4x4 &modelMatrix [[buffer(21)]],
  constant float3 *eyePositionPerView [[buffer(22)]])
{
  VisionSceneMeshVertex meshVertex = vertices[vertexId];
  float4 world = modelMatrix * float4(float3(meshVertex.position), 1.0);
  float3 modelX = modelMatrix[0].xyz;
  float3 modelY = modelMatrix[1].xyz;
  float3 modelZ = modelMatrix[2].xyz;
  float3x3 normalMatrix = float3x3(cross(modelY, modelZ),
                                    cross(modelZ, modelX),
                                    cross(modelX, modelY));

  VisionSceneMeshVaryings out;
  out.position = mvpPerView[ampId] * world;
  out.worldPosition = world.xyz;
  out.worldNormal = normalize(normalMatrix * float3(meshVertex.normal));
  out.eyePosition = eyePositionPerView[ampId];
  out.texcoord = meshVertex.texcoord;
  out.color = float3(meshVertex.color);
  return out;
}

fragment float4 fragmentShaderSceneMesh(
  VisionSceneMeshVaryings in [[stage_in]],
  constant float3 &baseColor [[buffer(23)]],
  texture2d<float> colorTexture [[texture(TextureIndexSceneMeshColor)]])
{
  constexpr sampler colorSampler(filter::linear, address::repeat);
  float3 normal = normalize(in.worldNormal);
  float3 lightDirection = normalize(in.eyePosition - in.worldPosition);
  float diffuse = max(dot(normal, lightDirection), 0.0);
  float3 color = baseColor * in.color * colorTexture.sample(colorSampler, in.texcoord).rgb;
  return float4(color * (0.28 + 0.72 * diffuse), 1.0);
}

vertex ScreenViewLabelVaryings vertexShaderScreenViewLabel(
  uint vertexId [[vertex_id]],
  ushort ampId [[amplification_id]],
  constant float4x4 *mvpPerView [[buffer(20)]],
  constant float4x4 &modelMatrix [[buffer(21)]],
  constant float2 &labelSize [[buffer(22)]])
{
  const float2 corners[6] = {
    float2(-0.5, -0.5), float2( 0.5, -0.5), float2(-0.5,  0.5),
    float2( 0.5, -0.5), float2( 0.5,  0.5), float2(-0.5,  0.5)
  };
  const float2 uvs[6] = {
    float2(0.0, 1.0), float2(1.0, 1.0), float2(0.0, 0.0),
    float2(1.0, 1.0), float2(1.0, 0.0), float2(0.0, 0.0)
  };

  ScreenViewLabelVaryings out;
  float2 corner = corners[vertexId] * labelSize;
  float4 world = modelMatrix * float4(corner.x, corner.y, 0.0, 1.0);
  out.position = mvpPerView[ampId] * world;
  out.uv = uvs[vertexId];
  return out;
}

fragment float4 fragmentShaderScreenViewLabel(
  ScreenViewLabelVaryings in [[stage_in]],
  texture2d<float> labelTexture [[texture(TextureIndexScreenViewLabel)]])
{
  constexpr sampler labelSampler(filter::linear, address::clamp_to_edge);
  float4 color = labelTexture.sample(labelSampler, in.uv);
  if (color.a < 0.01) {
    discard_fragment();
  }
  return color;
}

vertex MeasurementLineVaryings vertexShaderMeasurementLine(
  uint vertexId [[vertex_id]],
  uint instanceId [[instance_id]],
  ushort ampId [[amplification_id]],
  device const MeasurementLineInstance *lines [[buffer(25)]],
  constant float4x4 *mvpPerView [[buffer(20)]],
  constant float4x4 &modelMatrix [[buffer(21)]],
  constant float2 *viewportSizePerView [[buffer(26)]])
{
  const uint endpointIndices[6] = { 0, 1, 0, 1, 1, 0 };
  const float sides[6] = { -1.0, -1.0, 1.0, -1.0, 1.0, 1.0 };
  MeasurementLineInstance line = lines[instanceId];
  float4 startClip = mvpPerView[ampId] * modelMatrix * float4(line.startAndWidth.xyz, 1.0);
  float4 endClip = mvpPerView[ampId] * modelMatrix * float4(line.end.xyz, 1.0);
  float2 viewportSize = max(viewportSizePerView[ampId], float2(1.0));
  float startW = max(abs(startClip.w), 0.000001);
  float endW = max(abs(endClip.w), 0.000001);
  float2 startNDC = startClip.xy / startW;
  float2 endNDC = endClip.xy / endW;
  float2 pixelDirection = (endNDC - startNDC) * viewportSize * 0.5;
  float pixelLength = length(pixelDirection);
  float2 direction = pixelLength > 0.0001
    ? pixelDirection / pixelLength
    : float2(1.0, 0.0);
  float2 perpendicular = float2(-direction.y, direction.x);
  float2 offsetNDC = perpendicular * line.startAndWidth.w / viewportSize;

  uint endpoint = endpointIndices[vertexId];
  float4 clipPosition = endpoint == 0 ? startClip : endClip;
  clipPosition.xy += offsetNDC * sides[vertexId] * clipPosition.w;

  MeasurementLineVaryings out;
  out.position = clipPosition;
  out.color = line.color;
  return out;
}

fragment float4 fragmentShaderMeasurementLine(
  MeasurementLineVaryings in [[stage_in]])
{
  return in.color;
}

vertex MeasurementPointVaryings vertexShaderMeasurementPoint(
  uint vertexId [[vertex_id]],
  uint instanceId [[instance_id]],
  ushort ampId [[amplification_id]],
  device const MeasurementPointInstance *points [[buffer(25)]],
  constant float4x4 *mvpPerView [[buffer(20)]],
  constant float4x4 &modelMatrix [[buffer(21)]],
  constant float2 *viewportSizePerView [[buffer(26)]])
{
  const float2 corners[6] = {
    float2(-1.0, -1.0), float2( 1.0, -1.0), float2(-1.0,  1.0),
    float2( 1.0, -1.0), float2( 1.0,  1.0), float2(-1.0,  1.0)
  };
  MeasurementPointInstance point = points[instanceId];
  float4 clipPosition = mvpPerView[ampId] * modelMatrix *
    float4(point.centerAndRadius.xyz, 1.0);
  float2 viewportSize = max(viewportSizePerView[ampId], float2(1.0));
  clipPosition.xy += corners[vertexId] * point.centerAndRadius.w * 2.0 /
    viewportSize * clipPosition.w;

  MeasurementPointVaryings out;
  out.position = clipPosition;
  out.localPosition = corners[vertexId];
  out.color = point.color;
  return out;
}

fragment float4 fragmentShaderMeasurementPoint(
  MeasurementPointVaryings in [[stage_in]])
{
  float distanceFromCenter = length(in.localPosition);
  float antialiasWidth = max(fwidth(distanceFromCenter), 0.015);
  float ring = smoothstep(0.68 - antialiasWidth, 0.68 + antialiasWidth, distanceFromCenter) *
    (1.0 - smoothstep(0.94 - antialiasWidth, 0.94 + antialiasWidth, distanceFromCenter));
  float dot = 1.0 - smoothstep(0.20 - antialiasWidth, 0.20 + antialiasWidth, distanceFromCenter);
  float coverage = max(ring, dot);
  if (coverage < 0.01) {
    discard_fragment();
  }
  return float4(in.color.rgb, in.color.a * coverage);
}

vertex MarkerCompositeVaryings vertexShaderMarkerComposite(
  uint vertexId [[vertex_id]],
  ushort ampId [[amplification_id]])
{
  float2 positions[6] = {
    float2(-1.0, -1.0),
    float2( 1.0, -1.0),
    float2(-1.0,  1.0),
    float2( 1.0, -1.0),
    float2( 1.0,  1.0),
    float2(-1.0,  1.0)
  };

  MarkerCompositeVaryings out;
  out.position = float4(positions[vertexId], 0.5, 1.0);
  return out;
}

fragment MarkerCompositeOut fragmentShaderMarkerComposite(
  MarkerCompositeVaryings in [[stage_in]],
  ushort ampId [[amplification_id]],
  texture2d_array<float> markerColorTexture [[texture(TextureIndexMarkerColor)]],
  depth2d_array<float> markerDepthTexture [[texture(TextureIndexMarkerDepth)]])
{
  uint2 pixel = uint2(in.position.xy);
  if (pixel.x >= markerColorTexture.get_width() ||
      pixel.y >= markerColorTexture.get_height() ||
      ampId >= markerColorTexture.get_array_size()) {
    discard_fragment();
  }

  float markerDepth = markerDepthTexture.read(pixel, ampId);
  float4 markerColor = markerColorTexture.read(pixel, ampId);
  if (markerDepth <= 0.0 || markerColor.a <= 0.0) {
    discard_fragment();
  }

  MarkerCompositeOut out;
  out.color = markerColor;
  out.depth = markerDepth;
  return out;
}

/*
 Copyright (c) 2026 Computer Graphics and Visualization Group, University of Duisburg-
 Essen

 Permission is hereby granted, free of charge, to any person obtaining a copy of this
 software and associated documentation files (the "Software"), to deal in the Software
 without restriction, including without limitation the rights to use, copy, modify,
 merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
 permit persons to whom the Software is furnished to do so, subject to the following
 conditions:

 The above copyright notice and this permission notice shall be included in all copies
 or substantial portions of the Software.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
 INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
 PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
 HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF
 CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR
 THE USE OR OTHER DEALINGS IN THE SOFTWARE.
 */
