# Cross-platform Makefile (macOS + Linux) for borgvr_server_cpp
#
# Common targets:
#   make                         -> release build (default)
#   make CONFIG=debug            -> debug build
#   make clean                   -> remove build artifacts
#   make run ARGS="12345 64 /path/to/dataset.data" -> run the server
#
# Optional:
#   make ASAN=1                  -> build with sanitizers
#   make UNIVERSAL=1             -> macOS only: universal binary (arm64 + x86_64)
#   make SERVER_RENDERER=1       -> local GSC shell and headless Vulkan
#   make SERVER_AGENT=1          -> also build the optional agent host library
#   make SERVER_RENDERER=1 MOLTENVK_ROOT=/opt/homebrew/opt/molten-vk  -> macOS GPU

UNAME_S := $(shell uname -s)

# Toolchain defaults (override with: make CXX=...)
CXX ?= g++

TARGET    := borgvr_server

SRC_DIR   := src
INC_DIR   := include
BUILD_DIR := build
WEB_DIR   := ../web
TOOLS_DIR := tools

GENERATED_WEB_SRC := $(SRC_DIR)/GeneratedWebAssets.cpp
GENERATED_WEB_HDR := $(SRC_DIR)/GeneratedWebAssets.h
WEB_EMBED_TOOL_SRC := $(TOOLS_DIR)/embed_web_assets.cpp
WEB_EMBED_TOOL := $(BUILD_DIR)/tools/embed_web_assets
WEB_ASSETS := $(shell find $(WEB_DIR) -type f ! -name '.*' 2>/dev/null)

SRCS := $(filter-out $(GENERATED_WEB_SRC),$(wildcard $(SRC_DIR)/*.cpp)) $(GENERATED_WEB_SRC)
OBJS := $(patsubst $(SRC_DIR)/%.cpp,$(BUILD_DIR)/obj/%.o,$(SRCS))
SERVER_RENDERER ?= 0
SERVER_AGENT ?= 0
NATIVE_DIR := ../BorgVRAssistant/Sources/Native
AGENT_LIB := $(BUILD_DIR)/libborgvr_agent.$(if $(filter Darwin,$(UNAME_S)),dylib,so)

CONFIG    ?= release
ASAN      ?= 0
UNIVERSAL ?= 0
BUILD_TIMESTAMP ?= $(shell date -u +"%Y-%m-%dT%H:%M:%SZ")
BORGVR_SERVER_VERSION ?= 3.9

CXXFLAGS_BASE := -std=c++17 -Wall -Wextra -Wpedantic -I$(INC_DIR) -MMD -MP
CXXFLAGS_BASE += -pthread
LDFLAGS_BASE  := -pthread
ifeq ($(SERVER_RENDERER),1)
  OBJS := $(patsubst $(BUILD_DIR)/obj/%.o,$(BUILD_DIR)/obj/with-renderer/%.o,$(OBJS))
  RENDERER_DIR := $(BUILD_DIR)/obj/Renderer
  CXXFLAGS_BASE += -DSERVER_RENDERER=1
  ifeq ($(UNAME_S),Darwin)
    ifneq ($(strip $(MOLTENVK_ROOT)),)
      RENDERER_DIR := $(RENDERER_DIR)/MoltenVK
      RENDERER_FLAGS := -DSERVER_MOLTENVK=1 -isystem "$(MOLTENVK_ROOT)/libexec/include" -isystem "$(MOLTENVK_ROOT)/include"
      LDFLAGS_BASE += "$(MOLTENVK_ROOT)/lib/libMoltenVK.a" -framework IOSurface -framework CoreGraphics \
                      -framework AppKit -framework IOKit -framework Metal -framework Foundation \
                      -framework QuartzCore -framework CoreFoundation -lobjc
    endif
  else
    LDFLAGS_BASE += -lvulkan
  endif
  RENDERER_OBJS := $(patsubst Renderer/%.cpp,$(RENDERER_DIR)/%.o,$(wildcard Renderer/*.cpp))
  OBJS += $(RENDERER_OBJS)
endif
DEPS := $(OBJS:.o=.d)
BUILD_ID_FLAGS := -DBORGVR_BUILD_TIMESTAMP=\"$(BUILD_TIMESTAMP)\" -DBORGVR_SERVER_VERSION=\"$(BORGVR_SERVER_VERSION)\"

# macOS: universal binary (arm64 + x86_64)
ifeq ($(UNAME_S),Darwin)
  ifeq ($(UNIVERSAL),1)
    CXXFLAGS_BASE += -arch arm64 -arch x86_64
    LDFLAGS_BASE  += -arch arm64 -arch x86_64
  endif
endif

ifeq ($(CONFIG),debug)
  CXXFLAGS := $(CXXFLAGS_BASE) -O0 -g -DDEBUG
else ifeq ($(CONFIG),release)
  CXXFLAGS := $(CXXFLAGS_BASE) -O2 -DNDEBUG
else
  $(error Unknown CONFIG '$(CONFIG)'. Use CONFIG=debug or CONFIG=release.)
endif

# Sanitizers (useful for catching memory bugs)
ifeq ($(ASAN),1)
  CXXFLAGS += -fsanitize=address,undefined -fno-omit-frame-pointer
  LDFLAGS  := $(LDFLAGS_BASE) -fsanitize=address,undefined
else
  LDFLAGS  := $(LDFLAGS_BASE)
endif

.PHONY: all clean run test test-renderer print-vars FORCE

all: $(BUILD_DIR)/$(TARGET)
ifeq ($(SERVER_AGENT),1)
all: agent
endif

# Optional host library. No dependency on Swift or Vulkan, no agent in the TCP server.
.PHONY: agent
agent: $(AGENT_LIB)

$(AGENT_LIB): $(NATIVE_DIR)/BVRNative.cpp $(NATIVE_DIR)/BVRNative.h Agent/ScriptBridge.cpp Renderer/GSCInterpreter.cpp Renderer/GSCInterpreter.h
	@mkdir -p $(dir $@)
	$(CXX) $(filter-out -MMD -MP,$(CXXFLAGS)) -fPIC -shared -I$(NATIVE_DIR) -IRenderer $(filter %.cpp,$^) -o $@

$(WEB_EMBED_TOOL): $(WEB_EMBED_TOOL_SRC) $(SRC_DIR)/LZ4.cpp $(INC_DIR)/LZ4.h
	@mkdir -p $(dir $@)
	$(CXX) -std=c++17 -Wall -Wextra -Wpedantic -I$(INC_DIR) \
		$(WEB_EMBED_TOOL_SRC) $(SRC_DIR)/LZ4.cpp -o $@

$(GENERATED_WEB_SRC): $(WEB_ASSETS) $(WEB_EMBED_TOOL)
	$(WEB_EMBED_TOOL) --web-dir $(WEB_DIR) --out-dir $(SRC_DIR)

$(GENERATED_WEB_HDR): $(GENERATED_WEB_SRC)
	@test -f $@ || $(WEB_EMBED_TOOL) --web-dir $(WEB_DIR) --out-dir $(SRC_DIR)

SERVER_OBJ := $(BUILD_DIR)/obj$(if $(filter 1,$(SERVER_RENDERER)),/with-renderer)
$(SERVER_OBJ)/HTTPWebServer.o: $(GENERATED_WEB_HDR)

$(BUILD_DIR)/$(TARGET): $(OBJS)
	@mkdir -p $(dir $@)
	$(CXX) $(OBJS) -o $@ $(LDFLAGS)

$(SERVER_OBJ)/main.o: $(SRC_DIR)/main.cpp FORCE
	@mkdir -p $(dir $@)
	$(CXX) $(CXXFLAGS) $(BUILD_ID_FLAGS) -c $< -o $@

ifeq ($(SERVER_RENDERER),1)
$(RENDERER_DIR)/%.o: Renderer/%.cpp
	@mkdir -p $(dir $@)
	$(CXX) $(CXXFLAGS) $(RENDERER_FLAGS) -c $< -o $@
endif

$(SERVER_OBJ)/%.o: $(SRC_DIR)/%.cpp
	@mkdir -p $(dir $@)
	$(CXX) $(CXXFLAGS) -c $< -o $@

run: all
	./$(BUILD_DIR)/$(TARGET) $(ARGS)

test:
	sh ../Tests/Runner/test-auth-crypto.sh
	sh ../Tests/Runner/test-cpp-server-security.sh

ifeq ($(SERVER_RENDERER),1)
test-renderer: $(RENDERER_OBJS) $(addprefix $(SERVER_OBJ)/,BORGVRFileData.o BORGVRMetaData.o LZ4.o MemoryMappedFile.o)
	$(CXX) $(CXXFLAGS) $(RENDERER_FLAGS) -IRenderer ../Tests/Server/ServerRendererTests.cpp $^ -o $(BUILD_DIR)/test-renderer $(LDFLAGS)
	$(BUILD_DIR)/test-renderer Renderer/headless.gsc
else
test-renderer:
	@echo "Use make SERVER_RENDERER=1 test-renderer" >&2
	@exit 1
endif

clean:
	rm -rf $(BUILD_DIR)
	rm -f $(GENERATED_WEB_SRC) $(GENERATED_WEB_HDR)

print-vars:
	@echo "UNAME_S=$(UNAME_S)"
	@echo "CONFIG=$(CONFIG)"
	@echo "SERVER_RENDERER=$(SERVER_RENDERER)"
	@echo "ASAN=$(ASAN)"
	@echo "UNIVERSAL=$(UNIVERSAL)"
	@echo "BUILD_TIMESTAMP=$(BUILD_TIMESTAMP)"
	@echo "BORGVR_SERVER_VERSION=$(BORGVR_SERVER_VERSION)"
	@echo "CXX=$(CXX)"
	@echo "CXXFLAGS=$(CXXFLAGS)"
	@echo "LDFLAGS=$(LDFLAGS)"
	@echo "SRCS=$(SRCS)"

-include $(DEPS)

# Copyright (c) 2026 Computer Graphics and Visualization Group, University of Duisburg-Essen
#
# Permission is hereby granted, free of charge, to any person obtaining a copy of this
# software and associated documentation files (the "Software"), to deal in the Software
# without restriction, including without limitation the rights to use, copy, modify,
# merge, publish, distribute, sublicense, and/or sell copies of the Software, and to
# permit persons to whom the Software is furnished to do so, subject to the following
# conditions:
#
# The above copyright notice and this permission notice shall be included in all copies or
# substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
# INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
# PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS
# BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
# OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
# IN THE SOFTWARE.
