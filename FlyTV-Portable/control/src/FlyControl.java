import com.google.gson.JsonArray;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;

import java.io.*;
import java.net.HttpURLConnection;
import java.net.InetSocketAddress;
import java.net.URL;
import java.net.URLDecoder;
import java.net.URLEncoder;
import java.nio.charset.Charset;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;

/**
 * FlyTV 控制台：点播 / 源管理 二合一入口。
 * 复用软件自带 JRE 17，无第三方依赖（gson 来自 libs）。
 */
public final class FlyControl {

    static final int PORT_BASE = 9988;
    static final int PORT_SPAN = 12;   // 9988 ~ 9999，首选被占用时自动顺延
    static final int ENGINE_PORT = 9978;
    static volatile int consolePort = PORT_BASE;
    static final String RELEASE_PAGE = "https://github.com/LanLanff/FlyTV/releases/latest";
    static final String UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0 Safari/537.36";

    /** 推荐源（来自 qist/tvbox，均为实测可加载的纯 JSON 配置）。
     *  只在用户主动点「添加推荐源」时写入引擎配置列表；写入后就是普通条目，
     *  可随时切换或删除。控制台不自动下载、不本地缓存、不强制接管。 */
    static final String[][] RECOMMENDED = {
        { "qist · jsm（161 站点）", "https://qist.wyfc.qzz.io/jsm.json", "建安采集" },
        { "qist · 0825（135 站点）", "https://qist.wyfc.qzz.io/0825.json", "csp_Bili" },
        { "qist · dianshi（162 站点）", "https://qist.wyfc.qzz.io/dianshi.json", "建安采集" },
        { "qist · 0821（86 站点）", "https://qist.wyfc.qzz.io/0821.json", "百度" },
    };

    static Path installRoot, controlDir, webDir, dataDir, logDir;

    public static void main(String[] args) {
        try {
            installRoot = resolveInstallRoot();
            controlDir = installRoot.resolve("control");
            webDir = installRoot.resolve("web");
            dataDir = controlDir.resolve("data");
            logDir = installRoot.resolve("logs");
            Files.createDirectories(dataDir);
            Files.createDirectories(logDir);

            log("控制台启动，安装目录=" + installRoot);

            // 先探活：只有确认真的是本控制台且在正常响应，才当作「已在运行」。
            // 旧逻辑光看端口被占用就退出，遇到残留进程或其他软件占端口会直接开不出页面。
            int running = findHealthyConsole();
            if (running > 0) {
                log("已有可用控制台在端口 " + running + "，直接打开页面");
                openBrowser("http://127.0.0.1:" + running + "/");
                return;
            }

            HttpServer server = null;
            for (int p = PORT_BASE; p < PORT_BASE + PORT_SPAN; p++) {
                try {
                    server = HttpServer.create(new InetSocketAddress("127.0.0.1", p), 0);
                    consolePort = p;
                    break;
                } catch (Exception busy) {
                    log("端口 " + p + " 不可用，尝试下一个");
                }
            }
            if (server == null) {
                log("启动失败: 9988~9999 均被占用");
                return;
            }
            // 无界线程池：「检测全部源」这类长请求不会把健康检查一起堵死
            server.setExecutor(Executors.newCachedThreadPool());
            server.createContext("/", FlyControl::dispatch);
            server.start();
            log("控制台就绪: http://127.0.0.1:" + consolePort + "/");
            Runtime.getRuntime().addShutdownHook(new Thread(() -> log("控制台进程退出")));

            new Thread(FlyControl::bootEngineAsync, "engine-boot").start();
            openBrowser("http://127.0.0.1:" + consolePort + "/");
        } catch (Throwable t) {
            log("启动失败: " + t);
        }
    }

    // ---------------- 路径与引擎 ----------------

    static Path resolveInstallRoot() {
        String p = System.getProperty("flytv.install");
        if (p != null && !p.isEmpty()) return Paths.get(p).toAbsolutePath().normalize();
        try {
            Path self = Paths.get(FlyControl.class.getProtectionDomain().getCodeSource().getLocation().toURI());
            // .../install/control/flytv-control.jar
            Path ctl = Files.isDirectory(self) ? self : self.getParent();
            Path root = ctl.getParent();
            if (root != null && Files.exists(root.resolve("flytv-engine.jar"))) return root.toAbsolutePath().normalize();
        } catch (Exception ignored) { }
        return Paths.get("").toAbsolutePath().normalize();
    }

    /** 逐个端口探活，必须返回本控制台的专属标记才算数。 */
    static int findHealthyConsole() {
        for (int p = PORT_BASE; p < PORT_BASE + PORT_SPAN; p++) {
            try {
                String s = new String(httpGet("http://127.0.0.1:" + p + "/api/ping", null, 1200).body,
                        StandardCharsets.UTF_8);
                if (s.contains("flytv-control")) return p;
            } catch (Exception ignored) { }
        }
        return 0;
    }

    static boolean engineAlive() {
        return engineAlive(30000);
    }

    static boolean engineAlive(int timeoutMs) {
        try {
            String r = new String(httpGet("http://127.0.0.1:" + ENGINE_PORT + "/api/status", null, timeoutMs).body,
                    StandardCharsets.UTF_8);
            return r != null && r.contains("configUrl");
        } catch (Exception e) {
            return false;
        }
    }

    static void bootEngineAsync() {
        try {
            if (!engineAlive()) {
                startEngine();
                for (int i = 0; i < 60; i++) {
                    if (engineAlive()) break;
                    Thread.sleep(500);
                }
                log("引擎就绪=" + engineAlive());
            }
            ensureUsableConfig();
        } catch (Throwable t) {
            log("引擎启动异常: " + t);
        }
    }

    /** 仅当当前配置加载不出站点时，从用户自己的配置列表里挑一个能用的切过去。
     *  不添加、不下载、不解码、不接管任何源 —— 源全部由用户自己管理。 */
    static void ensureUsableConfig() {
        try {
            JsonObject st = JsonParser.parseString(engineGet("/api/status")).getAsJsonObject();
            String cur = str(st, "configUrl");
            int sites = st.has("siteCount") ? st.get("siteCount").getAsInt() : 0;
            if (sites > 0) {
                log("沿用现有配置: " + cur + "（" + sites + " 站点）");
                return;
            }
            JsonObject settings = JsonParser.parseString(engineGet("/api/settings")).getAsJsonObject();
            JsonArray arr = settings.getAsJsonArray("configs");
            if (arr != null) {
                for (JsonElement e : arr) {
                    String u = str(e.getAsJsonObject(), "url");
                    if (u.isEmpty() || u.equals(cur)) continue;
                    try {
                        String r = postForm("/api/config/select", mapOf("url", u));
                        if (countSites(r) > 0) {
                            log("当前配置无站点，已自动切换到可用配置: " + u);
                            return;
                        }
                    } catch (Exception ignored) { }
                }
            }
            log("配置列表中没有可用源，请在「源管理」自行添加");
        } catch (Exception e) {
            log("配置检查失败: " + e);
        }
    }

    static synchronized void startEngine() throws Exception {
        if (engineAlive()) return;
        Path javaw = installRoot.resolve("jre").resolve("bin").resolve("javaw.exe");
        if (!Files.exists(javaw)) javaw = installRoot.resolve("jre").resolve("bin").resolve("java.exe");
        if (!Files.exists(javaw)) throw new Exception("缺少 jre/bin/javaw.exe");
        Path engineJar = installRoot.resolve("flytv-engine.jar");
        if (!Files.exists(engineJar)) throw new Exception("缺少 flytv-engine.jar");

        List<String> cmd = new ArrayList<>();
        cmd.add(javaw.toString());
        cmd.add("-Dfile.encoding=UTF-8");
        cmd.add("-Dflytv.port=" + ENGINE_PORT);
        cmd.add("-cp");
        cmd.add(installRoot.resolve("libs") + File.separator + "*" + File.pathSeparator + engineJar);
        cmd.add("dev.flytv.engine.Main");

        ProcessBuilder pb = new ProcessBuilder(cmd);
        pb.directory(installRoot.toFile());
        pb.redirectErrorStream(true);
        pb.redirectOutput(ProcessBuilder.Redirect.appendTo(logDir.resolve("engine.log").toFile()));
        Process p = pb.start();
        log("引擎已拉起 pid=" + p.pid());
    }

    static void stopEngine() {
        try {
            String out = exec("netstat -ano -p TCP");
            for (String line : out.split("\n")) {
                String[] f = line.trim().split("\\s+");
                if (f.length >= 5 && f[1].endsWith(":" + ENGINE_PORT) && f[3].equalsIgnoreCase("LISTENING")) {
                    exec("taskkill /PID " + f[4] + " /T /F");
                    log("已结束引擎 pid=" + f[4]);
                    break;
                }
            }
        } catch (Exception e) {
            log("停止引擎失败: " + e);
        }
    }

    static String exec(String command) throws Exception {
        Process p = new ProcessBuilder("cmd", "/c", command).redirectErrorStream(true).start();
        ByteArrayOutputStream bos = new ByteArrayOutputStream();
        try (InputStream in = p.getInputStream()) {
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) > 0) bos.write(buf, 0, n);
        }
        p.waitFor();
        return new String(bos.toByteArray(), StandardCharsets.UTF_8);
    }

    // ---------------- 源管理辅助 ----------------

    /** 推荐清单（含是否已在引擎配置列表中）。只读，不自动添加。 */
    static String listRecommended() {
        JsonObject res = new JsonObject();
        JsonArray out = new JsonArray();
        java.util.Set<String> existing = new java.util.HashSet<>();
        try {
            JsonObject settings = JsonParser.parseString(engineGet("/api/settings")).getAsJsonObject();
            JsonArray arr = settings.getAsJsonArray("configs");
            if (arr != null) for (JsonElement e : arr) existing.add(str(e.getAsJsonObject(), "url"));
        } catch (Exception ignored) { }
        for (String[] r : RECOMMENDED) {
            JsonObject o = new JsonObject();
            o.addProperty("name", r[0]);
            o.addProperty("url", r[1]);
            o.addProperty("added", existing.contains(r[1]));
            out.add(o);
        }
        res.add("items", out);
        return res.toString();
    }

    /** 用户主动点击时，把推荐源作为普通条目写入引擎配置列表；不自动切换正在用的源。 */
    static String addRecommended(String onlyUrl) {
        JsonObject res = new JsonObject();
        int added = 0;
        for (String[] r : RECOMMENDED) {
            if (!onlyUrl.isEmpty() && !onlyUrl.equals(r[1])) continue;
            try {
                postForm("/api/config/add", mapOf("url", r[1], "name", r[0]));
                added++;
            } catch (Exception e) {
                log("添加推荐源失败 " + r[1] + ": " + e);
            }
        }
        res.addProperty("ok", true);
        res.addProperty("added", added);
        return res.toString();
    }

    /** 逐个试切配置以检测可用性，结束后恢复用户原本选中的源。 */
    static String checkConfigs() {
        JsonObject res = new JsonObject();
        JsonArray out = new JsonArray();
        String cur = "";
        try {
            JsonObject settings = JsonParser.parseString(engineGet("/api/settings")).getAsJsonObject();
            cur = str(settings, "configUrl");
            JsonArray arr = settings.getAsJsonArray("configs");
            if (arr != null) {
                for (JsonElement e : arr) {
                    String u = str(e.getAsJsonObject(), "url");
                    if (u.isEmpty()) continue;
                    JsonObject one = new JsonObject();
                    one.addProperty("url", u);
                    try {
                        String r = postForm("/api/config/select", mapOf("url", u));
                        int n = countSites(r);
                        one.addProperty("ok", n > 0);
                        one.addProperty("siteCount", n);
                    } catch (Exception ex) {
                        one.addProperty("ok", false);
                        one.addProperty("error", String.valueOf(ex.getMessage()));
                    }
                    out.add(one);
                }
            }
            if (!cur.isEmpty()) {
                try { postForm("/api/config/select", mapOf("url", cur)); } catch (Exception ignored) { }
            }
        } catch (Exception e) {
            res.addProperty("error", String.valueOf(e.getMessage()));
        }
        res.add("results", out);
        res.addProperty("restored", cur);
        return res.toString();
    }

    // ---------------- PC 可用源（实时筛选，不是内置源） ----------------

    /** 从用户当前在线配置里实测筛出「PC 上能直接播」的采集站。
     *  只保留能出 m3u8/mp4 直链的：优酷/爱奇艺网页链接需要第三方解析，PC 上基本打不开。
     *  结果写成本地 json，作为普通条目加入配置列表，可随时切回或删除；不自动执行。 */
    static String pcFilter(String srcUrl) {
        JsonObject res = new JsonObject();
        JsonArray kept = new JsonArray(), dropped = new JsonArray();
        try {
            if (srcUrl.isEmpty()) {
                JsonObject st = JsonParser.parseString(engineGet("/api/status")).getAsJsonObject();
                srcUrl = str(st, "configUrl");
            }
            String text = decodeText(httpGet(srcUrl, null, 20000).body);
            JsonObject cfg = JsonParser.parseString(text).getAsJsonObject();
            JsonArray sites = cfg.getAsJsonArray("sites");
            if (sites == null) throw new Exception("配置里没有 sites");

            List<JsonObject> candidates = new ArrayList<>();
            java.util.concurrent.ExecutorService pool = Executors.newFixedThreadPool(6);
            List<Future<JsonObject>> futures = new ArrayList<>();
            for (JsonElement e : sites) {
                JsonObject s = e.getAsJsonObject();
                int t = s.has("type") ? s.get("type").getAsInt() : 3;
                if (t == 0 || t == 1) {
                    candidates.add(s);
                    final JsonObject one = s;
                    futures.add(pool.submit(() -> probeSite(one)));
                }
            }
            List<JsonObject> good = new ArrayList<>();
            for (int i = 0; i < futures.size(); i++) {
                JsonObject r;
                try { r = futures.get(i).get(); } catch (Exception ex) { continue; }
                if (r.get("ok").getAsBoolean()) { kept.add(r); good.add(candidates.get(i)); }
                else dropped.add(r);
            }
            pool.shutdownNow();

            res.addProperty("source", srcUrl);
            res.addProperty("checked", candidates.size());
            res.add("kept", kept);
            res.add("dropped", dropped);
            if (good.isEmpty()) {
                res.addProperty("ok", false);
                res.addProperty("error", "没有找到能出直链线路的采集站");
                return res.toString();
            }

            Path f = webDir.resolve("pc-sites.json");
            Files.write(f, miniJson(good).getBytes(StandardCharsets.UTF_8));
            String localUrl = "http://127.0.0.1:" + ENGINE_PORT + "/web/pc-sites.json";

            boolean exists = false;
            try {
                JsonObject settings = JsonParser.parseString(engineGet("/api/settings")).getAsJsonObject();
                JsonArray cs = settings.getAsJsonArray("configs");
                if (cs != null) for (JsonElement e : cs)
                    if (localUrl.equals(str(e.getAsJsonObject(), "url"))) exists = true;
            } catch (Exception ignored) { }
            if (!exists) postForm("/api/config/add", mapOf("url", localUrl, "name", "PC 可用源（实测直连）"));
            postForm("/api/config/select", mapOf("url", localUrl));
            waitSites(good.size());

            // 引擎侧复核：直连探测能返回不代表引擎读得出（请求参数/分类差异），
            // 再用引擎自己的首页接口确认一次，避免把「看起来可用」的站点混进来。
            List<JsonObject> verified = new ArrayList<>();
            JsonArray finalKept = new JsonArray();
            for (int i = 0; i < good.size(); i++) {
                JsonObject s = good.get(i);
                boolean alive = false;
                try {
                    String h = new String(httpGet("http://127.0.0.1:" + ENGINE_PORT
                            + "/api/home?site=" + enc(str(s, "key")), null, 12000).body,
                            StandardCharsets.UTF_8);
                    JsonObject ho = JsonParser.parseString(h).getAsJsonObject();
                    JsonArray hl = ho.getAsJsonArray("list");
                    alive = hl != null && hl.size() > 0;
                } catch (Exception ignored) { }
                if (alive) { verified.add(s); finalKept.add(kept.get(i)); }
                else {
                    JsonObject bad = new JsonObject();
                    bad.addProperty("key", str(s, "key"));
                    bad.addProperty("name", str(s, "name"));
                    bad.addProperty("ok", false);
                    bad.addProperty("reason", "引擎首页读不出数据");
                    dropped.add(bad);
                }
            }
            res.add("kept", finalKept);
            res.add("dropped", dropped);
            if (verified.isEmpty()) {
                res.addProperty("ok", false);
                res.addProperty("error", "直连探测通过，但引擎首页都读不出数据");
                return res.toString();
            }
            if (verified.size() != good.size()) {
                Files.write(f, miniJson(verified).getBytes(StandardCharsets.UTF_8));
                postForm("/api/config/select", mapOf("url", localUrl));
            }

            res.addProperty("ok", true);
            res.addProperty("url", localUrl);
            res.addProperty("file", f.toString());
            res.addProperty("switched", true);
            log("PC 可用源生成: 保留 " + verified.size() + "/" + candidates.size() + " 个采集站 -> " + f);
        } catch (Exception e) {
            res.addProperty("ok", false);
            res.addProperty("error", String.valueOf(e.getMessage()));
            log("PC 可用源生成失败: " + e);
        }
        return res.toString();
    }

    static String miniJson(List<JsonObject> sites) {
        JsonObject o = new JsonObject();
        JsonArray a = new JsonArray();
        for (JsonObject s : sites) a.add(s);
        o.add("sites", a);
        return o.toString();
    }

    static void waitSites(int expected) {
        for (int i = 0; i < 15; i++) {
            try {
                JsonObject st = JsonParser.parseString(engineGet("/api/status")).getAsJsonObject();
                if (st.has("siteCount") && st.get("siteCount").getAsInt() == expected) return;
            } catch (Exception ignored) { }
            try { Thread.sleep(300); } catch (Exception ignored) { }
        }
    }

    static JsonObject probeSite(JsonObject s) {
        JsonObject r = new JsonObject();
        r.addProperty("key", str(s, "key"));
        r.addProperty("name", str(s, "name"));
        r.addProperty("ok", false);
        String api = str(s, "api");
        int type = s.has("type") ? s.get("type").getAsInt() : 1;
        String reason;
        try {
            String listUrl = withParam(withParam(api, "ac", type == 0 ? "videolist" : "list"), "pg", "1");
            String body = decodeText(httpGet(listUrl, null, 8000).body);
            String id = firstVodId(body);
            if (id.isEmpty()) reason = "列表打不开或无数据";
            else {
                String dUrl = withParam(withParam(api, "ac", type == 0 ? "videolist" : "detail"), "ids", id);
                String detail = decodeText(httpGet(dUrl, null, 8000).body);
                if (detail.contains(".m3u8") || detail.contains(".mp4")) {
                    r.addProperty("ok", true);
                    reason = "有 m3u8/mp4 直链线路";
                } else if (detail.contains("vod_play_url") || detail.contains("<dl>")) {
                    reason = "只有网页/需解析线路";
                } else {
                    reason = "详情没有播放地址";
                }
            }
        } catch (Exception e) {
            reason = String.valueOf(e.getMessage());
            if (reason.length() > 60) reason = reason.substring(0, 60);
        }
        r.addProperty("reason", reason);
        return r;
    }

    static String withParam(String url, String key, String val) {
        String[] parts = url.split("\\?", 2);
        Map<String, String> m = new LinkedHashMap<>();
        if (parts.length > 1) parseInto(parts[1], m);
        m.put(key, val);
        StringBuilder sb = new StringBuilder(parts[0]);
        boolean first = true;
        for (Map.Entry<String, String> e : m.entrySet()) {
            sb.append(first ? '?' : '&').append(e.getKey()).append('=').append(enc(e.getValue()));
            first = false;
        }
        return sb.toString();
    }

    static String firstVodId(String text) {
        java.util.regex.Matcher m = java.util.regex.Pattern
                .compile("\"vod_id\"\\s*:\\s*\"?(\\d+)").matcher(text);
        if (m.find()) return m.group(1);
        m = java.util.regex.Pattern.compile("<id>\\s*(\\d+)\\s*</id>").matcher(text);
        return m.find() ? m.group(1) : "";
    }

    static int countSites(String settingsJson) {
        try {
            JsonObject o = JsonParser.parseString(settingsJson).getAsJsonObject();
            if (o.has("siteCount")) return o.get("siteCount").getAsInt();
        } catch (Exception ignored) { }
        try {
            String s = engineGet("/api/status");
            JsonObject o = JsonParser.parseString(s).getAsJsonObject();
            return o.has("siteCount") ? o.get("siteCount").getAsInt() : 0;
        } catch (Exception ignored) { }
        return 0;
    }

    // ---------------- HTTP 工具 ----------------

    static final javax.net.ssl.SSLSocketFactory TRUST_ALL;
    static {
        javax.net.ssl.SSLSocketFactory f;
        try {
            javax.net.ssl.SSLContext ctx = javax.net.ssl.SSLContext.getInstance("TLS");
            ctx.init(null, new javax.net.ssl.TrustManager[]{ new javax.net.ssl.X509TrustManager() {
                public void checkClientTrusted(java.security.cert.X509Certificate[] c, String a) { }
                public void checkServerTrusted(java.security.cert.X509Certificate[] c, String a) { }
                public java.security.cert.X509Certificate[] getAcceptedIssuers() { return new java.security.cert.X509Certificate[0]; }
            } }, new java.security.SecureRandom());
            f = ctx.getSocketFactory();
        } catch (Exception e) {
            f = null;
        }
        TRUST_ALL = f;
    }

    /** 不少 IPTV 源站证书链不完整，Java 会报 PKIX；播放器普遍不校验，这里同样放宽以免整条流打不开。 */
    static void relaxTls(HttpURLConnection c) {
        if (TRUST_ALL != null && c instanceof javax.net.ssl.HttpsURLConnection) {
            javax.net.ssl.HttpsURLConnection h = (javax.net.ssl.HttpsURLConnection) c;
            h.setSSLSocketFactory(TRUST_ALL);
            h.setHostnameVerifier((host, session) -> true);
        }
    }

    static class Resp {
        int code;
        String type;
        byte[] body;
    }

    static Resp httpGet(String url, Map<String, String> headers, int timeoutMs) throws IOException {
        HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
        c.setInstanceFollowRedirects(true);
        relaxTls(c);
        c.setConnectTimeout(Math.min(timeoutMs, 15000));
        c.setReadTimeout(timeoutMs);
        c.setRequestProperty("User-Agent", UA);
        if (headers != null) for (Map.Entry<String, String> e : headers.entrySet()) c.setRequestProperty(e.getKey(), e.getValue());
        Resp r = new Resp();
        r.code = c.getResponseCode();
        r.type = c.getContentType();
        InputStream in = r.code >= 400 ? c.getErrorStream() : c.getInputStream();
        ByteArrayOutputStream bos = new ByteArrayOutputStream();
        if (in != null) {
            byte[] buf = new byte[65536];
            int n;
            while ((n = in.read(buf)) > 0) bos.write(buf, 0, n);
            in.close();
        }
        r.body = bos.toByteArray();
        c.disconnect();
        if (r.code >= 400) throw new IOException("HTTP " + r.code + " for " + url);
        return r;
    }

    static String decodeText(byte[] raw) {
        String utf8 = new String(raw, StandardCharsets.UTF_8);
        if (utf8.indexOf('\uFFFD') < 0) return utf8;
        try {
            return new String(raw, Charset.forName("GBK"));
        } catch (Exception e) {
            return utf8;
        }
    }

    static String engineGet(String path) throws IOException {
        return new String(httpGet("http://127.0.0.1:" + ENGINE_PORT + path, null, 30000).body, StandardCharsets.UTF_8);
    }

    static String postForm(String path, Map<String, String> form) throws IOException {
        StringBuilder sb = new StringBuilder();
        for (Map.Entry<String, String> kv : form.entrySet()) {
            if (sb.length() > 0) sb.append('&');
            sb.append(enc(kv.getKey())).append('=').append(enc(kv.getValue()));
        }
        String body = sb.toString();
        try {
            return new String(httpPostForm("http://127.0.0.1:" + ENGINE_PORT + path, body, 60000), StandardCharsets.UTF_8);
        } catch (IOException first) {
            // 引擎可能尚未就绪，等一会儿重试一次
            try { Thread.sleep(1500); } catch (InterruptedException ignored) { }
            return new String(httpPostForm("http://127.0.0.1:" + ENGINE_PORT + path, body, 60000), StandardCharsets.UTF_8);
        }
    }

    static byte[] httpPostForm(String url, String body, int timeoutMs) throws IOException {
        HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
        c.setRequestMethod("POST");
        c.setDoOutput(true);
        c.setConnectTimeout(8000);
        c.setReadTimeout(timeoutMs);
        c.setRequestProperty("Content-Type", "application/x-www-form-urlencoded; charset=UTF-8");
        try (OutputStream os = c.getOutputStream()) { os.write(body.getBytes(StandardCharsets.UTF_8)); }
        int code = c.getResponseCode();
        InputStream in = code >= 400 ? c.getErrorStream() : c.getInputStream();
        ByteArrayOutputStream bos = new ByteArrayOutputStream();
        if (in != null) {
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) > 0) bos.write(buf, 0, n);
            in.close();
        }
        c.disconnect();
        if (code >= 400) throw new IOException("engine HTTP " + code);
        return bos.toByteArray();
    }

    static void openBrowser(String url) {
        try {
            if (java.awt.Desktop.isDesktopSupported()) {
                java.awt.Desktop.getDesktop().browse(new java.net.URI(url));
                return;
            }
        } catch (Throwable ignored) { }
        try {
            new ProcessBuilder("rundll32", "url.dll,FileProtocolHandler", url).start();
        } catch (Exception e) {
            log("打开浏览器失败: " + e);
        }
    }

    static void log(String s) {
        String line = new java.text.SimpleDateFormat("yyyy-MM-dd HH:mm:ss").format(new Date()) + " " + s;
        System.out.println(line);
        try {
            if (logDir != null) {
                Files.createDirectories(logDir);
                Path f = logDir.resolve("control.log");
                if (Files.exists(f) && Files.size(f) > 2L * 1024 * 1024) {
                    Files.move(f, logDir.resolve("control.old.log"), java.nio.file.StandardCopyOption.REPLACE_EXISTING);
                }
                Files.write(f, (line + "\n").getBytes(StandardCharsets.UTF_8),
                        StandardOpenOption.CREATE, StandardOpenOption.APPEND);
            }
        } catch (Exception ignored) { }
    }

    // ---------------- 路由 ----------------

    static void dispatch(HttpExchange ex) {
        try {
            String path = ex.getRequestURI().getPath();
            if (path.equals("/") || path.equals("/index.html")) { serveFile(ex, controlDir.resolve("web").resolve("index.html")); return; }
            if (path.equals("/app.js")) { serveFile(ex, controlDir.resolve("web").resolve("app.js")); return; }
            if (path.equals("/style.css")) { serveFile(ex, controlDir.resolve("web").resolve("style.css")); return; }
            if (path.equals("/favicon.ico")) { serveFile(ex, installRoot.resolve("web").resolve("FlyTV.ico")); return; }

            if (path.equals("/api/ping")) {
                JsonObject o = new JsonObject();
                o.addProperty("app", "flytv-control");
                o.addProperty("port", consolePort);
                o.addProperty("version", "1.1");
                sendJson(ex, o.toString());
                return;
            }
            if (path.equals("/api/health")) { sendJson(ex, health()); return; }
            if (path.equals("/api/vod/configs")) { sendJson(ex, vodConfigs()); return; }
            if (path.equals("/api/vod/add") || path.equals("/api/vod/select") || path.equals("/api/vod/delete")) {
                Map<String, String> p = query(ex);
                Map<String, String> form = new LinkedHashMap<>();
                form.put("url", p.getOrDefault("url", ""));
                if (p.containsKey("name")) form.put("name", p.get("name"));
                String api = path.equals("/api/vod/add") ? "/api/config/add" : path.equals("/api/vod/select") ? "/api/config/select" : "/api/config/delete";
                String r = postForm(api, form);
                sendJson(ex, r);
                return;
            }
            if (path.equals("/api/vod/recommended")) { sendJson(ex, listRecommended()); return; }
            if (path.equals("/api/vod/recommended/add")) {
                sendJson(ex, addRecommended(query(ex).getOrDefault("url", "")));
                return;
            }
            if (path.equals("/api/vod/check")) { sendJson(ex, checkConfigs()); return; }
            if (path.equals("/api/vod/pc-filter")) {
                sendJson(ex, pcFilter(query(ex).getOrDefault("url", "")));
                return;
            }

            if (path.equals("/api/engine/restart")) {
                stopEngine();
                Thread.sleep(800);
                startEngine();
                JsonObject o = new JsonObject();
                o.addProperty("ok", true);
                sendJson(ex, o.toString());
                return;
            }
            if (path.equals("/api/engine/stop")) {
                stopEngine();
                JsonObject o = new JsonObject();
                o.addProperty("ok", true);
                sendJson(ex, o.toString());
                return;
            }
            if (path.equals("/api/about")) { sendJson(ex, about().toString()); return; }
            sendText(ex, 404, "not found");
        } catch (Exception e) {
            try { sendText(ex, 500, "error: " + e.getMessage()); } catch (Exception ignored) { }
        } finally {
            ex.close();
        }
    }

    static String health() {
        JsonObject o = new JsonObject();
        // 健康检查走快速路径：引擎忙时绝不拖住 30 秒，否则前端会误判成「控制台连接异常」
        boolean alive = engineAlive(2500);
        o.addProperty("app", "flytv-control");
        o.addProperty("engine", alive);
        o.addProperty("enginePort", ENGINE_PORT);
        o.addProperty("consolePort", consolePort);
        if (alive) {
            try {
                String s = new String(httpGet("http://127.0.0.1:" + ENGINE_PORT + "/api/status", null, 2500).body,
                        StandardCharsets.UTF_8);
                JsonObject st = JsonParser.parseString(s).getAsJsonObject();
                o.addProperty("siteCount", st.has("siteCount") ? st.get("siteCount").getAsInt() : 0);
                String cfg = st.has("configUrl") ? st.get("configUrl").getAsString() : "";
                o.addProperty("configUrl", cfg);
                // 推荐源带一个实测能出内容的起始站点，避免原版前端硬编码选中空的「玩偶」
                for (String[] r : RECOMMENDED) {
                    if (r[1].equals(cfg)) { o.addProperty("entrySite", r[2]); break; }
                }
                if (!o.has("entrySite") && cfg.endsWith("/web/pc-sites.json")) {
                    try {
                        Path pc = webDir.resolve("pc-sites.json");
                        if (Files.exists(pc)) {
                            JsonObject m = JsonParser.parseString(
                                    new String(Files.readAllBytes(pc), StandardCharsets.UTF_8)).getAsJsonObject();
                            JsonArray a = m.getAsJsonArray("sites");
                            if (a != null && a.size() > 0)
                                o.addProperty("entrySite", str(a.get(0).getAsJsonObject(), "key"));
                        }
                    } catch (Exception ignored) { }
                }
            } catch (Exception ignored) { }
        }
        return o.toString();
    }

    static String vodConfigs() {
        try {
            String s = engineGet("/api/settings");
            JsonObject o = JsonParser.parseString(s).getAsJsonObject();
            JsonObject res = new JsonObject();
            res.add("configs", o.has("configs") ? o.get("configs") : new JsonArray());
            res.addProperty("configUrl", o.has("configUrl") ? o.get("configUrl").getAsString() : "");
            res.addProperty("siteCount", o.has("siteCount") ? o.get("siteCount").getAsInt() : 0);
            return res.toString();
        } catch (Exception e) {
            JsonObject res = new JsonObject();
            res.addProperty("error", "引擎未就绪: " + e.getMessage());
            res.add("configs", new JsonArray());
            return res.toString();
        }
    }

    static JsonObject about() {
        JsonObject o = new JsonObject();
        o.addProperty("engineVersion", engineVersion());
        o.addProperty("consoleVersion", "1.1");
        o.addProperty("installRoot", installRoot.toString());
        o.addProperty("releasePage", RELEASE_PAGE);
        o.addProperty("dataDir", System.getenv("LOCALAPPDATA") + "\\TVBox for Windows");
        o.addProperty("guide", "自动更新走作者自建 HTTP 通道，建议手动从 GitHub Release 更新");
        return o;
    }

    static String engineVersion() {
        try {
            String s = engineGet("/api/update/status");
            JsonObject o = JsonParser.parseString(s).getAsJsonObject();
            return o.has("version") ? o.get("version").getAsString() : "";
        } catch (Exception e) {
            return "";
        }
    }

    static void serveFile(HttpExchange ex, Path f) throws IOException {
        if (!Files.exists(f)) { sendText(ex, 404, "not found"); return; }
        byte[] b = Files.readAllBytes(f);
        String n = f.getFileName().toString().toLowerCase();
        String ct = n.endsWith(".html") ? "text/html; charset=utf-8"
                : n.endsWith(".js") ? "application/javascript; charset=utf-8"
                : n.endsWith(".css") ? "text/css; charset=utf-8"
                : n.endsWith(".ico") ? "image/x-icon" : "application/octet-stream";
        ex.getResponseHeaders().set("Content-Type", ct);
        ex.getResponseHeaders().set("Cache-Control", "no-cache");
        ex.sendResponseHeaders(200, b.length);
        try (OutputStream os = ex.getResponseBody()) { os.write(b); }
    }

    static void sendJson(HttpExchange ex, String body) throws IOException {
        byte[] b = body.getBytes(StandardCharsets.UTF_8);
        ex.getResponseHeaders().set("Content-Type", "application/json; charset=utf-8");
        ex.getResponseHeaders().set("Access-Control-Allow-Origin", "*");
        ex.sendResponseHeaders(200, b.length);
        try (OutputStream os = ex.getResponseBody()) { os.write(b); }
    }

    static void sendText(HttpExchange ex, int code, String body) throws IOException {
        byte[] b = body.getBytes(StandardCharsets.UTF_8);
        ex.getResponseHeaders().set("Content-Type", "text/plain; charset=utf-8");
        ex.sendResponseHeaders(code, b.length);
        try (OutputStream os = ex.getResponseBody()) { os.write(b); }
    }

    static Map<String, String> query(HttpExchange ex) {
        Map<String, String> map = new LinkedHashMap<>();
        String q = ex.getRequestURI().getRawQuery();
        if (q != null) parseInto(q, map);
        try {
            if ("POST".equalsIgnoreCase(ex.getRequestMethod())) {
                String ct = ex.getRequestHeaders().getFirst("Content-Type");
                ByteArrayOutputStream bos = new ByteArrayOutputStream();
                try (InputStream in = ex.getRequestBody()) {
                    byte[] buf = new byte[8192];
                    int n;
                    while ((n = in.read(buf)) > 0) bos.write(buf, 0, n);
                }
                String body = new String(bos.toByteArray(), StandardCharsets.UTF_8);
                if (ct != null && ct.contains("json")) {
                    JsonObject o = JsonParser.parseString(body).getAsJsonObject();
                    for (Map.Entry<String, JsonElement> e : o.entrySet()) map.put(e.getKey(), e.getValue().getAsString());
                } else {
                    parseInto(body, map);
                }
            }
        } catch (Exception ignored) { }
        return map;
    }

    static void parseInto(String text, Map<String, String> map) {
        for (String pair : text.split("&")) {
            if (pair.isEmpty()) continue;
            int eq = pair.indexOf('=');
            try {
                String k = eq > 0 ? URLDecoder.decode(pair.substring(0, eq), "UTF-8") : pair;
                String v = eq > 0 ? URLDecoder.decode(pair.substring(eq + 1), "UTF-8") : "";
                if (!k.isEmpty()) map.put(k, v);
            } catch (Exception ignored) { }
        }
    }

    static String enc(String s) {
        try { return URLEncoder.encode(s, "UTF-8"); } catch (Exception e) { return s; }
    }

    static String str(JsonObject o, String k) {
        try { return o.has(k) && !o.get(k).isJsonNull() ? o.get(k).getAsString() : ""; } catch (Exception e) { return ""; }
    }

    static Map<String, String> mapOf(String... kv) {
        Map<String, String> m = new LinkedHashMap<>();
        for (int i = 0; i + 1 < kv.length; i += 2) m.put(kv[i], kv[i + 1]);
        return m;
    }
}
