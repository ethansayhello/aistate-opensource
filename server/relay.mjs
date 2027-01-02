import { certificateReport } from "./certificates.mjs";
import { createHash, randomBytes, timingSafeEqual } from "node:crypto";
import { mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { WebSocket, WebSocketServer } from "ws";

import { createUsage } from "./usage.mjs";
import { createAdmin } from "./admin.mjs";
import { createAPNs } from "./apns.mjs";

const TOKEN_GRACE = 2 * 60_000;
const PAIR_TTL = 5 * 60_000;
const MESSAGE_TTL = 24 * 60 * 60_000;
const REUSE_WINDOW = 5 * 60_000;
const START_RETRY = 90_000;
const ACTIVITY_LIFETIME = (7 * 60 + 50) * 60_000;
const DEVICE_TTL = 90 * MESSAGE_TTL;
const MAX_BODY = 256 * 1024;
const MAX_DEVICES = 20_000;
const matchesToken = (expected, token) => timingSafeEqual(Buffer.from(expected, "hex"), Buffer.from(digest(token), "hex"));
const id = () => randomBytes(18).toString("base64url");
const digest = value => createHash("sha256").update(value).digest("hex");
const phases = new Set(["running", "awaiting_approval", "waiting_reply", "error", "stale", "completed", "idle"]);
const noticeTools = new Map(["Codex", "WorkBuddy", "CodeBuddy"].map(name => [name.toLowerCase(), name]));
const notices = new Set(["approval", "resolved", "reply_resolved", "completed", "error", "waiting_reply", "stale"]);
const validId = value => typeof value === "string" && /^[a-zA-Z0-9_-]{12,64}$/.test(value);
const validCiphertext = (value, max) =>
    typeof value === "string" && value.length >= 40 && value.length <= max && /^[a-zA-Z0-9+/]+={0,2}$/.test(value);
const statusError = (status, message) => Object.assign(new Error(message), { status });

async function readBody(request, limit = MAX_BODY) {
    if (Number(request.headers["content-length"]) > limit) throw statusError(413, "body too large");
    let size = 0;
    const chunks = [];
    for await (const chunk of request) {
        size += chunk.length;
        if (size > limit) throw statusError(413, "body too large");
        chunks.push(chunk);
    }
    try {
        const value = JSON.parse(Buffer.concat(chunks));
        if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error();
        return value;
    } catch {
        throw statusError(400, "invalid JSON object");
    }
}

function sanitizedActivity(input) {
    if (!input || !phases.has(input.phase) || !validId(input.focus)) return null;
    const { phase, focus, running, approvals, started, calls, detail } = input;
    const finished = input.finished ?? null;
    if (![running, approvals, calls].every(n => Number.isSafeInteger(n) && n >= 0 && n <= 1_000_000)) return null;
    if (started !== null && (!Number.isSafeInteger(started) || started < 0 || started > Date.now() + 300_000)) return null;
    if (finished !== null && (!Number.isSafeInteger(finished) || finished < 0 || finished > Date.now() + 300_000)) return null;
    if (detail !== null && !validCiphertext(detail, 1200)) return null;
    return { phase, focus, running, approvals, started, calls, detail, finished };
}

export function createRelay({ file, apns = null, now = Date.now, trustProxy = false, logSnapshots = false }) {
    mkdirSync(dirname(file), { recursive: true, mode: 0o700 });
    let state = { devices: {}, invitations: {}, pairs: {}, deliveries: {} };
    try {
        state = JSON.parse(readFileSync(file, "utf8"));
    } catch (error) {
        if (error.code !== "ENOENT") throw error;
    }
    function save() {
        // A single relay process owns this file. Every transaction replaces it atomically.
        const temporary = `${file}.tmp`;
        writeFileSync(temporary, JSON.stringify(state), { mode: 0o600 });
        renameSync(temporary, file);
    }

    const limits = new Map();
    const listeners = new Map();
    const sockets = new Map();
    const stream = new WebSocketServer({ noServer: true, maxPayload: 1024, perMessageDeflate: false });
    const uploads = new WebSocketServer({ noServer: true, maxPayload: MAX_BODY, perMessageDeflate: false });
    let sending = false;
    let flushRequested = false;
    function rateLimit(key, limit) {
        let window = limits.get(key);
        if (!window || window.until < now()) {
            window = { until: now() + 60_000, used: 0 };
            limits.set(key, window);
        }
        if (++window.used > limit) throw statusError(429, "rate limit");
    }
    const sinceStart = now();
    function adminSnapshot() {
        const stamp = now();
        const pairs = Object.values(state.pairs);
        const alias = id => digest(id).slice(0, 8).toUpperCase();
        const bound = new Set(pairs.flatMap(p => [p.desktop, p.phone]));
        const devices = [];
        const tools = [];
        for (const [id, device] of Object.entries(state.devices)) {
            if (!bound.has(id) && !(device.platform === "watch" && bound.has(device.owner))) continue;
            const online = sockets.get(id)?.socket.readyState === WebSocket.OPEN;
            const last = device.snapshot?.expires > stamp ? device.snapshot : null;
            const links = device.owner ? [device.owner] : pairs.filter(p => p.desktop === id || p.phone === id)
                .map(p => p.desktop === id ? p.phone : p.desktop);
            devices.push({ id: alias(id), platform: device.platform, online, seen: device.seen,
                links: links.map(alias), push: !!device.push?.alert, phase: last?.phase, running: last?.running });
            for (const tool of last?.tools ?? []) tools.push({ ...tool, mac: alias(id), online });
        }
        return { certificates: certificateReport(process.env.AISTATE_CERT_STATUS, stamp), time: stamp, started: sinceStart, memory: process.memoryUsage().rss, version: process.version,
            apns: !!apns, queue: Object.keys(state.deliveries).length, pairs: pairs.length, tools, devices };
    }
    const usage = createUsage(file + ".usage", now, state);
    if (Object.values(state.pairs).some(p => !state.devices[p.desktop]?.usageID || !state.devices[p.phone]?.usageID)) {
        for (const p of Object.values(state.pairs)) usage.pair(p, true);
        save();
        usage.flush();
    }
    const admin = createAdmin({ usage, file: file + ".admin", now, readBody, rateLimit, snapshot: adminSnapshot });

    // Keep titles in memory only. Neither the relay data file nor APNs receives them.
    const desktopTasks = new WeakMap();
    const pairTasks = new WeakMap();
    const deliveryTasks = new WeakMap();
    function readTasks(tasks) {
        const result = new Map();
        if (!Array.isArray(tasks)) return result;
        for (const task of tasks.slice(0, 40)) {
            if (!validId(task?.focus) || !["codex", "codebuddy", "workbuddy"].includes(task.tool) ||
                !phases.has(task.phase) || typeof task.title !== "string") continue;
            const title = Array.from(task.title.replace(/[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]/g, " ").trim()).slice(0, 96).join("");
            const calls = Number.isSafeInteger(task.calls) && task.calls >= 0 ? task.calls : undefined;
            result.set(task.focus, { tool: task.tool, title: title || undefined, phase: task.phase, calls });
        }
        return result;
    }

    function recordTasks(actor, device, tasks, running) {
        const previous = desktopTasks.get(actor);
        const current = readTasks(tasks);
        for (const [focus, task] of current) {
            const before = previous?.get(focus);
            if (before?.phase === task.phase && before.title === task.title && before.tool === task.tool) continue;
            admin.record("desktop.state", { ...task, previous: before?.phase, running,
                mac: digest(device).slice(0, 8).toUpperCase() });
        }
        desktopTasks.set(actor, current);
    }

    function pairFor(device, pairId) {
        const pair = validId(pairId) ? state.pairs[pairId] : null;
        if (!pair || (pair.desktop !== device && pair.phone !== device)) throw statusError(404, "pair unavailable");
        return pair;
    }
    function authenticate(request) {
        const auth = /^Bearer ([\w-]{24})\.([\w-]{43})$/.exec(request.headers.authorization ?? "");
        const device = auth?.[1];
        const actor = device && state.devices[device];
        if (!actor || !matchesToken(actor.tokenHash, auth[2]) || actor.seen + DEVICE_TTL < now()) {
            throw statusError(401, "device authentication required");
        }
        if (actor.seen + 3600_000 < now()) { actor.seen = now(); save(); }
        return { device, actor };
    }
    function inboxFor(owner, since, includeDiagnostics = false) {
        const pairs = Object.entries(state.pairs).filter(([, p]) => p.phone === owner);
        const messages = pairs.flatMap(([key, p]) => p.message?.expires > now()
            && p.sequence > (Number.isSafeInteger(since[key]) ? since[key] : -1) ? [p.message] : []);
        const diagnostics = includeDiagnostics ? pairs.flatMap(([key, p]) => {
            const test = p.diagnostic;
            return test && !test.ack && test.expires > now() ? [{ pair: key, id: test.id, ct: test.ct }] : [];
        }) : [];
        return { messages, pairs: pairs.map(([key]) => key), diagnostics };
    }
    function sendFrame(device) {
        const active = sockets.get(device);
        if (!active || active.socket.readyState !== WebSocket.OPEN) return;
        if (active.socket.bufferedAmount > MAX_BODY * 4) {
            active.socket.terminate();
            return;
        }
        if (active.desktop) return;
        const result = inboxFor(device, active.since, true);
        // A batch can contain several maximum-size snapshots. Keep individual frames bounded.
        for (const message of result.messages) {
            active.socket.send(JSON.stringify({ pairs: result.pairs, messages: [message], diagnostics: result.diagnostics }));
            active.since[message.pair] = message.sequence;
        }
        if (!result.messages.length) active.socket.send(JSON.stringify(result));
    }
    function wake(phone) {
        listeners.get(phone)?.();
        sendFrame(phone);
    }
    // Anchor the grace period to pairing, never to the next incoming task.
    function canQueue(pairId, device, tokenKey, time) {
        const pair = state.pairs[pairId];
        const recipient = state.devices[device];
        if (!recipient || pair?.phone !== device) return false;
        if (recipient.push?.[tokenKey]) return true;
        return (tokenKey === "alert" || tokenKey === "start") &&
            Number.isFinite(pair.pairedAt) && time < pair.pairedAt + TOKEN_GRACE;
    }

    function cleanup() {
        const time = now();
        let changed = false;
        for (const [key, value] of limits) if (value.until < time) limits.delete(key);
        for (const [key, value] of Object.entries(state.invitations)) {
            if (value.expires < time) { delete state.invitations[key]; changed = true; }
        }
        for (const [key, value] of Object.entries(state.devices)) {
            if (value.snapshot?.expires <= time) { delete value.snapshot; changed = true; }
            if (value.seen + DEVICE_TTL < time) { delete state.devices[key]; changed = true; }
        }
        for (const [key, value] of Object.entries(state.devices)) {
            if (value.platform === "watch" && !state.devices[value.owner]) {
                delete state.devices[key]; changed = true;
            }
        }
        for (const [key, pair] of Object.entries(state.pairs)) {
            if (!state.devices[pair.desktop] || !state.devices[pair.phone]) {
                delete state.pairs[key]; changed = true;
            } else if (pair.message && pair.message.expires < time) {
                delete pair.message; changed = true;
            }
            // Persistent deadlines survive restarts and don't depend on another Mac event.
            if (pair.endAt <= time || pair.retryStartAt <= time) {
                const message = pair.message;
                if (state.pairs[key] && message?.activity && message.expires > time) {
                    pushSnapshot(key, pair, null, message.activity, message.id);
                }
                delete pair.endAt;
                delete pair.retryStartAt;
                changed = true;
            }
            if (pair.diagnostic && pair.diagnostic.expires < time) {
                delete pair.diagnostic; changed = true;
            }
        }
        for (const [key, value] of Object.entries(state.deliveries)) {
            if (value.expires <= time || !canQueue(value.pair, value.device, value.tokenKey, time)) {
                delete state.deliveries[key]; changed = true;
            }
        }
        if (changed) save();
    }

    function queuePush(pairId, device, tokenKey, type, priority, collapse, payload, options = {}) {
        if (!apns || !canQueue(pairId, device, tokenKey, now())) return;
        const key = digest(`${device}:${collapse}`).slice(0, 48);
        state.deliveries[key] = {
            pair: pairId, device, tokenKey, type, priority, collapse,
            queuedAt: now(), sequence: state.pairs[pairId]?.sequence,
            payload, expires: options.expires ?? now() + 120_000, retry: now() + (options.delay ?? 0), attempt: 0,
            rollover: options.rollover === true
        };
        if (admin) {
            const pair = state.pairs[pairId];
            const focus = payload.focus ?? payload.aps["content-state"]?.focus ?? pair.message?.activity?.focus;
            const task = pairTasks.get(pair)?.get(focus);
            if (task) deliveryTasks.set(state.deliveries[key], task);
        }
    }

    function permitsNotice(device, kind) {
        const prefs = state.devices[device]?.preferences;
        if (!kind || kind === "resolved" || kind === "reply_resolved" || !prefs) return true;
        if (prefs.silenced.includes(kind)) return false;
        const hour = new Date(now() + prefs.offset * 60_000).getUTCHours();
        return !prefs.quiet || !(prefs.start < prefs.end
            ? hour >= prefs.start && hour < prefs.end : hour >= prefs.start || hour < prefs.end);
    }

    function pushSnapshot(pairId, pair, notice, activity, messageId) {
        const phone = pair.phone;
        const english = state.devices[phone]?.preferences?.language === "en";
        const machine = pairId;
        if (notice) {
            const reply = notice.type === "reply_resolved" || notice.type === "waiting_reply";
            const isResolved = notice.type === "resolved" || notice.type === "reply_resolved";
            const isApproval = notice.type === "approval";
            if (!permitsNotice(phone, notice.type)) return;
            const alert = {
                title: notice.tool ?? "AIState",
                body: (english ? {
                    approval: notice.groupCount ? `Pending approvals: ${notice.groupCount}` : "Approval required on your Mac",
                    completed: "Task completed", error: "Task failed",
                    waiting_reply: "Waiting for your reply", stale: "Task may have stopped"
                } : {
                    approval: notice.groupCount ? `${notice.groupCount} 个操作待确认` : "有操作待确认，请回到电脑处理",
                    completed: "任务已完成", error: "任务遇到错误",
                    waiting_reply: "任务在等待你的回复", stale: "任务可能已停止"
                })[notice.type]
            };
            const aps = isResolved ? { "content-available": 1 } : {
                alert, "content-available": 1, "mutable-content": 1,
                "interruption-level": isApproval ? "time-sensitive" : "active",
                category: isApproval ? "APPROVAL" : notice.type === "error" ? "TASK_ERROR" : "TASK",
                "thread-id": machine
            };
            // Supersede retries for this question without merging unrelated approvals or completions.
            const collapse = reply ? `reply-${digest(machine + ":" + notice.focus).slice(0, 48)}`
                : isApproval || isResolved ? notice.focus : notice.identifier ?? notice.focus;
            queuePush(pairId, phone, "alert", isResolved ? "background" : "alert", isResolved ? 5 : 10,
                `notice-${collapse}`, { aps, machine, focus: notice.focus, notice: notice.type, revision: pair.sequence,
                    ...(notice.tool && !isResolved ? { tool: notice.tool } : {}),
                    ...(notice.groupCount ? { groupCount: notice.groupCount } : {}),
                    ...(isApproval && notice.encryptedPreview ? { preview: notice.encryptedPreview } : {}) },
                { expires: notice.createdAt ? Math.min(now() + MESSAGE_TTL, notice.createdAt + MESSAGE_TTL) : undefined });
            return true;
        }
        if (!activity) return;
        const active = ["running", "awaiting_approval", "waiting_reply"].includes(activity.phase);
        const updateKey = `activity:${machine}`;
        const hasUpdateToken = !!state.devices[phone]?.push?.[updateKey];
        if (active) delete pair.endAt;
        // A short gap between turns does not invalidate a push-to-start already
        // accepted by APNs. Keep its cooldown, but never retry an idle task.
        if (!active) {
            delete pair.retryStartAt;
            delete pair.startRetried;
        }
        if (hasUpdateToken || (!active && pair.lastStart && now() - pair.lastStart >= START_RETRY)) {
            delete pair.retryStartAt;
            delete pair.startRetried;
            delete pair.lastStart;
        }
        if (!active && !hasUpdateToken) {
            // A delayed retry must not start a card for an already finished task.
            delete state.deliveries[digest(`${phone}:activity-${machine}`).slice(0, 48)];
            return;
        }
        // An empty or interrupted snapshot has no card to reuse. Normal completions retain their grace period.
        const idle = activity.phase === "idle";
        if (idle) delete pair.endAt;
        else if (!active) pair.endAt ??= now() + REUSE_WINDOW;
        const closing = idle || (!active && pair.endAt <= now());
        const rollover = active && hasUpdateToken && pair.activityBegan && now() - pair.activityBegan >= ACTIVITY_LIFETIME;
        const critical = closing || rollover || !pair.lastActivity || pair.lastActivity.phase !== activity.phase
            || pair.lastActivity.running !== activity.running || pair.lastActivity.approvals !== activity.approvals
            || (activity.running <= 1 && pair.lastActivity.focus !== activity.focus);
        if (hasUpdateToken && !critical && now() - (pair.lastActivity?.time ?? 0) < 30_000) return;
        // One bounded retry with the latest state if the phone never registered a token.
        if (!hasUpdateToken && pair.lastStart && now() - pair.lastStart < START_RETRY) {
            if (!pair.startRetried) pair.retryStartAt = pair.lastStart + START_RETRY;
            return;
        }
        if (!hasUpdateToken && pair.startRetried) return;
        const event = hasUpdateToken ? (!closing && !rollover ? "update" : "end") : "start";
        const aps = {
            timestamp: Math.floor(now() / 1000), event, "content-state": { ...activity, revision: pair.sequence },
            ...(event === "start" ? {
                "attributes-type": "AIStateActivityAttributes",
                attributes: { machine },
                "input-push-token": 1,
                alert: { title: "AIState", body: english ? "Task status updated" : "任务状态已更新" }
            } : {}),
            ...(event === "end" ? { "dismissal-date": Math.floor(now() / 1000) - 1 } : {}),
            ...(event === "end" ? {} : { "stale-date": Math.floor((active ? now() + (event === "start" ? 60_000 : 1800_000) : pair.endAt) / 1000) })
        };
        queuePush(pairId, phone, hasUpdateToken ? updateKey : "start", "liveactivity",
            critical || event !== "update" ? 10 : 5, `activity-${machine}`, { aps, message: messageId }, { rollover });
        pair.lastActivity = { running: activity.running, phase: activity.phase, focus: activity.focus, approvals: activity.approvals, time: now() };
        if (event === "start" && state.devices[phone]?.push?.start) {
            pair.startRetried = !!pair.lastStart;
            if (pair.startRetried) delete pair.retryStartAt;
            else pair.retryStartAt = now() + START_RETRY;
            pair.lastStart = now();
            pair.activityBegan = now();
        } else if (hasUpdateToken && !pair.activityBegan) pair.activityBegan = now();
    }

    async function flushPush() {
        if (!apns) return;
        if (sending) { flushRequested = true; return; }
        sending = true;
        try {
            const due = Object.entries(state.deliveries).filter(([, item]) => item.retry <= now()).slice(0, 30);
            await Promise.all(due.map(async ([key, item]) => {
                if (item.expires <= now() || !canQueue(item.pair, item.device, item.tokenKey, now())) {
                    delete state.deliveries[key];
                    return;
                }
                if (!permitsNotice(item.device, item.payload.notice)) { delete state.deliveries[key]; return; }
                const deviceToken = state.devices[item.device]?.push?.[item.tokenKey];
                if (!deviceToken) {
                    // Registration wakes the delivery immediately. No polling while waiting.
                    item.retry = state.pairs[item.pair].pairedAt + TOKEN_GRACE;
                    return;
                }
                if (item.type === "background" && !item.payload.notice &&
                    sockets.get(item.device)?.socket.readyState === WebSocket.OPEN) {
                    delete state.deliveries[key];
                    return;
                }
                // Apply the current preference even to retries queued by older releases.
                const { aps } = item.payload;
                if (item.type === "alert" && aps.alert) {
                    if (state.devices[item.device]?.preferences?.sound === true) aps.sound = "default";
                    else delete aps.sound;
                }
                const message = state.pairs[item.pair].message;
                if (item.type === "background" && !item.payload.notice && message) item.sequence = message.sequence;
                const payload = pushPayload(item, message);
                const environment = state.devices[item.device]?.pushEnvironments?.[item.tokenKey];
                const result = await apns({ ...item, payload, deviceToken, environment }).catch(() => 503);
                const status = typeof result === "number" ? result : result.status;
                const rejectedToken = status === 400 && item.tokenKey.startsWith("activity:") &&
                    ["BadDeviceToken", "DeviceTokenNotForTopic"].includes(result.reason);
                const expired = status === 410 || rejectedToken;
                if (item.type === "alert" && aps.alert) usage.alert(status);
                admin?.record("apns.result", { ...deliveryTasks.get(item), channel: item.type, status, activity: aps.event,
                    notice: payload.notice, elapsed: now() - (item.queuedAt ?? item.retry) });
                if (logSnapshots) console.info(JSON.stringify({
                    event: "apns.result", type: item.type, sequence: item.sequence, status,
                    reason: rejectedToken ? result.reason : undefined,
                    inline: !!payload.envelope, notice: payload.notice, activity: aps.event,
                    priority: item.priority, elapsedMs: now() - (item.queuedAt ?? item.retry)
                }));
                // A later snapshot may have replaced this pending delivery while HTTP/2 was active.
                const ended = status === 200 && item.payload.aps.event === "end";
                if ((expired || ended) && state.devices[item.device]?.push?.[item.tokenKey] === deviceToken
                    && state.devices[item.device]?.pushEnvironments?.[item.tokenKey] === environment) {
                    delete state.devices[item.device].push[item.tokenKey];
                    delete state.devices[item.device].pushEnvironments?.[item.tokenKey];
                    if (item.tokenKey.startsWith("activity:") && state.pairs[item.pair]) {
                        delete state.pairs[item.pair].lastStart;
                        delete state.pairs[item.pair].activityBegan;
                    }
                }
                if (state.deliveries[key] !== item) {
                    // An end in flight can invalidate the token selected by a newer update.
                    const pair = state.pairs[item.pair];
                    if ((ended || expired) && item.tokenKey.startsWith("activity:") && pair?.message?.activity && !state.devices[item.device]?.push?.[item.tokenKey]) {
                        delete state.deliveries[key];
                        delete pair.lastStart;
                        pushSnapshot(item.pair, pair, null, pair.message.activity, pair.message.id);
                        flushRequested = true;
                    }
                    return;
                }
                if (status === 429 || status >= 500) {
                    item.retry = now() + Math.min(30_000, 1000 * 2 ** ++item.attempt);
                } else {
                    delete state.deliveries[key];
                    const pair = state.pairs[item.pair];
                    const expiredActivity = expired && item.tokenKey.startsWith("activity:") &&
                        !state.devices[item.device]?.push?.[item.tokenKey];
                    if (((ended && item.rollover) || expiredActivity) && pair?.message?.activity) {
                        delete pair.lastStart;
                        flushRequested = true;
                        pushSnapshot(item.pair, pair, null, pair.message.activity, pair.message.id);
                    }
                }
            }));
            if (due.length) save();
        } catch {
            console.error("APNs queue could not be persisted");
        } finally {
            sending = false;
            if (flushRequested) { flushRequested = false; void flushPush(); }
        }
    }

    const server = createServer(async (request, response) => {
        const reply = (status, value) => {
            if (response.destroyed) return;
            response.writeHead(status, {
                "content-type": "application/json; charset=utf-8", "cache-control": "no-store",
                "x-content-type-options": "nosniff"
            });
            response.end(JSON.stringify(value));
        };
        try {
            const url = new URL(request.url, "http://relay.invalid");
            const route = url.pathname;
            const method = request.method;
            const ip = trustProxy ? String(request.headers["x-real-ip"] ?? request.socket.remoteAddress) : request.socket.remoteAddress;
            rateLimit(`ip:${ip}`, 600);
            if (admin && (route === "/admin" || route.startsWith("/admin/")))
                return await admin.handle(request, response, route, ip, reply);
            if (method === "GET" && route === "/health") return reply(200, { ok: true, apns: !!apns });
            if (!route.startsWith("/v1/")) throw statusError(404, "route unavailable");
            if (method === "GET" && route === "/v1/usage/capabilities") return reply(200, {ok:true});
            if (method === "POST" && route === "/v1/devices") {
                rateLimit(`register:${ip}`, 20);
                if (Object.keys(state.devices).length >= MAX_DEVICES) throw statusError(503, "device capacity reached");
                const { platform } = await readBody(request);
                if (!["mac", "iphone"].includes(platform)) throw statusError(400, "invalid platform");
                const device = id();
                const token = randomBytes(32).toString("base64url");
                state.devices[device] = { platform, tokenHash: digest(token), seen: now(), push: {} };
                save();
                return reply(201, { device, token });
            }

            const { device, actor } = authenticate(request);
            if (admin) actor.seen = now();
            rateLimit(`device:${device}`, 240);

            if (route === "/v1/usage/launch" && method === "POST" && actor.platform !== "watch") {
                rateLimit("launch:" + device, 15);
                const body = await readBody(request, 256);
                if (!usage.launch(device, body?.anonymousID)) throw statusError(400, "invalid installation");
                save();
                return reply(200, {ok:true});
            }
            if (route === "/v1/usage" && (method === "POST" || method === "GET")) {
                rateLimit("usage:" + device, 30);
                if (method === "POST") {
                    const body = await readBody(request, 256);
                    if (!body || !usage.record(device, body.start, body.end))
                        throw statusError(400, "invalid foreground interval");
                }
                return reply(200, { ok:true });
            }
            if (actor.platform === "watch" && (route !== "/v1/inbox" || method !== "GET" || !state.devices[actor.owner])) {
                throw statusError(403, "watch access is read-only");
            }
            if (method === "POST" && route === "/v1/feedback") {
                if (!admin) throw statusError(503, "feedback unavailable");
                rateLimit(`feedback:device:${device}`, 5);
                rateLimit(`feedback:ip:${ip}`, 20);
                const { message, contact = "", requestId } = await readBody(request);
                if (!validId(requestId) || typeof message !== "string" || !message.trim() ||
                    message.length > 2000 || typeof contact !== "string" || contact.length > 120)
                    throw statusError(400, "invalid feedback");
                const key = digest(device + ":" + requestId);
                return admin.submitFeedback({ key, at: now(), platform: actor.platform,
                    message: message.trim(), contact: contact.trim() }, reply);
            }
            if (route === "/v1/watch-access" && ["POST", "DELETE"].includes(method) && actor.platform === "iphone") {
                for (const [key, record] of Object.entries(state.devices)) {
                    if (record.platform === "watch" && record.owner === device) delete state.devices[key];
                }
                if (method === "DELETE") { save(); return reply(200, { ok: true }); }
                if (Object.keys(state.devices).length >= MAX_DEVICES) throw statusError(503, "device capacity reached");
                const watch = id();
                const token = randomBytes(32).toString("base64url");
                state.devices[watch] = { platform: "watch", owner: device, tokenHash: digest(token), seen: now() };
                save();
                return reply(201, { device: watch, token });
            }

            if (method === "POST" && route === "/v1/pairings") {
                if (actor.platform !== "mac") throw statusError(403, "desktop required");
                const existing = Object.values(state.invitations).filter(p => p.desktop === device && p.expires >= now());
                if (existing.length >= 5) throw statusError(429, "too many pending pairings");
                const pairing = id();
                const expiry = now() + PAIR_TTL;
                state.invitations[pairing] = { desktop: device, expires: expiry };
                save();
                return reply(201, { pairing, expiry });
            }

            const binding = /^\/v1\/pairings\/([\w-]{24})(?:\/(join|confirm))?$/.exec(route);
            if (binding) {
                const [, pairing, action] = binding;
                const invite = state.invitations[pairing];
                if (!invite || invite.expires < now()) throw statusError(404, "pairing expired");
                if (action === "join" && method === "POST" && actor.platform === "iphone") {
                    const { publicKey, proof } = await readBody(request);
                    if (typeof publicKey !== "string" || !/^[A-Za-z0-9+/]{87}=$/.test(publicKey)
                        || !validCiphertext(proof, 1024)) throw statusError(400, "invalid join");
                    if (invite.phone && (invite.phone !== device || invite.publicKey !== publicKey || invite.proof !== proof)) {
                        throw statusError(409, "invitation in use");
                    }
                    Object.assign(invite, { phone: device, publicKey, proof });
                    save();
                    return reply(200, { ok: true });
                }
                if (device !== invite.desktop && device !== invite.phone) throw statusError(404, "pairing unavailable");
                if (action === "confirm" && method === "POST" && device === invite.desktop && invite.phone) {
                    const { confirmation } = await readBody(request);
                    if (!validCiphertext(confirmation, 1024)) throw statusError(400, "invalid confirmation");
                    if (!state.pairs[pairing]) {
                        if (Object.values(state.pairs).filter(p => p.desktop === device).length >= 20
                            || Object.values(state.pairs).filter(p => p.phone === invite.phone).length >= 20) {
                            throw statusError(409, "pair limit reached");
                        }
                        admin?.record("pair.add");
                        state.pairs[pairing] = { desktop: device, phone: invite.phone, sequence: -1, pairedAt: now() };
                        usage.pair(state.pairs[pairing]);
                    }
                    invite.confirmation = confirmation;
                    save();
                    return reply(200, { ok: true });
                }
                if (!action && method === "GET") return reply(200, {
                    phone: invite.phone, publicKey: invite.publicKey,
                    proof: invite.proof, confirmation: invite.confirmation
                });
            }

            if (method === "GET" && route === "/v1/peers") {
                const pairs = Object.entries(state.pairs).filter(([, p]) => p.desktop === device || p.phone === device);
                return reply(200, { pairs: pairs.map(([key]) => key) });
            }
            const removal = /^\/v1\/peers\/([\w-]{24})$/.exec(route);
            if (method === "DELETE" && removal) {
                const pair = pairFor(device, removal[1]);
                admin?.record("pair.remove");
                delete state.pairs[removal[1]];
                delete state.invitations[removal[1]];
                delete state.devices[pair.phone]?.push?.[`activity:${removal[1]}`];
                delete state.devices[pair.phone]?.pushEnvironments?.[`activity:${removal[1]}`];
                for (const [key, item] of Object.entries(state.deliveries)) {
                    if (item.pair === removal[1]) delete state.deliveries[key];
                }
                save();
                wake(pair.phone);
                return reply(200, { ok: true });
            }

            if (route === "/v1/push-tokens" && method === "PUT" && actor.platform === "iphone") {
                const { kind, token, environment } = await readBody(request);
                if ((environment !== undefined && !["sandbox", "production"].includes(environment)) ||
                    (process.env.AISTATE_STAGE === "test" && environment === "production")) {
                    throw statusError(400, "invalid push environment");
                }
                if (kind !== "alert" && kind !== "start") {
                    if (typeof kind !== "string" || !kind.startsWith("activity:")) throw statusError(400, "invalid push kind");
                    pairFor(device, kind.slice(9));
                }
                if (token !== null && (typeof token !== "string" || !/^(?:[\da-f]{2}){16,200}$/i.test(token))) {
                    throw statusError(400, "invalid push token");
                }
                if (token === (actor.push[kind] ?? null) && environment === actor.pushEnvironments?.[kind]) {
                    return reply(200, { ok: true });
                }
                actor.pushEnvironments ??= {};
                if (token && environment) actor.pushEnvironments[kind] = environment;
                else delete actor.pushEnvironments[kind];
                if (token === null) delete actor.push[kind];
                else actor.push[kind] = token;
                for (const [key, item] of Object.entries(state.deliveries)) {
                    if (item.device !== device || item.tokenKey !== kind) continue;
                    if (token) item.retry = now();
                    else delete state.deliveries[key];
                }
                // A late start token may recover a live task, never historical alerts.
                if (token && kind === "start") {
                    for (const [id, pair] of Object.entries(state.pairs)) {
                        const message = pair.message;
                        if (pair.phone === device && !actor.push[`activity:${id}`] &&
                            message?.expires > now() + MESSAGE_TTL - TOKEN_GRACE &&
                            ["running", "waiting_reply", "awaiting_approval"].includes(message.activity?.phase)) {
                            pushSnapshot(id, pair, null, message.activity, message.id);
                        }
                    }
                }
                // A phone may report its activity token after receiving the most recent snapshot.
                if (token && kind.startsWith("activity:")) {
                    const pairId = kind.slice(9);
                    const pair = state.pairs[pairId];
                    const activity = pair.message?.activity;
                    if (activity) {
                        pair.lastActivity = null;
                        pushSnapshot(pairId, pair, null, activity, pair.message.id);
                    }
                }
                save();
                void flushPush();
                return reply(200, { ok: true });
            }

            if (route === "/v1/notification-preferences" && method === "PUT" && actor.platform === "iphone") {
                const { silenced, quiet, start, end, offset, sound = false, language = "zh" } = await readBody(request);
                if (!["zh", "en"].includes(language) || !Array.isArray(silenced) || silenced.length > 5 || silenced.some(item => !notices.has(item) || item === "resolved" || item === "reply_resolved")
                    || typeof sound !== "boolean" || typeof quiet !== "boolean" || ![start, end].every(hour => Number.isInteger(hour) && hour >= 0 && hour < 24)
                    || !Number.isInteger(offset) || Math.abs(offset) > 14 * 60) {
                    throw statusError(400, "invalid notification preferences");
                }
                actor.preferences = { silenced: [...new Set(silenced)], quiet, start, end, offset, sound, language };
                if (silenced.length) {
                    for (const [key, item] of Object.entries(state.deliveries)) {
                        if (item.device === device && silenced.includes(item.payload.notice)) delete state.deliveries[key];
                    }
                }
                save();
                return reply(200, { ok: true });
            }

            const diagnostic = /^\/v1\/diagnostics\/([\w-]{24})\/([\w-]{12,64})$/.exec(route);
            if (diagnostic) {
                const [, pairId, testId] = diagnostic;
                const pair = pairFor(device, pairId);
                if (method === "POST" && actor.platform === "mac") {
                    const { ct } = await readBody(request);
                    if (!validCiphertext(ct, 1024)) throw statusError(400, "invalid test payload");
                    if (state.pairs[pairId] !== pair) throw statusError(404, "pair unavailable");
                    pair.diagnostic = { id: testId, ct, expires: now() + 60_000 };
                    save();
                    wake(pair.phone);
                    return reply(200, { ok: true });
                }
                const test = pair.diagnostic;
                if (!test || test.id !== testId || test.expires < now()) throw statusError(404, "test expired");
                if (method === "PUT" && actor.platform === "iphone") {
                    const { ack } = await readBody(request);
                    if (!validCiphertext(ack, 1024)) throw statusError(400, "invalid acknowledgement");
                    if (!test.ack) { test.ack = ack; save(); }
                    return reply(200, { ok: true });
                }
                if (method === "GET" && actor.platform === "mac") return reply(200, { ack: test.ack ?? null });
            }

            if (route === "/v1/messages" && method === "POST" && actor.platform === "mac") {
                const input = await readBody(request);
                const pair = pairFor(device, input.pair);
                if (!validId(input.id) || !Number.isSafeInteger(input.sequence) || input.sequence < 0
                    || !validCiphertext(input.ct, 240_000)) throw statusError(400, "invalid envelope");
                if (input.sequence <= pair.sequence) return reply(200, { ok: true, sequence: pair.sequence });
                const notice = notices.has(input.notice?.type) && validId(input.notice?.focus)
                    ? { type: input.notice.type, focus: input.notice.focus } : null;
                const tasks = readTasks(input.tasks);
                if (admin) pairTasks.set(pair, tasks);
                const activity = sanitizedActivity(input.activity);
                const previous = pair.message?.activity;
                const transition = activity && (!previous || previous.phase !== activity.phase
                    || previous.running !== activity.running || previous.approvals !== activity.approvals);
                let notified = false;
                let completed = false;
                pair.sequence = input.sequence;
                pair.message = {
                    pair: input.pair, id: input.id, sequence: input.sequence,
                    ct: input.ct, activity, expires: now() + MESSAGE_TTL
                };
                const approvalNotices = Array.isArray(input.approvalNotices)
                    ? input.approvalNotices.filter(item =>
                        ["approval", "resolved"].includes(item?.type) && validId(item?.focus)).slice(0, 20)
                    : [];
                const taskNotices = Array.isArray(input.taskNotices)
                    ? input.taskNotices.filter(item => notices.has(item?.type)
                        && !["approval", "resolved"].includes(item.type) && validId(item.focus)).slice(0, 20)
                    : [];
                pushSnapshot(input.pair, pair, null, activity, input.id);
                pair.receipts ??= {};
                for (const [key, expiry] of Object.entries(pair.receipts)) {
                    if (expiry < now()) delete pair.receipts[key];
                }
                for (const item of [notice, ...approvalNotices, ...taskNotices].filter(Boolean)) {
                    const identifier = validId(item.identifier) ? item.identifier : null;
                    if (identifier && Object.hasOwn(pair.receipts, identifier)) continue;
                    const createdAt = Number.isSafeInteger(item.createdAt) ? Math.min(item.createdAt, now()) : now();
                    if (createdAt + MESSAGE_TTL <= now()) continue;
                    const groupCount = Number.isInteger(item.groupCount) && item.groupCount > 3 && item.groupCount <= 40
                        ? item.groupCount : null;
                    const source = item.tool ?? tasks.get(item.focus)?.tool;
                    const tool = typeof source === "string" ? noticeTools.get(source.toLowerCase()) : undefined;
                    if (pushSnapshot(input.pair, pair, { type: item.type, focus: item.focus, identifier, createdAt, groupCount, tool,
                        encryptedPreview: validCiphertext(item.encryptedPreview, 3000) ? item.encryptedPreview : null
                    }, null, input.id)) {
                        notified = true;
                        if (item.type === "completed") completed = true;
                    }
                    if (identifier) pair.receipts[identifier] = now() + MESSAGE_TTL;
                }
                // A visible completion can be presented without giving the app execution time.
                // Coalesce a delayed refresh with any newer transition and skip active streams.
                const recipient = state.devices[pair.phone];
                // A short task can end without a visible completion alert. Reserve the
                // completion budget for the actual terminal transition, even if no
                // activity token has arrived and an old socket still looks connected.
                const missingToken = !recipient?.push?.[`activity:${input.pair}`];
                const needsRecovery = missingToken && activity?.phase === "completed" &&
                    ["running", "waiting_reply", "awaiting_approval"].includes(previous?.phase);
                completed ||= needsRecovery;
                if (apns && (completed || (transition && !notified)) && recipient?.push?.alert
                    && (needsRecovery || sockets.get(pair.phone)?.socket.readyState !== WebSocket.OPEN)) {
                    const recent = (recipient.refreshTimes ?? []).filter(time => now() - time < 3600_000);
                    // Preserve the final slot for a completion rather than a transient restart.
                    if (canRefresh(recent, completed, now())) {
                        recipient.refreshTimes = [...recent, now()];
                        queuePush(input.pair, pair.phone, "alert", "background", 5, `refresh-${input.pair}`,
                            { aps: { "content-available": 1 }, machine: input.pair }, { delay: needsRecovery ? 0 : completed ? 5000 : 0 });
                    } else if (logSnapshots) {
                        console.info(JSON.stringify({ event: "refresh.limited", sequence: input.sequence, completed }));
                    }
                }
                save();
                usage.tasks(device, input.tasks);
                if (logSnapshots) {
                    console.info(JSON.stringify({
                        event: "snapshot.accepted",
                        sequence: pair.sequence,
                        phase: activity?.phase ?? null,
                        running: activity?.running ?? null
                    }));
                }
                wake(pair.phone);
                void flushPush();
                return reply(200, { ok: true, sequence: pair.sequence });
            }

            if (route === "/v1/inbox" && method === "GET" && ["iphone", "watch"].includes(actor.platform)) {
                const owner = actor.owner ?? device;
                let since;
                try { since = JSON.parse(url.searchParams.get("since") || "{}"); }
                catch { throw statusError(400, "invalid inbox cursor"); }
                if (!since || typeof since !== "object" || Array.isArray(since)) throw statusError(400, "invalid inbox cursor");
                const deliver = () => inboxFor(owner, since, actor.platform === "iphone");
                const before = deliver();
                if (logSnapshots && before.messages.length) console.info(JSON.stringify({
                    event: "inbox.read", platform: actor.platform, sequences: before.messages.map(m => m.sequence)
                }));
                if (actor.platform === "watch" || before.messages.length || before.diagnostics.length || url.searchParams.get("wait") !== "1"
                    || Object.keys(since).some(pair => !before.pairs.includes(pair))) return reply(200, before);
                listeners.get(device)?.();
                const respond = () => {
                    clearTimeout(timer);
                    listeners.delete(device);
                    reply(200, deliver());
                };
                const timer = setTimeout(respond, 20_000);
                listeners.set(device, respond);
                response.once("close", () => {
                    clearTimeout(timer);
                    if (listeners.get(device) === respond) listeners.delete(device);
                });
                return;
            }

            throw statusError(404, "route unavailable");
        } catch (error) {
            if (!error.status) {
                console.error("Relay request failed", error.code ?? error.name);
                // Stop serving if a write failed after transaction state was mutated.
                if (error.code && /^(ENOSPC|EROFS|EIO|EACCES|EPERM)$/.test(error.code)) server.close();
            }
            reply(error.status ?? 500, { error: error.status ? error.message : "relay error" });
        }
    });
    server.on("upgrade", (request, socket, head) => {
        socket.on("error", () => {});
        try {
            const url = new URL(request.url, "http://relay.invalid");
            const desktop = url.pathname === "/v1/desktop/ws";
            if (!desktop && url.pathname !== "/v1/ws") throw statusError(404, "route unavailable");
            const ip = trustProxy ? String(request.headers["x-real-ip"] ?? socket.remoteAddress) : socket.remoteAddress;
            rateLimit(`stream:${ip}`, 240);
            const { device, actor } = authenticate(request);
            if (admin) actor.seen = now();
            if (desktop) {
                if (actor.platform !== "mac") throw statusError(403, "desktop required");
                uploads.handleUpgrade(request, socket, head, ws => {
                    sockets.get(device)?.socket.terminate();
                    const entry = { socket: ws, desktop: true, alive: true };
                    sockets.set(device, entry);
                    ws.on("error", () => ws.terminate());
                    ws.on("pong", () => { entry.alive = true; actor.seen = now(); });
                    ws.on("close", () => {
                        if (sockets.get(device) === entry) {
                            sockets.delete(device);
                        }
                    });
                    const acknowledge = () => ws.send(JSON.stringify({ sequence: actor.snapshot?.sequence ?? 0 }));
                    ws.on("message", bytes => {
                        if (sockets.get(device) !== entry || state.devices[device] !== actor) return ws.terminate();
                        try {
                            rateLimit(`device:${device}`, 240);
                            const { sequence, ct, phase, running, tools, tasks } = JSON.parse(bytes.toString());
                            const summaries = Array.isArray(tools) ? tools.slice(0, 40).filter(t =>
                                ["codex", "codebuddy", "workbuddy"].includes(t?.tool) &&
                                ["verified", "pending", "disabled"].includes(t.group) && phases.has(t.phase) &&
                                Number.isInteger(t.running) && t.running >= 0 && t.running <= 100000 &&
                                (t.updated == null || (Number.isSafeInteger(t.updated) && t.updated > 0 && t.updated <= now() + 300000)))
                                .map(({ tool, group, phase, running, updated }) => ({ tool, group, phase, running, updated })) : [];
                            if (!Number.isSafeInteger(sequence) || sequence <= 0 || !validCiphertext(ct, 240000)
                                || !phases.has(phase) || !Number.isInteger(running) || running < 0 || running > 40)
                                return ws.close(1008, "invalid snapshot");
                            if (sequence > (actor.snapshot?.sequence ?? 0)) {
                                const previous = actor.snapshot;
                                actor.snapshot = { sequence, ct, phase, running, tools: summaries, expires: now() + MESSAGE_TTL };
                                actor.seen = now();
                                try { save(); } catch {
                                    actor.snapshot = previous;
                                    return ws.close(1011, "storage unavailable");
                                }
                                if (admin && Array.isArray(tasks)) {
                                    recordTasks(actor, device, tasks, running);
                                } else if (previous?.phase !== phase || previous?.running !== running ||
                                    JSON.stringify(previous?.tools?.map(t => [t.tool,t.group,t.phase,t.running])) !==
                                    JSON.stringify(summaries.map(t => [t.tool,t.group,t.phase,t.running]))) {
                                    admin?.record("desktop.state", { phase, running, mac: digest(device).slice(0, 8).toUpperCase() });
                                }
                                if (logSnapshots) console.log(JSON.stringify({
                                    event: "desktop.accepted", sequence, phase, running
                                }));
                            }
                            acknowledge();
                        } catch { ws.close(1008, "invalid upload"); }
                    });
                    acknowledge();
                });
                return;
            }
            if (actor.platform !== "iphone") throw statusError(403, "iPhone stream required");
            let cursor;
            try { cursor = JSON.parse(url.searchParams.get("since") || "{}"); }
            catch { throw statusError(400, "invalid inbox cursor"); }
            if (!cursor || typeof cursor !== "object" || Array.isArray(cursor)) {
                throw statusError(400, "invalid inbox cursor");
            }
            const since = Object.assign(Object.create(null), cursor);
            stream.handleUpgrade(request, socket, head, upgraded => {
                sockets.get(device)?.socket.close(1000, "new connection");
                const entry = { socket: upgraded, since, alive: true };
                sockets.set(device, entry);
                upgraded.on("error", () => upgraded.terminate());
                upgraded.on("message", () => upgraded.close(1008, "read-only stream"));
                upgraded.on("pong", () => { entry.alive = true; actor.seen = now(); });
                upgraded.on("close", () => {
                    if (sockets.get(device) === entry) {
                        sockets.delete(device);
                    }
                });
                sendFrame(device);
            });
        } catch (error) {
            socket.end(`HTTP/1.1 ${error.status ?? 500} Rejected\r\nConnection: close\r\nContent-Length: 0\r\n\r\n`);
        }
    });
    server.requestTimeout = 30_000;
    server.headersTimeout = 10_000;
    cleanup();
    const timer = setInterval(() => { usage.flush(); cleanup(); void flushPush(); }, 1000);
    timer.unref();
    const heartbeat = setInterval(() => {
        for (const [device, active] of sockets) {
            if (!active.alive || !state.devices[device]) active.socket.terminate();
            else if (active.socket.readyState === WebSocket.OPEN) {
                active.alive = false;
                active.socket.ping();
                sendFrame(device);
            }
        }
    }, 15_000);
    heartbeat.unref();
    const close = server.close.bind(server);
    server.close = (...args) => {
        for (const active of sockets.values()) active.socket.terminate();
        uploads.close();
        stream.close();
        return close(...args);
    };
    server.once("close", () => { clearInterval(timer); clearInterval(heartbeat); usage.flush(); });
    return server;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
    const file = resolve(process.env.AISTATE_RELAY_DATA ?? "target/relay/data.json");
    const port = Number(process.env.PORT ?? "8787");
    const host = process.env.HOST ?? "127.0.0.1";
    createRelay({
        file, apns: createAPNs(), trustProxy: process.env.TRUST_PROXY === "1",
        logSnapshots: process.env.AISTATE_LOG_SNAPSHOTS === "1"
    }).listen(port, host, () => console.log(`AIState relay listening on ${host}:${port}`));
}

// Keep the encrypted snapshot out of the retry queue and never exceed APNs' payload limit.
export function pushPayload(item, message) {
    if (item.type === "liveactivity" || !message || message.sequence !== item.sequence ||
        message.ct.length > 4096) return item.payload;
    const { pair, id, sequence, ct, activity } = message;
    const payload = { ...item.payload, envelope: { pair, id, sequence, ct, activity } };
    return Buffer.byteLength(JSON.stringify(payload)) <= 4096 ? payload : item.payload;
}

export function canRefresh(recent, completed, time) {
    if (completed) return recent.length < 3;
    return recent.length < 2 && recent.every(sent => time - sent >= 120_000);
}
