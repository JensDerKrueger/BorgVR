#include "Scene.h"
#include "EditedVolume.h"
#include "ServerRenderer.h"
#include <future>
#include "VulkanContext.h"

#include <stdexcept>
#include <algorithm>
#include <cmath>
#include <limits>
#include <utility>

#if defined(__APPLE__) && !defined(SERVER_MOLTENVK)

namespace server_renderer {
bool vulkanBuiltIn() noexcept { return false; }

struct VulkanContext::Native {};
VulkanContext::VulkanContext(std::optional<uint32_t>) {
  throw std::runtime_error("Vulkan unavailable: rebuild with MoltenVK enabled");
}
VulkanContext::~VulkanContext() = default;
void VulkanContext::open(Volume, uint32_t) { throw std::runtime_error("Vulkan unavailable"); }
void VulkanContext::closeVolume() {}
std::vector<uint8_t> VulkanContext::render(const View&, std::vector<Vec3>*) { throw std::runtime_error("Vulkan unavailable"); }
Preview VulkanContext::capture(const View&,uint32_t,bool,const Preview*,double*) {
  throw std::runtime_error("Vulkan unavailable");
}
double VulkanContext::difference(const Preview&,const Preview&) { throw std::runtime_error("Vulkan unavailable"); }
void VulkanContext::testOffscreen() { throw std::runtime_error("Vulkan unavailable"); }
} // namespace server_renderer

#else

#include <vulkan/vulkan.h>

#include <cstring>
#include <vector>

namespace server_renderer {
bool vulkanBuiltIn() noexcept { return true; }

namespace {

void check(VkResult result, const char* operation) {
  if (result != VK_SUCCESS)
    throw std::runtime_error(std::string(operation) + " failed (VkResult " + std::to_string(result) + ")");
}

template<class T> T init(VkStructureType type) {
  T value{};
  value.sType = type;
  return value;
}

std::string apiVersion(uint32_t version) {
  return std::to_string(VK_VERSION_MAJOR(version)) + "." +
         std::to_string(VK_VERSION_MINOR(version)) + "." + std::to_string(VK_VERSION_PATCH(version));
}

} // namespace

struct VulkanContext::Native {
  VkInstance instance{};
  VkPhysicalDevice gpu{};
  VkDevice device{};
  VkQueue queue{};
  uint32_t family = 0;
  bool graphics = false;
  bool discrete = false;
  bool storageWrites = false;
  bool astcLDR = false;
  VkPhysicalDeviceMemoryProperties memory{};

  ~Native() {
    imaging.reset();
    frame.reset();
    volume.reset();
    if (device) vkDestroyDevice(device, nullptr);
    if (instance) vkDestroyInstance(instance, nullptr);
  }

  void createInstance() {
    auto app = init<VkApplicationInfo>(VK_STRUCTURE_TYPE_APPLICATION_INFO);
    app.pApplicationName = "BorgVR Server";
    app.apiVersion = VK_API_VERSION_1_1;
    auto info = init<VkInstanceCreateInfo>(VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO);
    info.pApplicationInfo = &app;
    check(vkCreateInstance(&info, nullptr, &instance), "vkCreateInstance");
  }

  uint32_t select(std::optional<uint32_t> requested) {
    uint32_t count = 0;
    check(vkEnumeratePhysicalDevices(instance, &count, nullptr), "vkEnumeratePhysicalDevices");
    if (requested && *requested >= count)
      throw std::runtime_error("Vulkan device index out of range; device count: " + std::to_string(count));
    std::vector<VkPhysicalDevice> devices(count);
    check(vkEnumeratePhysicalDevices(instance, &count, devices.data()), "vkEnumeratePhysicalDevices");
    uint32_t selected = 0;
    int best = -1;
    for (uint32_t i = 0; i < count; ++i) {
      if (requested && i != *requested) continue;
      VkPhysicalDeviceProperties props{};
      vkGetPhysicalDeviceProperties(devices[i], &props);
      if (props.apiVersion < VK_API_VERSION_1_1) continue;
      if (!requested && props.deviceType == VK_PHYSICAL_DEVICE_TYPE_CPU) continue;
      const int rank = props.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU ? 1 : 0;
      if (rank <= best) continue;
      uint32_t n = 0;
      vkGetPhysicalDeviceQueueFamilyProperties(devices[i], &n, nullptr);
      std::vector<VkQueueFamilyProperties> families(n);
      vkGetPhysicalDeviceQueueFamilyProperties(devices[i], &n, families.data());
      for (uint32_t j = 0; j < n; ++j) {
        if (!(families[j].queueFlags & VK_QUEUE_COMPUTE_BIT)) continue;
        const bool canDraw=(families[j].queueFlags & VK_QUEUE_GRAPHICS_BIT)!=0;
        if (rank==best && !canDraw) continue;
        graphics=canDraw;
        gpu = devices[i];
        family = j;
        selected = i;
        best = rank;
        if (graphics) break;
      }
    }
    if (!gpu) throw std::runtime_error("No suitable Vulkan 1.1 compute device");
    return selected;
  }

  void createDevice() {
    const float priority = 1;
    auto queues = init<VkDeviceQueueCreateInfo>(VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO);
    queues.queueFamilyIndex = family;
    queues.queueCount = 1;
    queues.pQueuePriorities = &priority;
    auto info = init<VkDeviceCreateInfo>(VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO);
    VkPhysicalDeviceFeatures available{}, enabled{};
    vkGetPhysicalDeviceFeatures(gpu, &available);
    enabled.shaderStorageImageWriteWithoutFormat=available.shaderStorageImageWriteWithoutFormat;
    storageWrites=enabled.shaderStorageImageWriteWithoutFormat;
    enabled.textureCompressionASTC_LDR=available.textureCompressionASTC_LDR;
    astcLDR=enabled.textureCompressionASTC_LDR;
    info.pEnabledFeatures=&enabled;
    info.queueCreateInfoCount = 1;
    info.pQueueCreateInfos = &queues;
    // Portability implementations require this extension when advertised.
    uint32_t count = 0;
    check(vkEnumerateDeviceExtensionProperties(gpu, nullptr, &count, nullptr), "device extensions");
    std::vector<VkExtensionProperties> extensions(count);
    check(vkEnumerateDeviceExtensionProperties(gpu, nullptr, &count, extensions.data()), "device extensions");
    const char* portability = "VK_KHR_portability_subset";
    for (const auto& extension : extensions) {
      if (std::strcmp(extension.extensionName, portability) == 0) {
        info.enabledExtensionCount = 1;
        info.ppEnabledExtensionNames = &portability;
      }
    }
    check(vkCreateDevice(gpu, &info, nullptr, &device), "vkCreateDevice");
    vkGetDeviceQueue(device, family, 0, &queue);
    vkGetPhysicalDeviceMemoryProperties(gpu, &memory);
  }

  VkDeviceMemory allocate(VkMemoryRequirements requirements, VkMemoryPropertyFlags flags,
                          VkMemoryPropertyFlags preferred=0) const {
    // Prefer a CPU-cached mapping for staging and shared-memory readback.
    if (preferred) for (uint32_t i=0;i<memory.memoryTypeCount;++i) {
      if ((requirements.memoryTypeBits & (1u<<i)) &&
          (memory.memoryTypes[i].propertyFlags & (flags|preferred))==(flags|preferred)) {
        flags|=preferred;
        break;
      }
    }
    for (uint32_t i = 0; i < memory.memoryTypeCount; ++i) {
      if (!(requirements.memoryTypeBits & (1u << i))) continue;
      if ((memory.memoryTypes[i].propertyFlags & flags) != flags) continue;
      auto info = init<VkMemoryAllocateInfo>(VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO);
      info.allocationSize = requirements.size;
      info.memoryTypeIndex = i;
      VkDeviceMemory allocation{};
      check(vkAllocateMemory(device, &info, nullptr, &allocation), "vkAllocateMemory");
      return allocation;
    }
    throw std::runtime_error("No compatible Vulkan memory type");
  }

  struct MeshPass;
  struct Buffer;
  struct Commands;
  struct Texture;
  struct Frame;
  struct Imaging;
  std::unique_ptr<Imaging> imaging;
  Imaging& preview();
  std::unique_ptr<Texture> volume;
  std::unique_ptr<Frame> frame;
};

VulkanContext::VulkanContext(std::optional<uint32_t> requested) : native_(std::make_unique<Native>()) {
  native_->createInstance();
  index_ = native_->select(requested);
  native_->createDevice();
  VkPhysicalDeviceProperties props{};
  vkGetPhysicalDeviceProperties(native_->gpu, &props);
  native_->discrete = props.deviceType == VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU;
  name_ = props.deviceName;
  version_ = apiVersion(props.apiVersion);
}

VulkanContext::~VulkanContext() = default;

struct VulkanContext::Native::Buffer {
  const Native& vk;
  VkDevice device;
  VkBuffer buffer{};
  void* mapped = nullptr;
  VkDeviceMemory memory{};
  const bool local;
  explicit Buffer(const Native& context, bool deviceOnly=false)
    : vk(context), device(vk.device), local(deviceOnly) {}
  Buffer(const Buffer&)=delete;
  Buffer& operator=(const Buffer&)=delete;
  VkDeviceSize capacity{};
  ~Buffer() { release(); }
  void release() {
    if (mapped) vkUnmapMemory(device, memory);
    vkDestroyBuffer(device, buffer, nullptr);
    vkFreeMemory(device, memory, nullptr);
    mapped=nullptr; buffer={}; memory={}; capacity=0;
  }
  void allocate(VkDeviceSize bytes, VkBufferUsageFlags usage) {
    if (capacity>=bytes) return;
    release();
    VkMemoryRequirements req{};
    auto data = init<VkBufferCreateInfo>(VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO);
    data.size = bytes;
    data.usage = usage;
    check(vkCreateBuffer(device, &data, nullptr, &buffer), "vkCreateBuffer");
    vkGetBufferMemoryRequirements(device, buffer, &req);
    memory = local ? vk.allocate(req,VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT)
                   : vk.allocate(req,VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT,
                                 VK_MEMORY_PROPERTY_HOST_CACHED_BIT);
    check(vkBindBufferMemory(device, buffer, memory, 0), "vkBindBufferMemory");
    if (!local) check(vkMapMemory(device, memory, 0, bytes, 0, &mapped), "map host buffer");
    capacity=bytes;
  }
  void read(void* output, size_t bytes) const {
    std::memcpy(output, mapped, bytes);
  }
};

struct VulkanContext::Native::Commands {
  const Native& vk;
  VkDevice device;
  VkCommandPool commands{};
  VkCommandBuffer cmd{};
  explicit Commands(const Native& context) : vk(context), device(vk.device) {}
  VkFence complete{};
  ~Commands() {
    vkDestroyFence(device, complete, nullptr);
    vkDestroyCommandPool(device, commands, nullptr);
  }

  void create() {
    auto info = init<VkFenceCreateInfo>(VK_STRUCTURE_TYPE_FENCE_CREATE_INFO);
    check(vkCreateFence(device, &info, nullptr, &complete), "create completion fence");
    auto poolInfo = init<VkCommandPoolCreateInfo>(VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO);
    poolInfo.queueFamilyIndex = vk.family;
    check(vkCreateCommandPool(device, &poolInfo, nullptr, &commands), "vkCreateCommandPool");
    auto alloc = init<VkCommandBufferAllocateInfo>(VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO);
    alloc.commandPool = commands;
    alloc.commandBufferCount = 1;
    check(vkAllocateCommandBuffers(device, &alloc, &cmd), "vkAllocateCommandBuffers");
  }
  void begin() {
    if (!cmd) create();
    else check(vkResetCommandPool(device, commands, 0), "reset command pool");
    auto begin = init<VkCommandBufferBeginInfo>(VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO);
    begin.flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT;
    check(vkBeginCommandBuffer(cmd, &begin), "vkBeginCommandBuffer");
  }

  void submitAndWait() {
    check(vkEndCommandBuffer(cmd), "vkEndCommandBuffer");
    auto submit = init<VkSubmitInfo>(VK_STRUCTURE_TYPE_SUBMIT_INFO);
    submit.commandBufferCount = 1;
    submit.pCommandBuffers = &cmd;
    check(vkResetFences(device, 1, &complete), "reset completion fence");
    check(vkQueueSubmit(vk.queue, 1, &submit, complete), "vkQueueSubmit");
    check(vkWaitForFences(device, 1, &complete, VK_TRUE, UINT64_MAX), "wait for compute result");
  }
};

static constexpr uint8_t blueNoise[]={
#include "BlueNoise128.inc"
};
static_assert(sizeof(blueNoise)==128*128);

#include "MeshPass.inc"

struct VulkanContext::Native::Texture {
  const Native& vk;
  VkDevice device;
  VkImage image{};
  VkImageView view{};
  VkSampler sampler{};
  VkDeviceMemory memory{};
  Volume source;
  Edits edits;
  std::shared_ptr<const EditMask> editMask;
  Buffer staging, brush;
  Buffer upload{vk,true};
  Buffer compressed{vk,vk.discrete}, decodeStatus{vk};
  struct Packet { size_t bytes=0; uint32_t blocks=0; } packets[2];
  bool scatter=false;
  VkBuffer rawBuffer() const { return upload.buffer ? upload.buffer : staging.buffer; }
  bool gpuMask=false;
  uint32_t treeWords=0,bufferLimit=0;

  bool onGPU(uint32_t id) const {
    return gpuMask && id<source.levels.front().count &&
           editMask->overlaps(BrickLayout(source,id).region(source));
  }
  uint32_t columns{}, rows{}, layers{}, batch{}, hand{};
  uint32_t astc=0, budgetMiB=0;
  bool restoreCompressed=false;
  size_t pageBytes{}, pitch{};
  std::vector<uint32_t> resident; // global brick -> slot + 2; 0 = absent
  // Coalesce scattered slot replacements into adjacent 1 KiB staging ranges.
  static constexpr uint32_t pageChunk=256;
  std::vector<uint8_t> dirtyPages;
  void setPage(uint32_t* table,uint32_t id,uint32_t page) {
    if (vk.discrete && table[id]!=page) dirtyPages[id/pageChunk]=1;
    table[id]=page;
  }
  std::vector<uint32_t> owners;
  uint32_t divisions=1, components=1, maskStride=0;
  std::array<IntensityRange,4> visible{},previousRanges{};
  bool iso=false,previousIso=false;
  bool masks=false;
  uint32_t dirtyBegin=0,dirtyCount=0,used=0;
  size_t bank=0;
  std::vector<uint32_t> pending;
  std::future<void> ahead;

  void setEdits(const Edits& next) {
    if (ahead.valid()) ahead.get();
    pending.clear();
    if (edits==next) return;
    auto mask=materializeMask(source,next);
    for (auto& id:owners) if (id!=UINT32_MAX) {
      auto box=BrickLayout(source,id).region(source);
      if ((editMask && editMask->overlaps(box)) || (mask && mask->overlaps(box))) {
        resident[id]=0;
        id=UINT32_MAX;
      }
    }
    edits=next;
    editMask=std::move(mask);
    size_t treeSize=editMask?editMask->nodes.size()*sizeof(editMask->nodes.front()):0;
    auto bytes=treeSize+(pitch+16)*batch;
    // 16-bit RGB's synthesized alpha crosses a word boundary. Use the same
    // CPU materializer as exports for that case and oversized masks/pages.
    gpuMask=editMask && bytes<=bufferLimit && staging.capacity<=bufferLimit &&
            pitch<=65535*128*4 && batch<=65535 && !(source.channels==3 && source.stride()==2);
    if (gpuMask) {
      brush.allocate(bytes,VK_BUFFER_USAGE_STORAGE_BUFFER_BIT|VK_BUFFER_USAGE_TRANSFER_SRC_BIT);
      treeWords=uint32_t(treeSize/4);
      if (treeSize) std::memcpy(brush.mapped,editMask->nodes.data(),treeSize);
    }
  }
  void prepareMasks(bool enabled, bool bufferChanged) {
    bool reuse=masks && !bufferChanged && iso==previousIso;
    masks=enabled;
    dirtyCount=0;
    if (!masks) return;
    for (unsigned c=0;c<components;++c)
      reuse&=visible[c].low==previousRanges[c].low && visible[c].high==previousRanges[c].high;
    if (!reuse) {
      dirtyBegin=0;
      dirtyCount=used;
    }
    previousRanges=visible;
    previousIso=iso;
  }
  void finishMasks(PagingStats& stats, const uint32_t* partial) {
    if (!masks) return;
    for (uint32_t j=0;j<dirtyCount;++j) {
      auto slot=(dirtyBegin+j)%owners.size();
      if (owners[slot]!=UINT32_MAX && (partial[slot/32] & (1u<<(slot%32)))) ++stats.partialBricks;
    }
    dirtyCount=0;
  }

  bool worthOffloading(size_t blocks) const {
    // Independent blocks provide parallelism; bytes amortize staging and dispatch.
    // Shared memory GPUs do not save a PCIe transfer.
    return pageBytes >= 8192 && blocks >= (vk.discrete ? 128u : 192u) &&
           blocks*pageBytes >= (vk.discrete ? 2u : 4u)*1024*1024;
  }

  Packet pack(const std::vector<uint32_t>& ids,size_t start) {
    if (!compressed.buffer || editMask || !worthOffloading(ids.size())) return {};
    size_t bytes=8*ids.size();
    uint32_t blocks=0;
    std::vector<Volume::Block> pages;
    pages.reserve(ids.size());
    for (auto id:ids) {
      auto page=source.storedBlock(id);
      if (!page.data || !page.size || page.size>pageBytes) return {};
      bytes+=(page.size+3)&~size_t(3);
      blocks+=page.size<pageBytes;
      pages.push_back(page);
    }
    if (!worthOffloading(blocks) || bytes>pitch*ids.size()) return {};
    auto* out=static_cast<uint8_t*>(vk.discrete?staging.mapped:compressed.mapped)+start;
    auto* directory=reinterpret_cast<uint32_t*>(out);
    size_t cursor=8*ids.size();
    for (auto page:pages) {
      *directory++=uint32_t(cursor/4);
      *directory++=page.size==pageBytes?0:uint32_t(page.size);
      std::memcpy(out+cursor,page.data,page.size);
      cursor+=(page.size+3)&~size_t(3);
    }
    return {cursor,blocks};
  }

  // Read only immutable page sources concurrently. The GPU never accesses
  // the other staging bank until the associated future has completed.
  void decode(const std::vector<uint32_t>& ids,size_t start) {
    auto& packet=packets[start!=0];
    packet=pack(ids,start);
    if (packet.bytes) return;
    auto range=[&](size_t begin,size_t end) {
      BrickReader reader(source,editMask.get());
      for (size_t i=begin;i<end;++i) {
        auto dst=static_cast<uint8_t*>(staging.mapped)+start+pitch*i;
        if (astc) source.readASTC(ids[i],dst,pageBytes);
        else if (onGPU(ids[i])) source.readBrick(ids[i],dst,pageBytes);
        else reader.read(ids[i],dst);
      }
    };
    const size_t tasks=std::min({size_t(4),ids.size(),1+ids.size()*pitch/(1u<<20)});
    std::vector<std::future<void>> workers;
    for (size_t i=1;i<tasks;++i)
      workers.push_back(std::async(std::launch::async,range,i*ids.size()/tasks,(i+1)*ids.size()/tasks));
    range(0,ids.size()/tasks);
    for (auto& worker:workers) worker.get();
  }

  explicit Texture(const Native& context) : vk(context), device(vk.device), staging(vk), brush(vk) {}
  ~Texture() {
    vkDestroySampler(device, sampler, nullptr);
    vkDestroyImageView(device, view, nullptr);
    vkDestroyImage(device, image, nullptr);
    vkFreeMemory(device, memory, nullptr);
  }

  void create(Volume volume, uint32_t cacheMiB, bool allowASTC=true) {
    source = std::move(volume);
    budgetMiB=cacheMiB;
    const auto side = source.side;
    pageBytes = size_t(side)*side*side*source.bytesPerVoxel;
    VkImageFormatProperties compressedLimits{};
    const VkFormat astcFormat=source.astcBlock==4?VK_FORMAT_ASTC_4x4_UNORM_BLOCK:VK_FORMAT_ASTC_8x8_UNORM_BLOCK;
    if (allowASTC && vk.astcLDR && source.readASTC && (source.astcBlock==4 || source.astcBlock==8)
        && side%source.astcBlock==0 && source.color && source.stride()==1) {
      VkFormatProperties features{};
      vkGetPhysicalDeviceFormatProperties(vk.gpu,astcFormat,&features);
      // 2D ASTC support alone is insufficient for a trilinearly filtered atlas.
      if ((features.optimalTilingFeatures&VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT) &&
          vkGetPhysicalDeviceImageFormatProperties(vk.gpu,astcFormat,VK_IMAGE_TYPE_3D,
            VK_IMAGE_TILING_OPTIMAL,VK_IMAGE_USAGE_SAMPLED_BIT|VK_IMAGE_USAGE_TRANSFER_DST_BIT,
            0,&compressedLimits)==VK_SUCCESS &&
          std::min({compressedLimits.maxExtent.width,compressedLimits.maxExtent.height,
                    compressedLimits.maxExtent.depth})>=side) {
        astc=source.astcBlock;
        pageBytes=size_t(side/astc)*(side/astc)*side*16;
      }
    }
    // Buffer-image offsets must be four-byte aligned, even for odd brick sizes.
    pitch = (pageBytes + 3) & ~size_t(3);
    VkPhysicalDeviceProperties props{};
    vkGetPhysicalDeviceProperties(vk.gpu, &props);
    bufferLimit=props.limits.maxStorageBufferRange;
    const uint32_t axis = (astc?std::min({compressedLimits.maxExtent.width,compressedLimits.maxExtent.height,
                                         compressedLimits.maxExtent.depth}):props.limits.maxImageDimension3D)/side;
    const auto limit = std::min<uint64_t>({(uint64_t(cacheMiB) << 20) / pageBytes,
                                          source.maxima.size(), uint64_t(axis)*axis*axis});
    if (!limit) throw std::runtime_error("brick does not fit the GPU cache");
    columns = std::min(axis, uint32_t(std::ceil(std::cbrt(double(limit)))));
    rows = std::min(std::min(axis, uint32_t(limit/columns)), uint32_t(std::ceil(std::sqrt(double(limit)/columns))));
    layers = std::min(axis, uint32_t(limit / (columns*rows)));
    owners.assign(columns*rows*layers, UINT32_MAX);
    resident.resize(source.maxima.size());
    if (vk.discrete) dirtyPages.resize((resident.size()+pageChunk-1)/pageChunk);
    if (source.border && side>16 && side-2*source.border>=4 && (!source.color || source.channels>=3)) {
      divisions=4;
      components=source.color?1:source.channels;
      maskStride=3; // Classification and 64 occupancy bits, see raycast.comp.
    }
    batch = uint32_t(std::min(owners.size(), std::max<size_t>(1, (32u << 20)/pitch)));
    const auto stagingBytes=pitch*batch*(owners.size()<source.maxima.size() || batch<owners.size()?2:1);
    auto target = init<VkImageCreateInfo>(VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO);
    target.imageType = VK_IMAGE_TYPE_3D;
    const bool byte = source.stride()==1;
    if (astc) target.format=astcFormat;
    else if (source.stride()==4) target.format=VK_FORMAT_R8G8B8A8_UNORM;
    else if (source.channels==1) target.format = byte ? VK_FORMAT_R8_UNORM : VK_FORMAT_R16_UNORM;
    else if (source.channels==2) target.format = byte ? VK_FORMAT_R8G8_UNORM : VK_FORMAT_R16G16_UNORM;
    else target.format = byte ? VK_FORMAT_R8G8B8A8_UNORM : VK_FORMAT_R16G16B16A16_UNORM;
    target.extent = {columns*side, rows*side, layers*side};
    target.mipLevels = target.arrayLayers = 1;
    target.samples = VK_SAMPLE_COUNT_1_BIT;
    target.usage = VK_IMAGE_USAGE_SAMPLED_BIT | VK_IMAGE_USAGE_TRANSFER_DST_BIT;
    VkFormatProperties format{};
    vkGetPhysicalDeviceFormatProperties(vk.gpu, target.format, &format);
    if (!(format.optimalTilingFeatures & VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT))
      throw std::runtime_error("device cannot filter this volume format");
    // Not every sampled 3D format or atlas extent also supports storage writes.
    const auto& limits=props.limits;
    VkImageFormatProperties writable{};
    scatter=!astc && vk.storageWrites && (format.optimalTilingFeatures & VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT) &&
      stagingBytes<=bufferLimit && batch<=limits.maxComputeWorkGroupCount[1] &&
      (uint64_t(side)*side*side+127)/128<=limits.maxComputeWorkGroupCount[0] &&
      vkGetPhysicalDeviceImageFormatProperties(vk.gpu,target.format,target.imageType,target.tiling,
        target.usage|VK_IMAGE_USAGE_STORAGE_BIT,target.flags,&writable)==VK_SUCCESS &&
      target.extent.width<=writable.maxExtent.width && target.extent.height<=writable.maxExtent.height &&
      target.extent.depth<=writable.maxExtent.depth;
    if (scatter) {
      target.usage|=VK_IMAGE_USAGE_STORAGE_BIT;
      if (vk.discrete) upload.allocate(pitch*batch,VK_BUFFER_USAGE_TRANSFER_DST_BIT|VK_BUFFER_USAGE_STORAGE_BUFFER_BIT);
      if (source.storedBlock && worthOffloading(batch) && batch<=limits.maxComputeWorkGroupCount[0] &&
          limits.maxPerStageDescriptorStorageBuffers>=5 && limits.maxDescriptorSetStorageBuffers>=5) {
        compressed.allocate(vk.discrete?pitch*batch:stagingBytes,
                            VK_BUFFER_USAGE_TRANSFER_DST_BIT|VK_BUFFER_USAGE_STORAGE_BUFFER_BIT);
        decodeStatus.allocate(4,VK_BUFFER_USAGE_STORAGE_BUFFER_BIT);
        *static_cast<uint32_t*>(decodeStatus.mapped)=0;
      }
    }
    staging.allocate(stagingBytes,VK_BUFFER_USAGE_TRANSFER_SRC_BIT|VK_BUFFER_USAGE_STORAGE_BUFFER_BIT|
                     VK_BUFFER_USAGE_TRANSFER_DST_BIT);
    check(vkCreateImage(device, &target, nullptr, &image), "volume image");
    VkMemoryRequirements req{};
    vkGetImageMemoryRequirements(device, image, &req);
    memory = vk.allocate(req, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    check(vkBindImageMemory(device, image, memory, 0), "bind volume memory");
    auto v = init<VkImageViewCreateInfo>(VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO);
    v.image = image;
    v.viewType = VK_IMAGE_VIEW_TYPE_3D;
    v.format = target.format;
    v.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
    check(vkCreateImageView(device, &v, nullptr, &view), "volume image view");
    auto s = init<VkSamplerCreateInfo>(VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO);
    s.minFilter = s.magFilter = VK_FILTER_LINEAR;
    s.addressModeU = s.addressModeV = s.addressModeW = VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE;
    check(vkCreateSampler(device, &s, nullptr, &sampler), "volume sampler");

    Commands commands(vk);
    commands.begin();
    auto transition = barrier(VK_IMAGE_LAYOUT_UNDEFINED, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                              0, VK_ACCESS_SHADER_READ_BIT);
    vkCmdPipelineBarrier(commands.cmd, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                         0, 0, nullptr, 0, nullptr, 1, &transition);
    commands.submitAndWait();
  }

  VkImageMemoryBarrier barrier(VkImageLayout oldLayout, VkImageLayout layout,
                               VkAccessFlags src, VkAccessFlags dst) const {
    auto t = init<VkImageMemoryBarrier>(VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER);
    t.srcQueueFamilyIndex = t.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    t.image = image;
    t.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
    t.oldLayout = oldLayout;
    t.newLayout = layout;
    t.srcAccessMask = src;
    t.dstAccessMask = dst;
    return t;
  }

  // Called only after the previous submission has completed. Never evict
  // a slot uploaded in this batch before its requesting rays can resume.
  template<class Pass>
  bool pageIn(uint32_t* table, PagingStats& stats, Pass& frame) {
    auto* bits = table + resident.size();
    const uint32_t words = uint32_t((resident.size()+31)/32);
    std::vector<uint32_t> ids;
    if (ahead.valid()) {
      ahead.get();
      ids.swap(pending);
      bank=bank?0:batch*pitch;
    }
    // A deferred request remains set until its ray can resume. Remove
    // prefetched IDs before collecting another batch from the bitmap.
    for (auto id:ids) bits[id/32]&=~(1u<<(id%32));
    bool ready=!ids.empty();
    // Rays need both pages at once. Reserve pairs before filling the usual
    // FIFO batch, keeping resident partners out of the overwrite interval.
    size_t limit=batch;
    if (frame.blendLOD && owners.size()<resident.size() && !ready) {
      for (uint32_t i=0;i<frame.pairSlots && ids.size()<limit;++i) {
        const auto* pair=table+frame.settings-3-2*i;
        if (!pair[0]) continue;
        const uint32_t a=pair[0]-1, b=pair[1]-1;
        if (a>=resident.size() || b>=resident.size()) throw std::runtime_error("invalid LOD pair");
        const auto partner=std::max(table[a],table[b]);
        if (partner>=2) {
          size_t slot=partner-2;
          if (ids.empty() && slot==hand) hand=(hand+1)%owners.size();
          size_t distance=(slot+owners.size()-hand)%owners.size();
          if (distance<=ids.size()) continue;
          limit=std::min(limit,distance);
        }
        for (auto id:{a,b}) {
          auto bit=1u<<(id%32);
          if ((bits[id/32]&bit) && ids.size()<limit) {
            ids.push_back(id);
            bits[id/32]&=~bit;
          }
        }
      }
    }
    const bool paired=!ready && !ids.empty();
    for (uint32_t i=0;i<words && pending.size()<batch && (!paired || ids.size()<limit);++i) {
      if (!bits[i]) continue;
      for (uint32_t j=0;j<32 && pending.size()<batch;++j) {
        if (!(bits[i]&(1u<<j))) continue;
        auto id=i*32+j;
        if (id>=resident.size() || table[id]) throw std::runtime_error("invalid GPU brick request");
        if (!ready && ids.size()<batch) ids.push_back(id);
        else pending.push_back(id);
        if (paired && ids.size()==limit) break;
      }
    }
    if (ids.empty()) return false;
    std::fill_n(bits,words,0);
    if (!ready) decode(ids,bank);
    if (!pending.empty()) {
      auto start=bank?0:batch*pitch;
      ahead=std::async(std::launch::async,[this,start]{decode(pending,start);});
    }
    // Consecutive slots (including ring wrap) need no per-brick descriptors.
    const size_t start=upload.buffer?0:bank;
    std::vector<VkBufferImageCopy> copies,painted;
    std::vector<VkBufferCopy> patches;
    if (!scatter) copies.reserve(ids.size());
    dirtyBegin=hand;
    dirtyCount=uint32_t(ids.size());
    used=uint32_t(std::min<size_t>(owners.size(),used+ids.size()));
    for (size_t i=0;(!scatter || gpuMask) && i<ids.size();++i) {
      const auto offset=start+pitch*i;
      auto src=offset;
      const bool edited=onGPU(ids[i]);
      if (edited) {
        auto origin=BrickLayout(source,ids[i]).origin;
        const auto index=scatter?patches.size():painted.size();
        auto job=static_cast<uint32_t*>(brush.mapped)+treeWords+4*index;
        for (int j=0;j<3;++j) job[j]=uint32_t(origin[j]);
        job[3]=uint32_t(offset/4);
        src=4*treeWords+16*batch+pitch*index;
        if (scatter) patches.push_back({src,offset,pitch});
      }
      if (scatter) continue;
      const uint32_t slot = uint32_t((hand+i) % owners.size());
      VkBufferImageCopy copy{};
      copy.bufferOffset = src;
      copy.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
      copy.imageExtent = {source.side, source.side, source.side};
      copy.imageOffset = {int32_t(slot%columns*source.side), int32_t(slot/columns%rows*source.side),
                          int32_t(slot/(columns*rows)*source.side)};
      (edited?painted:copies).push_back(copy);
    }

    // The following dispatch consumes these uploads in the same submission.
    auto& commands=frame.work;
    commands.begin();
    const auto cmd=commands.cmd;
    auto transferred=[&] {
      auto ready=init<VkMemoryBarrier>(VK_STRUCTURE_TYPE_MEMORY_BARRIER);
      ready.srcAccessMask=VK_ACCESS_TRANSFER_WRITE_BIT;
      ready.dstAccessMask=VK_ACCESS_SHADER_READ_BIT;
      vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                           0,1,&ready,0,nullptr,0,nullptr);
    };
    const auto packet=packets[bank!=0];
    if (upload.buffer) {
      VkBufferCopy linear{bank,0,packet.bytes?packet.bytes:pitch*ids.size()};
      vkCmdCopyBuffer(cmd,staging.buffer,packet.bytes?compressed.buffer:upload.buffer,1,&linear);
      transferred();
    }
    if (packet.bytes) {
      frame.decodeBlocks(cmd,uint32_t(ids.size()),uint32_t(start/4));
      stats.gpuLz4Bricks+=packet.blocks;
    }
    if (!patches.empty()) {
      frame.applyBrush(cmd,uint32_t(patches.size()));
      vkCmdCopyBuffer(cmd,brush.buffer,rawBuffer(),uint32_t(patches.size()),patches.data());
      transferred();
    }
    if (!painted.empty()) frame.applyBrush(cmd,uint32_t(painted.size()));
    const auto stage=scatter?VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT:VK_PIPELINE_STAGE_TRANSFER_BIT;
    auto write = barrier(VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
                         scatter?VK_IMAGE_LAYOUT_GENERAL:VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,
                         VK_ACCESS_SHADER_READ_BIT,scatter?VK_ACCESS_SHADER_WRITE_BIT:VK_ACCESS_TRANSFER_WRITE_BIT);
    vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,stage,0,0,nullptr,0,nullptr,1,&write);
    if (scatter) frame.uploadBricks(cmd,uint32_t(ids.size()),uint32_t(start/4));
    if (!copies.empty()) vkCmdCopyBufferToImage(cmd,staging.buffer,image,write.newLayout,
                                                 uint32_t(copies.size()),copies.data());
    if (!painted.empty()) vkCmdCopyBufferToImage(cmd,brush.buffer,image,write.newLayout,
                                                  uint32_t(painted.size()),painted.data());
    auto read = barrier(write.newLayout, write.oldLayout, write.dstAccessMask, write.srcAccessMask);
    vkCmdPipelineBarrier(cmd,stage,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                         0, 0, nullptr, 0, nullptr, 1, &read);
    for (size_t i=0;i<ids.size();++i) {
      auto id=ids[i];
      const auto old = owners[hand];
      if (old != UINT32_MAX) {
        ++stats.evictions;
        resident[old] = 0;
        if (table[old] >= 2) setPage(table,old,0);
      }
      owners[hand] = id;
      resident[id] = hand + 2;
      setPage(table,id,resident[id]);
      hand = (hand+1) % owners.size();
    }
    stats.uploads += ids.size();
    stats.uploadedBytes += ids.size()*pageBytes;
    return true;
  }
};

struct RayParameters {
  std::array<float, 3> extent;
  float threshold;
  std::array<float, 4> rotation;
  float zoom;
  uint32_t accumulator, brickMask, count;
  uint32_t width, height, depth, imageDimensions;
  Vec3 low;
  uint32_t transferOffset;
  Vec3 high;
  uint32_t settings;
  float tx, ty, perspective;
  uint32_t flags;
};
static_assert(sizeof(RayParameters) == 112, "raycast.comp push constant layout");

// Integral opacity mask in the same 256 x 256 domain as Metal's TransferVisibility2D.
struct TransferVisibility {
  std::vector<uint32_t> sums;
  double scale=0;
  void build(const std::vector<uint32_t>& lut,double maximum,float epsilon) {
    sums.assign(257*257,0);
    scale=255./maximum;
    for (unsigned y=0;y<256;++y) {
      unsigned row=0;
      for (unsigned x=0;x<256;++x) {
        auto alpha=lut[y*256+x]>>24;
        row+=alpha && alpha/255.f>=epsilon;
        unsigned p=(y+1)*257+x+1;
        sums[p]=sums[p-257]+row;
      }
    }
  }
  bool intersects(IntensityRange range,const uint8_t* gradient) const {
    // One texel on either side covers the linear sampler's footprint.
    auto left=unsigned(std::clamp(std::floor(range.low*scale)-1,0.,256.));
    auto right=unsigned(std::min(256.,std::ceil(range.high*scale)+2));
    if (left>=right) return true;
    unsigned top=257*std::max(0,int(gradient[0])-1);
    unsigned bottom=257*std::min(256,int(gradient[1])+2);
    return sums[bottom+right]+sums[top+left]!=sums[bottom+left]+sums[top+right];
  }
};

struct VulkanContext::Native::Frame {
  static constexpr uint32_t side = 16;
  static constexpr VkDeviceSize slots = side * sizeof(uint32_t);
  const Native& vk;
  VkDevice device;
  uint32_t width, height;
  const View* camera;
  Buffer readback, paging, deviceImage{vk,true}, devicePages{vk,true};
  VkBuffer imageBuffer() const { return camera && vk.discrete ? deviceImage.buffer : readback.buffer; }
  VkBuffer pageBuffer() const { return vk.discrete ? devicePages.buffer : paging.buffer; }
  Commands work;
  bool picking=false, blendLOD=false;
  // Page table and requests use global brick IDs; each ray may visit several LODs.
  uint32_t brickCount = 0, transferOffset = 0;
  std::unique_ptr<MeshPass> meshPass;
  uint32_t meshOffset=0;
  static constexpr uint32_t levelOffset = 41; // raycast.comp: four words per level after 1D TF bounds
  uint32_t partialSlots=0, maskOffset=0, cursors=0;
  static constexpr uint32_t pairSlots=256; // Hash slots in raycast.comp.
  uint32_t lookupBegin=0, lookupEnd=0;
  bool lookupDirty=true;
  uint32_t settings = 0, accumulator = 0;
  uint32_t mode = 0;
  VkImage image{};
  VkImageView view{};
  VkDeviceMemory imageMemory{};
  VkShaderModule shader{};
  VkPipelineLayout layout{};
  static constexpr uint32_t diagnosticMode=6;
  VkPipeline pipeline{}, brushPipeline{}, uploadPipeline{}, lz4Pipeline{}, classification{}, pipelines[6*4*2*2+1]{};
  VkDescriptorSetLayout bindings{};
  VkDescriptorPool pool{};
  VkDescriptorSet descriptors{};

  explicit Frame(const Native& context, const View* camera = nullptr)
    : vk(context), device(vk.device), width(camera ? camera->width : side),
      height(camera ? camera->height : side), camera(camera), readback(vk), paging(vk), work(vk) {}
  ~Frame() {
    vkDestroyDescriptorPool(device, pool, nullptr);
    vkDestroyPipeline(device, classification, nullptr);
    vkDestroyPipeline(device, brushPipeline, nullptr);
    vkDestroyPipeline(device, uploadPipeline, nullptr);
    vkDestroyPipeline(device, lz4Pipeline, nullptr);
    for (auto handle:pipelines) vkDestroyPipeline(device, handle, nullptr);
    vkDestroyPipelineLayout(device, layout, nullptr);
    vkDestroyDescriptorSetLayout(device, bindings, nullptr);
    vkDestroyShaderModule(device, shader, nullptr);
    vkDestroyImageView(device, view, nullptr);
    vkDestroyImage(device, image, nullptr);
    vkFreeMemory(device, imageMemory, nullptr);
  }

  void resources() {
    // The final image is consumed by the CPU only. Write RGBA directly into a
    // coherent linear buffer; no partial storage-image updates across passes.
    if (camera) {
      width=camera->width; height=camera->height;
      accumulator=0;
      const size_t bytes=size_t(width)*height*(picking?16:4);
      VkPhysicalDeviceProperties props{};
      vkGetPhysicalDeviceProperties(vk.gpu, &props);
      if (bytes>props.limits.maxStorageBufferRange)
        throw std::runtime_error("image exceeds Vulkan storage buffer range");
      if (vk.discrete) deviceImage.allocate(bytes,VK_BUFFER_USAGE_STORAGE_BUFFER_BIT|VK_BUFFER_USAGE_TRANSFER_SRC_BIT);
      else readback.allocate(bytes,VK_BUFFER_USAGE_STORAGE_BUFFER_BIT);
      return;
    }
    auto target = init<VkImageCreateInfo>(VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO);
    target.imageType = VK_IMAGE_TYPE_2D;
    target.format = VK_FORMAT_R8G8B8A8_UNORM;
    target.extent = {width, height, 1};
    target.mipLevels = target.arrayLayers = 1;
    target.samples = VK_SAMPLE_COUNT_1_BIT;
    target.usage = VK_IMAGE_USAGE_STORAGE_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
    check(vkCreateImage(device, &target, nullptr, &image), "vkCreateImage");
    VkMemoryRequirements req{};
    vkGetImageMemoryRequirements(device, image, &req);
    imageMemory = vk.allocate(req, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT);
    check(vkBindImageMemory(device, image, imageMemory, 0), "vkBindImageMemory");
    auto v = init<VkImageViewCreateInfo>(VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO);
    v.image = image;
    v.viewType = VK_IMAGE_VIEW_TYPE_2D;
    v.format = target.format;
    v.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
    check(vkCreateImageView(device, &v, nullptr, &view), "vkCreateImageView");

    readback.allocate(slots + size_t(width)*height*4,
                      VK_BUFFER_USAGE_STORAGE_BUFFER_BIT | VK_BUFFER_USAGE_TRANSFER_DST_BIT);
  }

  void preparePaging(PagingStats& stats) {
    auto& atlas = *vk.volume;
    if (camera->lod && *camera->lod >= atlas.source.levels.size())
      throw std::runtime_error("bricklod outside dataset hierarchy");
    stats.capacity = uint32_t(atlas.owners.size());
    stats.atlasASTCBlock=atlas.astc;
    brickCount = uint32_t(atlas.resident.size());
    atlas.setEdits(*camera);
    const auto& src = atlas.source;
    mode = src.color ? 5u : uint32_t(camera->mode);
    const bool transfer = mode!=2 && mode!=5, twoD = mode==3 || mode==4;
    const auto& maps = twoD ? camera->tf2d : camera->tf;
    std::vector<uint32_t> fallback;
    // Page table | feedback | settings & levels | masks | noise & LUTs | cursors | ray state | meshes.
    // Mask addresses stay fixed across resizes and TF changes. Only feedback crosses back per pass.
    const bool skip=camera->subbrickSkipping && atlas.maskStride;
    partialSlots = brickCount + (brickCount+31)/32;
    // Keep offsets stable when switching pipelines for the same atlas.
    const uint32_t pairWords=stats.capacity<brickCount ? 2*pairSlots : 0;
    settings = partialSlots + (skip ? (stats.capacity+31)/32 : 0) + pairWords + 1;
    transferOffset = settings + levelOffset + 4*uint32_t(src.levels.size());
    maskOffset=transferOffset;
    if (skip) transferOffset+=stats.capacity*atlas.maskStride;
    if (lookupBegin!=transferOffset) lookupDirty=true;
    lookupBegin=transferOffset;
    const bool useNoise=camera->sampleJitter==SampleJitter::BlueNoise;
    constexpr uint32_t noiseWords=sizeof(blueNoise)/sizeof(uint32_t);
    if (useNoise) transferOffset+=noiseWords;
    uint32_t end = transferOffset;
    if (transfer) for (unsigned c=0;c<src.channels;++c) {
      if (maps[c].empty() && fallback.empty()) fallback=defaultTransfer(twoD);
      auto size=maps[c].empty()?fallback.size():maps[c].size();
      if (size<1 || size>65536 || (twoD && size!=65536))
        throw std::runtime_error("invalid transfer function resolution");
      end+=uint32_t(size);
    }
    if (lookupEnd!=end) lookupDirty=true;
    lookupEnd=end;
    const auto pixels=width*height;
    cursors=end;
    end+=pixels;
    if (mode!=2 && !camera->bricks) { accumulator=end; end+=(picking?6:4)*pixels; }
    meshOffset=0;
    bool annotations=(!camera->hideMarkers && !camera->markers.empty()) ||
                     (!camera->hideMeasurements && !camera->measurements.empty());
    bool meshes=!camera->hideMarkers && std::any_of(camera->meshes.begin(),camera->meshes.end(),
                                                   [](const MeshInstance& m){return m.visible;});
    if (camera->box || annotations || meshes) {
      meshOffset=(end+1u)&~1u;
      end=meshOffset+3*pixels; // RGBA16F followed by D32
      if (!meshPass) meshPass=std::make_unique<MeshPass>(vk);
      meshPass->prepare(*camera,src,annotations);
    } else if (camera->meshes.empty() && camera->markers.empty() && camera->measurements.empty()) meshPass.reset();
    const auto bytes = size_t(end)*sizeof(uint32_t);
    VkPhysicalDeviceProperties props{};
    vkGetPhysicalDeviceProperties(vk.gpu, &props);
    if (bytes > props.limits.maxStorageBufferRange )
      throw std::runtime_error("frame exceeds Vulkan storage buffer range; reduce rendersize");
    const auto usage=VK_BUFFER_USAGE_STORAGE_BUFFER_BIT|VK_BUFFER_USAGE_TRANSFER_DST_BIT;
    const bool bufferChanged=bytes>(vk.discrete ? devicePages.capacity : paging.capacity);
    if (bufferChanged) lookupDirty=true;
    if (vk.discrete) {
      const bool newTable=paging.capacity<size_t(cursors)*4;
      if (newTable) lookupDirty=true;
      devicePages.allocate(bytes,usage|VK_BUFFER_USAGE_TRANSFER_SRC_BIT);
      paging.allocate(size_t(cursors)*4,VK_BUFFER_USAGE_TRANSFER_SRC_BIT|VK_BUFFER_USAGE_TRANSFER_DST_BIT);
      if (newTable) std::memset(paging.mapped,0,size_t(brickCount)*4);
      if (newTable || bufferChanged) std::fill(atlas.dirtyPages.begin(),atlas.dirtyPages.end(),1);
    } else paging.allocate(bytes,usage);
    auto* table = static_cast<uint32_t*>(paging.mapped);
    std::fill_n(table+settings,levelOffset,0u);
    if (!vk.discrete) std::fill_n(table+cursors,pixels,0u);
    auto* config=table+settings;
    if (useNoise) {
      if (!lookupDirty && std::memcmp(table+lookupBegin,blueNoise,sizeof(blueNoise))) lookupDirty=true;
      if (lookupDirty) std::memcpy(table+lookupBegin,blueNoise,sizeof(blueNoise));
    }
    Vec4 bias=src.maximaByChannel;
    bias[0]=src.normalizedMaximum;
    for (auto& f:bias) f=1/std::max(f,1e-10f);
    std::memcpy(config,bias.data(),16);
    static_assert(sizeof(Lighting)==48);
    std::memcpy(config+4,&camera->light,48);
    const auto& base=src.levels.front();
    const float voxelSize=std::max({src.extent[0]/base.width, src.extent[1]/base.height,
                                   src.extent[2]/base.depth});
    // Metal folds the aspect and vertical FOV into its width-based LOD factor.
    const float pixelAngle=camera->visibleHeight()/View::cameraDistance;
    const float projection[] = {View::cameraDistance/camera->zoom,
      pixelAngle*camera->screenSpaceError/(height*voxelSize),
      (View::nearZ-View::cameraDistance)/camera->zoom, (View::farZ-View::cameraDistance)/camera->zoom};
    std::memcpy(config+21,projection,sizeof(projection));
    blendLOD=stats.capacity>=2 && camera->needsLODBlend(src,projection[1]);
    config[25]=camera->lod.value_or(UINT32_MAX);
    config[26]=uint32_t(src.levels.size()-1);
    // Word 27 accumulates the LODs actually traversed, including empty bricks.
    std::memcpy(config+28,&camera->oversampling,4);
    config[29]=maskOffset;
    config[31]=meshOffset;
    config[32]=cursors;
    auto* levels=config+levelOffset;
    for (const auto& level:src.levels) {
      *levels++=level.width; *levels++=level.height; *levels++=level.depth; *levels++=level.first;
    }
    uint32_t offset=transferOffset;
    const double full=src.fullRange();
    atlas.iso=mode==2;
    const auto threshold=uint32_t(std::clamp(std::floor(camera->iso*src.normalizedMaximum*full),0.,full));
    atlas.visible.fill({atlas.iso?threshold:0,UINT32_MAX});
    if (src.color) atlas.visible[0].low=std::max(1u,uint32_t(std::ceil(camera->epsilon*full)));
    const auto channels=src.color?1u:src.channels;
    const bool bounds=src.brickRanges.size()==size_t(brickCount)*channels;
    const bool gradients=twoD && bounds && src.gradientBounds.size()==2*src.brickRanges.size();
    std::array<TransferVisibility,4> visibility;
    if (transfer) for (unsigned c=0;c<src.channels;++c) {
      const auto& data=maps[c].empty()?fallback:maps[c];
      config[17+c]=uint32_t(data.size());
      if (!lookupDirty && !std::equal(data.begin(),data.end(),table+offset)) lookupDirty=true;
      if (lookupDirty) std::copy(data.begin(),data.end(),table+offset);
      offset+=uint32_t(data.size());
      // Bound the nontransparent support along intensity, conservatively
      // projecting every gradient row for 2D transfer functions.
      unsigned width=twoD?256:unsigned(data.size()), first=width,last=0;
      unsigned firstSample=width,lastSample=0;
      for (unsigned i=0;i<data.size();++i) if (data[i]>>24) {
        if (!twoD) {
          firstSample=std::min(firstSample,i);
          lastSample=i;
        }
        if ((data[i]>>24)/255.f<camera->epsilon) continue;
        first=std::min(first,i%width);
        last=std::max(last,i%width);
      }
      if (!twoD) {
        // Preserve weak samples regardless of brick epsilon, linear filtering and clamp-to-edge.
        float low=1.f,high=0.f;
        if (firstSample<width) {
          low=(firstSample-1.f)/width;
          high=lastSample==width-1 ? std::numeric_limits<float>::max() : (lastSample+2.f)/width;
        }
        std::memcpy(config+33+c,&low,sizeof(low));
        std::memcpy(config+37+c,&high,sizeof(high));
      }
      const double unit=full/bias[c];
      if (gradients) visibility[c].build(data,unit,camera->epsilon);
      auto& range=atlas.visible[c];
      if (first==width) range={};
      else {
        float low=twoD?(first-1.f)/255.f:(first-.5f)/width;
        float high=twoD?(last+1.f)/255.f:(last+1.5f)/width;
        range.low=uint32_t(std::floor(std::max(0.f,low)*unit));
        range.high=high>=1 ? UINT32_MAX : uint32_t(std::ceil(high*unit));
      }
    }
    atlas.prepareMasks(skip,bufferChanged);
    for (uint32_t i = 0; i < brickCount; ++i) {
      bool keep=atlas.iso;
      for (unsigned c=0;c<channels;++c) {
        const size_t j=size_t(i)*channels+c;
        auto range=bounds ? src.brickRanges[j] : IntensityRange{0,src.color?UINT32_MAX:src.maxima[i]};
        // Edits can introduce zeros outside the original metadata and new gradients.
        bool changed=atlas.editMask && atlas.editMask->overlaps(BrickLayout(src,i).region(src));
        if (changed) range={0,UINT32_MAX};
        bool active=range.overlaps(atlas.visible[c]);
        if (active && gradients && !changed)
          active=visibility[c].intersects(range,src.gradientBounds.data()+2*j);
        keep=atlas.iso?keep && active:keep || active;
      }
      if (!keep) {
        atlas.setPage(table,i,1);
        ++stats.empty;
      } else {
        atlas.setPage(table,i,atlas.resident[i]);
      }
    }
    if (camera->bricks) markEmptySubtrees(atlas,table);
  }

  // Only the diagnostic table distinguishes an empty parent from one whose
  // entire subtree is empty. Never put this sentinel in the residency cache.
  static void markEmptySubtrees(Texture& atlas,uint32_t* table) {
    const auto& src=atlas.source;
    const uint32_t inner=src.side-2*src.border;
    auto count=[inner](uint32_t n){return (n-1)/inner+1;};
    for (size_t l=1;l<src.levels.size();++l) {
      const auto& level=src.levels[l];
      const auto& child=src.levels[l-1];
      const auto nx=count(child.width),ny=count(child.height),nz=count(child.depth);
      const auto w=count(level.width),h=count(level.height);
      for (uint32_t i=0;i<level.count;++i) {
        if (table[level.first+i]!=1) continue;
        const auto x=2*(i%w),y=2*(i/w%h),z=2*(i/w/h);
        bool empty=true;
        for (uint32_t dz=z;dz<std::min(z+2,nz);++dz)
          for (uint32_t dy=y;dy<std::min(y+2,ny);++dy)
            for (uint32_t dx=x;dx<std::min(x+2,nx);++dx)
              empty &= table[child.first+dx+nx*(dy+ny*dz)]==(l==1?1u:UINT32_MAX);
        if (empty) atlas.setPage(table,level.first+i,UINT32_MAX);
      }
    }
  }

  uint32_t bindingCount() const {
    if (!camera) return 2;
    return vk.volume->compressed.buffer ? 7 : vk.volume->scatter ? 6 : 5;
  }
  void createLayout() {
    const auto storage = camera ? VK_DESCRIPTOR_TYPE_STORAGE_BUFFER : VK_DESCRIPTOR_TYPE_STORAGE_IMAGE;
    const auto input = camera ? VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER : VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
    const VkDescriptorSetLayoutBinding entries[] = {
      {0, storage, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr},
      {1, input, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr},
      {2, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr},
      {3, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr},
      {4, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr},
      {5, VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr},
      {6, VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 1, VK_SHADER_STAGE_COMPUTE_BIT, nullptr}
    };
    auto set = init<VkDescriptorSetLayoutCreateInfo>(VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO);
    set.bindingCount = bindingCount();
    set.pBindings = entries;
    check(vkCreateDescriptorSetLayout(device, &set, nullptr, &bindings), "vkCreateDescriptorSetLayout");
    const VkDescriptorPoolSize sizes[] = {{storage, 1}, {input, 1}, {VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, 4},
                                          {VK_DESCRIPTOR_TYPE_STORAGE_IMAGE,1}};
    auto p = init<VkDescriptorPoolCreateInfo>(VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO);
    p.maxSets = 1;
    p.poolSizeCount = camera ? (vk.volume->scatter?4:3) : 2;
    p.pPoolSizes = sizes;
    check(vkCreateDescriptorPool(device, &p, nullptr, &pool), "vkCreateDescriptorPool");
    auto alloc = init<VkDescriptorSetAllocateInfo>(VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO);
    alloc.descriptorPool = pool;
    alloc.descriptorSetCount = 1;
    alloc.pSetLayouts = &bindings;
    check(vkAllocateDescriptorSets(device, &alloc, &descriptors), "vkAllocateDescriptorSets");
  }
  void bindResources() {
    const auto storage = camera ? VK_DESCRIPTOR_TYPE_STORAGE_BUFFER : VK_DESCRIPTOR_TYPE_STORAGE_IMAGE;
    const auto input = camera ? VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER : VK_DESCRIPTOR_TYPE_STORAGE_BUFFER;
    const VkDescriptorImageInfo target{VK_NULL_HANDLE, view, VK_IMAGE_LAYOUT_GENERAL};
    const VkDescriptorBufferInfo data{imageBuffer(), 0, camera ? VK_WHOLE_SIZE : slots};
    const VkDescriptorBufferInfo pages{pageBuffer(), 0, VK_WHOLE_SIZE};
    VkDescriptorBufferInfo raw=pages,painted=pages,status=pages;
    if (camera && (vk.volume->scatter || vk.volume->gpuMask)) raw.buffer=vk.volume->rawBuffer();
    if (camera && vk.volume->compressed.buffer) {
      painted.buffer=vk.volume->compressed.buffer;
      status.buffer=vk.volume->decodeStatus.buffer;
    }
    if (camera && vk.volume->gpuMask) painted.buffer=vk.volume->brush.buffer;
    VkDescriptorImageInfo texture{};
    if (camera) texture = {vk.volume->sampler, vk.volume->view, VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL};
    const VkDescriptorImageInfo atlas{VK_NULL_HANDLE,texture.imageView,VK_IMAGE_LAYOUT_GENERAL};
    const VkWriteDescriptorSet writes[] = {
      {VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, nullptr, descriptors, 0, 0, 1, storage, camera ? nullptr : &target, camera ? &data : nullptr, nullptr},
      {VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, nullptr, descriptors, 1, 0, 1, input,
       camera ? &texture : nullptr, camera ? nullptr : &data, nullptr},
      {VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, nullptr, descriptors, 2, 0, 1,
       VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, nullptr, &pages, nullptr},
      {VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, nullptr, descriptors, 3, 0, 1,
       VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, nullptr, &raw, nullptr},
      {VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, nullptr, descriptors, 4, 0, 1,
       VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, nullptr, &painted, nullptr},
      {VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, nullptr, descriptors, 5, 0, 1,
       VK_DESCRIPTOR_TYPE_STORAGE_IMAGE, &atlas, nullptr, nullptr},
      {VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, nullptr, descriptors, 6, 0, 1,
       VK_DESCRIPTOR_TYPE_STORAGE_BUFFER, nullptr, &status, nullptr}
    };
    vkUpdateDescriptorSets(device,bindingCount(),writes,0,nullptr);
  }
  void createShader() {

    auto l = init<VkPipelineLayoutCreateInfo>(VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO);
    const VkPushConstantRange range{VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(RayParameters)};
    if (camera) {
      l.pushConstantRangeCount = 1;
      l.pPushConstantRanges = &range;
    }
    l.setLayoutCount = 1;
    l.pSetLayouts = &bindings;
    check(vkCreatePipelineLayout(device, &l, nullptr, &layout), "vkCreatePipelineLayout");
    static constexpr uint32_t raycast[] =
#include "raycast.spv.inc"
    ;
    static constexpr uint32_t code[] =
#include "probe.spv.inc"
    ;
    auto module = init<VkShaderModuleCreateInfo>(VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO);
    module.codeSize = camera ? sizeof(raycast) : sizeof(code);
    module.pCode = camera ? raycast : code;
    check(vkCreateShaderModule(device, &module, nullptr, &shader), "vkCreateShaderModule");
  }
  void setupPipeline() {
    if (!descriptors) createLayout();
    bindResources();
    if (!shader) createShader();
    const uint32_t channels=camera?vk.volume->source.channels:1;
    const uint32_t adaptive=camera && mode!=2 && camera->adaptive;
    const bool diagnostic=camera && camera->bricks;
    auto& cached=pipelines[diagnostic?diagnosticMode*16:((mode*4+channels-1)*2+adaptive)*2+blendLOD];
    if (cached) { pipeline=cached; return; }
    auto compute = init<VkComputePipelineCreateInfo>(VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO);
    compute.layout = layout;
    compute.stage.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    compute.stage.stage = VK_SHADER_STAGE_COMPUTE_BIT;
    compute.stage.module = shader;
    compute.stage.pName = "main";
    // Frame and its pipeline cache are discarded whenever the atlas changes.
    // The offscreen probe has neither a volume nor specialization constants.
    std::array<uint32_t,10> values{};
    std::array<VkSpecializationMapEntry,values.size()> entries{};
    const VkSpecializationInfo specialization{uint32_t(entries.size()),entries.data(),sizeof(values),values.data()};
    if (camera) {
      const auto& atlas=*vk.volume;
      const auto& src=atlas.source;
      values={diagnostic?diagnosticMode:mode,channels,adaptive,src.side,src.border,
              atlas.columns,atlas.rows,atlas.layers,src.stride(),uint32_t(blendLOD)};
      for (uint32_t i=0;i<entries.size();++i)
        entries[i]={i,i*uint32_t(sizeof(uint32_t)),sizeof(uint32_t)};
      compute.stage.pSpecializationInfo=&specialization;
    }
    check(vkCreateComputePipelines(device, VK_NULL_HANDLE, 1, &compute, nullptr, &cached), "compute pipeline");
    pipeline=cached;
  }

  template<size_t N> void prepareCompute(VkPipeline& target,const uint32_t (&code)[N]) {
    if (target) return;
    auto info=init<VkShaderModuleCreateInfo>(VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO);
    info.codeSize=sizeof(code);info.pCode=code;
    VkShaderModule module{};
    check(vkCreateShaderModule(device,&info,nullptr,&module),"brick shader");
    auto compute=init<VkComputePipelineCreateInfo>(VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO);
    compute.layout=layout;
    compute.stage.sType=VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    compute.stage.stage=VK_SHADER_STAGE_COMPUTE_BIT;
    compute.stage.module=module;
    compute.stage.pName="main";
    auto result=vkCreateComputePipelines(device,VK_NULL_HANDLE,1,&compute,nullptr,&target);
    vkDestroyShaderModule(device,module,nullptr);
    check(result,"brick compute pipeline");
  }

  void decodeBlocks(VkCommandBuffer cmd,uint32_t count,uint32_t start) {
    static constexpr uint32_t code[] =
#include "lz4.spv.inc"
    ;
    prepareCompute(lz4Pipeline,code);
    const uint32_t params[]={start,start,uint32_t(vk.volume->pageBytes)};
    vkCmdBindDescriptorSets(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,layout,0,1,&descriptors,0,nullptr);
    vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,lz4Pipeline);
    vkCmdPushConstants(cmd,layout,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof(params),params);
    vkCmdDispatch(cmd,count,1,1);
    auto ready=init<VkMemoryBarrier>(VK_STRUCTURE_TYPE_MEMORY_BARRIER);
    ready.srcAccessMask=VK_ACCESS_SHADER_WRITE_BIT;
    ready.dstAccessMask=VK_ACCESS_SHADER_READ_BIT;
    vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                         0,1,&ready,0,nullptr,0,nullptr);
  }

  void uploadBricks(VkCommandBuffer cmd,uint32_t count,uint32_t start) {
    static constexpr uint32_t code[] =
#include "upload.spv.inc"
    ;
    prepareCompute(uploadPipeline,code);
    const auto& a=*vk.volume;
    const auto& v=a.source;
    const uint32_t params[]={v.side,v.bytesPerVoxel,v.stride(),a.columns,a.rows,
                             a.hand,uint32_t(a.owners.size()),start,uint32_t(a.pitch/4)};
    vkCmdBindDescriptorSets(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,layout,0,1,&descriptors,0,nullptr);
    vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,uploadPipeline);
    vkCmdPushConstants(cmd,layout,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof(params),params);
    vkCmdDispatch(cmd,(v.side*v.side*v.side+127)/128,count,1);
  }

  void applyBrush(VkCommandBuffer cmd,uint32_t count) {
    static constexpr uint32_t code[] =
#include "brush.spv.inc"
    ;
    prepareCompute(brushPipeline,code);
    auto& a=*vk.volume;
    const auto& v=a.source;
    auto& l=v.levels[0];
    const uint32_t params[]={l.width,l.height,l.depth,v.side,v.bytesPerVoxel,v.stride(),v.channels,
      v.color,a.editMask->root,a.treeWords,a.treeWords+4*a.batch,uint32_t(a.pitch/4)};
    vkCmdBindDescriptorSets(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,layout,0,1,&descriptors,0,nullptr);
    vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,brushPipeline);
    vkCmdPushConstants(cmd,layout,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof(params),params);
    vkCmdDispatch(cmd,uint32_t((a.pitch+511)/512),count,1);
    auto barrier=init<VkMemoryBarrier>(VK_STRUCTURE_TYPE_MEMORY_BARRIER);
    // Read the finished brush output and allow its copy to overwrite the
    // corresponding part of the linear upload after both earlier accesses.
    barrier.srcAccessMask=VK_ACCESS_SHADER_WRITE_BIT|VK_ACCESS_TRANSFER_WRITE_BIT;
    barrier.dstAccessMask=VK_ACCESS_TRANSFER_READ_BIT|VK_ACCESS_TRANSFER_WRITE_BIT;
    vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT|VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,
                         0,1,&barrier,0,nullptr,0,nullptr);
  }

  void classify(VkCommandBuffer cmd) {
    auto& a=*vk.volume;
    if (!a.masks || !a.dirtyCount) return;
    static constexpr uint32_t code[] =
#include "subbrick.spv.inc"
    ;
    prepareCompute(classification,code);
    const auto& src=a.source;
    struct Parameters {
      uint32_t lo[4],hi[4],side,border,divisions,components,offset,first,capacity,stride,iso,color,bytes,partial;
    } p{{},{},src.side,src.border,a.divisions,a.components,
        maskOffset,a.dirtyBegin,uint32_t(a.owners.size()),
        a.maskStride,a.iso,src.color,src.stride(),partialSlots};
    for (unsigned c=0;c<a.components;++c) {p.lo[c]=a.visible[c].low;p.hi[c]=a.visible[c].high;}
    vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,classification);
    for (uint32_t i=0;i<a.dirtyCount;i+=65535) {
      p.first=(a.dirtyBegin+i)%p.capacity;
      vkCmdPushConstants(cmd,layout,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof(p),&p);
      vkCmdDispatch(cmd,std::min(65535u,a.dirtyCount-i),1,1);
    }
    auto barrier=init<VkMemoryBarrier>(VK_STRUCTURE_TYPE_MEMORY_BARRIER);
    barrier.srcAccessMask=VK_ACCESS_SHADER_WRITE_BIT;
    barrier.dstAccessMask=VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_SHADER_WRITE_BIT;
    vkCmdPipelineBarrier(cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                         0,1,&barrier,0,nullptr,0,nullptr);
    vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipeline);
  }
  void stagePages(VkCommandBuffer cmd,bool resume) {
    if (!vk.discrete) {
      auto* table=static_cast<uint32_t*>(paging.mapped);
      std::fill(table+brickCount,table+settings-1,0u);
      table[settings-1]=UINT32_MAX;
      return;
    }
    auto& dirty=vk.volume->dirtyPages;
    std::vector<VkBufferCopy> changes;
    auto copy=[&](uint32_t start,uint32_t end) {
      if (start<end) changes.push_back({4ull*start,4ull*start,4ull*(end-start)});
    };
    for (uint32_t i=0;i<dirty.size();) {
      if (!dirty[i]) { ++i; continue; }
      const auto first=i;
      while (i<dirty.size() && dirty[i]) ++i;
      copy(first*Texture::pageChunk,std::min(brickCount,i*Texture::pageChunk));
    }
    if (!resume) {
      copy(settings,maskOffset);
      if (lookupDirty) copy(lookupBegin,lookupEnd);
      vkCmdFillBuffer(cmd,pageBuffer(),4ull*cursors,4ull*width*height,0);
    }
    if (!changes.empty())
      vkCmdCopyBuffer(cmd,paging.buffer,pageBuffer(),uint32_t(changes.size()),changes.data());
    vkCmdFillBuffer(cmd,pageBuffer(),4ull*brickCount,4ull*(settings-1-brickCount),0);
    vkCmdFillBuffer(cmd,pageBuffer(),4ull*(settings-1),4,UINT32_MAX);
  }

  void downloadImage() {
    if (!vk.discrete) return;
    // The final pass is not known until its requests have been consumed.
    // Never transfer full images between passes or before GPU downsampling.
    const auto bytes=VkDeviceSize(width)*height*(picking?16:4);
    readback.allocate(bytes,VK_BUFFER_USAGE_TRANSFER_DST_BIT|VK_BUFFER_USAGE_TRANSFER_SRC_BIT|VK_BUFFER_USAGE_STORAGE_BUFFER_BIT);
    work.begin();
    auto barrier=init<VkMemoryBarrier>(VK_STRUCTURE_TYPE_MEMORY_BARRIER);
    barrier.srcAccessMask=VK_ACCESS_SHADER_WRITE_BIT;
    barrier.dstAccessMask=VK_ACCESS_TRANSFER_READ_BIT;
    vkCmdPipelineBarrier(work.cmd,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,
                         0,1,&barrier,0,nullptr,0,nullptr);
    VkBufferCopy copy{0,0,bytes};
    vkCmdCopyBuffer(work.cmd,imageBuffer(),readback.buffer,1,&copy);
    barrier.srcAccessMask=VK_ACCESS_TRANSFER_WRITE_BIT;
    barrier.dstAccessMask=VK_ACCESS_HOST_READ_BIT;
    vkCmdPipelineBarrier(work.cmd,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_HOST_BIT,
                         0,1,&barrier,0,nullptr,0,nullptr);
    work.submitAndWait();
  }

  void dispatch(bool resume = false, bool uploads = false) {
    if (!uploads) work.begin();
    const auto cmd = work.cmd;
    if (camera) stagePages(cmd,resume);
    if (!resume && meshOffset) meshPass->draw(cmd,*camera,vk.volume->source.longestMeters,pageBuffer(),meshOffset);
    if (!camera) vkCmdFillBuffer(cmd, readback.buffer, 0, slots, 0xffffffffu);
    auto memory = init<VkMemoryBarrier>(VK_STRUCTURE_TYPE_MEMORY_BARRIER);
    memory.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT | VK_ACCESS_SHADER_WRITE_BIT;
    memory.dstAccessMask = VK_ACCESS_SHADER_READ_BIT | VK_ACCESS_SHADER_WRITE_BIT;
    auto transition = init<VkImageMemoryBarrier>(VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER);
    transition.srcQueueFamilyIndex = transition.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    transition.image = image;
    transition.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
    transition.oldLayout = resume ? VK_IMAGE_LAYOUT_GENERAL : VK_IMAGE_LAYOUT_UNDEFINED;
    transition.newLayout = VK_IMAGE_LAYOUT_GENERAL;
    transition.dstAccessMask = VK_ACCESS_SHADER_WRITE_BIT;
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_TRANSFER_BIT,
                         VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                         0, 1, &memory, 0, nullptr, camera ? 0 : 1, camera ? nullptr : &transition);
    vkCmdBindPipeline(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, pipeline);
    vkCmdBindDescriptorSets(cmd, VK_PIPELINE_BIND_POINT_COMPUTE, layout, 0, 1, &descriptors, 0, nullptr);
    if (camera) {
      classify(cmd);
      const auto& src = vk.volume->source;
      const auto& base=src.levels.front();
      Vec3 low=camera->low, high=camera->high;
      auto border=src.renderingBorder();
      for (unsigned i=0;i<3;++i) {
        low[i]+=border[i];
        high[i]-=border[i];
      }
      const RayParameters params{src.extent, camera->iso * src.normalizedMaximum, camera->rotation,
                                 camera->projectedScale(), accumulator,
                                 (camera->resident?1u:0u) | (camera->empty?2u:0u) | (camera->missing?4u:0u),
                                 brickCount,
                                 base.width, base.height, base.depth, width | (height<<16),
                                 low, transferOffset, high, settings,
                                 camera->translation[0]/camera->visibleHeight(),
                                 camera->translation[1]/camera->visibleHeight(), camera->perspective(),
                                 (camera->sampleJitter==SampleJitter::Hash?8u:0u) | (picking?16u:0u)
                                 | (camera->sampleJitter==SampleJitter::BlueNoise?128u:0u)
                                 | (vk.volume->masks?32u:0u)};
      vkCmdPushConstants(cmd, layout, VK_SHADER_STAGE_COMPUTE_BIT, 0, sizeof(params), &params);
    }
    vkCmdDispatch(cmd, (width+7) / 8, (height+7) / 8, 1);

    auto sourceStages=VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT|VK_PIPELINE_STAGE_TRANSFER_BIT;
    if (camera && vk.discrete) {
      memory.dstAccessMask=VK_ACCESS_TRANSFER_READ_BIT;
      vkCmdPipelineBarrier(cmd,sourceStages,VK_PIPELINE_STAGE_TRANSFER_BIT,0,1,&memory,0,nullptr,0,nullptr);
      const VkDeviceSize lod=4ull*(settings+27);
      const VkBufferCopy feedback[]={
        {4ull*brickCount,4ull*brickCount,4ull*(settings-brickCount)}, {lod,lod,4}
      };
      vkCmdCopyBuffer(cmd,pageBuffer(),paging.buffer,2,feedback);
    }
    memory.dstAccessMask = VK_ACCESS_HOST_READ_BIT;
    vkCmdPipelineBarrier(cmd, sourceStages, VK_PIPELINE_STAGE_HOST_BIT,
                         0, 1, &memory, 0, nullptr, 0, nullptr);
    work.submitAndWait();
    if (camera) {
      lookupDirty=false;
      if (vk.discrete) std::fill(vk.volume->dirtyPages.begin(),vk.volume->dirtyPages.end(),0);
    }
  }

  void copyImage() {
    Commands commands(vk);
    commands.begin();
    const auto cmd = commands.cmd;
    auto transition = init<VkImageMemoryBarrier>(VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER);
    transition.srcQueueFamilyIndex = transition.dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED;
    transition.image = image;
    transition.subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
    transition.oldLayout = VK_IMAGE_LAYOUT_GENERAL;
    transition.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    transition.srcAccessMask = VK_ACCESS_SHADER_WRITE_BIT;
    transition.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT,
                         0, 0, nullptr, 0, nullptr, 1, &transition);
    VkBufferImageCopy copy{};
    copy.bufferOffset = slots;
    copy.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1};
    copy.imageExtent = {width, height, 1};
    vkCmdCopyImageToBuffer(cmd, image, transition.newLayout, readback.buffer, 1, &copy);
    auto memory = init<VkMemoryBarrier>(VK_STRUCTURE_TYPE_MEMORY_BARRIER);
    memory.srcAccessMask = VK_ACCESS_TRANSFER_WRITE_BIT;
    memory.dstAccessMask = VK_ACCESS_HOST_READ_BIT;
    vkCmdPipelineBarrier(cmd, VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | VK_PIPELINE_STAGE_TRANSFER_BIT,
                         VK_PIPELINE_STAGE_HOST_BIT, 0, 1, &memory, 0, nullptr, 0, nullptr);
    commands.submitAndWait();
  }

  void verify() const {
    uint8_t bytes[slots + side*side*4];
    readback.read(bytes, sizeof(bytes));
    uint32_t reported[side];
    uint8_t pixels[side][side][4];
    std::memcpy(reported, bytes, slots);
    std::memcpy(pixels, bytes + slots, sizeof(pixels));
    for (uint32_t x = 0; x < side; ++x) {
      if (reported[x] != x) throw std::runtime_error("atomic brick request failed at slot " + std::to_string(x));
      for (uint32_t y = 0; y < side; ++y) {
        const auto& pixel = pixels[y][x];
        if (pixel[0] != x * 17 || pixel[1] != y * 17 || pixel[2] != 0 || pixel[3] != 255)
          throw std::runtime_error("Vulkan readback failed at " + std::to_string(x) + "," + std::to_string(y));
      }
    }
  }
};

struct VulkanContext::Native::Imaging {
  VkDevice device;
  Buffer source, reference, output;
  Buffer deviceSource, deviceReference, deviceOutput;
  Commands work;
  VkDescriptorSetLayout bindings{};
  VkDescriptorPool pool{};
  VkDescriptorSet set{};
  VkPipelineLayout layout{};
  VkShaderModule module{};
  VkPipeline pipeline{};
  struct Params {
    uint32_t width,height,outWidth,outHeight,scale,compare,background,pad;
    Vec4 top,bottom;
  };
  explicit Imaging(const Native& vk)
    : device(vk.device),source(vk),reference(vk),output(vk),
      deviceSource(vk,true),deviceReference(vk,true),deviceOutput(vk,true),work(vk) {}
  ~Imaging() {
    vkDestroyPipeline(device,pipeline,nullptr);
    vkDestroyShaderModule(device,module,nullptr);
    vkDestroyPipelineLayout(device,layout,nullptr);
    vkDestroyDescriptorPool(device,pool,nullptr);
    vkDestroyDescriptorSetLayout(device,bindings,nullptr);
  }
  void create() {
    VkDescriptorSetLayoutBinding entries[3]{};
    for (unsigned i=0;i<3;++i)
      entries[i]={i,VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,1,VK_SHADER_STAGE_COMPUTE_BIT,nullptr};
    auto b=init<VkDescriptorSetLayoutCreateInfo>(VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO);
    b.bindingCount=3;
    b.pBindings=entries;
    check(vkCreateDescriptorSetLayout(device,&b,nullptr,&bindings),"preview bindings");
    const VkDescriptorPoolSize size{VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,3};
    auto p=init<VkDescriptorPoolCreateInfo>(VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO);
    p.maxSets=p.poolSizeCount=1;
    p.pPoolSizes=&size;
    check(vkCreateDescriptorPool(device,&p,nullptr,&pool),"preview pool");
    auto a=init<VkDescriptorSetAllocateInfo>(VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO);
    a.descriptorPool=pool;
    a.descriptorSetCount=1;
    a.pSetLayouts=&bindings;
    check(vkAllocateDescriptorSets(device,&a,&set),"preview descriptors");
    VkPushConstantRange range{VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof(Params)};
    auto l=init<VkPipelineLayoutCreateInfo>(VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO);
    l.pushConstantRangeCount=l.setLayoutCount=1;
    l.pPushConstantRanges=&range;
    l.pSetLayouts=&bindings;
    check(vkCreatePipelineLayout(device,&l,nullptr,&layout),"preview layout");
    static constexpr uint32_t code[] =
#include "preview.spv.inc"
    ;
    auto shader=init<VkShaderModuleCreateInfo>(VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO);
    shader.pCode=code;
    shader.codeSize=sizeof(code);
    check(vkCreateShaderModule(device,&shader,nullptr,&module),"preview shader");
    auto compute=init<VkComputePipelineCreateInfo>(VK_STRUCTURE_TYPE_COMPUTE_PIPELINE_CREATE_INFO);
    compute.layout=layout;
    compute.stage.sType=VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO;
    compute.stage.stage=VK_SHADER_STAGE_COMPUTE_BIT;
    compute.stage.module=module;
    compute.stage.pName="main";
    check(vkCreateComputePipelines(device,VK_NULL_HANDLE,1,&compute,nullptr,&pipeline),"preview pipeline");
  }

  double process(VkBuffer input, const Params& params, const Preview* previous, Preview* result,
                 bool inputOnHost) {
    const auto area=params.outWidth*params.outHeight;
    const auto bytes=size_t(area)*4;
    const auto resultBytes=8+(result?bytes:0);
    const bool staged=output.vk.discrete;
    const auto storage=VK_BUFFER_USAGE_STORAGE_BUFFER_BIT;
    reference.allocate(previous?bytes:4,storage|VK_BUFFER_USAGE_TRANSFER_SRC_BIT);
    if (previous) {
      if (previous->pixels.size()!=bytes) throw std::runtime_error("invalid reference frame");
      std::memcpy(reference.mapped,previous->pixels.data(),bytes);
    }
    output.allocate(resultBytes,storage|VK_BUFFER_USAGE_TRANSFER_DST_BIT);
    auto* totals=static_cast<uint32_t*>(output.mapped);
    work.begin();
    auto cmd=work.cmd;
    auto upload=[&](Buffer& dst,VkBuffer src,VkDeviceSize size) {
      dst.allocate(size,storage|VK_BUFFER_USAGE_TRANSFER_DST_BIT);
      VkBufferCopy region{0,0,size};
      vkCmdCopyBuffer(cmd,src,dst.buffer,1,&region);
      return dst.buffer;
    };
    auto ref=reference.buffer, target=output.buffer;
    if (staged) {
      // capture() normally consumes the full-resolution GPU image directly.
      if (inputOnHost) input=upload(deviceSource,input,VkDeviceSize(params.width)*params.height*4);
      if (previous) ref=upload(deviceReference,ref,bytes);
      deviceOutput.allocate(resultBytes,storage|VK_BUFFER_USAGE_TRANSFER_SRC_BIT|VK_BUFFER_USAGE_TRANSFER_DST_BIT);
      target=deviceOutput.buffer;
      vkCmdFillBuffer(cmd,target,0,8,0);
    } else totals[0]=totals[1]=0;
    VkDescriptorBufferInfo buffers[]={{input,0,VK_WHOLE_SIZE},{ref,0,VK_WHOLE_SIZE},
                                      {target,0,VK_WHOLE_SIZE}};
    VkWriteDescriptorSet writes[3]{};
    for (unsigned i=0;i<3;++i)
      writes[i]={VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,nullptr,set,i,0,1,
                 VK_DESCRIPTOR_TYPE_STORAGE_BUFFER,nullptr,&buffers[i],nullptr};
    vkUpdateDescriptorSets(device,3,writes,0,nullptr);
    auto barrier=init<VkMemoryBarrier>(VK_STRUCTURE_TYPE_MEMORY_BARRIER);
    auto stages=VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT|VK_PIPELINE_STAGE_TRANSFER_BIT;
    barrier.srcAccessMask=VK_ACCESS_SHADER_WRITE_BIT|VK_ACCESS_TRANSFER_WRITE_BIT;
    barrier.dstAccessMask=VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_SHADER_WRITE_BIT;
    vkCmdPipelineBarrier(cmd,stages,VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                         0,1,&barrier,0,nullptr,0,nullptr);
    vkCmdBindPipeline(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,pipeline);
    vkCmdBindDescriptorSets(cmd,VK_PIPELINE_BIND_POINT_COMPUTE,layout,0,1,&set,0,nullptr);
    vkCmdPushConstants(cmd,layout,VK_SHADER_STAGE_COMPUTE_BIT,0,sizeof(params),&params);
    vkCmdDispatch(cmd,(params.outWidth+7)/8,(params.outHeight+7)/8,1);
    if (staged) {
      barrier.dstAccessMask=VK_ACCESS_TRANSFER_READ_BIT;
      vkCmdPipelineBarrier(cmd,stages,VK_PIPELINE_STAGE_TRANSFER_BIT,0,1,&barrier,0,nullptr,0,nullptr);
      VkBufferCopy region{0,0,resultBytes};
      vkCmdCopyBuffer(cmd,target,output.buffer,1,&region);
    }
    barrier.dstAccessMask=VK_ACCESS_HOST_READ_BIT;
    vkCmdPipelineBarrier(cmd,stages,VK_PIPELINE_STAGE_HOST_BIT,
                         0,1,&barrier,0,nullptr,0,nullptr);
    work.submitAndWait();
    if (result) {
      result->pixels.resize(bytes);
      std::memcpy(result->pixels.data(),totals+2,bytes);
    }
    return double(totals[0])/std::max({1u,area/100,totals[1]});
  }
};

VulkanContext::Native::Imaging& VulkanContext::Native::preview() {
  if (!imaging) {
    auto next=std::make_unique<Imaging>(*this);
    next->create();
    imaging=std::move(next);
  }
  return *imaging;
}

Preview VulkanContext::capture(const View& view, uint32_t maxWidth, bool alpha,
                               const Preview* previous, double* fraction) {
  if (!maxWidth || maxWidth>1024) throw std::runtime_error("capture width must be 1..1024");
  const bool labels=view.measurementLabels && !view.hideMeasurements && !view.measurements.empty();
  renderFrame(view,nullptr,labels);
  Preview image;
  image.width=std::min(view.width,maxWidth);
  image.height=std::max(1u,(view.height*image.width+view.width/2)/view.width);
  if (previous && (previous->width!=image.width || previous->height!=image.height)) previous=nullptr;
  Native::Imaging::Params params{view.width,view.height,image.width,image.height,1,previous!=nullptr,
                                  !alpha,0,{},{}};
  std::copy_n(view.background[0].begin(),3,params.top.begin());
  std::copy_n(view.bottomColor().begin(),3,params.bottom.begin());
  const auto& frame=*native_->frame;
  const double change=native_->preview().process(labels?frame.readback.buffer:frame.imageBuffer(),params,previous,&image,labels);
  if (fraction) *fraction=change;
  return image;
}

double VulkanContext::difference(const Preview& before, const Preview& after) {
  if (before.width!=after.width || before.height!=after.height) return 0;
  if (!after.width || after.width>1024 || !after.height || after.height>8192 ||
      after.pixels.size()!=size_t(after.width)*after.height*4)
    throw std::runtime_error("invalid preview dimensions");
  auto& process=native_->preview();
  process.source.allocate(after.pixels.size(),VK_BUFFER_USAGE_STORAGE_BUFFER_BIT|VK_BUFFER_USAGE_TRANSFER_SRC_BIT);
  std::memcpy(process.source.mapped,after.pixels.data(),after.pixels.size());
  return process.process(process.source.buffer,
    {after.width,after.height,after.width,after.height,0,1,0,0,{},{}},&before,nullptr,true);
}

void VulkanContext::testOffscreen() {
  Native::Frame probe(*native_);
  probe.resources();
  probe.setupPipeline();
  probe.dispatch();
  probe.copyImage();
  probe.verify();
}

void VulkanContext::closeVolume() {
  native_->frame.reset();
  native_->volume.reset();
  stats_ = {};
}

void VulkanContext::open(Volume volume, uint32_t cacheMiB) {
  if (!volume.readBrick || volume.levels.empty() || volume.levels.size()>32 ||
      volume.maxima.size() > UINT32_MAX/2 || !volume.side || volume.side > 2048 ||
      volume.border > (volume.side-1)/2 || volume.channels==0 || volume.channels>4 ||
      (volume.stride()!=1 && volume.stride()!=2 && !(volume.channels==1 && volume.stride()==4 && !volume.color)) ||
      volume.bytesPerVoxel!=volume.stride()*(volume.channels==3?4:volume.channels))
    throw std::runtime_error("invalid volume layout");
  const auto inner = volume.side - 2*volume.border;
  uint32_t first = 0;
  for (const auto& level : volume.levels) {
    auto count = [inner](uint64_t size) { return (size+inner-1)/inner; };
    if (!level.count || level.first!=first || uint64_t(level.first)+level.count > volume.maxima.size() ||
        count(level.width)*count(level.height)*count(level.depth) != level.count)
      throw std::runtime_error("invalid brick grid");
    first += level.count;
  }
  auto texture = std::make_unique<Native::Texture>(*native_);
  texture->create(std::move(volume), cacheMiB);
  native_->frame.reset();
  native_->volume = std::move(texture);
}

std::vector<uint8_t> VulkanContext::render(const View& view, std::vector<Vec3>* positions) {
  renderFrame(view,positions);
  std::vector<uint8_t> pixels(size_t(view.width)*view.height*4);
  native_->frame->readback.read(pixels.data(),pixels.size());
  return pixels;
}

void VulkanContext::renderFrame(const View& view, std::vector<Vec3>* positions, bool download) {
  if (!native_->volume) throw std::runtime_error("no volume loaded");
  if ((native_->volume->astc && !view.unmodified()) ||
      (native_->volume->restoreCompressed && view.unmodified())) {
    // Never recompress modified voxels. Restore the original sampling path on undo.
    // Release the old atlas before allocating the new one to respect the cache budget.
    auto source=std::move(native_->volume->source);
    auto budget=native_->volume->budgetMiB;
    native_->frame.reset();
    native_->volume.reset();
    auto next=std::make_unique<Native::Texture>(*native_);
    next->create(std::move(source),budget,view.unmodified());
    next->restoreCompressed=!view.unmodified();
    native_->volume=std::move(next);
  }
  if (!(view.zoom > 0) || !std::isfinite(view.zoom) || !(view.fov>=10 && view.fov<=120) ||
      !(view.screenSpaceError>0) || !std::isfinite(view.screenSpaceError))
    throw std::runtime_error("invalid projection");
  if (!view.width || view.width > 8192 || !view.height || view.height > 8192)
    throw std::runtime_error("invalid render dimensions");
  if (!(view.oversampling>=View::minOversampling && view.oversampling<=View::maxOversampling))
    throw std::runtime_error("invalid oversampling");
  // Diagnostic rays have no volume hit. An auxiliary volume pass here would
  // change the very residency state the extended screenshot is measuring.
  if (positions && view.bricks) {
    const float miss=std::numeric_limits<float>::quiet_NaN();
    positions->assign(size_t(view.width)*view.height,Vec3{miss,miss,miss});
    positions=nullptr;
  }
  // Annotations can occlude a visible ray but must never become volume picks.
  if (positions && (view.box || (!view.hideMarkers && (!view.markers.empty() || !view.meshes.empty())) ||
                    (!view.hideMeasurements && !view.measurements.empty()))) {
    auto volumeOnly=view;
    volumeOnly.box=volumeOnly.bricks=false;
    volumeOnly.hideMarkers=volumeOnly.hideMeasurements=true;
    renderFrame(volumeOnly,positions);
    return renderFrame(view,nullptr);
  }
  if (!native_->frame) native_->frame=std::make_unique<Native::Frame>(*native_,&view);
  auto& frame=*native_->frame;
  frame.camera=&view;
  frame.picking=positions!=nullptr;
  frame.resources();
  stats_ = {};
  frame.preparePaging(stats_);
  frame.setupPipeline();
  auto* table=static_cast<uint32_t*>(frame.paging.mapped);
  const size_t count=size_t(view.width)*view.height;
  bool retried=false, uploads=false;
  for (;;) {
    frame.dispatch(stats_.passes++ > 0,uploads);
    auto& atlas=*native_->volume;
    if (uploads && atlas.packets[atlas.bank!=0].bytes &&
        *static_cast<uint32_t*>(atlas.decodeStatus.mapped)) {
      // The upload and traversal share one submission. Discard its results,
      // including any new cache entries, before reporting a corrupt block.
      if (atlas.ahead.valid()) atlas.ahead.wait();
      std::fill(atlas.resident.begin(),atlas.resident.end(),0);
      std::fill(atlas.owners.begin(),atlas.owners.end(),UINT32_MAX);
      atlas.hand=atlas.used=atlas.dirtyCount=0;
      *static_cast<uint32_t*>(atlas.decodeStatus.mapped)=0;
      throw std::runtime_error("LZ4 decompression failed in GPU brick batch");
    }
    native_->volume->finishMasks(stats_,table+frame.partialSlots);
    uploads=native_->volume->pageIn(table,stats_,frame);
    if (uploads) {
      retried=false;
      continue;
    }
    const auto unfinished=table[frame.settings-1];
    if (unfinished==UINT32_MAX) {
      uint32_t mask=table[frame.settings+27];
      if (mask) {
        while (!(mask&1)) { ++stats_.lod; mask>>=1; }
        stats_.maxLod=stats_.lod;
        while (mask>>=1) ++stats_.maxLod;
      }
      break;
    }
    // An empty request bitmap alone is not a completion signal. Re-dispatch
    // unfinished rays only; never save a partial frame or spin indefinitely.
    if (retried) throw std::runtime_error("incomplete ray at pixel "+std::to_string(unfinished));
    retried=true;
  }
  if (download) frame.downloadImage();
  if (positions) {
    static_assert(sizeof(Vec3)==12);
    positions->resize(count);
    std::memcpy(positions->data(),static_cast<uint8_t*>(frame.readback.mapped)+count*4,count*sizeof(Vec3));
  }
  if (view.measurementLabels && !view.hideMeasurements && !view.measurements.empty()) {
    std::vector<uint8_t> pixels(count*4);
    frame.readback.read(pixels.data(),pixels.size());
    drawOverlay(native_->volume->source,view,pixels);
    std::memcpy(frame.readback.mapped,pixels.data(),pixels.size());
  }
}

} // namespace server_renderer
#endif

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
