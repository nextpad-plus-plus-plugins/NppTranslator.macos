// NppTranslator — macOS port of the Windows Notepad++ plugin (AndyD, GPL-3).
// Translates the selected text in place (multi-selection, single undo step)
// via Google Free or DeepL, previews before applying, swaps languages, and
// has a "translate into CSV column" mode for localization tables.
//
// Port notes vs. the Windows source:
//  * WinHTTP (HttpClient.cpp) → NSURLSession (synchronous via semaphore,
//    15 s timeout), same GET/POST surface and the same response parsers for
//    the Google gtx payload and the DeepL JSON.
//  * Everything is UTF-8 std::string here — Scintilla is already UTF-8, so
//    the Utf8Util conversions collapse; the CsvUtil helpers keep their exact
//    semantics with an ASCII case-insensitive compare where the Windows build
//    used _wcsicmp.
//  * The three Win32 dialogs become AppKit: a Settings panel, a Preview panel
//    (NSTableView original/translated + Apply), and a CSV-column prompt.
//  * UI language: English (the Windows build follows the N++ UI language via
//    NPPM_GETNATIVELANGFILENAME, not implemented here).
//  * Default shortcuts: Windows Ctrl+Shift+T / Ctrl+Alt+T → ⌘⇧T / ⌘⌥T (the
//    host applies plugin chords only with Cmd or Ctrl; its collision pass
//    drops a chord an existing menu item owns).
//  * Multi-selection replacement is applied back-to-front inside one undo
//    action, byte positions throughout (ported verbatim).
// All messages used are old-stock; no 1.1.5-only API — works on 1.1.3+.
#import <Cocoa/Cocoa.h>
#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"
#include <algorithm>
#include <memory>
#include <string>
#include <vector>

namespace {

NppData nppData;
FuncItem funcItem[7];

intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(nppData._nppHandle, msg, w, l);
}
intptr_t sciMsg(NppHandle h, uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(h, msg, w, l);
}

void showError(const std::string &msg) {
    NSAlert *a = [[NSAlert alloc] init];
    a.alertStyle = NSAlertStyleWarning;
    a.messageText = @"NppTranslator";
    a.informativeText = [NSString stringWithUTF8String:msg.c_str()] ?: @"Error";
    [a runModal];
}
void showInfo(const std::string &msg) {
    NSAlert *a = [[NSAlert alloc] init];
    a.alertStyle = NSAlertStyleInformational;
    a.messageText = @"NppTranslator";
    a.informativeText = [NSString stringWithUTF8String:msg.c_str()] ?: @"";
    [a runModal];
}

// ── small string helpers ─────────────────────────────────────────────────────

std::string trim(std::string value) {
    while (!value.empty() && isspace((unsigned char)value.front())) value.erase(value.begin());
    while (!value.empty() && isspace((unsigned char)value.back())) value.pop_back();
    return value;
}
bool asciiCaseEq(const std::string &a, const std::string &b) {
    if (a.size() != b.size()) return false;
    for (size_t i = 0; i < a.size(); ++i)
        if (tolower((unsigned char)a[i]) != tolower((unsigned char)b[i])) return false;
    return true;
}
std::string urlEncode(const std::string &value) {
    static const char *hex = "0123456789ABCDEF";
    std::string out;
    out.reserve(value.size() * 3);
    for (unsigned char c : value) {
        if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
            c == '-' || c == '_' || c == '.' || c == '~')
            out.push_back((char)c);
        else if (c == ' ')
            out.push_back('+');
        else {
            out.push_back('%');
            out.push_back(hex[c >> 4]);
            out.push_back(hex[c & 0x0F]);
        }
    }
    return out;
}
// Encode one UTF-16 unit (or combine a surrogate pair) to UTF-8.
void appendUtf16Unit(std::string &out, unsigned unit, unsigned *pendingHigh) {
    if (unit >= 0xD800 && unit <= 0xDBFF) { *pendingHigh = unit; return; }
    uint32_t cp = unit;
    if (unit >= 0xDC00 && unit <= 0xDFFF) {
        if (!*pendingHigh) return;   // stray low surrogate: drop
        cp = 0x10000 + ((*pendingHigh - 0xD800) << 10) + (unit - 0xDC00);
        *pendingHigh = 0;
    }
    if (cp < 0x80) out.push_back((char)cp);
    else if (cp < 0x800) {
        out.push_back((char)(0xC0 | (cp >> 6)));
        out.push_back((char)(0x80 | (cp & 0x3F)));
    } else if (cp < 0x10000) {
        out.push_back((char)(0xE0 | (cp >> 12)));
        out.push_back((char)(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back((char)(0x80 | (cp & 0x3F)));
    } else {
        out.push_back((char)(0xF0 | (cp >> 18)));
        out.push_back((char)(0x80 | ((cp >> 12) & 0x3F)));
        out.push_back((char)(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back((char)(0x80 | (cp & 0x3F)));
    }
}

// ── CsvUtil (ported; semantics unchanged) ────────────────────────────────────

struct CsvField {
    size_t start = 0, end = 0;
    std::string text;
    bool quoted = false;
};
struct CsvLine {
    char delimiter = ',';
    std::vector<CsvField> fields;
};

char DetectCsvDelimiter(const std::string &line) {
    int commas = 0, semis = 0;
    bool inQuotes = false;
    for (size_t i = 0; i < line.size(); ++i) {
        const char c = line[i];
        if (c == '"') {
            if (inQuotes && i + 1 < line.size() && line[i + 1] == '"') { ++i; continue; }
            inQuotes = !inQuotes;
        } else if (!inQuotes) {
            if (c == ',') ++commas;
            else if (c == ';') ++semis;
        }
    }
    return semis > commas ? ';' : ',';
}

CsvLine ParseCsvLine(const std::string &line, char delimiter) {
    CsvLine out;
    out.delimiter = delimiter;
    const size_t n = line.size();
    size_t i = 0;
    while (true) {
        CsvField field;
        field.start = i;
        if (i < n && line[i] == '"') {
            field.quoted = true;
            ++i;
            while (i < n) {
                if (line[i] == '"') {
                    if (i + 1 < n && line[i + 1] == '"') { field.text.push_back('"'); i += 2; }
                    else { ++i; break; }
                } else {
                    field.text.push_back(line[i]);
                    ++i;
                }
            }
            field.end = i;
        } else {
            while (i < n && line[i] != delimiter) {
                field.text.push_back(line[i]);
                ++i;
            }
            field.end = i;
        }
        out.fields.push_back(field);
        if (i < n && line[i] == delimiter) {
            ++i;
            if (i == n) {
                CsvField empty;
                empty.start = empty.end = i;
                out.fields.push_back(empty);
                break;
            }
            continue;
        }
        break;
    }
    return out;
}

std::string EncodeCsvField(const std::string &text, char delimiter, bool forceQuote) {
    bool quote = forceQuote;
    for (unsigned char c : text)
        if (c == (unsigned char)delimiter || c == '"' || c == '\r' || c == '\n') { quote = true; break; }
    if (!quote) return text;
    std::string out = "\"";
    for (char c : text) {
        if (c == '"') out += "\"\"";
        else out.push_back(c);
    }
    out.push_back('"');
    return out;
}

std::string HeaderFieldText(const CsvField &field, bool firstField) {
    std::string text = field.text;
    if (firstField && text.size() >= 3 && (unsigned char)text[0] == 0xEF &&
        (unsigned char)text[1] == 0xBB && (unsigned char)text[2] == 0xBF)
        text.erase(0, 3);
    return trim(std::move(text));
}

bool LangHeaderMatch(const std::string &header, const std::string &code) {
    const std::string wanted = trim(code);
    if (wanted.empty() || asciiCaseEq(wanted, "auto")) return false;
    if (asciiCaseEq(header, wanted)) return true;
    if (header.size() > wanted.size() &&
        asciiCaseEq(header.substr(0, wanted.size()), wanted)) {
        const char next = header[wanted.size()];
        return next == '-' || next == '_';
    }
    return false;
}

int FindLangColumn(const CsvLine &header, const std::string &code) {
    for (size_t i = 0; i < header.fields.size(); ++i)
        if (LangHeaderMatch(HeaderFieldText(header.fields[i], i == 0), code))
            return (int)i;
    return -1;
}

int ResolveCsvColumn(const std::string &spec, const CsvLine *header) {
    const std::string value = trim(spec);
    if (value.empty()) return -1;
    bool digits = true;
    for (char c : value)
        if (c < '0' || c > '9') { digits = false; break; }
    if (digits) {
        const int number = atoi(value.c_str());
        return number >= 1 ? number - 1 : -1;
    }
    if (!header) return -1;
    return FindLangColumn(*header, value);
}

int FieldAt(const CsvLine &line, size_t offset) {
    if (line.fields.empty()) return -1;
    for (size_t i = 0; i < line.fields.size(); ++i) {
        const CsvField &field = line.fields[i];
        if (field.start == field.end && offset == field.start) return (int)i;
        if (offset >= field.start && offset < field.end) return (int)i;
    }
    for (size_t i = 0; i < line.fields.size(); ++i)
        if (line.fields[i].end == offset) return (int)i;
    return -1;
}

// ── settings ─────────────────────────────────────────────────────────────────

enum class TranslateProvider { GoogleFree = 0, DeepL = 1 };
enum class DeepLEndpoint { Free = 0, Pro = 1 };

struct PluginSettings {
    TranslateProvider provider = TranslateProvider::GoogleFree;
    std::string sourceLang = "auto";
    std::string targetLang = "it";
    std::string deeplApiKey;
    DeepLEndpoint deeplEndpoint = DeepLEndpoint::Free;
    std::string csvColumn;

    std::string iniPath() const {
        char dir[2048] = {};
        npp(NPPM_GETPLUGINSCONFIGDIR, sizeof(dir), (intptr_t)dir);
        return std::string(dir) + "/NppTranslator.ini";
    }
    static std::string readIni(NSString *contents, const char *key, const char *def) {
        if (!contents) return def;
        NSString *needle = [NSString stringWithFormat:@"%s=", key];
        for (NSString *rawLine in [contents componentsSeparatedByString:@"\n"]) {
            NSString *line = [rawLine stringByTrimmingCharactersInSet:
                              [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if ([line hasPrefix:needle])
                return [line substringFromIndex:needle.length].UTF8String ?: def;
        }
        return def;
    }
    void load() {
        NSString *contents = [NSString stringWithContentsOfFile:@(iniPath().c_str())
                                                       encoding:NSUTF8StringEncoding error:nil];
        provider = readIni(contents, "provider", "google_free") == "deepl"
                       ? TranslateProvider::DeepL : TranslateProvider::GoogleFree;
        sourceLang = readIni(contents, "source_lang", "auto");
        targetLang = readIni(contents, "target_lang", "it");
        deeplApiKey = readIni(contents, "deepl_api_key", "");
        deeplEndpoint = readIni(contents, "deepl_endpoint", "free") == "pro"
                            ? DeepLEndpoint::Pro : DeepLEndpoint::Free;
        csvColumn = readIni(contents, "csv_column", "");
    }
    void save() const {
        std::string text = "[Translate]\n";
        text += std::string("provider=") + (provider == TranslateProvider::DeepL ? "deepl" : "google_free") + "\n";
        text += "source_lang=" + sourceLang + "\n";
        text += "target_lang=" + targetLang + "\n";
        text += "deepl_api_key=" + deeplApiKey + "\n";
        text += std::string("deepl_endpoint=") + (deeplEndpoint == DeepLEndpoint::Pro ? "pro" : "free") + "\n";
        text += "csv_column=" + csvColumn + "\n";
        NSData *d = [NSData dataWithBytes:text.data() length:text.size()];
        [d writeToFile:@(iniPath().c_str()) atomically:YES];
    }
    void swapLanguages() {
        if (asciiCaseEq(sourceLang, "auto")) {
            sourceLang = targetLang;
            targetLang = "en";
            if (asciiCaseEq(sourceLang, "en")) targetLang = "it";
            return;
        }
        std::swap(sourceLang, targetLang);
    }
    std::string providerName() const {
        return provider == TranslateProvider::DeepL ? "DeepL" : "Google Free";
    }
    std::string deeplHost() const {
        return deeplEndpoint == DeepLEndpoint::Pro ? "api.deepl.com" : "api-free.deepl.com";
    }
};
PluginSettings &GetSettings() {
    static PluginSettings s;
    return s;
}

// ── HTTP (NSURLSession, synchronous) ─────────────────────────────────────────

struct HttpResponse {
    int statusCode = 0;
    std::string body;
    std::string error;
};

HttpResponse httpRequest(NSMutableURLRequest *request) {
    HttpResponse out;
    request.timeoutInterval = 15.0;
    [request setValue:@"NppTranslator-macOS" forHTTPHeaderField:@"User-Agent"];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *bodyData = nil;
    __block NSHTTPURLResponse *response = nil;
    __block NSError *error = nil;
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request
        completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            bodyData = d;
            response = [r isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)r : nil;
            error = e;
            dispatch_semaphore_signal(sem);
        }];
    [task resume];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC))) {
        [task cancel];
        out.error = "The request timed out.";
        return out;
    }
    if (error) {
        out.error = error.localizedDescription.UTF8String ?: "Network error.";
        return out;
    }
    out.statusCode = (int)(response ? response.statusCode : 0);
    if (bodyData) out.body.assign((const char *)bodyData.bytes, bodyData.length);
    return out;
}

HttpResponse httpGet(const std::string &host, const std::string &pathAndQuery) {
    NSString *url = [NSString stringWithFormat:@"https://%s%s", host.c_str(), pathAndQuery.c_str()];
    NSURL *u = [NSURL URLWithString:url];
    if (!u) return {0, "", "Invalid URL."};
    return httpRequest([NSMutableURLRequest requestWithURL:u]);
}

HttpResponse httpPost(const std::string &host, const std::string &path, const std::string &body,
                      const std::string &contentType,
                      const std::vector<std::pair<std::string, std::string>> &headers) {
    NSString *url = [NSString stringWithFormat:@"https://%s%s", host.c_str(), path.c_str()];
    NSURL *u = [NSURL URLWithString:url];
    if (!u) return {0, "", "Invalid URL."};
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:u];
    req.HTTPMethod = @"POST";
    req.HTTPBody = [NSData dataWithBytes:body.data() length:body.size()];
    [req setValue:@(contentType.c_str()) forHTTPHeaderField:@"Content-Type"];
    for (const auto &h : headers)
        [req setValue:@(h.second.c_str()) forHTTPHeaderField:@(h.first.c_str())];
    return httpRequest(req);
}

// ── translators ──────────────────────────────────────────────────────────────

struct TranslateRequest {
    std::string sourceLang, targetLang;
    std::vector<std::string> texts;
};
struct TranslateResult {
    bool ok = false;
    std::string error;
    std::vector<std::string> translations;
};

// JSON string unescape used by both parsers (ported verbatim, surrogate pairs
// combined properly).
std::string unescapeJsonRun(const std::string &body, size_t &p) {
    std::string piece;
    unsigned pendingHigh = 0;
    while (p < body.size()) {
        const char c = body[p++];
        if (c == '\\' && p < body.size()) {
            const char n = body[p++];
            switch (n) {
                case 'n': piece.push_back('\n'); break;
                case 'r': piece.push_back('\r'); break;
                case 't': piece.push_back('\t'); break;
                case '"': piece.push_back('"'); break;
                case '\\': piece.push_back('\\'); break;
                case '/': piece.push_back('/'); break;
                case 'u':
                    if (p + 3 < body.size()) {
                        unsigned code = 0;
                        for (int k = 0; k < 4; ++k) {
                            const char h = body[p++];
                            code <<= 4;
                            if (h >= '0' && h <= '9') code |= (unsigned)(h - '0');
                            else if (h >= 'a' && h <= 'f') code |= (unsigned)(h - 'a' + 10);
                            else if (h >= 'A' && h <= 'F') code |= (unsigned)(h - 'A' + 10);
                        }
                        appendUtf16Unit(piece, code, &pendingHigh);
                    }
                    break;
                default: piece.push_back(n); break;
            }
        } else if (c == '"') {
            break;
        } else {
            piece.push_back(c);
        }
    }
    return piece;
}

// Response shape: [[["translated","original",...],...], ...]
std::string ParseGoogleGtxResponse(const std::string &body) {
    std::string out;
    const size_t start = body.find("[[[");
    if (start == std::string::npos) return {};
    size_t pos = start;
    while (pos < body.size()) {
        const size_t seg = body.find("[\"", pos);
        if (seg == std::string::npos) break;
        if (body.find("]],", start) != std::string::npos && seg > body.find("]],", start)) break;
        size_t p = seg + 2;
        out += unescapeJsonRun(body, p);
        const size_t close = body.find(']', p);
        if (close == std::string::npos) break;
        pos = close + 1;
        if (pos + 1 < body.size() && body[pos] == ']') break;
    }
    return out;
}

TranslateResult googleTranslateOne(const std::string &text, const std::string &sl, const std::string &tl) {
    TranslateResult r;
    const std::string path = "/translate_a/single?client=gtx&sl=" + urlEncode(sl) +
                             "&tl=" + urlEncode(tl) + "&dt=t&q=" + urlEncode(text);
    const HttpResponse resp = httpGet("translate.googleapis.com", path);
    if (!resp.error.empty()) { r.error = resp.error; return r; }
    if (resp.statusCode == 429 || resp.statusCode == 503) {
        r.error = "Google Free is rate-limited right now (HTTP " + std::to_string(resp.statusCode) + "). Try again later.";
        return r;
    }
    if (resp.statusCode != 200) {
        r.error = "Google Free returned HTTP " + std::to_string(resp.statusCode) + ".";
        return r;
    }
    if (resp.body.find("sorry") != std::string::npos || resp.body.find("/sorry/") != std::string::npos) {
        r.error = "Google asked for a captcha — the free endpoint is temporarily blocked.";
        return r;
    }
    const std::string translated = ParseGoogleGtxResponse(resp.body);
    if (translated.empty()) {
        r.error = "Google Free returned an unexpected response.";
        return r;
    }
    r.ok = true;
    r.translations.push_back(translated);
    return r;
}

TranslateResult googleTranslate(const TranslateRequest &request) {
    TranslateResult all;
    all.translations.reserve(request.texts.size());
    const std::string sl = request.sourceLang.empty() ? "auto" : request.sourceLang;
    const std::string tl = request.targetLang.empty() ? "it" : request.targetLang;
    for (const auto &text : request.texts) {
        if (text.empty()) { all.translations.emplace_back(); continue; }
        TranslateResult one = googleTranslateOne(text, sl, tl);
        if (!one.ok) {
            all.ok = false;
            all.error = one.error;
            return all;
        }
        all.translations.push_back(one.translations[0]);
    }
    all.ok = true;
    return all;
}

std::string toDeepLLang(std::string code) {
    for (char &c : code)
        if (c >= 'a' && c <= 'z') c = (char)(c - 'a' + 'A');
    if (code == "AUTO") return {};
    return code;
}
std::vector<std::string> ParseDeepLTexts(const std::string &body) {
    std::vector<std::string> out;
    const std::string key = "\"text\":\"";
    size_t pos = 0;
    while ((pos = body.find(key, pos)) != std::string::npos) {
        pos += key.size();
        out.push_back(unescapeJsonRun(body, pos));
    }
    return out;
}

TranslateResult deeplTranslate(const TranslateRequest &request) {
    TranslateResult result;
    const PluginSettings &s = GetSettings();
    if (s.deeplApiKey.empty()) {
        result.error = "Set the DeepL API key in Plugins ▸ NppTranslator ▸ Settings first.";
        return result;
    }
    std::string form;
    for (const auto &t : request.texts) {
        if (!form.empty()) form.push_back('&');
        form += "text=" + urlEncode(t);
    }
    form += "&target_lang=" + urlEncode(toDeepLLang(request.targetLang.empty() ? "IT" : request.targetLang));
    const std::string source = toDeepLLang(request.sourceLang);
    if (!source.empty() && source != "AUTO") form += "&source_lang=" + urlEncode(source);

    const HttpResponse resp = httpPost(s.deeplHost(), "/v2/translate", form,
        "application/x-www-form-urlencoded", {{"Authorization", "DeepL-Auth-Key " + s.deeplApiKey}});
    if (!resp.error.empty()) { result.error = resp.error; return result; }
    if (resp.statusCode == 403) { result.error = "DeepL rejected the API key (HTTP 403)."; return result; }
    if (resp.statusCode == 456) { result.error = "The DeepL quota is exhausted (HTTP 456)."; return result; }
    if (resp.statusCode != 200) {
        result.error = "DeepL returned HTTP " + std::to_string(resp.statusCode) + ".";
        return result;
    }
    result.translations = ParseDeepLTexts(resp.body);
    if (result.translations.size() != request.texts.size()) {
        result.error = "DeepL returned an unexpected response.";
        result.translations.clear();
        return result;
    }
    result.ok = true;
    return result;
}

// ── selection service (ported verbatim) ──────────────────────────────────────

struct TextSpan {
    Sci_Position start = 0, end = 0;
    std::string textUtf8;
};

NppHandle currentScintilla() {
    int which = 0;
    npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    return which == 1 ? nppData._scintillaSecondHandle : nppData._scintillaMainHandle;
}

std::string rangeText(NppHandle sci, Sci_Position start, Sci_Position end) {
    const Sci_Position len = end - start;
    if (len <= 0) return "";
    std::string text((size_t)len + 1, '\0');
    Sci_TextRangeFull tr{};
    tr.chrg.cpMin = start;
    tr.chrg.cpMax = end;
    tr.lpstrText = text.data();
    sciMsg(sci, SCI_GETTEXTRANGEFULL, 0, (intptr_t)&tr);
    text.resize((size_t)len);
    return text;
}

int nonEmptySelectionCount() {
    NppHandle sci = currentScintilla();
    const int nSel = (int)sciMsg(sci, SCI_GETSELECTIONS);
    int count = 0;
    for (int i = 0; i < nSel; ++i) {
        if (sciMsg(sci, SCI_GETSELECTIONNEND, (uintptr_t)i) >
            sciMsg(sci, SCI_GETSELECTIONNSTART, (uintptr_t)i))
            ++count;
    }
    return count;
}

bool lineSpan(Sci_Position line, TextSpan &span) {
    NppHandle sci = currentScintilla();
    span.start = (Sci_Position)sciMsg(sci, SCI_POSITIONFROMLINE, (uintptr_t)line);
    span.end = (Sci_Position)sciMsg(sci, SCI_GETLINEENDPOSITION, (uintptr_t)line);
    if (span.end < span.start) return false;
    span.textUtf8 = rangeText(sci, span.start, span.end);
    return true;
}

std::vector<TextSpan> getSpansToTranslate() {
    NppHandle sci = currentScintilla();
    std::vector<TextSpan> spans;
    const int nSel = (int)sciMsg(sci, SCI_GETSELECTIONS);
    bool anyNonEmpty = nonEmptySelectionCount() > 0;
    if (anyNonEmpty) {
        for (int i = 0; i < nSel; ++i) {
            TextSpan span;
            span.start = (Sci_Position)sciMsg(sci, SCI_GETSELECTIONNSTART, (uintptr_t)i);
            span.end = (Sci_Position)sciMsg(sci, SCI_GETSELECTIONNEND, (uintptr_t)i);
            if (span.end <= span.start) continue;
            span.textUtf8 = rangeText(sci, span.start, span.end);
            spans.push_back(std::move(span));
        }
    } else {
        // current line
        const Sci_Position caret = (Sci_Position)sciMsg(sci, SCI_GETCURRENTPOS);
        const Sci_Position line = (Sci_Position)sciMsg(sci, SCI_LINEFROMPOSITION, (uintptr_t)caret);
        TextSpan span;
        if (lineSpan(line, span) && span.end > span.start)
            spans.push_back(std::move(span));
    }
    return spans;
}

bool replaceSpans(const std::vector<TextSpan> &originalSpans,
                  const std::vector<std::string> &replacementsUtf8) {
    if (originalSpans.size() != replacementsUtf8.size() || originalSpans.empty()) return false;
    NppHandle sci = currentScintilla();
    struct Indexed { size_t index; Sci_Position start; };
    std::vector<Indexed> order;
    order.reserve(originalSpans.size());
    for (size_t i = 0; i < originalSpans.size(); ++i)
        order.push_back({i, originalSpans[i].start});
    std::sort(order.begin(), order.end(),
              [](const Indexed &a, const Indexed &b) { return a.start > b.start; });  // right-to-left
    sciMsg(sci, SCI_BEGINUNDOACTION);
    for (const auto &item : order) {
        const TextSpan &span = originalSpans[item.index];
        const std::string &repl = replacementsUtf8[item.index];
        sciMsg(sci, SCI_SETTARGETRANGE, (uintptr_t)span.start, span.end);
        sciMsg(sci, SCI_REPLACETARGET, (uintptr_t)-1, (intptr_t)repl.c_str());
    }
    sciMsg(sci, SCI_ENDUNDOACTION);
    return true;
}

bool replaceRange(Sci_Position start, Sci_Position end, const std::string &textUtf8) {
    NppHandle sci = currentScintilla();
    sciMsg(sci, SCI_BEGINUNDOACTION);
    sciMsg(sci, SCI_SETTARGETRANGE, (uintptr_t)start, end);
    sciMsg(sci, SCI_REPLACETARGET, (uintptr_t)-1, (intptr_t)textUtf8.c_str());
    sciMsg(sci, SCI_ENDUNDOACTION);
    return true;
}

// ── engine ───────────────────────────────────────────────────────────────────

struct PreparedTranslation {
    bool ok = false;
    std::string error;
    std::vector<TextSpan> spans;
    std::vector<std::string> translations;
};

TranslateResult translateTexts(const std::vector<std::string> &texts) {
    TranslateResult result;
    if (texts.empty()) {
        result.error = "There is no text to translate.";
        return result;
    }
    TranslateRequest req;
    const PluginSettings &s = GetSettings();
    req.sourceLang = s.sourceLang;
    req.targetLang = s.targetLang;
    req.texts = texts;
    result = s.provider == TranslateProvider::DeepL ? deeplTranslate(req) : googleTranslate(req);
    if (!result.ok && result.error.empty())
        result.error = "Translation with " + s.providerName() + " failed.";
    return result;
}

PreparedTranslation translateCurrentSelections() {
    PreparedTranslation prepared;
    prepared.spans = getSpansToTranslate();
    if (prepared.spans.empty()) {
        prepared.error = "Select some text (or place the caret on a non-empty line) first.";
        return prepared;
    }
    std::vector<std::string> texts;
    texts.reserve(prepared.spans.size());
    for (const auto &span : prepared.spans) texts.push_back(span.textUtf8);
    TranslateResult result = translateTexts(texts);
    if (!result.ok) {
        prepared.error = result.error;
        return prepared;
    }
    prepared.translations = std::move(result.translations);
    prepared.ok = true;
    return prepared;
}

} // namespace

// ── dialogs ──────────────────────────────────────────────────────────────────

@interface TrPreviewDialog : NSObject <NSTableViewDataSource>
@property(strong) NSPanel *panel;
@property(strong) NSTableView *table;
@property(assign) const std::vector<TextSpan> *spans;
@property(assign) const std::vector<std::string> *translations;
@end
@implementation TrPreviewDialog
- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv {
    return (NSInteger)self.spans->size();
}
- (id)tableView:(NSTableView *)tv objectValueForTableColumn:(NSTableColumn *)col row:(NSInteger)row {
    if ([col.identifier isEqualToString:@"orig"])
        return @((*self.spans)[(size_t)row].textUtf8.c_str());
    return @((*self.translations)[(size_t)row].c_str());
}
- (void)applyClicked:(id)s { [NSApp stopModalWithCode:NSModalResponseOK]; }
- (void)cancelClicked:(id)s { [NSApp stopModalWithCode:NSModalResponseCancel]; }
- (BOOL)run {
    NSPanel *p = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 560, 320)
                                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable
                                              backing:NSBackingStoreBuffered defer:NO];
    p.title = @"Translation Preview";
    self.panel = p;
    NSView *cv = p.contentView;
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(12, 52, 536, 256)];
    scroll.hasVerticalScroller = YES;
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.table = [[NSTableView alloc] initWithFrame:scroll.bounds];
    NSTableColumn *c1 = [[NSTableColumn alloc] initWithIdentifier:@"orig"];
    c1.title = @"Original";
    c1.width = 255;
    [self.table addTableColumn:c1];
    NSTableColumn *c2 = [[NSTableColumn alloc] initWithIdentifier:@"xlat"];
    c2.title = @"Translation";
    c2.width = 255;
    [self.table addTableColumn:c2];
    self.table.dataSource = self;
    scroll.documentView = self.table;
    [cv addSubview:scroll];
    NSButton *apply = [NSButton buttonWithTitle:@"Apply" target:self action:@selector(applyClicked:)];
    apply.frame = NSMakeRect(456, 12, 92, 28);
    apply.keyEquivalent = @"\r";
    apply.autoresizingMask = NSViewMinXMargin;
    [cv addSubview:apply];
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancelClicked:)];
    cancel.frame = NSMakeRect(358, 12, 92, 28);
    cancel.keyEquivalent = @"\033";
    cancel.autoresizingMask = NSViewMinXMargin;
    [cv addSubview:cancel];
    [p center];
    NSModalResponse resp = [NSApp runModalForWindow:p];
    [p orderOut:nil];
    return resp == NSModalResponseOK;
}
@end

@interface TrSettingsDialog : NSObject
@property(strong) NSPanel *panel;
@property(strong) NSPopUpButton *providerPopup, *endpointPopup;
@property(strong) NSTextField *sourceField, *targetField, *keyField, *csvField;
@end
@implementation TrSettingsDialog
- (void)okClicked:(id)s { [NSApp stopModalWithCode:NSModalResponseOK]; }
- (void)cancelClicked:(id)s { [NSApp stopModalWithCode:NSModalResponseCancel]; }
- (void)run {
    PluginSettings &st = GetSettings();
    const CGFloat W = 420, H = 272;
    NSPanel *p = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, W, H)
                                            styleMask:NSWindowStyleMaskTitled
                                              backing:NSBackingStoreBuffered defer:NO];
    p.title = @"NppTranslator Settings";
    self.panel = p;
    NSView *cv = p.contentView;
    auto label = [&](NSString *text, CGFloat y) {
        NSTextField *l = [NSTextField labelWithString:text];
        l.frame = NSMakeRect(16, y, 150, 18);
        [cv addSubview:l];
    };
    label(@"Provider:", H - 40);
    self.providerPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(170, H - 46, 230, 26) pullsDown:NO];
    [self.providerPopup addItemWithTitle:@"Google Free"];
    [self.providerPopup addItemWithTitle:@"DeepL"];
    [self.providerPopup selectItemAtIndex:st.provider == TranslateProvider::DeepL ? 1 : 0];
    [cv addSubview:self.providerPopup];

    label(@"Source language:", H - 76);
    self.sourceField = [[NSTextField alloc] initWithFrame:NSMakeRect(170, H - 80, 230, 24)];
    self.sourceField.stringValue = @(st.sourceLang.c_str());
    self.sourceField.placeholderString = @"auto";
    [cv addSubview:self.sourceField];

    label(@"Target language:", H - 112);
    self.targetField = [[NSTextField alloc] initWithFrame:NSMakeRect(170, H - 116, 230, 24)];
    self.targetField.stringValue = @(st.targetLang.c_str());
    self.targetField.placeholderString = @"it";
    [cv addSubview:self.targetField];

    label(@"DeepL API key:", H - 148);
    self.keyField = [[NSTextField alloc] initWithFrame:NSMakeRect(170, H - 152, 230, 24)];
    self.keyField.stringValue = @(st.deeplApiKey.c_str());
    [cv addSubview:self.keyField];

    label(@"DeepL endpoint:", H - 184);
    self.endpointPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(170, H - 190, 230, 26) pullsDown:NO];
    [self.endpointPopup addItemWithTitle:@"Free (api-free.deepl.com)"];
    [self.endpointPopup addItemWithTitle:@"Pro (api.deepl.com)"];
    [self.endpointPopup selectItemAtIndex:st.deeplEndpoint == DeepLEndpoint::Pro ? 1 : 0];
    [cv addSubview:self.endpointPopup];

    label(@"CSV target column:", H - 220);
    self.csvField = [[NSTextField alloc] initWithFrame:NSMakeRect(170, H - 224, 230, 24)];
    self.csvField.stringValue = @(st.csvColumn.c_str());
    self.csvField.placeholderString = @"number or header name";
    [cv addSubview:self.csvField];

    NSButton *ok = [NSButton buttonWithTitle:@"Save" target:self action:@selector(okClicked:)];
    ok.frame = NSMakeRect(W - 112, 12, 96, 28);
    ok.keyEquivalent = @"\r";
    [cv addSubview:ok];
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancelClicked:)];
    cancel.frame = NSMakeRect(W - 214, 12, 96, 28);
    cancel.keyEquivalent = @"\033";
    [cv addSubview:cancel];

    [p center];
    NSModalResponse resp = [NSApp runModalForWindow:p];
    [p orderOut:nil];
    if (resp != NSModalResponseOK) return;
    st.provider = self.providerPopup.indexOfSelectedItem == 1
                      ? TranslateProvider::DeepL : TranslateProvider::GoogleFree;
    st.sourceLang = trim(self.sourceField.stringValue.UTF8String ?: "auto");
    if (st.sourceLang.empty()) st.sourceLang = "auto";
    st.targetLang = trim(self.targetField.stringValue.UTF8String ?: "it");
    if (st.targetLang.empty()) st.targetLang = "it";
    st.deeplApiKey = trim(self.keyField.stringValue.UTF8String ?: "");
    st.deeplEndpoint = self.endpointPopup.indexOfSelectedItem == 1
                           ? DeepLEndpoint::Pro : DeepLEndpoint::Free;
    st.csvColumn = trim(self.csvField.stringValue.UTF8String ?: "");
    st.save();
}
@end

namespace {

bool showCsvColumnDialog(std::string &spec) {
    NSAlert *a = [[NSAlert alloc] init];
    a.alertStyle = NSAlertStyleInformational;
    a.messageText = @"Translate into CSV column";
    a.informativeText = @"Target column (1-based number, or a header name like 'it'):";
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 220, 24)];
    field.stringValue = @(spec.c_str());
    a.accessoryView = field;
    [a addButtonWithTitle:@"OK"];
    [a addButtonWithTitle:@"Cancel"];
    if ([a runModal] != NSAlertFirstButtonReturn) return false;
    spec = field.stringValue.UTF8String ?: "";
    return true;
}

// ── commands ─────────────────────────────────────────────────────────────────

void translateAndReplace() {
    PreparedTranslation prepared = translateCurrentSelections();
    if (!prepared.ok) { showError(prepared.error); return; }
    if (!replaceSpans(prepared.spans, prepared.translations))
        showError("Could not apply the translation.");
}

void translatePreview() {
    PreparedTranslation prepared = translateCurrentSelections();
    if (!prepared.ok) { showError(prepared.error); return; }
    TrPreviewDialog *dlg = [[TrPreviewDialog alloc] init];
    dlg.spans = &prepared.spans;
    dlg.translations = &prepared.translations;
    if ([dlg run]) {
        if (!replaceSpans(prepared.spans, prepared.translations))
            showError("Could not apply the translation.");
    }
}

void translateIntoColumn() {
    if (nonEmptySelectionCount() > 1) {
        showError("CSV mode works on a single selection (or the caret cell).");
        return;
    }
    NppHandle sci = currentScintilla();
    const Sci_Position selStart = (Sci_Position)sciMsg(sci, SCI_GETSELECTIONSTART);
    const Sci_Position selEnd = (Sci_Position)sciMsg(sci, SCI_GETSELECTIONEND);
    const Sci_Position lineIndex = (Sci_Position)sciMsg(sci, SCI_LINEFROMPOSITION, (uintptr_t)selStart);

    TextSpan line, firstLine;
    if (!lineSpan(lineIndex, line) || !lineSpan(0, firstLine)) {
        showError("There is no text to translate.");
        return;
    }
    PluginSettings &settings = GetSettings();
    const char headerDelim = DetectCsvDelimiter(firstLine.textUtf8);
    const CsvLine headerParsed = ParseCsvLine(firstLine.textUtf8, headerDelim);
    const bool hasHeader = FindLangColumn(headerParsed, settings.targetLang) >= 0 ||
                           FindLangColumn(headerParsed, settings.sourceLang) >= 0 ||
                           FindLangColumn(headerParsed, "en") >= 0;
    const CsvLine *header = hasHeader ? &headerParsed : nullptr;
    if (hasHeader && lineIndex == 0) {
        showError("The caret is on the header row — move it to a data row.");
        return;
    }
    const char delimiter = hasHeader ? headerDelim : DetectCsvDelimiter(line.textUtf8);
    const CsvLine csv = ParseCsvLine(line.textUtf8, delimiter);

    const bool wholeLine = selEnd > selStart && selStart <= line.start && selEnd >= line.end;
    int sourceField = -1;
    if (wholeLine && csv.fields.size() == 1) {
        sourceField = 0;
    } else if (wholeLine) {
        if (header) {
            if (!asciiCaseEq(settings.sourceLang, "auto"))
                sourceField = FindLangColumn(*header, settings.sourceLang);
            else
                sourceField = FindLangColumn(*header, "en");
        }
        if (sourceField < 0) {
            showError("Select a single CSV cell (or one whole line with a known source column).");
            return;
        }
    } else {
        const size_t relStart = selStart >= line.start ? (size_t)(selStart - line.start) : 0;
        const size_t relEnd = (selEnd > line.start) ? (size_t)(selEnd - line.start) : relStart;
        const int startField = FieldAt(csv, relStart);
        const size_t endProbe = relEnd > relStart ? relEnd - 1 : relStart;
        const int endField = FieldAt(csv, endProbe);
        if (startField < 0 || startField != endField) {
            showError("Select a single CSV cell (or one whole line with a known source column).");
            return;
        }
        sourceField = startField;
    }
    if (sourceField < 0 || (size_t)sourceField >= csv.fields.size()) {
        showError("Select a single CSV cell (or one whole line with a known source column).");
        return;
    }
    const std::string sourceText = trim(csv.fields[(size_t)sourceField].text);
    if (sourceText.empty()) {
        showError("The source cell is empty.");
        return;
    }
    int targetField = ResolveCsvColumn(settings.csvColumn, header);
    if (targetField < 0 && header)
        targetField = FindLangColumn(*header, settings.targetLang);
    if (targetField < 0) {
        std::string spec = std::to_string(sourceField + 2);
        if (!showCsvColumnDialog(spec)) return;
        targetField = ResolveCsvColumn(spec, header);
        if (targetField < 0) {
            showError("That is not a valid target column.");
            return;
        }
        settings.csvColumn = trim(spec);
        settings.save();
    }
    if (targetField == sourceField) {
        showError("The target column equals the source column.");
        return;
    }
    const TranslateResult result = translateTexts({sourceText});
    if (!result.ok || result.translations.empty()) {
        showError(result.error.empty() ? "Translation failed." : result.error);
        return;
    }
    const std::string &translated = result.translations[0];
    if ((size_t)targetField < csv.fields.size()) {
        const CsvField &field = csv.fields[(size_t)targetField];
        replaceRange(line.start + (Sci_Position)field.start,
                     line.start + (Sci_Position)field.end,
                     EncodeCsvField(translated, delimiter, field.quoted));
    } else {
        std::string extra;
        for (int i = (int)csv.fields.size(); i < targetField; ++i) extra.push_back(delimiter);
        extra += EncodeCsvField(translated, delimiter, false);
        replaceRange(line.end, line.end, extra);
    }

    // Move the selection to the next row's source cell.
    const Sci_Position next = lineIndex + 1;
    if (next >= (Sci_Position)sciMsg(sci, SCI_GETLINECOUNT)) return;
    TextSpan nextLine;
    if (!lineSpan(next, nextLine)) return;
    const CsvLine nextCsv = ParseCsvLine(nextLine.textUtf8, delimiter);
    if ((size_t)sourceField < nextCsv.fields.size()) {
        const CsvField &field = nextCsv.fields[(size_t)sourceField];
        sciMsg(sci, SCI_SETSEL, (uintptr_t)(nextLine.start + (Sci_Position)field.start),
               nextLine.start + (Sci_Position)field.end);
        return;
    }
    sciMsg(sci, SCI_SETSEL, (uintptr_t)nextLine.start, nextLine.start);
}

void swapLanguages() {
    PluginSettings &s = GetSettings();
    s.swapLanguages();
    s.save();
    showInfo("Languages updated: " + s.sourceLang + " → " + s.targetLang);
}

void openSettings() {
    TrSettingsDialog *dlg = [[TrSettingsDialog alloc] init];
    [dlg run];
}

void openAbout() {
    NSAlert *a = [[NSAlert alloc] init];
    a.alertStyle = NSAlertStyleInformational;
    a.messageText = @"NppTranslator";
    a.informativeText =
        @"Translate the selected text in place (multi-selection aware, one undo "
        @"step), preview before applying, or translate into a CSV column for "
        @"localization tables.\n\n"
        @"Providers: Google Free (no key) and DeepL (API key in Settings).\n\n"
        @"Copyright © 2026 AndyD (GPL-3). macOS port of the Windows plugin.";
    [a runModal];
}

ShortcutKey g_skTranslate{false, false, true, true, 'T'};   // ⌘⇧T
ShortcutKey g_skColumn{false, true, false, true, 'T'};      // ⌘⌥T

void setCommand(size_t i, const char *name, PFUNCPLUGINCMD f, ShortcutKey *sk) {
    strncpy(funcItem[i]._itemName, name, sizeof(funcItem[i]._itemName) - 1);
    funcItem[i]._pFunc = f;
    funcItem[i]._init2Check = false;
    funcItem[i]._pShKey = sk;
}

} // namespace

NPP_EXPORT void setInfo(struct NppData data) {
    nppData = data;
    GetSettings().load();
    setCommand(0, "Translate and Replace", translateAndReplace, &g_skTranslate);
    setCommand(1, "Translate with Preview…", translatePreview, nullptr);
    setCommand(2, "Translate into CSV Column", translateIntoColumn, &g_skColumn);
    setCommand(3, "---", nullptr, nullptr);
    setCommand(4, "Swap Languages", swapLanguages, nullptr);
    setCommand(5, "Settings…", openSettings, nullptr);
    setCommand(6, "About", openAbout, nullptr);
}
NPP_EXPORT const char *getName(void) { return "NppTranslator"; }
NPP_EXPORT struct FuncItem *getFuncsArray(int *count) {
    *count = 7;
    return funcItem;
}
NPP_EXPORT void beNotified(SCNotification *n) { (void)n; }
NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) { return 1; }
