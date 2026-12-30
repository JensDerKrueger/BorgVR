#include "BVRNative.h"
#include "GSCInterpreter.h"
#include <sstream>
#include <stdexcept>

// Use the renderer's parser, including its variable scope and arithmetic. The
// host registers only its own commands and returns a borrowed UTF-8 result.
using Callback = const char* (*)(const char*, size_t, const char* const*);
extern "C" BVR_PUBLIC int bvr_script(const char* source, const char* commands,
                                    const char* values, Callback call) try {
  if (!source || !commands || !values || !call) return -1;
  using GSC = server_renderer::GSCInterpreter;
  GSC gsc;
  auto bind = [&](const char* list, bool value) {
    std::istringstream names(list);
    std::string name;
    while (names >> name) {
      auto invoke = [name,call](const GSC::Args& args) {
        std::vector<const char*> argv;
        for (auto& s : args) argv.push_back(s.c_str());
        auto reply = call(name.c_str(),argv.size(),argv.data());
        if (!reply) throw std::runtime_error(name + " failed");
        return std::string(reply);
      };
      // Forward releases before capture so only frames still referenced by
      // the outer script stay pinned in the persistent renderer session.
      if (value && name == "capture") {
        gsc.value(name,[invoke,call,frames=GSC::Args{}](const GSC::Args& args,
                  const GSC::References& referenced) mutable {
          for (auto it=frames.begin(); it!=frames.end();) {
            if (referenced(*it)) { ++it; continue; }
            const char* id=it->c_str();
            if (!call("release",1,&id)) throw std::runtime_error("release failed");
            it=frames.erase(it);
          }
          frames.push_back(invoke(args));
          return frames.back();
        });
      } else if (value) gsc.value(name,invoke);
      else gsc.command(name,invoke);
    }
  };
  bind(commands,false);
  bind(values,true);
  std::istringstream input(source);
  gsc.execute(input);
  return 0;
} catch (const std::exception& e) {
  const char* error = e.what();
  call(nullptr,1,&error);
  return -1;
} catch (...) { return -1; }

/*
MIT License

Copyright (c) 2026 Computer Graphics and Visualization Group, University of
 Duisburg-Essen

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
 */
