#include "HTTPWebServer.h"

#include "BORGVRFileData.h"
#include "GeneratedWebAssets.h"
#include "LZ4.h"

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cstring>
#include <fstream>
#include <iomanip>
#include <limits>
#include <cmath>
#include <sstream>

namespace {

constexpr size_t kChunkedResponseThreshold = 1024 * 1024;
constexpr size_t kHTTPChunkBytes = 16 * 1024;
constexpr size_t kAppleLZ4BlockBytes = 64 * 1024;
constexpr size_t kMaxHTTPBrickBatchCount = 128;
constexpr int kMaxActiveHTTPHandlers = 128;
constexpr int kMaximumAuthenticationAttempts = 3;
constexpr const char* kApplicationVersionPlaceholder = "__BORGVR_APPLICATION_VERSION__";

#ifndef BORGVR_PARTIAL_INPUT_TIMEOUT_MS
#define BORGVR_PARTIAL_INPUT_TIMEOUT_MS 30000
#endif

struct EmbeddedWebAssetCache {
  std::vector<std::vector<uint8_t>> bodies;
  std::vector<bool> valid;

  EmbeddedWebAssetCache() {
    const EmbeddedWebAsset* assets = embeddedWebAssets();
    const size_t count = embeddedWebAssetCount();
    bodies.resize(count);
    valid.assign(count, false);

    for (size_t index = 0; index < count; ++index) {
      const EmbeddedWebAsset& asset = assets[index];
      std::vector<uint8_t>& body = bodies[index];
      if (asset.encoding == EmbeddedWebAssetEncoding::raw) {
        if (asset.storedSize != asset.uncompressedSize) continue;
        body.assign(asset.data, asset.data + asset.storedSize);
        valid[index] = true;
        continue;
      }

      if (asset.encoding != EmbeddedWebAssetEncoding::lz4 ||
          asset.storedSize == 0 || asset.uncompressedSize == 0) {
        continue;
      }
      body.resize(asset.uncompressedSize);
      const size_t decodedSize = lz4::decompressBlock(
        asset.data, asset.storedSize, body.data(), body.size()
      );
      if (decodedSize == asset.uncompressedSize) {
        valid[index] = true;
      } else {
        body.clear();
      }
    }
  }
};

const std::vector<uint8_t>* decodedEmbeddedWebAsset(const EmbeddedWebAsset* asset) {
  if (!asset) return nullptr;
  const EmbeddedWebAsset* assets = embeddedWebAssets();
  const size_t count = embeddedWebAssetCount();
  if (asset < assets || asset >= assets + count) return nullptr;

  static const EmbeddedWebAssetCache cache;
  const size_t index = static_cast<size_t>(asset - assets);
  return cache.valid[index] ? &cache.bodies[index] : nullptr;
}

class HandlerCounter {
public:
  explicit HandlerCounter(std::atomic<int>& counter, bool increment = true) : counter_(counter) {
    if (increment) counter_.fetch_add(1);
  }

  ~HandlerCounter() {
    counter_.fetch_sub(1);
  }

  HandlerCounter(const HandlerCounter&) = delete;
  HandlerCounter& operator=(const HandlerCounter&) = delete;

private:
  std::atomic<int>& counter_;
};

std::string trimCopy(const std::string& s) {
  size_t start = 0;
  while (start < s.size() && std::isspace(static_cast<unsigned char>(s[start]))) ++start;
  size_t end = s.size();
  while (end > start && std::isspace(static_cast<unsigned char>(s[end - 1]))) --end;
  return s.substr(start, end - start);
}

std::string lowerCopy(std::string s) {
  std::transform(s.begin(), s.end(), s.begin(),
                 [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  return s;
}

bool isHTTPToken(const std::string& text) {
  if (text.empty()) return false;
  for (const unsigned char character : text) {
    const bool alphaNumeric = std::isalnum(character) != 0;
    const bool punctuation = character == '!' || character == '#' || character == '$' ||
      character == '%' || character == '&' || character == '\'' || character == '*' ||
      character == '+' || character == '-' || character == '.' || character == '^' ||
      character == '_' || character == '`' || character == '|' || character == '~';
    if (!alphaNumeric && !punctuation) return false;
  }
  return true;
}

bool containsUnsafeHTTPText(const std::string& text) {
  return std::any_of(text.begin(), text.end(), [](unsigned char character) {
    return character == 0 || character == '\r' || character == '\n' ||
      (character < 0x20 && character != '\t') || character == 0x7f;
  });
}

bool hasStrictCRLFLineEndings(const std::string& text) {
  for (size_t index = 0; index < text.size(); ++index) {
    if (text[index] == '\r') {
      if (index + 1 >= text.size() || text[index + 1] != '\n') return false;
    } else if (text[index] == '\n') {
      if (index == 0 || text[index - 1] != '\r') return false;
    }
  }
  return true;
}

std::string htmlEscape(const std::string& text) {
  std::string escaped;
  escaped.reserve(text.size());
  for (const char character : text) {
    switch (character) {
      case '&': escaped += "&amp;"; break;
      case '<': escaped += "&lt;"; break;
      case '>': escaped += "&gt;"; break;
      case '\"': escaped += "&quot;"; break;
      case '\'': escaped += "&#39;"; break;
      default: escaped += character; break;
    }
  }
  return escaped;
}

std::vector<uint8_t> replacingApplicationVersion(const std::vector<uint8_t>& body,
                                                  const std::string& applicationVersion) {
  std::string html(body.begin(), body.end());
  const std::string replacement = htmlEscape(applicationVersion);
  size_t offset = 0;
  while ((offset = html.find(kApplicationVersionPlaceholder, offset)) != std::string::npos) {
    html.replace(offset, std::strlen(kApplicationVersionPlaceholder), replacement);
    offset += replacement.size();
  }
  return std::vector<uint8_t>(html.begin(), html.end());
}

bool constantTimeEquals(const std::string& a, const std::string& b) {
  size_t diff = a.size() ^ b.size();
  const size_t count = std::min(a.size(), b.size());
  for (size_t i = 0; i < count; ++i) {
    diff |= static_cast<unsigned char>(a[i]) ^ static_cast<unsigned char>(b[i]);
  }
  return diff == 0;
}

int base64Value(char c) {
  if (c >= 'A' && c <= 'Z') return c - 'A';
  if (c >= 'a' && c <= 'z') return c - 'a' + 26;
  if (c >= '0' && c <= '9') return c - '0' + 52;
  if (c == '+') return 62;
  if (c == '/') return 63;
  if (c == '=') return -2;
  return -1;
}

bool base64Decode(const std::string& text, std::string& out) {
  out.clear();
  if (text.empty() || text.size() % 4 != 0) return false;

  std::vector<uint8_t> bytes;
  bytes.reserve((text.size() / 4) * 3);
  for (size_t i = 0; i < text.size(); i += 4) {
    const int v0 = base64Value(text[i]);
    const int v1 = base64Value(text[i + 1]);
    const int v2 = base64Value(text[i + 2]);
    const int v3 = base64Value(text[i + 3]);
    if (v0 < 0 || v1 < 0 || v2 == -1 || v3 == -1) return false;

    const uint32_t triple =
      (static_cast<uint32_t>(v0) << 18) |
      (static_cast<uint32_t>(v1) << 12) |
      (static_cast<uint32_t>(v2 < 0 ? 0 : v2) << 6) |
      static_cast<uint32_t>(v3 < 0 ? 0 : v3);
    bytes.push_back(static_cast<uint8_t>((triple >> 16) & 0xff));
    if (v2 != -2) bytes.push_back(static_cast<uint8_t>((triple >> 8) & 0xff));
    if (v3 != -2) bytes.push_back(static_cast<uint8_t>(triple & 0xff));
  }

  out.assign(reinterpret_cast<const char*>(bytes.data()), bytes.size());
  return true;
}

std::string headerValue(const HTTPWebServer::Request& request, const std::string& name) {
  const std::string lowerName = lowerCopy(name);
  for (const auto& header : request.headers) {
    if (lowerCopy(header.first) == lowerName) {
      return header.second;
    }
  }
  return "";
}

std::string jsonEscape(const std::string& text) {
  std::ostringstream oss;
  for (unsigned char c : text) {
    switch (c) {
      case '\\': oss << "\\\\"; break;
      case '"': oss << "\\\""; break;
      case '\b': oss << "\\b"; break;
      case '\f': oss << "\\f"; break;
      case '\n': oss << "\\n"; break;
      case '\r': oss << "\\r"; break;
      case '\t': oss << "\\t"; break;
      default:
        if (c < 0x20) {
          oss << "\\u" << std::hex << std::setw(4) << std::setfill('0') << static_cast<int>(c)
              << std::dec << std::setfill(' ');
        } else {
          oss << static_cast<char>(c);
        }
        break;
    }
  }
  return oss.str();
}

bool parseUnsigned(const std::string& text, size_t& out) {
  if (text.empty()) return false;
  size_t value = 0;
  for (char c : text) {
    if (!std::isdigit(static_cast<unsigned char>(c))) return false;
    const size_t digit = static_cast<size_t>(c - '0');
    if (value > (std::numeric_limits<size_t>::max() - digit) / 10) return false;
    value = value * 10 + digit;
  }
  out = value;
  return true;
}

std::string urlDecode(const std::string& text) {
  std::string out;
  out.reserve(text.size());
  for (size_t i = 0; i < text.size(); ++i) {
    if (text[i] == '%' && i + 2 < text.size()) {
      const auto hex = text.substr(i + 1, 2);
      char* end = nullptr;
      const long value = std::strtol(hex.c_str(), &end, 16);
      if (end && *end == '\0') {
        out.push_back(static_cast<char>(value));
        i += 2;
        continue;
      }
    }
    out.push_back(text[i] == '+' ? ' ' : text[i]);
  }
  return out;
}

std::string stripQueryAndFragment(const std::string& target) {
  const auto pos = target.find_first_of("?#");
  return pos == std::string::npos ? target : target.substr(0, pos);
}

std::string queryValue(const std::string& target, const std::string& key) {
  const auto question = target.find('?');
  if (question == std::string::npos) return "";
  const auto fragment = target.find('#', question + 1);
  const std::string query = target.substr(
    question + 1,
    fragment == std::string::npos ? std::string::npos : fragment - question - 1
  );

  size_t start = 0;
  while (start <= query.size()) {
    const size_t end = query.find('&', start);
    const std::string item = query.substr(
      start,
      end == std::string::npos ? std::string::npos : end - start
    );
    const size_t equals = item.find('=');
    const std::string itemKey = urlDecode(equals == std::string::npos ? item : item.substr(0, equals));
    if (itemKey == key) {
      return urlDecode(equals == std::string::npos ? "" : item.substr(equals + 1));
    }
    if (end == std::string::npos) break;
    start = end + 1;
  }
  return "";
}

std::vector<size_t> parseBrickIDs(const std::string& idsText) {
  std::vector<size_t> ids;
  size_t start = 0;
  while (start <= idsText.size() && ids.size() < kMaxHTTPBrickBatchCount) {
    const size_t end = idsText.find(',', start);
    const std::string item = trimCopy(idsText.substr(
      start,
      end == std::string::npos ? std::string::npos : end - start
    ));
    size_t value = 0;
    if (parseUnsigned(item, value)) {
      ids.push_back(value);
    }
    if (end == std::string::npos) break;
    start = end + 1;
  }
  return ids;
}

std::string displayNameFor(const DatasetInfo& dataset) {
  if (!dataset.datasetDescription.empty()) {
    return dataset.datasetDescription;
  }
  const auto slash = dataset.filename.find_last_of("/\\");
  const std::string basename = slash == std::string::npos ? dataset.filename : dataset.filename.substr(slash + 1);
  const auto dot = basename.find_last_of('.');
  return dot == std::string::npos ? basename : basename.substr(0, dot);
}

std::string variantName(const BORGVRMetaData& md) {
  return md.compression() ? "compressed" : "raw";
}

std::string datasetCompressionName(const BORGVRMetaData& md) {
  return md.compression() ? "lz4" : "none";
}

std::string jsonNumber(double value) {
  if (std::isnan(value)) return "\"NaN\"";
  if (std::isinf(value)) return value > 0 ? "\"+Infinity\"" : "\"-Infinity\"";
  std::ostringstream output;
  output << std::setprecision(std::numeric_limits<double>::max_digits10) << value;
  return output.str();
}

void appendLE32(std::vector<uint8_t>& out, uint32_t value) {
  out.push_back(static_cast<uint8_t>(value & 0xff));
  out.push_back(static_cast<uint8_t>((value >> 8) & 0xff));
  out.push_back(static_cast<uint8_t>((value >> 16) & 0xff));
  out.push_back(static_cast<uint8_t>((value >> 24) & 0xff));
}

void writeLE32(std::vector<uint8_t>& out, size_t offset, uint32_t value) {
  out[offset + 0] = static_cast<uint8_t>(value & 0xff);
  out[offset + 1] = static_cast<uint8_t>((value >> 8) & 0xff);
  out[offset + 2] = static_cast<uint8_t>((value >> 16) & 0xff);
  out[offset + 3] = static_cast<uint8_t>((value >> 24) & 0xff);
}

std::vector<uint8_t> encodeAppleLZ4Stream(const std::string& text) {
  const auto* input = reinterpret_cast<const uint8_t*>(text.data());
  size_t offset = 0;
  std::vector<uint8_t> out;
  out.reserve(text.size() / 2);

  while (offset < text.size()) {
    const size_t blockLength = std::min(kAppleLZ4BlockBytes, text.size() - offset);
    std::vector<uint8_t> compressed(lz4::compressBlockBound(blockLength));
    const size_t compressedLength = lz4::compressBlock(input + offset,
                                                       blockLength,
                                                       compressed.data(),
                                                       compressed.size());
    if (compressedLength == 0) {
      return {};
    }

    out.insert(out.end(), {'b', 'v', '4', '1'});
    appendLE32(out, static_cast<uint32_t>(blockLength));
    appendLE32(out, static_cast<uint32_t>(compressedLength));
    out.insert(out.end(), compressed.begin(), compressed.begin() + static_cast<ptrdiff_t>(compressedLength));
    offset += blockLength;
  }

  out.insert(out.end(), {'b', 'v', '4', '$'});
  return out;
}

} // namespace

HTTPWebServer::HTTPWebServer(uint16_t port,
                             TCPServer& datasetServer,
                             std::shared_ptr<Logger> logger,
                             std::string applicationVersion,
                             std::string authSecret)
  : port_(port),
    datasetServer_(datasetServer),
    logger_(std::move(logger)),
    applicationVersion_(std::move(applicationVersion)),
    authSecret_(trimCopy(authSecret)) {}

HTTPWebServer::~HTTPWebServer() {
  stop();
}

bool HTTPWebServer::start() {
  if (running_.load()) return true;

  if (!listener_.listenLocalhost(port_)) {
    if (logger_) logger_->error("Failed to listen for HTTP/WebGPU on localhost port " + std::to_string(port_));
    return false;
  }

  running_.store(true);
  acceptThread_ = std::thread([this]() { acceptLoop(); });
  if (logger_) {
    logger_->info("HTTP/WebGPU server started on http://localhost:" + std::to_string(port_));
  }
  return true;
}

void HTTPWebServer::stop() {
  if (!running_.exchange(false)) {
    return;
  }

  listener_.close();
  if (acceptThread_.joinable()) {
    acceptThread_.join();
  }
  while (activeHandlers_.load() > 0) {
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
  }
  if (logger_) logger_->info("HTTP/WebGPU server stopped");
}

void HTTPWebServer::acceptLoop() {
  while (running_.load()) {
    TcpSocket client = listener_.accept();
    if (!client.valid()) {
      if (!running_.load()) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(20));
      continue;
    }

    if (activeHandlers_.load() >= kMaxActiveHTTPHandlers) {
      if (logger_) {
        logger_->warning(
          "[client " + client.peerAddress() + "] HTTP/WebGPU connection limit reached; rejecting client"
        );
      }
      continue;
    }

    const std::string clientAddress = client.peerAddress();
    activeHandlers_.fetch_add(1);
    try {
      std::thread([this, clientAddress](TcpSocket socket) {
        HandlerCounter counter(activeHandlers_, false);
        try {
          handleClient(std::move(socket));
        } catch (const std::exception& e) {
          if (logger_) {
            logger_->warning(
              "[client " + clientAddress + "] HTTP client handler aborted: " + e.what()
            );
          }
        } catch (...) {
          if (logger_) {
            logger_->warning(
              "[client " + clientAddress + "] HTTP client handler aborted with an unknown exception."
            );
          }
        }
      }, std::move(client)).detach();
    } catch (const std::exception& e) {
      activeHandlers_.fetch_sub(1);
      if (logger_) {
        logger_->error(
          "[client " + clientAddress + "] Failed to start HTTP client thread: " + e.what()
        );
      }
    }
  }
}

void HTTPWebServer::handleClient(TcpSocket socket) {
  int handledRequestCount = 0;
  int failedAuthenticationAttempts = 0;
  std::string receiveBuffer;
  receiveBuffer.reserve(4096);
  while (running_.load()) {
    Request request;
    if (!parseRequest(socket, receiveBuffer, request)) {
      return;
    }
    ++handledRequestCount;
    bool closeAfterSend = shouldCloseConnection(request, handledRequestCount);

    if (request.method == "OPTIONS") {
      sendTextResponse(socket, 204, "No Content", "text/plain; charset=utf-8", "",
                       {{"Access-Control-Allow-Methods", "GET, OPTIONS"},
                        {"Access-Control-Allow-Headers", "Authorization, Content-Type"}},
                       closeAfterSend);
      if (closeAfterSend) return;
      continue;
    }

    if (request.method != "GET") {
      sendError(socket, 405, "Method Not Allowed", "Only GET is supported.", closeAfterSend);
      if (closeAfterSend) return;
      continue;
    }

    if (!isAuthorized(request)) {
      ++failedAuthenticationAttempts;
      const int delayMilliseconds = 200 << std::min(failedAuthenticationAttempts - 1, 2);
      std::this_thread::sleep_for(std::chrono::milliseconds(delayMilliseconds));
      closeAfterSend = closeAfterSend ||
        failedAuthenticationAttempts >= kMaximumAuthenticationAttempts;
      sendUnauthorized(socket, closeAfterSend);
      if (closeAfterSend) return;
      continue;
    }
    failedAuthenticationAttempts = 0;

    if (!routeRequest(socket, request, closeAfterSend)) {
      sendError(socket, 404, "Not Found", "No resource exists at this path.", closeAfterSend);
    }
    if (closeAfterSend) {
      return;
    }
  }
}

bool HTTPWebServer::parseRequest(TcpSocket& socket,
                                 std::string& receiveBuffer,
                                 Request& request) const {
  uint8_t temp[1024];

  constexpr size_t kMaxHeaderBytes = 32 * 1024;
  const auto startedAt = std::chrono::steady_clock::now();
  while (receiveBuffer.find("\r\n\r\n") == std::string::npos) {
    if (receiveBuffer.size() >= kMaxHeaderBytes ||
        std::chrono::steady_clock::now() - startedAt >
          std::chrono::milliseconds(BORGVR_PARTIAL_INPUT_TIMEOUT_MS)) {
      return false;
    }
    const int rc = socket.recvSome(temp, sizeof(temp));
    if (rc <= 0) return false;
    receiveBuffer.append(reinterpret_cast<const char*>(temp), static_cast<size_t>(rc));
  }

  const size_t headerEnd = receiveBuffer.find("\r\n\r\n");
  constexpr size_t delimiterLength = 4;
  if (headerEnd == std::string::npos || headerEnd > kMaxHeaderBytes) {
    return false;
  }

  const std::string headerText = receiveBuffer.substr(0, headerEnd);
  receiveBuffer.erase(0, headerEnd + delimiterLength);
  if (!hasStrictCRLFLineEndings(headerText)) return false;

  std::istringstream lines(headerText);
  std::string line;
  if (!std::getline(lines, line)) return false;
  if (!line.empty() && line.back() == '\r') line.pop_back();

  {
    std::istringstream firstLine(trimCopy(line));
    firstLine >> request.method >> request.target >> request.version;
    std::string unexpected;
    if (request.method.empty() || request.target.empty() || request.version.empty() ||
        (firstLine >> unexpected) ||
        (request.version != "HTTP/1.0" && request.version != "HTTP/1.1") ||
        !isHTTPToken(request.method) || containsUnsafeHTTPText(request.target)) {
      return false;
    }
  }

  request.path = urlDecode(stripQueryAndFragment(request.target));
  if (request.path.empty() || containsUnsafeHTTPText(request.path)) return false;
  if (request.path[0] != '/') {
    request.path = "/" + request.path;
  }

  bool sawContentLength = false;
  bool sawHost = false;
  while (std::getline(lines, line)) {
    if (!line.empty() && line.back() == '\r') line.pop_back();
    if (!line.empty() && (line.front() == ' ' || line.front() == '\t')) return false;
    line = trimCopy(line);
    if (line.empty()) continue;
    const auto colon = line.find(':');
    if (colon == std::string::npos) return false;
    const std::string name = trimCopy(line.substr(0, colon));
    const std::string value = trimCopy(line.substr(colon + 1));
    if (!isHTTPToken(name) || containsUnsafeHTTPText(value)) return false;

    const std::string lowerName = lowerCopy(name);
    if (lowerName == "transfer-encoding") return false;
    if (lowerName == "host") {
      if (sawHost || value.empty()) return false;
      sawHost = true;
    }
    if (lowerName == "content-length") {
      if (sawContentLength) return false;
      sawContentLength = true;
      size_t contentLength = 0;
      if (!parseUnsigned(value, contentLength) || contentLength != 0) return false;
    }
    request.headers.emplace_back(name, value);
  }

  if (request.version == "HTTP/1.1" && !sawHost) return false;

  return true;
}

bool HTTPWebServer::isAuthorized(const Request& request) const {
  if (authSecret_.empty()) {
    return true;
  }

  const std::string authorization = headerValue(request, "Authorization");
  constexpr const char* prefix = "Basic ";
  if (authorization.size() <= 6 || authorization.compare(0, 6, prefix) != 0) {
    return false;
  }

  std::string credentials;
  if (!base64Decode(authorization.substr(6), credentials)) {
    return false;
  }

  const auto colon = credentials.find(':');
  const std::string password = colon == std::string::npos ? credentials : credentials.substr(colon + 1);
  return constantTimeEquals(password, authSecret_);
}

bool HTTPWebServer::shouldCloseConnection(const Request& request, int handledRequestCount) const {
  if (handledRequestCount >= 1000) {
    return true;
  }

  const std::string connection = lowerCopy(headerValue(request, "Connection"));
  std::istringstream tokens(connection);
  std::string token;
  while (std::getline(tokens, token, ',')) {
    token = trimCopy(token);
    if (token == "close") {
      return true;
    }
    if (token == "keep-alive") {
      return false;
    }
  }

  return request.version != "HTTP/1.1";
}

bool HTTPWebServer::routeRequest(TcpSocket& socket, const Request& request, bool closeAfterSend) {
  if (request.path == "/web-data/datasets.json") {
    return sendCatalog(socket, closeAfterSend);
  }

  if (request.path == "/web-data/transfer-functions.json") {
    return sendTransferFunctionCatalog(socket, closeAfterSend);
  }

  if (request.path == "/web-data/marker-files.json") {
    return sendMarkerFileCatalog(socket, closeAfterSend);
  }

  if (request.path == "/web-data/measurement-files.json") {
    return sendMeasurementFileCatalog(socket, closeAfterSend);
  }

  if (request.path == "/web-data/meshes.json") {
    return sendMeshCatalog(socket, closeAfterSend);
  }

  constexpr const char* transferFunctionPrefix = "/web-data/transfer-functions/";
  const std::string tfPrefix(transferFunctionPrefix);
  if (request.path.compare(0, tfPrefix.size(), tfPrefix) == 0) {
    std::string id = request.path.substr(tfPrefix.size());
    const std::string suffix = ".tf1d";
    if (id.size() > suffix.size() &&
        id.compare(id.size() - suffix.size(), suffix.size(), suffix) == 0) {
      id.resize(id.size() - suffix.size());
    }
    return sendTransferFunction(socket, id, closeAfterSend);
  }

  constexpr const char* markerFilePrefix = "/web-data/marker-files/";
  const std::string markerPrefix(markerFilePrefix);
  if (request.path.compare(0, markerPrefix.size(), markerPrefix) == 0) {
    std::string id = request.path.substr(markerPrefix.size());
    const std::string suffix = ".marker";
    if (id.size() > suffix.size() &&
        id.compare(id.size() - suffix.size(), suffix.size(), suffix) == 0) {
      id.resize(id.size() - suffix.size());
    }
    return sendMarkerFile(socket, id, closeAfterSend);
  }

  constexpr const char* measurementFilePrefix = "/web-data/measurement-files/";
  const std::string measurementPrefix(measurementFilePrefix);
  if (request.path.compare(0, measurementPrefix.size(), measurementPrefix) == 0) {
    std::string id = request.path.substr(measurementPrefix.size());
    const std::string suffix = ".measurement";
    if (id.size() > suffix.size() &&
        id.compare(id.size() - suffix.size(), suffix.size(), suffix) == 0) {
      id.resize(id.size() - suffix.size());
    }
    return sendMeasurementFile(socket, id, closeAfterSend);
  }

  constexpr const char* meshFilePrefix = "/web-data/meshes/";
  const std::string meshPrefix(meshFilePrefix);
  if (request.path.compare(0, meshPrefix.size(), meshPrefix) == 0) {
    std::string id = request.path.substr(meshPrefix.size());
    const std::string suffix = ".mesh";
    if (id.size() > suffix.size() &&
        id.compare(id.size() - suffix.size(), suffix.size(), suffix) == 0) {
      id.resize(id.size() - suffix.size());
    }
    return sendMeshFile(socket, id, closeAfterSend);
  }

  constexpr const char* datasetPrefix = "/web-data/datasets/";
  const std::string prefix(datasetPrefix);
  if (request.path.compare(0, prefix.size(), prefix) == 0) {
    const std::string rest = request.path.substr(prefix.size());
    const auto slash = rest.find('/');
    if (slash == std::string::npos) {
      return false;
    }

    const std::string datasetID = rest.substr(0, slash);
    const std::string tail = rest.substr(slash + 1);
    if (tail == "dataset.json.lz4" || tail == "histogram.bin") {
      return sendDatasetManifest(socket, datasetID, closeAfterSend, tail == "histogram.bin");
    }
    if (tail == "bricks.batch") {
      return sendBrickBatch(socket, datasetID, queryValue(request.target, "ids"), closeAfterSend);
    }

    constexpr const char* bricksPrefix = "bricks/";
    const std::string bricks(bricksPrefix);
    if (tail.compare(0, bricks.size(), bricks) == 0) {
      return sendBrick(socket, datasetID, tail.substr(bricks.size()), closeAfterSend);
    }
  }

  return sendStaticFile(socket, request.path, closeAfterSend);
}

bool HTTPWebServer::sendCatalog(TcpSocket& socket, bool closeAfterSend) {
  const auto datasets = datasetServer_.datasetsSnapshot();

  std::ostringstream oss;
  oss << "{\n"
      << "  \"format\": \"borgvr-web-catalog\",\n"
      << "  \"version\": 1,\n"
      << "  \"generatedAt\": \"dynamic\",\n"
      << "  \"datasets\": [\n";

  for (size_t i = 0; i < datasets.size(); ++i) {
    const auto& dataset = datasets[i];
    const std::string name = displayNameFor(dataset);
    oss << "    {\n"
        << "      \"catalogID\": \"" << jsonEscape(dataset.id + "#server") << "\",\n"
        << "      \"id\": \"" << jsonEscape(dataset.id) << "\",\n"
        << "      \"name\": \"" << jsonEscape(name) << "\",\n"
        << "      \"description\": \"" << jsonEscape(dataset.datasetDescription.empty() ? name : dataset.datasetDescription) << "\",\n"
        << "      \"metadata\": \"datasets/" << jsonEscape(dataset.id) << "/dataset.json.lz4\",\n"
        << "      \"variant\": \"server\",\n"
        << "      \"size\": [" << dataset.width << ", " << dataset.height << ", " << dataset.depth << "],\n"
        << "      \"voxelSpacing\": [" << dataset.voxelSpacingX << ", " << dataset.voxelSpacingY << ", " << dataset.voxelSpacingZ << "]\n"
        << "    }" << (i + 1 < datasets.size() ? "," : "") << "\n";
  }

  oss << "  ]\n"
      << "}\n";
  return sendTextResponse(socket, 200, "OK", "application/json; charset=utf-8", oss.str(), {}, closeAfterSend);
}

bool HTTPWebServer::sendTransferFunctionCatalog(TcpSocket& socket, bool closeAfterSend) {
  const auto transferFunctions = datasetServer_.transferFunctionsSnapshot();

  std::ostringstream oss;
  oss << "{\n"
      << "  \"format\": \"borgvr-transfer-functions\",\n"
      << "  \"version\": 1,\n"
      << "  \"generatedAt\": \"dynamic\",\n"
      << "  \"transferFunctions\": [\n";

  for (size_t i = 0; i < transferFunctions.size(); ++i) {
    const auto& tf = transferFunctions[i];
    oss << "    {\n"
        << "      \"id\": \"" << jsonEscape(tf.id) << "\",\n"
        << "      \"description\": \"" << jsonEscape(tf.transferFunctionDescription) << "\",\n"
        << "      \"byteCount\": " << tf.byteCount << ",\n"
        << "      \"url\": \"transfer-functions/" << jsonEscape(tf.id) << ".tf1d\"\n"
        << "    }" << (i + 1 < transferFunctions.size() ? "," : "") << "\n";
  }

  oss << "  ]\n"
      << "}\n";
  return sendTextResponse(socket, 200, "OK", "application/json; charset=utf-8", oss.str(), {}, closeAfterSend);
}

bool HTTPWebServer::sendTransferFunction(TcpSocket& socket, const std::string& id, bool closeAfterSend) {
  if (id.size() != 32 ||
      !std::all_of(id.begin(), id.end(), [](unsigned char c) { return std::isxdigit(c) != 0; })) {
    return false;
  }

  TransferFunctionInfo info;
  if (!datasetServer_.findTransferFunctionById(id, info)) {
    return false;
  }

  std::ifstream input(info.filename, std::ios::binary);
  if (!input) {
    return false;
  }
  std::vector<uint8_t> body(
    (std::istreambuf_iterator<char>(input)),
    std::istreambuf_iterator<char>()
  );

  return sendResponse(socket, 200, "OK", "application/octet-stream", body, {}, closeAfterSend);
}

bool HTTPWebServer::sendMarkerFileCatalog(TcpSocket& socket, bool closeAfterSend) {
  const auto markerFiles = datasetServer_.markerFilesSnapshot();

  std::ostringstream oss;
  oss << "{\n"
      << "  \"format\": \"borgvr-marker-files\",\n"
      << "  \"version\": 1,\n"
      << "  \"generatedAt\": \"dynamic\",\n"
      << "  \"markerFiles\": [\n";

  for (size_t i = 0; i < markerFiles.size(); ++i) {
    const auto& marker = markerFiles[i];
    oss << "    {\n"
        << "      \"id\": \"" << jsonEscape(marker.id) << "\",\n"
        << "      \"datasetID\": \"" << jsonEscape(marker.datasetId) << "\",\n"
        << "      \"description\": \"" << jsonEscape(marker.markerDescription) << "\",\n"
        << "      \"byteCount\": " << marker.byteCount << ",\n"
        << "      \"url\": \"marker-files/" << jsonEscape(marker.id) << ".marker\"\n"
        << "    }" << (i + 1 < markerFiles.size() ? "," : "") << "\n";
  }

  oss << "  ]\n"
      << "}\n";
  return sendTextResponse(socket, 200, "OK", "application/json; charset=utf-8", oss.str(), {}, closeAfterSend);
}

bool HTTPWebServer::sendMarkerFile(TcpSocket& socket, const std::string& id, bool closeAfterSend) {
  if (id.size() != 32 ||
      !std::all_of(id.begin(), id.end(), [](unsigned char c) { return std::isxdigit(c) != 0; })) {
    return false;
  }

  MarkerFileInfo info;
  if (!datasetServer_.findMarkerFileById(id, info)) {
    return false;
  }

  std::ifstream input(info.filename, std::ios::binary);
  if (!input) {
    return false;
  }
  std::vector<uint8_t> body(
    (std::istreambuf_iterator<char>(input)),
    std::istreambuf_iterator<char>()
  );
  if (body.size() != info.byteCount) {
    return false;
  }

  return sendResponse(socket, 200, "OK", "application/octet-stream", body, {}, closeAfterSend);
}

bool HTTPWebServer::sendMeasurementFileCatalog(TcpSocket& socket, bool closeAfterSend) {
  const auto measurementFiles = datasetServer_.measurementFilesSnapshot();

  std::ostringstream oss;
  oss << "{\n"
      << "  \"format\": \"borgvr-measurement-files\",\n"
      << "  \"version\": 1,\n"
      << "  \"generatedAt\": \"dynamic\",\n"
      << "  \"measurementFiles\": [\n";

  for (size_t i = 0; i < measurementFiles.size(); ++i) {
    const auto& measurement = measurementFiles[i];
    oss << "    {\n"
        << "      \"id\": \"" << jsonEscape(measurement.id) << "\",\n"
        << "      \"datasetID\": \"" << jsonEscape(measurement.datasetId) << "\",\n"
        << "      \"description\": \""
        << jsonEscape(measurement.measurementDescription) << "\",\n"
        << "      \"byteCount\": " << measurement.byteCount << ",\n"
        << "      \"url\": \"measurement-files/" << jsonEscape(measurement.id)
        << ".measurement\"\n"
        << "    }" << (i + 1 < measurementFiles.size() ? "," : "") << "\n";
  }

  oss << "  ]\n"
      << "}\n";
  return sendTextResponse(
    socket,
    200,
    "OK",
    "application/json; charset=utf-8",
    oss.str(),
    {},
    closeAfterSend
  );
}

bool HTTPWebServer::sendMeasurementFile(TcpSocket& socket,
                                        const std::string& id,
                                        bool closeAfterSend) {
  if (id.size() != 32 ||
      !std::all_of(id.begin(), id.end(), [](unsigned char c) {
        return std::isxdigit(c) != 0;
      })) {
    return false;
  }

  MeasurementFileInfo info;
  if (!datasetServer_.findMeasurementFileById(id, info)) {
    return false;
  }

  std::ifstream input(info.filename, std::ios::binary);
  if (!input) {
    return false;
  }
  std::vector<uint8_t> body(
    (std::istreambuf_iterator<char>(input)),
    std::istreambuf_iterator<char>()
  );
  if (body.size() != info.byteCount) {
    return false;
  }

  return sendResponse(socket, 200, "OK", "application/octet-stream", body, {}, closeAfterSend);
}

bool HTTPWebServer::sendMeshCatalog(TcpSocket& socket, bool closeAfterSend) {
  const auto meshes = datasetServer_.meshFilesSnapshot();
  std::ostringstream oss;
  oss << "{\n"
      << "  \"format\": \"borgvr-meshes\",\n"
      << "  \"version\": 1,\n"
      << "  \"generatedAt\": \"dynamic\",\n"
      << "  \"meshes\": [\n";
  for (size_t i = 0; i < meshes.size(); ++i) {
    const auto& mesh = meshes[i];
    oss << "    {\n"
        << "      \"id\": \"" << jsonEscape(mesh.id) << "\",\n"
        << "      \"name\": \"" << jsonEscape(mesh.name) << "\",\n"
        << "      \"description\": \"" << jsonEscape(mesh.description) << "\",\n"
        << "      \"byteCount\": " << mesh.byteCount << ",\n"
        << "      \"url\": \"meshes/" << jsonEscape(mesh.id) << ".mesh\"\n"
        << "    }" << (i + 1 < meshes.size() ? "," : "") << "\n";
  }
  oss << "  ]\n}\n";
  return sendTextResponse(socket, 200, "OK", "application/json; charset=utf-8", oss.str(), {}, closeAfterSend);
}

bool HTTPWebServer::sendMeshFile(TcpSocket& socket, const std::string& id, bool closeAfterSend) {
  MeshFileInfo info;
  if (!datasetServer_.findMeshFileById(id, info)) return false;
  std::ifstream input(info.filename, std::ios::binary);
  if (!input) return false;
  std::vector<uint8_t> body((std::istreambuf_iterator<char>(input)),
                            std::istreambuf_iterator<char>());
  if (body.size() != info.byteCount) return false;
  return sendResponse(socket, 200, "OK", "application/octet-stream", body, {}, closeAfterSend);
}

bool HTTPWebServer::sendDatasetManifest(TcpSocket& socket, const std::string& datasetID,
                                        bool closeAfterSend, bool histogramOnly) {
  DatasetInfo info;
  if (!datasetServer_.findDatasetById(datasetID, info)) {
    return false;
  }

  try {
    BORGVRFileData dataset(info.filename);
    const BORGVRMetaData& md = dataset.metadata();
    if (histogramOnly) {
      if (md.histogramBlock().empty()) return false;
      return sendResponse(socket, 200, "OK", "application/octet-stream", md.histogramBlock(), {}, closeAfterSend);
    }
    const bool floating = md.componentType() == ComponentType::FloatingPoint;
    const bool signedType = md.componentType() == ComponentType::SignedInteger;
    const char* channelInterpretation = "independentChannels";
    switch (md.channelInterpretation()) {
      case ChannelInterpretation::IndependentChannels: break;
      case ChannelInterpretation::RGB: channelInterpretation = "rgb"; break;
      case ChannelInterpretation::RGBA: channelInterpretation = "rgba"; break;
      case ChannelInterpretation::RGB_ASTC4x4: channelInterpretation = "rgbASTC4x4"; break;
      case ChannelInterpretation::RGBA_ASTC4x4: channelInterpretation = "rgbaASTC4x4"; break;
      case ChannelInterpretation::RGB_ASTC8x8: channelInterpretation = "rgbASTC8x8"; break;
      case ChannelInterpretation::RGBA_ASTC8x8: channelInterpretation = "rgbaASTC8x8"; break;
    }
    const double dataRangeMax = floating
      ? (md.bytesPerComponent() == 4 ? double(std::numeric_limits<float>::max()) : std::numeric_limits<double>::max())
      : std::ldexp(1.0, md.bytesPerComponent() * 8 - (signedType ? 1 : 0)) - 1;
    const double dataRangeMin = floating ? -dataRangeMax : signedType ? -dataRangeMax - 1 : 0;

    std::ostringstream oss;
    oss << "{\n"
        << "  \"format\": \"borgvr-web-dataset\",\n"
        << "  \"version\": 1,\n"
        << "  \"id\": \"" << jsonEscape(md.uniqueID()) << "\",\n"
        << "  \"name\": \"" << jsonEscape(displayNameFor(info)) << "\",\n"
        << "  \"description\": \"" << jsonEscape(info.datasetDescription) << "\",\n"
        << "  \"metaDescription\": \"" << jsonEscape(md.metaDescription()) << "\",\n"
        << "  \"meta\": \"" << jsonEscape(md.meta()) << "\",\n"
        << "  \"provenance\": [";
    for (size_t i = 0; i < md.provenance().size(); ++i) {
      if (i) oss << ", ";
      const auto& entry = md.provenance()[i];
      oss << "{\"timestampMilliseconds\": " << entry.timestampMilliseconds << ", \"text\": \"" << jsonEscape(entry.text) << "\"}";
    }
    oss << "],\n"
        << "  \"variant\": \"" << variantName(md) << "\",\n"
        << "  \"volume\": {\n"
        << "    \"size\": [" << md.width() << ", " << md.height() << ", " << md.depth() << "],\n"
        << "    \"voxelSpacing\": [" << md.voxelSpacingX() << ", " << md.voxelSpacingY() << ", " << md.voxelSpacingZ() << "],\n"
        << "    \"componentCount\": " << md.componentCount() << ",\n"
        << "    \"channelInterpretation\": \"" << channelInterpretation << "\",\n"
        << "    \"bytesPerComponent\": " << md.bytesPerComponent() << ",\n"
        << "    \"valueType\": \"" << (floating ? "float" : signedType ? "int" : "uint") << "\",\n"
        << "    \"endianness\": \"little\",\n"
        << "    \"valueRange\": [" << jsonNumber(md.minValue()) << ", " << jsonNumber(md.maxValue()) << "],\n"
        << "    \"componentRanges\": [";
    for (size_t component = 0; component < md.componentRanges().size(); ++component) {
      if (component > 0) oss << ", ";
      const auto& range = md.componentRanges()[component];
      oss << "[" << jsonNumber(range.minValue) << ", " << jsonNumber(range.maxValue) << "]";
    }
    oss << "],\n"
        << "    \"dataRange\": [" << jsonNumber(dataRangeMin) << ", " << jsonNumber(dataRangeMax) << "]\n"
        << "  },\n"
        << "  \"bricking\": {\n"
        << "    \"brickSize\": " << md.brickSize() << ",\n"
        << "    \"overlap\": " << md.overlap() << ",\n"
        << "    \"indexing\": \"borgvr-linear\",\n"
        << "    \"brickOrder\": \"x-fastest-y-z\",\n"
        << "    \"compression\": \"" << datasetCompressionName(md) << "\",\n"
        << "    \"supportedCompressions\": [\"none\", \"lz4\"]\n"
        << "  },\n"
        << "  \"levels\": [\n";

    const auto& levels = md.levelMetadata();
    for (size_t i = 0; i < levels.size(); ++i) {
      const auto& level = levels[i];
      const int total = level.totalBricks.x * level.totalBricks.y * level.totalBricks.z;
      oss << "    {\n"
          << "      \"level\": " << i << ",\n"
          << "      \"size\": [" << level.size.x << ", " << level.size.y << ", " << level.size.z << "],\n"
          << "      \"brickCount\": [" << level.totalBricks.x << ", " << level.totalBricks.y << ", " << level.totalBricks.z << "],\n"
          << "      \"brickTotal\": " << total << ",\n"
          << "      \"firstBrick\": " << level.prevBricks << "\n"
          << "    }" << (i + 1 < levels.size() ? "," : "") << "\n";
    }

    oss << "  ],\n"
        << "  \"hasHistogram\": " << (md.histogramBlock().empty() ? "false" : "true") << ",\n";
    if (!md.gradientBounds().empty()) {
      oss << "  \"gradientBounds\": [";
      for (size_t i = 0; i < md.gradientBounds().size(); ++i)
        oss << (i ? "," : "") << unsigned(md.gradientBounds()[i]);
      oss << "],\n";
    }
    oss << "  \"brickMetadata\": {\n"
        << "    \"format\": \"component-min-max-byteLength-v2\",\n"
        << "    \"fields\": [\"min\", \"max\", \"byteLength\"";
    for (size_t component = 0; component < md.componentRanges().size(); ++component) {
      oss << ", \"component" << component << "Min\", \"component" << component << "Max\"";
    }
    oss << "],\n"
        << "    \"values\": [\n";

    const auto& bricks = md.brickMetadata();
    for (size_t i = 0; i < bricks.size(); ++i) {
      const auto& bm = bricks[i];
      oss << "      " << jsonNumber(bm.minValue) << ", " << jsonNumber(bm.maxValue) << ", " << bm.size;
      for (const auto& range : bm.componentRanges) {
        oss << ", " << jsonNumber(range.minValue) << ", " << jsonNumber(range.maxValue);
      }
      oss << (i + 1 < bricks.size() ? "," : "") << "\n";
    }

    oss << "    ]\n"
        << "  }\n"
        << "}\n";

    const std::string json = oss.str();
    auto body = encodeAppleLZ4Stream(json);
    if (body.empty() && !json.empty()) {
      return sendError(socket, 500, "Internal Server Error", "Unable to compress dataset metadata.", closeAfterSend);
    }
    return sendResponse(socket,
                        200,
                        "OK",
                        "application/octet-stream",
                        body,
                        {{"X-BorgVR-Uncompressed-Length", std::to_string(json.size())},
                         {"X-BorgVR-Content", "dataset-manifest-lz4"}},
                        closeAfterSend);
  } catch (const std::exception& e) {
    if (logger_) {
      logger_->error(
        "[client " + socket.peerAddress() + "] HTTP manifest failed: " + e.what()
      );
    }
    return sendError(socket, 500, "Internal Server Error", "Unable to open dataset metadata.", closeAfterSend);
  }
}

bool HTTPWebServer::sendBrick(TcpSocket& socket, const std::string& datasetID, const std::string& filename, bool closeAfterSend) {
  DatasetInfo info;
  if (!datasetServer_.findDatasetById(datasetID, info)) {
    return false;
  }

  size_t brickIndex = 0;
  if (!parseUnsigned(filename, brickIndex)) {
    return false;
  }

  try {
    BORGVRFileData dataset(info.filename);
    const BORGVRMetaData& md = dataset.metadata();
    if (brickIndex >= md.brickMetadata().size()) {
      return false;
    }

    const auto& bm = md.getBrickMetadata(static_cast<int>(brickIndex));
    const size_t byteCount = static_cast<size_t>(bm.size);
    std::vector<uint8_t> body(byteCount);
    dataset.getRawBrick(bm, body.data(), body.size());
    return sendResponse(socket, 200, "OK", "application/octet-stream", body, {}, closeAfterSend);
  } catch (const std::exception& e) {
    if (logger_) {
      logger_->error("[client " + socket.peerAddress() + "] HTTP brick failed: " + e.what());
    }
    return sendError(socket, 500, "Internal Server Error", "Unable to read brick.", closeAfterSend);
  }
}

bool HTTPWebServer::sendBrickBatch(TcpSocket& socket, const std::string& datasetID, const std::string& idsText, bool closeAfterSend) {
  DatasetInfo info;
  if (!datasetServer_.findDatasetById(datasetID, info)) {
    return false;
  }

  const auto requestedIDs = parseBrickIDs(idsText);
  if (requestedIDs.empty()) {
    return false;
  }

  try {
    BORGVRFileData dataset(info.filename);
    const BORGVRMetaData& md = dataset.metadata();
    const auto& bricks = md.brickMetadata();

    struct BatchEntry {
      uint32_t id = 0;
      uint32_t offset = 0;
      uint32_t size = 0;
      const BrickMetadata* metadata = nullptr;
    };

    std::vector<BatchEntry> entries;
    entries.reserve(requestedIDs.size());
    size_t payloadSize = 0;
    for (const size_t brickID : requestedIDs) {
      if (brickID >= bricks.size()) {
        continue;
      }
      const auto& bm = bricks[brickID];
      if (bm.size < 0) {
        continue;
      }
      const size_t byteCount = static_cast<size_t>(bm.size);
      if (byteCount > std::numeric_limits<uint32_t>::max() ||
          payloadSize > std::numeric_limits<uint32_t>::max() - byteCount) {
        continue;
      }
      entries.push_back(BatchEntry{
        static_cast<uint32_t>(brickID),
        0,
        static_cast<uint32_t>(byteCount),
        &bm
      });
      payloadSize += byteCount;
    }

    if (entries.empty()) {
      return false;
    }

    const size_t tableBytes = 8 + entries.size() * 12;
    if (tableBytes > std::numeric_limits<uint32_t>::max() ||
        payloadSize > std::numeric_limits<uint32_t>::max() - tableBytes) {
      return sendError(socket, 413, "Payload Too Large", "Brick batch is too large.", closeAfterSend);
    }

    std::vector<uint8_t> body(tableBytes + payloadSize);
    writeLE32(body, 0, 0x31425642);
    writeLE32(body, 4, static_cast<uint32_t>(entries.size()));

    size_t payloadOffset = tableBytes;
    for (size_t index = 0; index < entries.size(); ++index) {
      auto& entry = entries[index];
      entry.offset = static_cast<uint32_t>(payloadOffset);
      const size_t tableOffset = 8 + index * 12;
      writeLE32(body, tableOffset + 0, entry.id);
      writeLE32(body, tableOffset + 4, entry.offset);
      writeLE32(body, tableOffset + 8, entry.size);
      dataset.getRawBrick(*entry.metadata, body.data() + payloadOffset, entry.size);
      payloadOffset += entry.size;
    }

    return sendResponse(socket,
                        200,
                        "OK",
                        "application/octet-stream",
                        body,
                        {{"X-BorgVR-Content", "brick-batch-v1"}},
                        closeAfterSend);
  } catch (const std::exception& e) {
    if (logger_) {
      logger_->error(
        "[client " + socket.peerAddress() + "] HTTP brick batch failed: " + e.what()
      );
    }
    return sendError(socket, 500, "Internal Server Error", "Unable to read brick batch.", closeAfterSend);
  }
}

bool HTTPWebServer::sendStaticFile(TcpSocket& socket, const std::string& requestPath, bool closeAfterSend) {
  const EmbeddedWebAsset* asset = findEmbeddedWebAsset(requestPath.c_str());
  if (!asset) {
    return false;
  }

  const std::vector<uint8_t>* body = decodedEmbeddedWebAsset(asset);
  if (!body) {
    if (logger_) {
      logger_->error(
        "[client " + socket.peerAddress() + "] Embedded web asset decompression failed for " +
        requestPath
      );
    }
    return sendError(socket,
                     500,
                     "Internal Server Error",
                     "Unable to decode embedded web asset.",
                     closeAfterSend);
  }
  if (std::strcmp(asset->path, "/index.html") == 0) {
    const auto renderedBody = replacingApplicationVersion(*body, applicationVersion_);
    return sendResponse(
      socket, 200, "OK", asset->contentType, renderedBody, {}, closeAfterSend
    );
  }
  return sendResponse(socket, 200, "OK", asset->contentType, *body, {}, closeAfterSend);
}

bool HTTPWebServer::sendResponse(TcpSocket& socket,
                                 int status,
                                 const std::string& reason,
                                 const std::string& contentType,
                                 const std::vector<uint8_t>& body,
                                 const std::vector<std::pair<std::string, std::string>>& extraHeaders,
                                 bool closeAfterSend) const {
  if (body.size() >= kChunkedResponseThreshold) {
    return sendChunkedResponse(socket, status, reason, contentType, body, extraHeaders, closeAfterSend);
  }

  std::ostringstream header;
  header << "HTTP/1.1 " << status << " " << reason << "\r\n"
         << "Content-Length: " << body.size() << "\r\n"
         << "Content-Type: " << contentType << "\r\n"
         << "Connection: " << (closeAfterSend ? "close" : "keep-alive") << "\r\n"
         << "Access-Control-Allow-Origin: *\r\n"
         << "Access-Control-Expose-Headers: X-BorgVR-Uncompressed-Length\r\n"
         << "Cache-Control: no-store\r\n";
  if (!closeAfterSend) {
    header << "Keep-Alive: timeout=15, max=1000\r\n";
  }
  for (const auto& item : extraHeaders) {
    header << item.first << ": " << item.second << "\r\n";
  }
  header << "\r\n";

  if (!socket.sendAll(header.str())) {
    if (logger_) {
      logger_->warning(
        "[client " + socket.peerAddress() + "] HTTP response header send failed for status " +
        std::to_string(status)
      );
    }
    return false;
  }
  if (!body.empty() && !socket.sendAll(body)) {
    if (logger_) {
      const std::string message =
        "[client " + socket.peerAddress() + "] HTTP response body send failed for status " +
        std::to_string(status) + " with " + std::to_string(body.size()) + " bytes";
      if (status == 401) {
        logger_->debug(message);
      } else {
        logger_->warning(message);
      }
    }
    return false;
  }
  return true;
}

bool HTTPWebServer::sendChunkedResponse(TcpSocket& socket,
                                        int status,
                                        const std::string& reason,
                                        const std::string& contentType,
                                        const std::vector<uint8_t>& body,
                                        const std::vector<std::pair<std::string, std::string>>& extraHeaders,
                                        bool closeAfterSend) const {
  std::ostringstream header;
  header << "HTTP/1.1 " << status << " " << reason << "\r\n"
         << "Transfer-Encoding: chunked\r\n"
         << "Content-Type: " << contentType << "\r\n"
         << "Connection: " << (closeAfterSend ? "close" : "keep-alive") << "\r\n"
         << "Access-Control-Allow-Origin: *\r\n"
         << "Access-Control-Expose-Headers: X-BorgVR-Uncompressed-Length\r\n"
         << "Cache-Control: no-store\r\n";
  if (!closeAfterSend) {
    header << "Keep-Alive: timeout=15, max=1000\r\n";
  }
  for (const auto& item : extraHeaders) {
    header << item.first << ": " << item.second << "\r\n";
  }
  header << "\r\n";

  if (!socket.sendAll(header.str())) {
    if (logger_) {
      logger_->warning(
        "[client " + socket.peerAddress() + "] HTTP chunked response header send failed for status " +
        std::to_string(status)
      );
    }
    return false;
  }

  size_t offset = 0;
  while (offset < body.size()) {
    const size_t chunkSize = std::min(kHTTPChunkBytes, body.size() - offset);

    std::ostringstream chunkHeader;
    chunkHeader << std::hex << chunkSize << "\r\n";
    if (!socket.sendAll(chunkHeader.str()) ||
        !socket.sendAll(body.data() + offset, chunkSize) ||
        !socket.sendAll("\r\n")) {
      if (logger_) {
        logger_->warning(
          "[client " + socket.peerAddress() + "] HTTP chunked response body send failed for status " +
          std::to_string(status) + " at offset " + std::to_string(offset) +
          " of " + std::to_string(body.size()) + " bytes"
        );
      }
      return false;
    }

    offset += chunkSize;
  }

  if (!socket.sendAll("0\r\n\r\n")) {
    if (logger_) {
      logger_->warning(
        "[client " + socket.peerAddress() + "] HTTP chunked response terminator send failed for status " +
        std::to_string(status)
      );
    }
    return false;
  }

  return true;
}

bool HTTPWebServer::sendTextResponse(TcpSocket& socket,
                                     int status,
                                     const std::string& reason,
                                     const std::string& contentType,
                                     const std::string& body,
                                     const std::vector<std::pair<std::string, std::string>>& extraHeaders,
                                     bool closeAfterSend) const {
  return sendResponse(socket,
                      status,
                      reason,
                      contentType,
                      std::vector<uint8_t>(body.begin(), body.end()),
                      extraHeaders,
                      closeAfterSend);
}

bool HTTPWebServer::sendError(TcpSocket& socket,
                              int status,
                              const std::string& reason,
                              const std::string& message,
                              bool closeAfterSend) const {
  std::ostringstream body;
  body << "{\n"
       << "  \"error\": \"" << jsonEscape(reason) << "\",\n"
       << "  \"message\": \"" << jsonEscape(message) << "\"\n"
       << "}\n";
  return sendTextResponse(socket,
                          status,
                          reason,
                          "application/json; charset=utf-8",
                          body.str(),
                          {},
                          closeAfterSend);
}

bool HTTPWebServer::sendUnauthorized(TcpSocket& socket, bool closeAfterSend) const {
  return sendTextResponse(socket,
                          401,
                          "Unauthorized",
                          "application/json; charset=utf-8",
                          "{\n  \"error\": \"Unauthorized\",\n  \"message\": \"A BorgVR server password is required.\"\n}\n",
                          {{"WWW-Authenticate", "Basic realm=\"BorgVR Dataset Server\""}},
                          closeAfterSend);
}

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
