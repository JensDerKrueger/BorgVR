#include "GSCInterpreter.h"

#include <cctype>
#include <charconv>
#include <cmath>
#include <cstdint>
#include <cstdlib>
#include <iomanip>
#include <limits>
#include <optional>
#include <sstream>
#include <stdexcept>
#include <utility>

namespace server_renderer {
namespace {
using Args = GSCInterpreter::Args;
using Variables = GSCInterpreter::Variables;
using Integer = std::int64_t;

void require(bool ok, const std::string& message) {
  if (!ok) throw std::runtime_error(message);
}

Args tokenize(const std::string& line) {
  Args words;
  std::string token;
  char quote = 0;
  bool escaped = false, started = false;
  auto finish = [&] {
    if (started) words.push_back(token);
    token.clear();
    started = false;
  };
  for (char c : line) {
    if (escaped) {
      token += c;
      escaped = false;
    } else if (quote) {
      if (c == '\\') escaped = true;
      else if (c == quote) quote = 0;
      else token += c;
    } else if (c == '#') {
      break;
    } else if (std::isspace(static_cast<unsigned char>(c))) {
      finish();
    } else {
      started = true;
      if (c == '"' || c == '\'') quote = c;
      else token += c;
    }
  }
  require(!quote, "unterminated quoted string");
  finish();
  return words;
}

std::string expand(const std::string& token, const Variables& vars) {
  std::string result;
  for (size_t i = 0; i < token.size();) {
    if (token[i++] != '$') {
      result += token[i-1];
    } else if (i < token.size() && token[i] == '$') {
      result += '$';
      ++i;
    } else {
      std::string key;
      if (i < token.size() && token[i] == '{') {
        auto end = token.find('}', ++i);
        require(end != std::string::npos, "missing } in variable");
        key = token.substr(i, end-i);
        i = end+1;
      } else {
        const auto start = i;
        while (i < token.size() && (std::isalnum(static_cast<unsigned char>(token[i])) || token[i] == '_')) ++i;
        key = token.substr(start, i-start);
      }
      auto found = vars.find(key);
      require(found != vars.end(), "undefined variable $" + key);
      result += found->second;
    }
    require(result.size() <= 2*1024*1024, "expanded token too long");
  }
  return result;
}

std::optional<Integer> integer(const std::string& text) {
  Integer n;
  auto end = text.data() + text.size();
  auto result = std::from_chars(text.data(), end, n);
  if (result.ec == std::errc{} && result.ptr == end) return n;
  return {};
}

std::optional<double> number(const std::string& text) {
  char* end = nullptr;
  double value = std::strtod(text.c_str(), &end);
  if (!text.empty() && end == text.c_str()+text.size() && std::isfinite(value)) return value;
  return {};
}

bool condition(const Args& a) {
  if (a.size() == 1) {
    if (auto n = integer(a[0])) return *n != 0;
    if (a[0] == "true" || a[0] == "on" || a[0] == "yes") return true;
    if (a[0] == "false" || a[0] == "off" || a[0] == "no") return false;
  } else if (a.size() == 3) {
    auto compare = [&](auto x, auto y) {
      if (a[1] == "==") return x == y;
      if (a[1] == "!=") return x != y;
      if (a[1] == ">") return x > y;
      if (a[1] == "<") return x < y;
      if (a[1] == ">=") return x >= y;
      if (a[1] == "<=") return x <= y;
      throw std::runtime_error("invalid comparison");
    };
    if (auto x = integer(a[0]), y = integer(a[2]); x && y) return compare(*x, *y);
    if (auto x = number(a[0]), y = number(a[2]); x && y) return compare(*x, *y);
    if (a[1] == "==" || a[1] == "!=") return compare(a[0], a[2]);
  }
  throw std::runtime_error("invalid if condition");
}

Integer calculate(Integer x, char op, Integer y) {
  constexpr auto low = std::numeric_limits<Integer>::min();
  constexpr auto high = std::numeric_limits<Integer>::max();
  switch (op) {
    case '+':
      if (y >= 0 ? x <= high-y : x >= low-y) return x+y;
      break;
    case '-':
      if (y >= 0 ? x >= low+y : x <= high+y) return x-y;
      break;
    case '*':
      if (!x || !y) return 0;
      if (x > 0 ? (y > 0 ? x <= high/y : y >= low/x)
                : (y > 0 ? x >= low/y : x >= high/y)) return x*y;
      break;
    case '/':
      require(y != 0, "division by zero");
      if (x != low || y != -1) return x/y;
      break;
  }
  throw std::runtime_error("integer overflow");
}

std::string arithmetic(const std::string& lhs, char op, const std::string& rhs) {
  if (auto x = integer(lhs), y = integer(rhs); x && y) return std::to_string(calculate(*x, op, *y));
  auto x = number(lhs), y = number(rhs);
  require(x && y, "expected numeric operands");
  require(op != '/' || *y != 0, "division by zero");
  double result = op == '+' ? *x + *y : op == '-' ? *x - *y : op == '*' ? *x * *y : *x / *y;
  require(std::isfinite(result), "non-finite result");
  std::ostringstream s;
  s << std::setprecision(std::numeric_limits<double>::max_digits10) << result;
  auto text = s.str();
  if (text.find_first_of(".eE") == std::string::npos) text += ".0";
  return text;
}

// GSC operands and operators are separate tokens. Evaluate products before sums.
std::string expression(const Args& args) {
  size_t i = 0;
  auto product = [&]() {
    auto result = args.at(i++);
    while (i < args.size() && (args[i] == "*" || args[i] == "/")) {
      char op = args[i++][0];
      require(i < args.size(), "missing operand");
      result = arithmetic(result, op, args[i++]);
    }
    return result;
  };
  auto result = product();
  while (i < args.size()) {
    require(args[i] == "+" || args[i] == "-", "invalid expression");
    char op = args[i++][0];
    require(i < args.size(), "missing operand");
    result = arithmetic(result, op, product());
  }
  return result;
}

struct Instruction {
  size_t line;
  std::string name;
  Args args;
  size_t jump = 0;
};

struct Loop {
  size_t first, end;
  Integer count, index = 0;
  std::string counter;
  std::optional<std::string> saved;
};
} // namespace

void GSCInterpreter::command(const std::string& name, Command action) {
  commands_[name] = std::move(action);
}

void GSCInterpreter::setDirectory(const std::string& path) {
  if (path.empty()) throw std::runtime_error("empty output directory");
  auto dir=std::filesystem::absolute(std::filesystem::u8path(path));
  std::filesystem::create_directories(dir);
  directory_=std::move(dir);
}

std::filesystem::path GSCInterpreter::resolve(const std::string& path) const {
  if (path.empty()) throw std::runtime_error("empty path");
  return directory_/std::filesystem::u8path(path);
}

void GSCInterpreter::fileCommand(const std::string& name, Command action, bool last) {
  command(name,[this,action=std::move(action),last](Args args) {
    if (args.empty()) throw std::runtime_error("expected a file path");
    auto& path=last?args.back():args.front();
    path=resolve(path).u8string();
    action(args);
  });
}

void GSCInterpreter::value(const std::string& name, Value action) {
  values_[name] = [action=std::move(action)](const Args& args,const References&){return action(args);};
}

void GSCInterpreter::value(const std::string& name, ManagedValue action) {
  values_[name] = std::move(action);
}

void GSCInterpreter::execute(std::istream& source) const {
  Variables vars;
  execute(source, vars);
}

void GSCInterpreter::execute(std::istream& source, Variables& vars) const {
  size_t line = 0;
  std::vector<Loop> loops;
  auto restoreCounter = [&] {
    auto& loop = loops.back();
    if (loop.saved) vars[loop.counter] = std::move(*loop.saved);
    else if (!loop.counter.empty()) vars.erase(loop.counter);
    loops.pop_back();
  };
  try {
    std::vector<Instruction> program;
    std::vector<size_t> blocks;
    std::string raw;
    size_t bytes = 0;
    // Resolve all block edges before executing the first command.
    while (std::getline(source, raw)) {
      ++line;
      bytes += raw.size()+1;
      require(bytes <= 4*1024*1024, "script too large");
      if (line == 1 && raw.compare(0, 3, "\xef\xbb\xbf") == 0) raw.erase(0, 3);
      auto words = tokenize(raw);
      if (words.empty()) continue;
      const auto i = program.size();
      const auto& name = words[0];
      if (name == "if" || name == "repeat") {
        require(name == "if" ? (words.size() == 2 || words.size() == 4) :
                (words.size() == 2 || (words.size() == 4 && words[2] == "as")), "invalid " + name);
        blocks.push_back(i);
      } else if (name == "else" || name == "endif" || name == "endrepeat") {
        require(words.size() == 1 && !blocks.empty(), "unmatched " + name);
        auto& start = program[blocks.back()];
        require(name == "endrepeat" ? start.name == "repeat" :
                (start.name == "if" || (name == "endif" && start.name == "else")), "unmatched " + name);
        start.jump = i+1;
        if (name == "else") blocks.back() = i;
        else blocks.pop_back();
      } else if (name == "break") {
        bool inLoop = false;
        for (auto block : blocks) if (program[block].name == "repeat") inLoop = true;
        require(inLoop && words.size() == 1, "invalid break");
      } else if (name == "set" || name == "unset") {
        require(name == "set" ? words.size() >= 3 : words.size() == 2, "invalid " + name);
      } else {
        require(commands_.count(name), "unsupported command: " + name);
      }
      program.push_back({line, name, Args(words.begin()+1, words.end())});
    }
    require(source.eof() && !source.bad(), "cannot read script");
    if (!blocks.empty()) {
      line = program[blocks.back()].line;
      throw std::runtime_error("unclosed " + program[blocks.back()].name);
    }

    References references=[&](const std::string& handle) {
      for (const auto& var:vars) if (var.second==handle) return true;
      for (const auto& loop:loops) if (loop.saved==handle) return true;
      return false;
    };
    size_t budget = 1000000;
    for (size_t pc = 0; pc < program.size();) {
      const auto& inst = program[pc++];
      line = inst.line;
      require(budget-- > 0, "instruction limit exceeded");
      const auto& cmd = inst.name;
      auto args = inst.args;
      if (cmd == "repeat") {
        auto count = integer(expand(args[0], vars));
        require(count && *count >= 0, "invalid loop count");
        if (*count == 0) { pc = inst.jump; continue; }
        Loop frame{pc, inst.jump, *count, 0, {}, {}};
        if (args.size() == 3) {
          auto& key = frame.counter;
          key = args[2];
          if (key.size() >= 3 && key[0] == '$' && key[1] == '{' && key.back() == '}')
            key = key.substr(2, key.size()-3);
          else if (!key.empty() && key.front() == '$') key.erase(0, 1);
          require(!key.empty(), "empty counter name");
          if (vars.count(key)) frame.saved = vars[key];
          vars[key] = "0";
        }
        loops.push_back(std::move(frame));
        continue;
      }
      if (cmd == "endrepeat" || cmd == "break") {
        auto& loop = loops.back();
        if (cmd == "endrepeat" && ++loop.index < loop.count) {
          if (!loop.counter.empty()) vars[loop.counter] = std::to_string(loop.index);
          pc = loop.first;
        } else {
          pc = loop.end;
          restoreCounter();
        }
        continue;
      }
      for (auto& arg : args) arg = expand(arg, vars);
      if (cmd == "if") {
        if (!condition(args)) pc = inst.jump;
      } else if (cmd == "else") {
        pc = inst.jump;
      } else if (cmd == "endif") {
        continue;
      } else if (cmd == "unset") {
        vars.erase(args[0]);
      } else if (cmd == "set") {
        Args rhs(args.begin()+1, args.end());
        auto callback = values_.find(rhs[0]);
        vars[args[0]] = callback == values_.end() ? expression(rhs) :
                        callback->second(Args(rhs.begin()+1, rhs.end()),references);
      } else {
        commands_.at(cmd)(args);
      }
    }
  } catch (const std::exception& error) {
    while (!loops.empty()) restoreCounter();
    throw std::runtime_error("line " + std::to_string(line) + ": " + error.what());
  }
}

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
