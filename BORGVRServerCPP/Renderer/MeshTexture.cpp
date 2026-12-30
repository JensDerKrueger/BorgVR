#include "Volume.h"
#include <algorithm>
#include <cmath>
#include <stdexcept>
#include <string_view>

namespace server_renderer {
namespace {
using Bytes=std::vector<uint8_t>;
void require(bool ok) {
  if (!ok) throw std::runtime_error("invalid or unsupported embedded mesh texture");
}

struct Input {
  std::string_view s;
  std::string_view take(size_t n) {
    require(n<=s.size());
    auto data=s.substr(0,n);
    s.remove_prefix(n);
    return data;
  }
  unsigned number(int n=1) {
    unsigned v=0;
    for (unsigned char c:take(n)) v=(v<<8)|c;
    return v;
  }
};

MeshTexture image(unsigned w,unsigned h) {
  require(w && h && w<=16384 && h<=16384 && size_t(w)*h<=64*1024*1024);
  return {w,h,Bytes(size_t(w)*h*4,255)};
}

// JPEG and DEFLATE both use canonical Huffman codes in MSB-first order.
struct Huffman {
  unsigned counts[17]{};
  std::vector<unsigned> symbols;
  void lengths(const Bytes& lengths) {
    for (auto n:lengths) {require(n<=15);if (n) ++counts[n];}
    for (int n=1;n<=15;++n)
      for (size_t i=0;i<lengths.size();++i) if (lengths[i]==n) symbols.push_back(unsigned(i));
  }
  template<class Stream> unsigned read(Stream& stream) const {
    unsigned code=0,index=0;
    for (int n=1;n<=16;++n) {
      code=code*2+stream.get(1);
      if (code<counts[n]) return symbols.at(index+code);
      code-=counts[n];
      index+=counts[n];
    }
    throw std::runtime_error("invalid Huffman code in mesh texture");
  }
};

struct Deflate {
  Input input;
  unsigned pending=0,bits=0;
  unsigned get(unsigned n) {
    while (bits<n) {pending|=input.number()<<bits;bits+=8;}
    auto v=pending&((1u<<n)-1);
    pending>>=n;bits-=n;
    return v;
  }
  Bytes inflate(size_t limit) {
    const auto header=input.number(2);
    require(header%31==0 && (header&0x0f20)==0x0800 && header<0x8000);
    Bytes out;
    out.reserve(limit);
    bool final=false;
    while (!final) {
      final=get(1);
      auto type=get(2);
      if (!type) {
        bits=pending=0;
        auto n=get(16);
        require((get(16)^n)==65535 && n<=limit-out.size());
        auto block=input.take(n);
        out.insert(out.end(),block.begin(),block.end());
        continue;
      }
      require(type<=2);
      Huffman lit,dist;
      if (type==1) {
        Bytes lengths(288,8);
        std::fill_n(lengths.begin()+144,112,9);
        std::fill_n(lengths.begin()+256,24,7);
        lit.lengths(lengths);
        dist.lengths(Bytes(32,5));
      } else {
        unsigned n=get(5)+257,m=get(5)+1,k=get(4)+4;
        constexpr int order[]={16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15};
        Bytes lengths(19);
        for (unsigned i=0;i<k;++i) lengths[order[i]]=uint8_t(get(3));
        Huffman codes;
        codes.lengths(lengths);
        lengths.clear();
        while (lengths.size()<n+m) {
          auto c=codes.read(*this);
          if (c<16) lengths.push_back(uint8_t(c));
          else {
            require(c!=16 || !lengths.empty());
            auto count=c==16?3+get(2):c==17?3+get(3):11+get(7);
            uint8_t value=c==16?lengths.back():0;
            lengths.insert(lengths.end(),count,value);
          }
        }
        require(lengths.size()==n+m && lengths[256]);
        lit.lengths(Bytes(lengths.begin(),lengths.begin()+n));
        dist.lengths(Bytes(lengths.begin()+n,lengths.end()));
      }
      for (;;) {
        auto c=lit.read(*this);
        if (c==256) break;
        require(c<=285 && out.size()<limit);
        if (c<256) {out.push_back(uint8_t(c));continue;}
        constexpr unsigned base[]={3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258};
        auto n=base[c-257]+get(c<265 || c==285?0:1+(c-265)/4);
        auto d=dist.read(*this);
        require(d<30);
        auto extra=d<4?0:d/2-1;
        auto distance=d<4?d+1:1+((2+(d&1))<<extra)+get(extra);
        require(distance<=out.size() && n<=limit-out.size());
        while (n--) out.push_back(out[out.size()-distance]);
      }
    }
    unsigned a=1,b=0;
    for (auto x:out) {a=(a+x)%65521;b=(b+a)%65521;}
    require(out.size()==limit && input.number(4)==((b<<16)|a) && input.s.empty());
    return out;
  }
};

MeshTexture png(Input in) {
  require(in.take(8)=="\x89PNG\r\n\x1a\n");
  std::string packed;
  std::string_view palette;
  unsigned w=0,h=0,type=0;
  for (;;) {
    auto length=in.number(4);
    auto tag=in.take(4);
    Input chunk{in.take(length)};
    uint32_t crc=~0u;
    for (auto part:{tag,chunk.s}) for (unsigned char b:part) {
      crc^=b;
      for (int bit=0;bit<8;++bit) crc=(crc>>1)^((crc&1)?0xedb88320u:0);
    }
    require(~crc==in.number(4));
    if (tag=="IHDR") {
      require(!w && length==13);
      w=chunk.number(4);h=chunk.number(4);
      require(chunk.number()==8);
      type=chunk.number();
      require(chunk.number(3)==0);
    } else if (tag=="PLTE") palette=chunk.s;
    else if (tag=="IDAT") packed.append(chunk.s);
    else if (tag=="IEND") break;
    else require((tag.front()&32)!=0);
  }
  const unsigned channels=type==0 || type==3?1:type==2?3:type==4?2:type==6?4:0;
  require(channels!=0);
  auto out=image(w,h);
  size_t pitch=1+w*channels;
  auto bytes=Deflate{{packed}}.inflate(pitch*h);
  for (unsigned y=0;y<h;++y) {
    auto row=bytes.data()+y*pitch;
    auto mode=*row++;
    require(mode<=4);
    for (unsigned i=0;i<w*channels;++i) {
      int a=i>=channels?row[i-channels]:0,b=y?(row-pitch)[i]:0,c=y && i>=channels?(row-pitch)[i-channels]:0;
      int da=std::abs(b-c),db=std::abs(a-c),dc=std::abs(a+b-2*c);
      int paeth=da<=db && da<=dc?a:db<=dc?b:c;
      row[i]=uint8_t(row[i]+(mode==0?0:mode==1?a:mode==2?b:mode==3?(a+b)/2:paeth));
    }
    for (unsigned x=0;x<w;++x) {
      auto src=row+x*channels;
      auto dst=out.rgba.data()+4*(y*w+x);
      if (type==3) {
        require(size_t(src[0])*3+3<=palette.size());
        std::copy_n(palette.data()+3*src[0],3,dst);
      } else if (channels<=2) std::fill_n(dst,3,*src);
      else std::copy_n(src,3,dst);
    }
  }
  return out;
}

// Baseline JPEG, one interleaved scan. Decode one MCU at a time; the
// inverse DCT is separable, with precomputed normalized cosine weights.
struct JPEG {
  Input input;
  unsigned pending=0,bits=0;
  struct Channel {
    unsigned id=0,h=1,v=1,table=0,dc=0,ac=0;
    int prediction=0;
    std::array<float,256> samples{};
  } channel[3];
  Huffman codes[2][4];
  unsigned quant[4][64]{};
  float basis[8][8]{};

  unsigned get(unsigned n) {
    while (bits<n) {
      auto byte=input.number();
      if (byte==255) require(input.number()==0);
      pending=(pending<<8)|byte;bits+=8;
    }
    bits-=n;
    return (pending>>bits)&((1u<<n)-1);
  }
  int signedBits(unsigned n) {
    if (!n) return 0;
    int v=int(get(n));
    return v<(1<<(n-1))?v+1-(1<<n):v;
  }
  void block(Channel& c,unsigned x,unsigned y) {
    constexpr unsigned order[]={
      0,1,8,16,9,2,3,10,17,24,32,25,18,11,4,5,12,19,26,33,40,48,41,34,27,20,13,6,7,14,21,28,
      35,42,49,56,57,50,43,36,29,22,15,23,30,37,44,51,58,59,52,45,38,31,39,46,53,60,61,54,47,55,62,63};
    float values[64]{},temp[64]{};
    auto n=codes[0][c.dc].read(*this);
    require(n<=11 && quant[c.table][0]);
    c.prediction+=signedBits(n);
    require(std::abs(c.prediction)<32768);
    values[0]=float(c.prediction)*quant[c.table][0];
    for (unsigned i=1;i<64;) {
      auto run=codes[1][c.ac].read(*this);
      if (!run) break;
      if (run==240) {i+=16;require(i<=64);continue;}
      i+=run>>4;
      require(i<64 && (run&15) && (run&15)<=10);
      values[order[i]]=float(signedBits(run&15))*quant[c.table][i];
      ++i;
    }
    for (unsigned j=0;j<8;++j) for (unsigned i=0;i<8;++i)
      for (unsigned k=0;k<8;++k) temp[j*8+i]+=values[j*8+k]*basis[i][k];
    for (unsigned j=0;j<8;++j) for (unsigned i=0;i<8;++i) {
      float sum=0;
      for (unsigned k=0;k<8;++k) sum+=temp[k*8+i]*basis[j][k];
      c.samples[(8*y+j)*8*c.h+8*x+i]=std::clamp(std::round(sum),-128.f,127.f);
    }
  }

  MeshTexture decode() {
    require(input.number(2)==0xffd8);
    unsigned width=0,height=0,channels=0,mx=1,my=1,interval=0;
    for (;;) {
      require(input.number()==255);
      auto tag=input.number();
      while (tag==255) tag=input.number();
      Input chunk{input.take(input.number(2)-2)};
      if (tag==0xc0) {
        require(!channels && chunk.number()==8);
        height=chunk.number(2);width=chunk.number(2);channels=chunk.number();
        require(channels==1 || channels==3);
        for (unsigned i=0;i<channels;++i) {
          auto& c=channel[i];
          c.id=chunk.number();auto f=chunk.number();c.h=f>>4;c.v=f&15;c.table=chunk.number();
          require(c.h && c.v && c.h<=2 && c.v<=2 && c.table<4);
          mx=std::max(mx,c.h);my=std::max(my,c.v);
        }
      } else if (tag==0xdb) while (!chunk.s.empty()) {
        auto id=chunk.number();require(id<4);
        for (auto& value:quant[id]) value=chunk.number();
      } else if (tag==0xc4) while (!chunk.s.empty()) {
        auto id=chunk.number();require((id>>4)<2 && (id&15)<4);
        auto& table=codes[id>>4][id&15];
        table.symbols.clear();
        unsigned total=0;
        for (int i=1;i<=16;++i) total+=(table.counts[i]=chunk.number());
        require(total<=256);
        for (unsigned char c:chunk.take(total)) table.symbols.push_back(c);
      } else if (tag==0xdd) interval=chunk.number(2);
      else if (tag==0xda) {
        require(channels && chunk.number()==channels);
        for (unsigned i=0;i<channels;++i) {
          auto& c=channel[i];
          require(chunk.number()==c.id);
          auto f=chunk.number();c.dc=f>>4;c.ac=f&15;
          require(c.dc<4 && c.ac<4);
        }
        require(chunk.number(3)==0x003f00);
        break;
      } else if (tag<0xe0) throw std::runtime_error("mesh requires baseline JPEG or non-interlaced 8-bit PNG");
    }
    auto out=image(width,height);
    for (int i=0;i<8;++i) for (int k=0;k<8;++k)
      basis[i][k]=k?float(.5*std::cos((2*i+1)*k*3.141592653589793/16)):.35355339f;
    unsigned mcu=0,restart=0;
    for (unsigned y=0;y<height;y+=my*8) for (unsigned x=0;x<width;x+=mx*8) {
      if (interval && mcu && mcu%interval==0) {
        bits=pending=0;
        require(input.number(2)==0xffd0+restart%8);
        ++restart;
        for (auto& c:channel) c.prediction=0;
      }
      ++mcu;
      for (unsigned i=0;i<channels;++i) {
        auto& c=channel[i];
        for (unsigned j=0;j<c.v;++j) for (unsigned k=0;k<c.h;++k) block(c,k,j);
      }
      for (unsigned j=0;j<my*8 && y+j<height;++j) for (unsigned i=0;i<mx*8 && x+i<width;++i) {
        auto sample=[&](const Channel& c){return c.samples[(j*c.v/my)*c.h*8+i*c.h/mx];};
        float l=sample(channel[0])+128,cb=sample(channel[1]),cr=sample(channel[2]);
        auto byte=[](float v){return uint8_t(std::clamp(v+.5f,0.f,255.f));};
        auto dst=out.rgba.data()+4*((y+j)*width+x+i);
        dst[0]=byte(l+1.402f*cr);dst[1]=byte(l-.344136f*cb-.714136f*cr);dst[2]=byte(l+1.772f*cb);
      }
    }
    require(input.number(2)==0xffd9);
    return out;
  }
};
} // namespace

MeshTexture decodeMeshTexture(unsigned encoding,const std::string& data) {
  if (encoding==1) return png({data});
  if (encoding==2) {
    JPEG decoder{};
    decoder.input.s=data;
    return decoder.decode();
  }
  throw std::runtime_error("unknown mesh texture encoding");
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
