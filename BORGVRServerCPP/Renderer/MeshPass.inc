// Included by VulkanContext.cpp after the command and memory helpers.
// Render scene meshes and annotations into an offscreen depth/color pair.
struct VulkanContext::Native::MeshPass {
  const Native& vk;
  VkDevice device;
  VkRenderPass pass{};
  VkPipelineLayout layout{};
  VkPipeline pipeline{},twoSided{};
  VkDescriptorSetLayout bindings{};
  VkSampler sampler{};
  VkFramebuffer framebuffer{};
  VkExtent2D extent{};

  struct Image {
    const Native& vk;
    VkImage image{};
    VkDeviceMemory memory{};
    VkImageView view{};
    explicit Image(const Native& context):vk(context) {}
    ~Image() {release();}
    void release() {
      vkDestroyImageView(vk.device,view,nullptr);
      vkDestroyImage(vk.device,image,nullptr);
      vkFreeMemory(vk.device,memory,nullptr);
      image={};memory={};view={};
    }
    void create(VkExtent2D size,VkFormat format,VkImageUsageFlags usage,VkImageAspectFlags aspect) {
      release();
      auto i=init<VkImageCreateInfo>(VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO);
      i.imageType=VK_IMAGE_TYPE_2D;
      i.format=format;
      i.extent={size.width,size.height,1};
      i.mipLevels=i.arrayLayers=1;
      i.samples=VK_SAMPLE_COUNT_1_BIT;
      i.usage=usage;
      check(vkCreateImage(vk.device,&i,nullptr,&image),"mesh image");
      VkMemoryRequirements req;
      vkGetImageMemoryRequirements(vk.device,image,&req);
      memory=vk.allocate(req,VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
      check(vkBindImageMemory(vk.device,image,memory,0),"mesh image memory");
      auto v=init<VkImageViewCreateInfo>(VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO);
      v.image=image;v.viewType=VK_IMAGE_VIEW_TYPE_2D;v.format=format;
      v.subresourceRange={aspect,0,1,0,1};
      check(vkCreateImageView(vk.device,&v,nullptr,&view),"mesh image view");
    }
  };
  Image hits,depth;
  struct Asset {
    Buffer vertices,indices;
    Image texture;
    VkDescriptorPool pool{};
    VkDescriptorSet descriptor{};
    std::weak_ptr<const MeshAsset> source;
    explicit Asset(const Native& n):vertices(n),indices(n),texture(n) {}
    ~Asset(){vkDestroyDescriptorPool(texture.vk.device,pool,nullptr);}
  };
  std::map<const MeshAsset*,std::unique_ptr<Asset>> cache;
  std::unique_ptr<Asset> annotations;
  std::unique_ptr<Asset> box;
  Vec3 boxExtent{};
  uint32_t boxIndices=0;
  uint32_t surfacesBegin=0,edgesBegin=0,handlesBegin=0,annotationCount=0;
  explicit MeshPass(const Native& n):vk(n),device(n.device),hits(n),depth(n) {}
  ~MeshPass() {
    cache.clear();
    annotations.reset();
    box.reset();
    vkDestroyPipeline(device,twoSided,nullptr);
    vkDestroyFramebuffer(device,framebuffer,nullptr);
    vkDestroyPipeline(device,pipeline,nullptr);
    vkDestroyPipelineLayout(device,layout,nullptr);
    vkDestroyDescriptorSetLayout(device,bindings,nullptr);
    vkDestroySampler(device,sampler,nullptr);
    vkDestroyRenderPass(device,pass,nullptr);
  }

  void upload(Asset& asset,const MeshAsset& a,bool annotationBatch=false) {
    auto copy=[](Buffer& dst,const auto& values,VkBufferUsageFlags usage) {
      auto bytes=values.size()*sizeof(values.front());
      dst.allocate(bytes,usage);
      std::memcpy(dst.mapped,values.data(),bytes);
    };
    copy(asset.vertices,a.vertices,VK_BUFFER_USAGE_VERTEX_BUFFER_BIT);
    copy(asset.indices,a.indices,VK_BUFFER_USAGE_INDEX_BUFFER_BIT);
    if (asset.descriptor) return;
    // Annotations have no albedo. Reuse that binding for the tiled rank map.
    const auto& tex=a.texture;
    if (!tex.width || !tex.height || tex.rgba.size()!=size_t(tex.width)*tex.height*4)
      throw std::runtime_error("invalid mesh texture");
    const auto width=annotationBatch?128u:tex.width, height=annotationBatch?128u:tex.height;
    asset.texture.create({width,height},annotationBatch?VK_FORMAT_R8_UNORM:VK_FORMAT_R8G8B8A8_SRGB,
      VK_IMAGE_USAGE_TRANSFER_DST_BIT|VK_IMAGE_USAGE_SAMPLED_BIT,VK_IMAGE_ASPECT_COLOR_BIT);
    Buffer pixels(vk);
    if (annotationBatch) {
      pixels.allocate(sizeof(blueNoise),VK_BUFFER_USAGE_TRANSFER_SRC_BIT);
      std::memcpy(pixels.mapped,blueNoise,sizeof(blueNoise));
    } else copy(pixels,tex.rgba,VK_BUFFER_USAGE_TRANSFER_SRC_BIT);
    Commands work(vk);
    work.begin();
    auto barrier=init<VkImageMemoryBarrier>(VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER);
    barrier.srcQueueFamilyIndex=barrier.dstQueueFamilyIndex=VK_QUEUE_FAMILY_IGNORED;
    barrier.image=asset.texture.image;
    barrier.subresourceRange={VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1};
    barrier.newLayout=VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL;
    barrier.dstAccessMask=VK_ACCESS_TRANSFER_WRITE_BIT;
    vkCmdPipelineBarrier(work.cmd,VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,
                         0,0,nullptr,0,nullptr,1,&barrier);
    VkBufferImageCopy region{};
    region.imageSubresource={VK_IMAGE_ASPECT_COLOR_BIT,0,0,1};
    region.imageExtent={width,height,1};
    vkCmdCopyBufferToImage(work.cmd,pixels.buffer,barrier.image,barrier.newLayout,1,&region);
    barrier.oldLayout=barrier.newLayout;barrier.srcAccessMask=barrier.dstAccessMask;
    barrier.newLayout=VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
    barrier.dstAccessMask=VK_ACCESS_SHADER_READ_BIT;
    vkCmdPipelineBarrier(work.cmd,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT,
                         0,0,nullptr,0,nullptr,1,&barrier);
    work.submitAndWait();
    VkDescriptorPoolSize size{VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,1};
    auto p=init<VkDescriptorPoolCreateInfo>(VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO);
    p.maxSets=p.poolSizeCount=1;p.pPoolSizes=&size;
    check(vkCreateDescriptorPool(device,&p,nullptr,&asset.pool),"mesh pool");
    auto d=init<VkDescriptorSetAllocateInfo>(VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO);
    d.descriptorPool=asset.pool;d.descriptorSetCount=1;d.pSetLayouts=&bindings;
    check(vkAllocateDescriptorSets(device,&d,&asset.descriptor),"mesh descriptors");
    VkDescriptorImageInfo map{sampler,asset.texture.view,barrier.newLayout};
    auto write=init<VkWriteDescriptorSet>(VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET);
    write.dstSet=asset.descriptor;write.descriptorType=size.type;
    write.descriptorCount=1;write.pImageInfo=&map;
    vkUpdateDescriptorSets(device,1,&write,0,nullptr);
  }

  struct Transform {
    Vec4 orientation,rotation;
    Vec3 offset; float zoom;
    Vec3 scale; float invMeters;
    float panX,panY,height,aspect;
    float eye,nearZ,farZ; uint32_t parallel;
    Vec3 base; uint32_t kind=0;
    float width=0,screenHeight=0;
  };

  void create() {
    if (!vk.graphics) throw std::runtime_error("meshes and annotations need a Vulkan graphics + compute queue");
    auto s=init<VkSamplerCreateInfo>(VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO);
    s.minFilter=s.magFilter=VK_FILTER_LINEAR;
    check(vkCreateSampler(device,&s,nullptr,&sampler),"mesh sampler");
    VkDescriptorSetLayoutBinding entry{0,VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,1,VK_SHADER_STAGE_FRAGMENT_BIT,nullptr};
    auto b=init<VkDescriptorSetLayoutCreateInfo>(VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO);
    b.bindingCount=1;b.pBindings=&entry;
    check(vkCreateDescriptorSetLayout(device,&b,nullptr,&bindings),"mesh bindings");
    const VkPushConstantRange range{VK_SHADER_STAGE_VERTEX_BIT,0,sizeof(Transform)};
    auto l=init<VkPipelineLayoutCreateInfo>(VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO);
    l.pushConstantRangeCount=l.setLayoutCount=1;l.pPushConstantRanges=&range;l.pSetLayouts=&bindings;
    check(vkCreatePipelineLayout(device,&l,nullptr,&layout),"mesh layout");

    VkAttachmentDescription attachments[2]{};
    for (auto& a:attachments) {
      a.samples=VK_SAMPLE_COUNT_1_BIT;
      a.loadOp=VK_ATTACHMENT_LOAD_OP_CLEAR;
      a.stencilLoadOp=VK_ATTACHMENT_LOAD_OP_DONT_CARE;
      a.stencilStoreOp=VK_ATTACHMENT_STORE_OP_DONT_CARE;
    }
    attachments[0].format=VK_FORMAT_R16G16B16A16_SFLOAT;
    attachments[0].storeOp=VK_ATTACHMENT_STORE_OP_STORE;
    attachments[0].finalLayout=VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    attachments[1].format=VK_FORMAT_D32_SFLOAT;
    attachments[1].storeOp=VK_ATTACHMENT_STORE_OP_STORE;
    attachments[1].finalLayout=VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    VkAttachmentReference color{0,VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL};
    VkAttachmentReference z{1,VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL};
    VkSubpassDescription sub{};
    sub.pipelineBindPoint=VK_PIPELINE_BIND_POINT_GRAPHICS;
    sub.colorAttachmentCount=1;sub.pColorAttachments=&color;sub.pDepthStencilAttachment=&z;
    VkSubpassDependency dependency{0,VK_SUBPASS_EXTERNAL,VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT|
      VK_PIPELINE_STAGE_EARLY_FRAGMENT_TESTS_BIT|VK_PIPELINE_STAGE_LATE_FRAGMENT_TESTS_BIT,
      VK_PIPELINE_STAGE_TRANSFER_BIT,VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT|VK_ACCESS_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT,VK_ACCESS_TRANSFER_READ_BIT,0};
    auto r=init<VkRenderPassCreateInfo>(VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO);
    r.attachmentCount=2;r.pAttachments=attachments;r.subpassCount=1;r.pSubpasses=&sub;
    r.dependencyCount=1;r.pDependencies=&dependency;
    check(vkCreateRenderPass(device,&r,nullptr,&pass),"mesh render pass");

    static constexpr uint32_t vertex[] =
#include "mesh.vert.spv.inc"
    ;
    static constexpr uint32_t fragment[] =
#include "mesh.frag.spv.inc"
    ;
    VkPipelineShaderStageCreateInfo stages[2]{};
    auto stage=[&](int i,VkShaderStageFlagBits type,const auto& code) {
      auto info=init<VkShaderModuleCreateInfo>(VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO);
      info.codeSize=sizeof(code);info.pCode=code;
      stages[i].sType=VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
      stages[i].stage=type;stages[i].pName="main";
      check(vkCreateShaderModule(device,&info,nullptr,&stages[i].module),"mesh shader");
    };
    VkVertexInputBindingDescription binding{0,sizeof(MeshVertex),VK_VERTEX_INPUT_RATE_VERTEX};
    VkVertexInputAttributeDescription attributes[]={
      {0,0,VK_FORMAT_R32G32B32_SFLOAT,offsetof(MeshVertex,position)},
      {1,0,VK_FORMAT_R32G32B32_SFLOAT,offsetof(MeshVertex,normal)},
      {2,0,VK_FORMAT_R32G32_SFLOAT,offsetof(MeshVertex,uv)},
      {3,0,VK_FORMAT_R32G32B32_SFLOAT,offsetof(MeshVertex,color)}};
    auto input=init<VkPipelineVertexInputStateCreateInfo>(VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO);
    input.vertexBindingDescriptionCount=1;input.pVertexBindingDescriptions=&binding;
    input.vertexAttributeDescriptionCount=4;input.pVertexAttributeDescriptions=attributes;
    auto assembly=init<VkPipelineInputAssemblyStateCreateInfo>(VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO);
    assembly.topology=VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST;
    auto viewport=init<VkPipelineViewportStateCreateInfo>(VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO);
    viewport.viewportCount=viewport.scissorCount=1;
    VkDynamicState states[]={VK_DYNAMIC_STATE_VIEWPORT,VK_DYNAMIC_STATE_SCISSOR};
    auto dynamic=init<VkPipelineDynamicStateCreateInfo>(VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO);
    dynamic.dynamicStateCount=2;dynamic.pDynamicStates=states;
    auto raster=init<VkPipelineRasterizationStateCreateInfo>(VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO);
    raster.lineWidth=1;raster.cullMode=VK_CULL_MODE_BACK_BIT;raster.frontFace=VK_FRONT_FACE_COUNTER_CLOCKWISE;
    auto ms=init<VkPipelineMultisampleStateCreateInfo>(VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO);
    ms.rasterizationSamples=VK_SAMPLE_COUNT_1_BIT;
    auto depthTest=init<VkPipelineDepthStencilStateCreateInfo>(VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO);
    depthTest.depthTestEnable=depthTest.depthWriteEnable=VK_TRUE;depthTest.depthCompareOp=VK_COMPARE_OP_GREATER;
    auto blend=init<VkPipelineColorBlendStateCreateInfo>(VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO);
    VkPipelineColorBlendAttachmentState output{};
    output.colorWriteMask=VK_COLOR_COMPONENT_R_BIT|VK_COLOR_COMPONENT_G_BIT|VK_COLOR_COMPONENT_B_BIT|VK_COLOR_COMPONENT_A_BIT;
    output.blendEnable=VK_TRUE;
    output.srcColorBlendFactor=VK_BLEND_FACTOR_SRC_ALPHA;
    output.srcAlphaBlendFactor=VK_BLEND_FACTOR_ONE;
    output.dstColorBlendFactor=output.dstAlphaBlendFactor=VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA;
    blend.attachmentCount=1;blend.pAttachments=&output;
    auto pipe=init<VkGraphicsPipelineCreateInfo>(VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO);
    pipe.stageCount=2;pipe.pStages=stages;pipe.pVertexInputState=&input;
    pipe.pInputAssemblyState=&assembly;pipe.pViewportState=&viewport;pipe.pRasterizationState=&raster;
    pipe.pMultisampleState=&ms;pipe.pDepthStencilState=&depthTest;pipe.pColorBlendState=&blend;
    pipe.pDynamicState=&dynamic;pipe.layout=layout;pipe.renderPass=pass;
    try {
      stage(0,VK_SHADER_STAGE_VERTEX_BIT,vertex);
      stage(1,VK_SHADER_STAGE_FRAGMENT_BIT,fragment);
      auto build=[&](VkPipeline& target) {
        check(vkCreateGraphicsPipelines(device,VK_NULL_HANDLE,1,&pipe,nullptr,&target),"geometry pipeline");
      };
      build(pipeline);
      raster.cullMode=VK_CULL_MODE_NONE;
      build(twoSided);
    } catch (...) {
      for (auto& shader:stages) vkDestroyShaderModule(device,shader.module,nullptr);
      throw;
    }
    for (auto& shader:stages) vkDestroyShaderModule(device,shader.module,nullptr);
  }

  void prepare(const View& v,const Volume& volume,bool hasAnnotations) {
    if (!pipeline) create();
    if (!framebuffer || extent.width!=v.width || extent.height!=v.height) {
      vkDestroyFramebuffer(device,framebuffer,nullptr);
      framebuffer={};
      extent={v.width,v.height};
      hits.create(extent,VK_FORMAT_R16G16B16A16_SFLOAT,VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT|VK_IMAGE_USAGE_TRANSFER_SRC_BIT,
                  VK_IMAGE_ASPECT_COLOR_BIT);
      depth.create(extent,VK_FORMAT_D32_SFLOAT,VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT|VK_IMAGE_USAGE_TRANSFER_SRC_BIT,VK_IMAGE_ASPECT_DEPTH_BIT);
      VkImageView views[]={hits.view,depth.view};
      auto f=init<VkFramebufferCreateInfo>(VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO);
      f.renderPass=pass;f.attachmentCount=2;f.pAttachments=views;
      f.width=v.width;f.height=v.height;f.layers=1;
      check(vkCreateFramebuffer(device,&f,nullptr,&framebuffer),"mesh framebuffer");
    }
    if (v.box) {
      auto size=volume.extent, border=volume.renderingBorder();
      for (int k=0;k<3;++k) size[k]*=1-2*border[k];
      if (size!=boxExtent) {
        auto geometry=boundingBoxGeometry(size);
        if (!geometry.indices.empty()) {
          if (!box) box=std::make_unique<Asset>(vk);
          upload(*box,geometry);
        }
        boxIndices=uint32_t(geometry.indices.size());
        boxExtent=size;
      }
    }
    annotationCount=0;
    if (hasAnnotations) {
      auto geometry=annotationGeometry(volume,v);
      surfacesBegin=geometry.surfaces;
      edgesBegin=geometry.edges;
      handlesBegin=geometry.handles;
      annotationCount=uint32_t(geometry.mesh.indices.size());
      if (annotationCount) {
        if (!annotations) annotations=std::make_unique<Asset>(vk);
        upload(*annotations,geometry.mesh,true);
      }
    }
    for (auto it=cache.begin();it!=cache.end();) {
      if (it->second->source.expired()) it=cache.erase(it);
      else ++it;
    }
    if (!v.hideMarkers) for (auto& m:v.meshes) if (m.visible && !cache.count(m.asset.get())) {
      auto a=std::make_unique<Asset>(vk);
      a->source=m.asset;
      upload(*a,*m.asset);
      cache.emplace(m.asset.get(),std::move(a));
    }
  }

  void draw(VkCommandBuffer cmd,const View& v,float longest,VkBuffer dst,uint32_t offset) {
    auto begin=init<VkRenderPassBeginInfo>(VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO);
    VkClearValue clear[2]{};
    begin.framebuffer=framebuffer;begin.renderPass=pass;begin.renderArea.extent=extent;
    begin.clearValueCount=2;begin.pClearValues=clear;
    vkCmdBeginRenderPass(cmd,&begin,VK_SUBPASS_CONTENTS_INLINE);
    vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_GRAPHICS,pipeline);
    VkViewport viewport{0,0,float(v.width),float(v.height),0,1};
    vkCmdSetViewport(cmd,0,1,&viewport);
    vkCmdSetScissor(cmd,0,1,&begin.renderArea);
    auto bind=[&](const Asset& a) {
      VkDeviceSize zero=0;
      vkCmdBindVertexBuffers(cmd,0,1,&a.vertices.buffer,&zero);
      vkCmdBindIndexBuffer(cmd,a.indices.buffer,0,VK_INDEX_TYPE_UINT32);
      vkCmdBindDescriptorSets(cmd,VK_PIPELINE_BIND_POINT_GRAPHICS,layout,0,1,&a.descriptor,0,nullptr);
    };
    if (!v.hideMarkers) for (auto& m:v.meshes) if (m.visible) {
      bind(*cache.at(m.asset.get()));
      Transform transform{v.rotation,m.rotation,m.translation,v.zoom,m.scale,1.f/longest,
        v.translation[0],v.translation[1],v.visibleHeight(),float(v.width)/v.height,
        View::cameraDistance,View::nearZ,View::farZ,v.parallel,m.asset->baseColor};
      vkCmdPushConstants(cmd,layout,VK_SHADER_STAGE_VERTEX_BIT,0,sizeof(transform),&transform);
      vkCmdDrawIndexed(cmd,uint32_t(m.asset->indices.size()),1,0,0,0);
    }
    if (v.box && boxIndices) {
      bind(*box);
      Transform transform{v.rotation,{0,0,0,1},{},v.zoom,{1,1,1},1,
        v.translation[0],v.translation[1],v.visibleHeight(),float(v.width)/v.height,
        View::cameraDistance,View::nearZ,View::farZ,v.parallel,{1,1,1},4};
      vkCmdPushConstants(cmd,layout,VK_SHADER_STAGE_VERTEX_BIT,0,sizeof(transform),&transform);
      vkCmdDrawIndexed(cmd,boxIndices,1,0,0,0);
    }
    if (annotationCount) {
      bind(*annotations);
      Transform transform{v.rotation,{0,0,0,1},{},v.zoom,{1,1,1},1,
        v.translation[0],v.translation[1],v.visibleHeight(),float(v.width)/v.height,
        View::cameraDistance,View::nearZ,View::farZ,v.parallel,{1,1,1},1,float(v.width),float(v.height)};
      auto drawRange=[&](VkPipeline state,uint32_t first,uint32_t end,uint32_t kind=1) {
        if (first==end) return;
        transform.kind=kind;
        vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_GRAPHICS,state);
        vkCmdPushConstants(cmd,layout,VK_SHADER_STAGE_VERTEX_BIT,0,sizeof(transform),&transform);
        vkCmdDrawIndexed(cmd,end-first,1,first,0,0);
      };
      drawRange(pipeline,0,surfacesBegin);
      drawRange(twoSided,surfacesBegin,edgesBegin,3);
      drawRange(pipeline,edgesBegin,handlesBegin);
      drawRange(twoSided,handlesBegin,annotationCount,2);
    }
    vkCmdEndRenderPass(cmd);
    VkBufferImageCopy copy{};
    copy.bufferOffset=VkDeviceSize(offset)*4;
    copy.imageSubresource={VK_IMAGE_ASPECT_COLOR_BIT,0,0,1};
    copy.imageExtent={v.width,v.height,1};
    vkCmdCopyImageToBuffer(cmd,hits.image,VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,dst,1,&copy);
    copy.bufferOffset+=VkDeviceSize(v.width)*v.height*8;
    copy.imageSubresource.aspectMask=VK_IMAGE_ASPECT_DEPTH_BIT;
    vkCmdCopyImageToBuffer(cmd,depth.image,VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,dst,1,&copy);
  }
};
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
