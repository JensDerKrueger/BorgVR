#pragma once
#include "Volume.h"
#include <cctype>
#include <cmath>
#include <set>
#include <sstream>
#include <stdexcept>

namespace server_renderer::document {
inline void check(bool valid) {
  if (!valid) throw std::runtime_error("invalid BorgVR document or transfer function");
}

// The GSC wire format uses numeric arrays and ASCII field/enum names only.
// Decode directly into the target types, with no arbitrary JSON recursion.
struct Reader {
  std::istringstream input;
  explicit Reader(const std::string& text):input(text) { input.imbue(std::locale::classic()); }
  bool take(char c) {
    input>>std::ws;
    if (input.peek()!=c) return false;
    input.get();
    return true;
  }
  void finish() { input>>std::ws;check(input.eof()); }
  std::string word() {
    check(take('"'));
    std::string s;
    for (char c;input.get(c);) {
      if (c=='"') return s;
      if (c=='\\') check(bool(input.get(c)) && (c=='/' || c=='"' || c=='\\'));
      check(static_cast<unsigned char>(c)>=32);
      s+=c;
    }
    throw std::runtime_error("unterminated JSON string");
  }
  float number(float lo=0,float hi=1) {
    float x;
    check(bool(input>>x) && x>=lo && x<=hi);
    return x;
  }
  bool boolean() {
    bool b;
    check(bool(input>>std::boolalpha>>b));return b;
  }
  template<class F> void list(size_t limit,F read) {
    check(take('['));
    if (take(']')) return;
    size_t i=0;
    do { check(++i<=limit);read(); } while (take(','));
    check(take(']'));
  }
  template<class F> void fields(F read, bool allowEmpty=false) {
    check(take('{'));
    if (allowEmpty && take('}')) return;
    std::set<std::string> seen;
    do {
      auto name=word();
      check(seen.insert(name).second && take(':'));
      read(name);
    } while (take(','));
    check(take('}'));
  }
  // Swift settings may contain unrelated UI, server or platform values.
  // Consume them without retaining (or later exporting) their contents.
  void skipValue(unsigned depth=0) {
    check(depth<32);
    input>>std::ws;
    switch (input.peek()) {
      case '{': fields([&](const std::string&){skipValue(depth+1);},true); break;
      case '[': list(100000,[&]{skipValue(depth+1);}); break;
      case '"':
        input.get();
        for (;;) {
          int c=input.get();
          check(c>=32);
          if (c=='"') break;
          if (c=='\\') {
            c=input.get();
            if (c=='u') {
              for (int i=0;i<4;++i) check(std::isxdigit(input.get()));
            } else check(c>=0 && std::string("\"\\/bfnrt").find(char(c))!=std::string::npos);
          }
        }
        break;
      case 'n': for (char c:std::string("null")) check(input.get()==c); break;
      case 't': case 'f': boolean(); break;
      default: { double n; check(bool(input>>n) && std::isfinite(n)); }
    }
  }
  template<size_t N> std::array<float,N> vec(float lo=0,float hi=1) {
    std::array<float,N> v;
    check(take('['));
    for (size_t i=0;i<N;++i) {
      if (i) check(take(','));
      v[i]=number(lo,hi);
    }
    check(take(']'));
    return v;
  }
  Vec4 sample() {
    auto v=vec<4>(0,255);
    for (auto& f:v) {check(std::floor(f)==f);f/=255;}
    return v;
  }
};


std::string uuid(const std::string& existing={});
std::vector<uint32_t> readPrimitives(Reader&, std::string& description);
} // namespace server_renderer::document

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
