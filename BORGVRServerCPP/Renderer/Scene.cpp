#include "Scene.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <iomanip>
#include <map>
#include <numeric>
#include <sstream>
#include <stdexcept>

namespace server_renderer {
namespace {
using Point = std::array<double,3>;
using Edge = std::array<size_t,2>;
using Face = std::array<size_t,3>;
Point operator+(Point a, Point b) { return {a[0]+b[0], a[1]+b[1], a[2]+b[2]}; }
Point operator-(Point a, Point b) { return {a[0]-b[0], a[1]-b[1], a[2]-b[2]}; }
Point operator*(Point a, double s) { return {a[0]*s, a[1]*s, a[2]*s}; }
Point cross(Point a, Point b) {
  return {a[1]*b[2]-a[2]*b[1], a[2]*b[0]-a[0]*b[2], a[0]*b[1]-a[1]*b[0]};
}
double dot(Point a, Point b) { return a[0]*b[0]+a[1]*b[1]+a[2]*b[2]; }
double length(Point a) { return std::sqrt(dot(a,a)); }
Point unit(Point a) {
  double n = length(a);
  if (n < 1e-12) throw std::runtime_error("degenerate measurement");
  return a*(1/n);
}

double areaHull(std::vector<Point>& points, std::vector<Edge>& edges, std::vector<Face>& faces) {
  const Point origin = points[0], u = unit(points[1]-origin);
  const Point v = unit(cross(cross(u, points[2]-origin),u));
  for (auto& p : points) p = {dot(p-origin,u), dot(p-origin,v), 0};
  std::vector<size_t> order(points.size()), hull;
  std::iota(order.begin(), order.end(), 0);
  std::sort(order.begin(),order.end(),[&](size_t a,size_t b){return points[a]<points[b];});
  for (int pass=0; pass<2; ++pass) {
    auto base = hull.size();
    for (auto id : order) {
      while (hull.size() >= base+2) {
        auto a=points[hull[hull.size()-2]], b=points[hull.back()];
        if (cross(b-a, points[id]-a)[2] > 0) break;
        hull.pop_back();
      }
      hull.push_back(id);
    }
    hull.pop_back();
    std::reverse(order.begin(),order.end());
  }
  double area=0;
  for (size_t i=0; i<hull.size(); ++i) {
    auto a=hull[i], b=hull[(i+1)%hull.size()];
    edges.push_back({a,b});
    if (i>0 && i+1<hull.size()) faces.push_back({hull[0],a,b});
    area += cross(points[a],points[b])[2];
  }
  return std::abs(area)*0.5;
}

// Grow an oriented tetrahedron across the horizon of each new point.
double volumeHull(const std::vector<Point>& p, std::vector<Edge>& edges, std::vector<Face>& faces) {
  size_t b=0,c=0,d=0;
  for (size_t i=1;i<p.size();++i)
    if (length(p[i]-p[0])>length(p[b]-p[0])) b=i;
  if (length(p[b]-p[0])<1e-12) return 0;
  auto axis = unit(p[b]-p[0]);
  for (size_t i=1;i<p.size();++i)
    if (length(cross(axis,p[i]-p[0]))>length(cross(axis,p[c]-p[0]))) c=i;
  if (length(cross(axis,p[c]-p[0]))<1e-12) return 0;
  auto n=unit(cross(axis,p[c]-p[0]));
  for (size_t i=1;i<p.size();++i)
    if (std::abs(dot(n,p[i]-p[0]))>std::abs(dot(n,p[d]-p[0]))) d=i;
  if (std::abs(dot(n,p[d]-p[0]))<1e-10) return 0;
  auto inside=(p[0]+p[b]+p[c]+p[d])*0.25;
  auto normal=[&](Face f){return cross(p[f[1]]-p[f[0]],p[f[2]]-p[f[0]]);};
  auto add=[&](Face f){
    if (dot(normal(f),inside-p[f[0]])>0) std::swap(f[1],f[2]);
    faces.push_back(f);
  };
  add({0,b,c}); add({0,b,d}); add({0,c,d}); add({b,c,d});
  for (size_t i=1;i<p.size();++i) {
    if (i==b || i==c || i==d) continue;
    std::map<Edge,int> horizon;
    faces.erase(std::remove_if(faces.begin(),faces.end(),[&](Face f){
      auto g=normal(f);
      if (dot(g,p[i]-p[f[0]])<=1e-10*length(g)) return false;
      for (int j=0;j<3;++j) {
        auto [x,y]=std::minmax(f[j],f[(j+1)%3]);
        ++horizon[{x,y}];
      }
      return true;
    }),faces.end());
    for (auto [edge,count]:horizon) if (count==1) add({edge[0],edge[1],i});
  }
  double volume=0;
  std::map<Edge,Point> adjacent;
  for (auto f:faces) {
    auto g=normal(f);
    if (length(g)<1e-12) continue;
    volume+=dot(g,p[f[0]]-inside)/6;
    for (int j=0;j<3;++j) {
      auto [x,y]=std::minmax(f[j],f[(j+1)%3]);
      auto [it,first]=adjacent.emplace(Edge{x,y},unit(g));
      if (!first && dot(it->second,unit(g))<0.999999) edges.push_back(it->first);
    }
  }
  return volume;
}

double geometry(const Volume& volume, const Measurement& m, std::vector<Edge>& edges,
                std::vector<Face>& faces, std::vector<Vec3>& positions) {
  positions=m.points;
  edges.clear();
  std::vector<Point> p;
  for (auto a:m.points)
    p.push_back({double(a[0])*volume.extent[0], double(a[1])*volume.extent[1], double(a[2])*volume.extent[2]});
  const double scale = volume.longestMeters;
  if (m.kind=="length" && p.size()>=2) {
    double sum=0;
    for (size_t i=1;i<p.size();++i) {
      edges.push_back({i-1,i});
      sum+=length(p[i]-p[i-1]);
    }
    return sum*scale;
  }
  if (m.kind=="area" && p.size()>=3) {
    if (length(cross(p[1]-p[0],p[2]-p[0]))<1e-12) return 0;
    auto n=unit(cross(p[1]-p[0],p[2]-p[0]));
    for (size_t i=3;i<p.size();++i) {
      auto projected=p[i]-n*dot(n,p[i]-p[0]);
      for (int k=0;k<3;++k) positions[i][k]=float(projected[k]/volume.extent[k]);
    }
    return areaHull(p,edges,faces)*scale*scale;
  }
  if (m.kind=="volume" && p.size()>=4) return volumeHull(p,edges,faces)*scale*scale*scale;
  return 0; // Swift documents may contain a measurement still being placed.
}

} // namespace

double measure(const Volume& volume, const Measurement& m, std::vector<Edge>& edges) {
  std::vector<Face> faces;
  std::vector<Vec3> positions;
  return geometry(volume,m,edges,faces,positions);
}

float View::visibleHeight() const {
  // Both screen projections frame the same plane through the model origin.
  return 2 * cameraDistance * std::tan(fov * 0.00872664626f);
}

static Point rotated(Point p, Vec4 q) {
  Point axis{q[0],q[1],q[2]};
  return p+cross(axis,cross(axis,p)+p*q[3])*2;
}

bool View::needsLODBlend(const Volume& volume, float depthScale) const {
  if (!lodBlending || lod || bricks || volume.levels.size()<2) return false;
  // Match the first 0.3-level transition in raycast.comp, including roundoff.
  const double limit=std::exp2(0.85)*0.9999;
  if (parallel) return cameraDistance/zoom*depthScale>=limit;
  const auto eye=rotated({-translation[0]/zoom,-translation[1]/zoom,cameraDistance/zoom},
                         {-rotation[0],-rotation[1],-rotation[2],rotation[3]});
  const auto border=volume.renderingBorder();
  Point far{};
  for (int i=0;i<3;++i) {
    const double a=(low[i]+border[i]-.5)*volume.extent[i];
    const double b=(high[i]-border[i]-.5)*volume.extent[i];
    far[i]=std::max(std::abs(a-eye[i]),std::abs(b-eye[i]));
  }
  return length(far)*depthScale>=limit;
}

float View::viewAngle(Vec3 direction) const {
  Point p{direction[0],direction[1],direction[2]};
  double n = length(p);
  if (!(n > 0) || !std::isfinite(n)) throw std::runtime_error("invalid view direction");
  return float(std::acos(std::clamp(rotated(p,rotation)[2]/n,-1.,1.))*180/std::acos(-1.));
}

static Point offset(Vec3 point, Vec3 extent, Vec4 rotation) {
  Point local{};
  for (int i=0;i<3;++i) local[i]=(point[i]-.5)*extent[i];
  return rotated(local,rotation);
}

void zoomToFit(View& view, Vec3 extent) {
  const double half=view.visibleHeight()*.5;
  const double aspect=double(view.width)/view.height;
  double limit=0;
  for (int i=0;i<8;++i) {
    auto p=offset({float(i&1),float((i>>1)&1),float(i>>2)},extent,view.rotation);
    // Solve the side and depth clip inequalities for reciprocal scale.
    double side=std::max(std::abs(p[0])/aspect,std::abs(p[1]))/half;
    if (!view.parallel) side+=p[2]/View::cameraDistance;
    limit=std::max({limit,side,p[2]/(View::cameraDistance-View::nearZ),
                    -p[2]/(View::farZ-View::cameraDistance)});
  }
  if (!(limit>0)) throw std::runtime_error("invalid volume bounds");
  view.zoom=std::nextafter(float(1/limit),0.f);
  view.translation={};
}

void focusAt(View& view, Vec3 extent, Vec3 point, float zoom) {
  if (!(zoom>=1 && zoom<=8)) throw std::runtime_error("relative zoom must be 1..8");
  const auto p=offset(point,extent,view.rotation);
  const double distance=View::cameraDistance;
  const double factor=view.parallel?zoom:distance*zoom/std::max(.0001,distance+(zoom-1)*view.zoom*p[2]);
  const float scale=std::clamp(float(view.zoom*factor),.2f,20.f);
  if (!view.parallel && scale*p[2]>=distance) throw std::runtime_error("focus behind camera");
  view.zoom=scale;
  view.translation={float(-scale*p[0]),float(-scale*p[1]),0};
}

void rotateAroundPoint(View& view, Vec3 extent, Vec3 point, float degrees) {
  auto q=view.rotation;
  const auto pivot=offset(point,extent,q);
  double angle=-std::remainder(degrees,360.f)*std::acos(-1.)/360;
  float c=float(std::cos(angle)), s=float(std::sin(angle));
  view.rotation={c*q[0]-s*q[1],c*q[1]+s*q[0],c*q[2]+s*q[3],c*q[3]-s*q[2]};
  float norm=std::sqrt(std::inner_product(view.rotation.begin(),view.rotation.end(),view.rotation.begin(),0.f));
  for (auto& f:view.rotation) f/=norm;
  const auto next=offset(point,extent,view.rotation);
  for (int i=0;i<2;++i) view.translation[i]+=float(view.zoom*(pivot[i]-next[i]));
}

std::optional<Vec3> pick(const View& view, Vec3 extent, const std::vector<Vec3>& positions,
                         float x, float y, bool nearby) {
  int w=int(view.width), h=int(view.height);
  if (!(x>=0 && x<=1 && y>=0 && y<=1) || positions.size()!=size_t(w)*h || !w || !h)
    throw std::runtime_error("invalid picking image or coordinates");
  int u=std::min(w-1,int(x*w)),v=std::min(h-1,int(y*h));
  const auto& point=positions[v*w+u];
  if (std::isfinite(point[0])) return point;
  if (!nearby) return {};
  const int radius=std::max(1,std::min(w,h)/10);
  int best=radius*radius+1;
  std::optional<Vec3> result;
  for (int j=std::max(0,v-radius);j<=std::min(h-1,v+radius);++j)
    for (int i=std::max(0,u-radius);i<=std::min(w-1,u+radius);++i) {
      int r=(i-u)*(i-u)+(j-v)*(j-v);
      const auto& neighbor=positions[j*w+i];
      if (r>=best || !std::isfinite(neighbor[0])) continue;
      best=r;
      // Borrow depth only. Unproject the original pixel on the neighbor's plane.
      double z=offset(neighbor,extent,view.rotation)[2]*view.zoom;
      double unit=view.visibleHeight()*(view.parallel?1.:1.-z/View::cameraDistance)/(h*view.zoom);
      auto q=view.rotation;
      q[3]=-q[3];
      auto delta=rotated({(u-i)*unit,(j-v)*unit,0},q);
      result=neighbor;
      for (int k=0;k<3;++k) (*result)[k]+=float(delta[k]/extent[k]);
    }
  return result;
}

uint32_t pack(Vec4 color) {
  uint32_t result=0;
  for (unsigned i=0;i<4;++i)
    result |= uint32_t(std::clamp(color[i],0.f,1.f)*255+0.5f)<<(8*i);
  return result;
}

namespace {
struct Canvas {
  const Volume& volume;
  const View& view;
  double size() const { return view.height; }
  double w(double z) const { return 1-view.perspective()*view.projectedScale()*z; }
  Point project(Vec3 p) const {
    Point a;
    for (int i=0;i<3;++i) a[i]=(p[i]-0.5)*volume.extent[i];
    a=rotated(a,view.rotation);
    double w=this->w(a[2]);
    if (View::cameraDistance-view.zoom*a[2]<View::nearZ || View::cameraDistance-view.zoom*a[2]>View::farZ) return {0,0,-1e20};
    return {view.width*0.5+size()*(a[0]*view.projectedScale()+view.translation[0]/view.visibleHeight())/w,
            view.height*0.5-size()*(a[1]*view.projectedScale()+view.translation[1]/view.visibleHeight())/w,a[2]};
  }
};

Vec4 measurementColor(const Measurement& m) {
  if (m.kind=="length") return {1,.72f,.12f,1};
  if (m.kind=="area") return {.1f,.78f,.92f,1};
  return {.82f,.3f,.95f,1};
}

// Five by seven metric glyphs. Each row is a five-bit scanline.
const uint8_t* glyph(char c) {
  static const uint8_t rows[][7]={
    {14,17,19,21,25,17,14},{4,12,4,4,4,4,14},{14,17,1,2,4,8,31},
    {30,1,1,14,1,1,30},{2,6,10,18,31,2,2},{31,16,16,30,1,1,30},
    {6,8,16,30,17,17,14},{31,1,2,4,8,8,8},{14,17,17,14,17,17,14},
    {14,17,17,15,1,2,12},{0,0,0,0,0,6,6},{0,0,26,21,21,21,21},
    {14,2,14,8,14,0,0},{14,2,6,2,14,0,0},{0,0,0,0,0,0,0}
  };
  return rows[c>='0'&&c<='9'?c-'0':c=='.'?10:c=='m'?11:c=='^'?12:c=='#'?13:14];
}
} // namespace

namespace {
struct Knot { Point p; double radius; };
constexpr double tau=6.283185307179586;
Vec3 floats(Point a) { return {float(a[0]),float(a[1]),float(a[2])}; }

// Generate in units of the longest volume axis, just like Metal's volumeScale.
// Annotation vertices reuse the mesh layout: uv.x carries opacity (screen-door coverage for hulls) except for
// measurement handles, which store quad corners in uv and pixel radius in normal.z.
struct Builder {
  const Volume& volume;
  MeshAsset& mesh;
  Point local(Vec3 p) const {
    Point result;
    for (int k=0;k<3;++k) result[k]=(double(p[k])-.5)*volume.extent[k];
    return result;
  }
  uint32_t vertex(Point p,Point normal,Vec4 color) {
    if (mesh.vertices.size()>=8000000) throw std::runtime_error("annotation geometry exceeds vertex budget");
    mesh.vertices.push_back({floats(p),floats(normal),{color[3],0},{color[0],color[1],color[2]}});
    return uint32_t(mesh.vertices.size()-1);
  }
  void quad(uint32_t a,uint32_t b,uint32_t c,uint32_t d) {
    mesh.indices.insert(mesh.indices.end(),{a,b,c,a,c,d});
  }
  void sphere(Knot center,Vec4 color) {
    for (int i=0;i<=20;++i) {
      double elevation=tau*(.25-i/40.);
      for (int j=0;j<=32;++j) {
        double angle=tau*j/32;
        Point n{std::cos(elevation)*std::cos(angle),std::cos(elevation)*std::sin(angle),std::sin(elevation)};
        auto k=vertex(center.p+n*center.radius,n,color);
        if (i && j) quad(k-34,k-1,k,k-33);
      }
    }
  }

  // Centripetal Catmull-Rom, with the same radius-dependent subdivision as Swift.
  static std::vector<Knot> smooth(const std::vector<Knot>& path) {
    std::vector<Knot> curve;
    for (size_t i=1;i<path.size();++i) {
      auto a=path[i-1],b=path[i];
      Point before=i>1?path[i-2].p:a.p*2-b.p;
      Point after=i+1<path.size()?path[i+1].p:b.p*2-a.p;
      double d=length(b.p-a.p);
      if (d<1e-6) continue;
      int count=int(std::clamp(std::ceil(d/(.2*(a.radius+b.radius))),2.,8.));
      double t0=-std::sqrt(std::max(length(a.p-before),1e-6)),t2=std::sqrt(d);
      double t3=t2+std::sqrt(std::max(length(after-b.p),1e-6));
      for (int j=0;j<count;++j) {
        double u=double(j)/count,t=t2*u;
        auto mix=[&](Point x,Point y,double lo,double hi){return x+(y-x)*((t-lo)/(hi-lo));};
        auto mid=mix(a.p,b.p,0,t2);
        Point l=mix(mix(before,a.p,t0,0),mid,t0,t2),r=mix(mid,mix(b.p,after,t2,t3),0,t3);
        curve.push_back({mix(l,r,0,t2),a.radius+(b.radius-a.radius)*u});
      }
    }
    curve.push_back(path.back());
    return curve;
  }

  void tube(const std::vector<Knot>& path,Vec4 color) {
    if (path.size()<2) return;
    auto curve=path.size()>2?smooth(path):path;
    Point prev{0,0,1},n{};
    for (size_t i=0;i<curve.size();++i) {
      auto delta=curve[std::min(i+1,curve.size()-1)].p-curve[i?i-1:0].p;
      Point t=length(delta)>1e-4?unit(delta):prev;
      if (!i) n=unit(cross(std::abs(t[1])<.9?Point{0,1,0}:Point{1,0,0},t));
      else {
        auto axis=cross(prev,t);
        double cosine=std::clamp(dot(prev,t),-1.,1.);
        if (cosine>-.999999) n=n+cross(axis,n)+cross(axis,cross(axis,n))*(1/(1+cosine));
      }
      Point side=unit(cross(t,n));
      n=unit(cross(side,t));
      prev=t;
      for (int j=0;j<=12;++j) {
        auto normal=n*std::cos(tau*j/12)+side*std::sin(tau*j/12);
        auto k=vertex(curve[i].p+normal*curve[i].radius,normal,color);
        if (i && j) quad(k-14,k-13,k,k-1);
      }
    }
  }
  void handle(Point p,Vec4 color,bool anchor) {
    auto first=uint32_t(mesh.vertices.size());
    for (int j=0;j<4;++j) {
      vertex(p,{0,0,anchor?8.:7.},anchor?Vec4{1,1,1,1}:color);
      mesh.vertices.back().uv={j&1?1.f:-1.f,j&2?1.f:-1.f};
    }
    quad(first,first+1,first+3,first+2);
  }
};
} // namespace

AnnotationGeometry annotationGeometry(const Volume& volume,const View& view) {
  AnnotationGeometry result;
  Builder b{volume,result.mesh};
  auto& indices=result.mesh.indices;
  if (!view.hideMarkers) for (const auto& m:view.markers) {
    if (m.points.empty()) continue;
    std::vector<Knot> path;
    for (auto v:m.points) path.push_back({b.local({v[0],v[1],v[2]}),v[3]});
    b.sphere(path.front(),m.color);
    if (m.stroke && path.size()>1) {
      b.tube(path,m.color);
      b.sphere(path.back(),m.color);
    } else if (m.origin) {
      double r=std::max(.0001,path.front().radius*.1);
      b.tube({{path.front().p,r},{b.local(*m.origin),r}},m.color);
    }
  }
  result.surfaces=uint32_t(indices.size());
  struct Shape { Vec4 color; std::vector<Edge> edges; std::vector<Vec3> points; bool area; };
  std::vector<Shape> shapes;
  if (!view.hideMeasurements) for (auto& m:view.measurements) {
    shapes.push_back({measurementColor(m),{},{},m.kind=="area"});
    auto& shape=shapes.back();
    std::vector<Face> faces;
    geometry(volume,m,shape.edges,faces,shape.points);
    auto color=shape.color;
    color[3]=shape.area?22.f/64:15.f/64; // Preserve the original area and hull coverage.
    for (auto f:faces) {
      auto a=b.local(shape.points[f[0]]),x=b.local(shape.points[f[1]]),y=b.local(shape.points[f[2]]);
      auto normal=cross(x-a,y-a);
      if (length(normal)<1e-12) continue;
      normal=unit(normal);
      for (auto p:{a,x,y}) indices.push_back(b.vertex(p,normal,color));
    }
  }
  result.edges=uint32_t(indices.size());
  for (auto& s:shapes) for (auto e:s.edges)
    b.tube({{b.local(s.points[e[0]]),.0015},{b.local(s.points[e[1]]),.0015}},s.color);
  result.handles=uint32_t(indices.size());
  for (auto& s:shapes) for (size_t i=0;i<s.points.size();++i)
    b.handle(b.local(s.points[i]),s.color,s.area && i<3);
  return result;
}

MeshAsset boundingBoxGeometry(Vec3 extent) {
  MeshAsset mesh;
  // Match Metal's twelve inset bars. XYZ is affine, so the rasterizer
  // can interpolate the unlit color directly from the eight corners of each bar.
  const float thickness=std::min(.0015f,.25f*std::min({extent[0],extent[1],extent[2]}));
  if (!(thickness>0)) return mesh;
  for (int axis=0;axis<3;++axis) for (int side=0;side<4;++side) {
    Vec3 center{},size{thickness,thickness,thickness};
    size[axis]=extent[axis];
    for (int i=0;i<2;++i) {
      int k=(axis+i+1)%3;
      center[k]=(extent[k]-thickness)*((side&(1<<i))?.5f:-.5f);
    }
    const auto first=uint32_t(mesh.vertices.size());
    for (int corner=0;corner<8;++corner) {
      Vec3 p{},color{};
      for (int k=0;k<3;++k) {
        p[k]=center[k]+size[k]*((corner&(1<<k))?.5f:-.5f);
        color[k]=std::clamp(p[k]/extent[k]+.5f,0.f,1.f);
      }
      mesh.vertices.push_back({p,{},{},color});
    }
    for (uint32_t i:{0,2,3,0,3,1, 4,5,7,4,7,6, 0,1,5,0,5,4,
                     2,6,7,2,7,3, 0,4,6,0,6,2, 1,3,7,1,7,5})
      mesh.indices.push_back(first+i);
  }
  return mesh;
}

void drawOverlay(const Volume& volume,const View& view,std::vector<uint8_t>& rgba) {
  Canvas canvas{volume,view};
  auto paint=[&](uint32_t pixel,uint32_t color) {
    for (unsigned i=0;i<4;++i) rgba[pixel*4+i]=uint8_t(color>>(8*i));
  };
  if (view.hideMeasurements) return;
  int scale=std::clamp(int(canvas.size()/340),1,4);
  std::vector<std::pair<int,int>> labels;
  for (const auto& m:view.measurements) {
    std::vector<Edge> edges;
    double value=measure(volume,m,edges);
    if (value<=0) continue;
    int power=m.kind=="length"?1:m.kind=="area"?2:3;
    auto color=pack(measurementColor(m));
    Point middle{};
    for (auto p:m.points) middle=middle+canvas.project(p);
    middle=middle*(1./m.points.size());
    if (middle[0]<0 || middle[1]<0 || middle[0]>=view.width || middle[1]>=view.height || middle[2]<-1e18) continue;
    std::ostringstream s;
    s.imbue(std::locale::classic());
    s << std::fixed << std::setprecision(2) << value*std::pow(1000.,power)
      << (power==1?" mm":power==2?" mm^":" mm#");
    auto label=s.str();
    int w=int(label.size()*6+3)*scale,h=11*scale;
    int x=std::clamp(int(middle[0])-w/2,0,std::max(0,int(view.width)-w));
    int y=std::clamp(int(middle[1])-h-4*scale,0,std::max(0,int(view.height)-h));
    for (auto [u,v]:labels)
      if (std::abs(u-x)<w && std::abs(y-v)<h && v+2*h<int(view.height)) y=v+h+1;
    labels.emplace_back(x,y);
    for (int j=0;j<h && y+j<int(view.height);++j) for (int i=0;i<w && x+i<int(view.width);++i) {
      int a=i/scale-2,b=j/scale-2;
      bool ink=a>=0 && a/6<int(label.size()) && a%6<5 && b>=0 && b<7 &&
               (glyph(label[a/6])[b]&(16>>(a%6)));
      paint((y+j)*view.width+x+i,ink?color:0xff171717);
    }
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
