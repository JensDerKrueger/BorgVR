#pragma once

#include <filesystem>
#include <functional>
#include <iosfwd>
#include <memory>
#include <string>

namespace server_renderer {

// Build capability only; device selection stays lazy and script-controlled.
bool vulkanBuiltIn() noexcept;

// Local scripts only. Throws with file and line information on failure.
using AssetLookup = std::function<std::filesystem::path(const std::string&)>;
using DatasetLookup = AssetLookup;
using DatasetVisitor = std::function<void(const std::string&, const std::string&)>;
using DatasetCatalog = std::function<void(const DatasetVisitor&)>;
using Analysis = std::function<std::string(const std::string& dataset, const std::string& prompt,
                                           const std::string& png, const std::string& visualization)>;
std::string stdioAnalysis(const std::string&, const std::string&, const std::string&, const std::string&);

// Synchronous, one caller at a time. The log stream must outlive the session.
class RendererSession final {
public:
  explicit RendererSession(std::ostream& log, DatasetLookup lookup = {}, AssetLookup meshLookup = {},
                           Analysis analysis = {});
  ~RendererSession();
  void runFile(const std::filesystem::path& path);
  void execute(const std::string& source);
  void reset(bool keepDevice = false);

private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

void runStdioSession(const DatasetLookup& lookup, const AssetLookup& meshLookup, const DatasetCatalog& catalog = {});
void runGSC(const std::filesystem::path& path, std::ostream& log, const DatasetLookup& lookup = {},
            const AssetLookup& meshLookup = {}, const Analysis& analysis = {});

} // namespace server_renderer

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
