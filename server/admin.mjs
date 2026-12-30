import { createHash, randomBytes, scrypt, timingSafeEqual } from "node:crypto";
import { existsSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { promisify } from "node:util";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

const hash = value => createHash("sha256").update(value).digest("hex");
const random = () => randomBytes(32).toString("base64url");
const derive = (password, salt) => promisify(scrypt)(password, salt, 64,
    { N: 32768, r: 8, p: 3, maxmem: 64 * 1024 * 1024 });
const same = (a, b) => timingSafeEqual(Buffer.from(a, "hex"), Buffer.from(b, "hex"));
const day = 86400000;

export async function initialize(file) {
    const username = randomBytes(9).toString("hex");
    const code = random(), salt = random(), initial = random();
    const password = (await derive(initial, salt)).toString("hex");
    writeFileSync(file, JSON.stringify({ username, salt, password, setup: hash(code), sessions: [] }),
        { mode: 0o600, flag: "wx" });
    return { username, password: initial, code };
}

export function createAdmin({ usage, file, now, readBody, rateLimit, snapshot }) {
    if (!existsSync(file)) return null;
    const staging = process.env.AISTATE_STAGE === "test";
    const prefix = staging ? "/test/admin/" : "/admin/";
    let account = JSON.parse(readFileSync(file, "utf8"));
    // Legacy stores have no username. Require an explicit operator choice on upgrade.
    account.username ??= process.env.AISTATE_ADMIN_USERNAME?.trim();
    if (!account.username) console.error("Legacy admin login disabled. Set AISTATE_ADMIN_USERNAME.");
    const assets = new Map(["index.html", "app.js", "style.css", "robot.png"].map(name =>
        [name, readFileSync(new URL("admin/" + name, import.meta.url))]));
    if (staging) {
        assets.set("index.html", assets.get("index.html").toString().replaceAll("AIState", "AIState · 测试"));
    }
    // Keep contact details out of task snapshots, logs and normal status polling.
    const inbox = file + ".feedback";
    let feedback = existsSync(inbox) ? JSON.parse(readFileSync(inbox, "utf8")) : [];
    function submitFeedback(entry, reply) {
        if (feedback.some(item => item.key === entry.key)) return reply(200, { ok: true });
        if (feedback.length >= 5000) return reply(503, { error: "feedback storage full" });
        const next = [entry, ...feedback];
        writeFileSync(inbox + ".tmp", JSON.stringify(next), { mode: 0o600 });
        renameSync(inbox + ".tmp", inbox);
        feedback = next;
        return reply(201, { ok: true });
    }
    const events = [];
    const record = (type, detail = {}) => {
        events.unshift({ at: now(), type, ...detail });
        if (events.length > 500) events.pop();
    };
    record("service.start");
    function save(next) {
        writeFileSync(file + ".tmp", JSON.stringify(next), { mode: 0o600 });
        renameSync(file + ".tmp", file);
        account = next;
    }
    let busy = false;
    async function handle(req, res, route, ip, reply) {
        res.setHeader("cache-control", "no-store");
        res.setHeader("content-security-policy", "default-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'; object-src 'none'");
        res.setHeader("x-content-type-options", "nosniff");
        res.setHeader("referrer-policy", "no-referrer");
        if (route === "/admin") {
            res.writeHead(302, { location: prefix });
            return res.end();
        }
        const name = route.slice(7) || "index.html";
        if (req.method === "GET" && assets.has(name)) {
            res.setHeader("content-type", { "index.html": "text/html; charset=utf-8", "app.js": "text/javascript; charset=utf-8",
                "style.css": "text/css; charset=utf-8", "robot.png": "image/png" }[name]);
            return res.end(assets.get(name));
        }
        if (!account.username) return reply(503, { error: "管理账户尚未迁移，请联系部署人员" });
        if (!["api/status", "api/login", "api/logout", "api/password"].includes(name)) return reply(404, {});
        const local = !staging && /^(localhost|127\.0\.0\.1)(:\d+)?$/.test(req.headers.host || "");
        const cookie = staging ? "__Secure-AIStateTest" : local ? "aistateLocal" : "__Host-AIStateAdmin";
        function issue(value, age) {
            res.setHeader("set-cookie", cookie + "=" + value + "; HttpOnly; Path=" + (staging ? prefix : "/") + "; SameSite=Strict" +
                (local ? "" : "; Secure") + (age == null ? "" : "; Max-Age=" + age));
        }
        const token = (req.headers.cookie ?? "").split(/;\s*/).find(s => s.startsWith(cookie + "="))?.slice(cookie.length + 1);
        const key = hash(token || "");
        const valid = () => account.sessions.filter(s => s.until > now());
        const signedIn = valid().some(s => s.key === key) && !account.setup;
        if (req.method === "GET" && name === "api/status") {
            if (!signedIn) return reply(401, { setup: !!account.setup });
            const status = { ...snapshot(), username: account.username, events };
            const params = new URL(req.url, "http://relay.invalid").searchParams;
            if (params.has("usage")) return reply(200, { ...status, usage: usage.report() });
            const page = params.get("feedback");
            if (page === null) return reply(200, status);
            if (!/^[1-9]\d{0,3}$/.test(page)) return reply(400, { error: "invalid page" });
            const size = 20, offset = (Number(page) - 1) * size;
            const items = feedback.slice(offset, offset + size).map(({ at, platform, message, contact }) =>
                ({ at, platform, message, contact }));
            return reply(200, { ...status, feedback: { items, page: Number(page), size, total: feedback.length } });
        }
        if (req.method !== "POST" || req.headers["x-aistate"] !== "admin" ||
            req.headers["content-type"] !== "application/json" ||
            (req.headers.origin && req.headers.origin !== (local ? "http://" : "https://") + req.headers.host))
            return reply(403, { error: "请求来源无效" });
        if (name === "api/logout") {
            if (signedIn) save({ ...account, sessions: valid().filter(s => s.key !== key) });
            issue("", 0);
            return reply(200, {});
        }
        if (name !== "api/login" && !(name === "api/password" && signedIn)) return reply(404, {});
        rateLimit("admin:" + ip, 8);
        rateLimit("admin:total", 60);
        const input = await readBody(req);
        if (busy) return reply(429, { error: "请稍后重试" });
        busy = true;
        try {
            const { username, password, code, next, remember } = input;
            if (typeof password !== "string" || password.length > 256 || username !== account.username ||
                (account.setup && (typeof code !== "string" || !same(hash(code), account.setup))) ||
                !same((await derive(password, account.salt)).toString("hex"), account.password)) {
                record("auth.failed");
                return reply(401, { error: "账号、密码或激活码不正确", setup: !!account.setup });
            }
            let base = account;
            const change = !!account.setup || name === "api/password";
            if (change) {
                if (typeof next !== "string" || next.trim().length < 12 || next.length > 256 || next === password)
                    return reply(400, { error: "请使用至少 12 位的新密码" });
                const salt = random();
                base = { username, salt, password: (await derive(next, salt)).toString("hex") };
            }
            const session = random();
            const ttl = remember === true ? 30 * day : 8 * 3600000;
            const sessions = change ? [] : valid().filter(s => s.key !== key).slice(-7);
            sessions.push({ key: hash(session), until: now() + ttl });
            save({ ...base, sessions });
            issue(session, remember === true ? ttl / 1000 : null);
            record(change ? "auth.changed" : "auth.login");
            return reply(200, { ok: true });
        } finally { busy = false; }
    }
    return { handle, record, submitFeedback };
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
    if (process.argv[2] !== "init" || !process.argv[3]) throw new Error("usage: node admin.mjs init <admin-file>");
    if (process.stdout.isTTY) throw new Error("Redirect initial credentials to a private file");
    process.stdout.write(JSON.stringify(await initialize(process.argv[3])) + "\n");
}
