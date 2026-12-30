#pragma once

#include <functional>
#include <filesystem>
#include <iosfwd>
#include <string>
#include <unordered_map>
#include <vector>

namespace server_renderer {

class GSCInterpreter {
public:
  using Args = std::vector<std::string>;
  using Variables = std::unordered_map<std::string, std::string>;
  using Command = std::function<void(const Args&)>;
  using Value = std::function<std::string(const Args&)>;

  using References = std::function<bool(const std::string&)>;
  using ManagedValue = std::function<std::string(const Args&, const References&)>;
  void value(const std::string& name, ManagedValue action);
  void command(const std::string& name, Command action);
  void fileCommand(const std::string& name, Command action, bool last = false);
  void setDirectory(const std::string& path);
  std::filesystem::path resolve(const std::string& path) const;
  void value(const std::string& name, Value action);
  void execute(std::istream& source) const;
  void execute(std::istream& source, Variables& vars) const;

private:
  std::filesystem::path directory_;
  std::unordered_map<std::string, Command> commands_;
  std::unordered_map<std::string, ManagedValue> values_;
};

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
