import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { once } from "node:events";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { WebSocket } from "ws";
import { createRelay } from "./relay.mjs";

const cipher = () => randomBytes(48).toString("base64");
const publicKey = () => randomBytes(65).toString("base64");
const opaque = () => randomBytes(16).toString("hex");

test("pairing, WebSocket and offline state, mocked APNs, diagnostics and revocation", async t => {
    const dir = await mkdtemp(join(tmpdir(), "aistate-relay-"));
    const data = join(dir, "relay.json");
    const pushes = [];
    let now = Date.now();
    const options = { file: data, apns: async push => { pushes.push(push); return 200; }, now: () => now };
    let relay = createRelay(options).listen(0, "127.0.0.1");
    t.after(async () => {
        await new Promise(resolve => relay.close(resolve));
        await rm(dir, {recursive:true, force:true});
    });
    await once(relay, "listening");

    async function request(path, method = "GET", actor, body, expected = 200) {
        const response = await fetch(`http://127.0.0.1:${relay.address().port}/v1/${path}`, {
            method,
            headers: {
                ...(actor ? { Authorization: `Bearer ${actor.device}.${actor.token}` } : {}),
                ...(body ? { "Content-Type": "application/json" } : {})
            },
            body: body ? JSON.stringify(body) : undefined
        });
        const result = await response.json();
        assert.equal(response.status, expected, JSON.stringify(result));
        return result;
    }

    const mac = await request("devices", "POST", null, { platform: "mac" }, 201);
    const phone = await request("devices", "POST", null, { platform: "iphone" }, 201);
    const other = await request("devices", "POST", null, { platform: "iphone" }, 201);
    const upload = actor => new WebSocket(`ws://127.0.0.1:${relay.address().port}/v1/desktop/ws`, {
        headers: { Authorization: `Bearer ${actor.device}.${actor.token}` }
    });
    const invalid = upload(phone);
    const [, rejected] = await once(invalid, "unexpected-response");
    assert.equal(rejected.statusCode, 403);
    rejected.resume();
    const uploader = upload(mac);
    const receipt = async socket => JSON.parse((await once(socket, "message"))[0]).sequence;
    assert.equal(await receipt(uploader), 0);
    const frame = { sequence: 42, phase: "running", running: 1, ct: cipher() };
    uploader.send(JSON.stringify(frame));
    assert.equal(await receipt(uploader), 42);
    uploader.send(JSON.stringify({ ...frame, sequence: 41, phase: "idle" }));
    assert.equal(await receipt(uploader), 42);
    assert.equal(JSON.parse(await readFile(data)).devices[mac.device].snapshot.phase, "running");
    const resumed = upload(mac);
    assert.equal(await receipt(resumed), 42);
    resumed.send("{}");
    assert.equal((await once(resumed, "close"))[0], 1008);
    const invite = await request("pairings", "POST", mac, null, 201);
    const pair = invite.pairing;
    const joinRequest = { publicKey: publicKey(), proof: cipher() };
    await request(`pairings/${pair}/join`, "POST", phone, joinRequest);
    await request(`pairings/${pair}/join`, "POST", other, joinRequest, 409);
    await request(`pairings/${pair}`, "GET", other, null, 404);
    assert.equal((await request(`pairings/${pair}`, "GET", mac)).phone, phone.device);
    const delegated = await request("watch-access", "POST", phone, null, 201);
    await request("peers", "GET", delegated, null, 403);
    const confirmation = cipher();
    await request(`pairings/${pair}/confirm`, "POST", mac, { confirmation });
    assert.equal((await request(`pairings/${pair}`, "GET", phone)).confirmation, confirmation);

    await request("push-tokens", "PUT", phone, { kind: "alert", token: opaque(), environment: "other" }, 400);
    for (const kind of ["alert", "start"]) {
        const token = randomBytes(32).toString("hex");
        await request("push-tokens", "PUT", phone, { kind, token });
        if (kind === "alert") await request("push-tokens", "PUT", phone, { kind, token, environment: "production" });
    }
    await request("inbox", "GET", null, null, 401);
    const socketURL = `ws://127.0.0.1:${relay.address().port}/v1/ws`;
    const browser = new WebSocket(socketURL, { headers: { Authorization: `Bearer ${phone.device}.${phone.token}` } });
    const denied = new WebSocket(socketURL, { headers: { Authorization: `Bearer ${delegated.device}.${delegated.token}` } });
    const deniedUpgrade = once(denied, "unexpected-response");
    const first = once(browser, "message");
    const [responseRequest, response] = await deniedUpgrade;
    responseRequest.destroy();
    response.resume();
    assert.equal(response.statusCode, 403);
    assert.deepEqual(JSON.parse((await first)[0]).pairs, [pair]);

    const diagnosticPath = `diagnostics/${pair}/${opaque()}`;
    const diagnosticPayload = cipher();
    const diagnosticFrame = once(browser, "message");
    await request(diagnosticPath, "POST", mac, { ct: diagnosticPayload });
    assert.equal(JSON.parse((await diagnosticFrame)[0]).diagnostics[0].ct, diagnosticPayload);
    assert.deepEqual((await request("inbox", "GET", delegated)).diagnostics, []);
    const ack = cipher();
    await request(diagnosticPath, "PUT", phone, { ack });
    assert.equal((await request(diagnosticPath, "GET", mac)).ack, ack);
    await request(diagnosticPath, "GET", other, null, 404);

    const focus = opaque();
    const ct = cipher();
    const preview = cipher();
    const activity = { phase: "awaiting_approval", focus, running: 1, approvals: 1, started: now, calls: 4, detail: cipher() };
    const message = {
        pair, id: opaque(), sequence: now, ct, activity: { ...activity, project: "should not persist" },
        approvalNotices: [{ type: "approval", focus, tool: "CodeBuddy", encryptedPreview: preview }]
    };
    const wake = request("inbox?wait=1", "GET", phone);
    const onStream = once(browser, "message");
    await request("messages", "POST", mac, message);
    assert.equal((await wake).messages[0].ct, ct);
    assert.equal(JSON.parse((await onStream)[0]).messages[0].ct, ct);
    const disconnected = once(browser, "close");
    browser.close();
    await disconnected;
    assert.equal((await request("inbox", "GET", delegated)).messages[0].ct, ct);
    await request("messages", "POST", delegated, message, 403);
    assert.deepEqual((await request("inbox", "GET", other)).messages, []);
    await request("messages", "POST", mac, message);
    await new Promise(resolve => setTimeout(resolve, 20));
    assert.equal(pushes.filter(push => push.payload.notice === "approval").length, 1);
    assert.equal(pushes.find(push => push.payload.notice === "approval").environment, "production");
    assert.equal(pushes.find(push => push.type === "liveactivity").environment, undefined);
    const initial = pushes.find(push => push.payload.notice === "approval").payload;
    assert.equal(initial.tool, "CodeBuddy");
    assert.equal(initial.aps.alert.title, "CodeBuddy");
    assert.equal(initial.preview, preview);
    assert.equal(initial.envelope.ct, ct);
    assert.equal(pushes.filter(push => push.type === "background").length, 0);
    assert.ok(initial.aps.alert);
    assert.equal(initial.aps["mutable-content"], 1);
    assert.equal(initial.aps["content-available"], 1);
    assert.ok(!("sound" in initial.aps));
    assert.equal(pushes.find(push => push.type === "liveactivity").payload.aps.event, "start");
    const saved = await readFile(data, "utf8");
    assert.ok(saved.includes(ct));
    assert.ok(!saved.includes("should not persist"));
    assert.ok(!saved.includes(mac.token));

    await request("push-tokens", "PUT", phone, { kind: `activity:${pair}`, token: randomBytes(32).toString("hex") });
    const noticeID = opaque();
    const groupedID = opaque();
    const completed = {
        ...message, id: opaque(), sequence: now + 1, ct: cipher(),
        activity: { ...activity, phase: "completed", approvals: 0 },
        approvalNotices: [{ type: "resolved", focus },
            { type: "approval", focus: groupedID, groupCount: 4, identifier: opaque() }],
        taskNotices: [{ type: "completed", focus, tool: "Codex", identifier: noticeID, createdAt: now }]
    };
    await request("messages", "POST", mac, completed);
    await request("messages", "POST", mac, message); // An older snapshot cannot roll the state back.
    assert.equal((await request("inbox", "GET", phone)).messages[0].ct, completed.ct);
    // The same durable notice may be attached to a later snapshot after the desktop restarts.
    const replay = { ...completed, id: opaque(), sequence: completed.sequence + 1, approvalNotices: [] };
    await request("messages", "POST", mac, replay);
    await request("notification-preferences", "PUT", phone,
        { silenced: ["error"], quiet: false, start: 22, end: 8, offset: 0 });
    await request("messages", "POST", mac, {
        ...replay, id: opaque(), sequence: replay.sequence + 1,
        taskNotices: [{ type: "error", focus, identifier: opaque(), createdAt: now }]
    });
    for (let attempt = 0; attempt < 30 && !pushes.some(push => push.payload.groupCount === 4); attempt++) {
        await new Promise(resolve => setTimeout(resolve, 15));
    }
    assert.equal(pushes.filter(push => push.payload.notice === "completed").length, 1);
    const completion = pushes.find(push => push.payload.notice === "completed").payload.aps;
    assert.equal(completion.alert.title, "Codex");
    assert.equal(completion["interruption-level"], "active");
    assert.equal(completion["mutable-content"], 1);
    assert.ok(!("sound" in completion));
    assert.equal(pushes.filter(push => push.payload.groupCount === 4).length, 1);
    assert.equal(pushes.filter(push => push.payload.notice === "error").length, 0);
    let sequence = replay.sequence + 1;
    const replies = [];
    for (const type of ["waiting_reply", "reply_resolved"]) {
        await request("messages", "POST", mac, {
            ...replay, id: opaque(), sequence: ++sequence,
            taskNotices: [{ type, focus, tool: "WorkBuddy", identifier: opaque(), createdAt: now }]
        });
        const find = () => pushes.find(push => push.payload.notice === type);
        for (let n = 0; n < 40 && !find(); n++) await new Promise(resolve => setTimeout(resolve, 15));
        assert.equal(find().payload.revision, sequence);
        replies.push(find());
    }
    assert.equal(replies[0].payload.aps.alert.title, "WorkBuddy");
    assert.equal(replies[1].payload.tool, undefined);
    assert.equal(replies[0].collapse, replies[1].collapse);
    assert.equal(replies[1].type, "background");
    assert.deepEqual(replies[1].payload.aps, { "content-available": 1 });
    for (const sound of [true, false, undefined]) {
        await request("notification-preferences", "PUT", phone,
            { sound, language: sound ? "en" : undefined, silenced: [], quiet: false, start: 22, end: 8, offset: 0 });
        const index = pushes.length;
        await request("messages", "POST", mac, {
            ...replay, id: opaque(), sequence: ++sequence,
            taskNotices: [{ type: "error", focus, tool: sound ? "codex" : "Private alias", identifier: opaque(), createdAt: now }]
        });
        const findAlert = () => pushes.slice(index).find(push => push.payload.notice === "error");
        for (let attempt = 0; attempt < 30 && !findAlert(); attempt++) {
            await new Promise(resolve => setTimeout(resolve, 15));
        }
        const { aps } = findAlert().payload;
        assert.equal(aps.alert.title, sound ? "Codex" : "AIState");
        assert.equal(aps.alert.body, sound ? "Task failed" : "任务遇到错误");
        if (sound) assert.equal(aps.sound, "default");
        else assert.ok(!("sound" in aps));
    }

    // A completion schedules one delayed refresh even if newer counters arrive.
    const pending = JSON.parse(await readFile(data, "utf8")).deliveries;
    const refreshes = Object.values(pending).filter(item => item.collapse.startsWith("refresh-"));
    assert.equal(refreshes.length, 1);
    assert.equal(refreshes[0].retry, now + 5000);
    relay.close();
    await once(relay, "close");
    // Delay the APNs end response until the next task has already arrived.
    let releaseEnd;
    const endGate = new Promise(resolve => { releaseEnd = resolve; });
    const events = [];
    const refreshesSent = [];
    options.apns = async push => {
        if (push.type === "background") refreshesSent.push(push.sequence);
        if (push.type === "liveactivity") {
            events.push(push.payload.aps);
            if (push.payload.aps.event === "end") await endGate;
        }
        return 200;
    };
    relay = createRelay(options).listen(0, "127.0.0.1");
    await once(relay, "listening");
    assert.equal((await request("inbox", "GET", phone)).messages[0].ct, completed.ct);
    const sendPhase = phase => request("messages", "POST", mac, {
        pair, id: opaque(), sequence: ++sequence, ct: cipher(),
        activity: { ...activity, phase, approvals: 0, running: phase === "running" ? 1 : 0 }
    });
    await sendPhase("running");
    await request("push-tokens", "PUT", phone, { kind: `activity:${pair}`, token: randomBytes(32).toString("hex") });
    try {
        await sendPhase("completed");
        assert.equal(events.at(-1).event, "update");
        assert.equal(events.at(-1)["content-state"].phase, "completed");
        now += 240_000;
        await sendPhase("running");
        assert.equal(events.at(-1).event, "update");
        assert.equal(events.at(-1)["content-state"].phase, "running");
        await sendPhase("completed");
        now += 300_001;
        for (let i = 0; i < 60 && events.at(-1).event !== "end"; i++)
            await new Promise(resolve => setTimeout(resolve, 25));
        assert.equal(events.at(-1).event, "end");
        assert.ok(events.at(-1)["dismissal-date"] < now / 1000);
        await sendPhase("running");
    } finally { releaseEnd(); }
    for (let i = 0; i < 50 && events.at(-1).event === "end"; i++)
        await new Promise(resolve => setTimeout(resolve, 10));
    assert.equal(events.at(-1).event, "start");
    assert.equal(events.at(-1)["content-state"].phase, "running");
    const starts = () => events.filter(e => e.event === "start").length;
    const initialStarts = starts();
    now += 90_001;
    for (let i = 0; i < 60 && starts() === initialStarts; i++)
        await new Promise(resolve => setTimeout(resolve, 25));
    assert.equal(starts(), initialStarts + 1);
    now += 180_000;
    await sendPhase("running");
    assert.equal(starts(), initialStarts + 1);
    // With no update token and no completion alert, the terminal transition
    // must still wake the phone. A late token gets the latest completed state.
    assert.ok(events.at(-1)["stale-date"] <= Math.floor(now / 1000) + 60);
    now += 8000;
    await sendPhase("completed");
    assert.ok(refreshesSent.includes(sequence));
    await request("push-tokens", "PUT", phone, { kind: `activity:${pair}`, token: randomBytes(32).toString("hex") });
    assert.equal(events.at(-1).event, "update");
    assert.equal(events.at(-1)["content-state"].phase, "completed");
    await sendPhase("running");
    await sendPhase("idle");
    assert.equal(events.at(-1).event, "end");
    assert.ok(events.at(-1)["dismissal-date"] < now / 1000);
    now += 86_400_001;
    assert.deepEqual((await request("inbox", "GET", phone)).messages, []);
    await request(`peers/${pair}`, "DELETE", phone);
    await request("messages", "POST", mac, completed, 404);
    assert.deepEqual((await request("peers", "GET", mac)).pairs, []);
    assert.deepEqual((await request("inbox", "GET", delegated)).pairs, []);
    await request("watch-access", "DELETE", phone);
    await request("inbox", "GET", delegated, null, 401);
});

test("eight-second cold task wakes the phone without an alert and backfills a late activity token", async t => {
    const dir = await mkdtemp(join(tmpdir(), "aistate-relay-"));
    const data = join(dir, "relay.json");
    const pushes = [];
    let now = Date.now();
    let updateResult = 200;
    const options = { file: data, apns: async push => { pushes.push(push); return push.payload.aps.event === "update" ? updateResult : 200; }, now: () => now };
    let relay = createRelay(options).listen(0, "127.0.0.1");
    t.after(async () => {
        await new Promise(resolve => relay.close(resolve));
        await rm(dir, {recursive:true, force:true});
    });
    await once(relay, "listening");

    async function request(path, method = "GET", actor, body, expected = 200) {
        const response = await fetch(`http://127.0.0.1:${relay.address().port}/v1/${path}`, {
            method,
            headers: {
                ...(actor ? { Authorization: `Bearer ${actor.device}.${actor.token}` } : {}),
                ...(body ? { "Content-Type": "application/json" } : {})
            },
            body: body ? JSON.stringify(body) : undefined
        });
        const result = await response.json();
        assert.equal(response.status, expected, JSON.stringify(result));
        return result;
    }

    const mac = await request("devices", "POST", null, { platform: "mac" }, 201);
    const phone = await request("devices", "POST", null, { platform: "iphone" }, 201);
    const { pairing: pair } = await request("pairings", "POST", mac, null, 201);
    await request(`pairings/${pair}/join`, "POST", phone, { publicKey: publicKey(), proof: cipher() });
    await request(`pairings/${pair}/confirm`, "POST", mac, { confirmation: cipher() });
    const register = kind => request("push-tokens", "PUT", phone, {kind, token: randomBytes(32).toString("hex")});
    await register("alert");
    await register("start");
    const focus = opaque(), started = now;
    const send = phase => request("messages", "POST", mac, {
        pair, id: opaque(), sequence: now, ct: cipher(),
        activity: {phase, focus, running: phase === "running" ? 1 : 0, approvals: 0, started, calls: 0, detail: cipher()}
    });
    await send("running");
    const start = pushes.find(p => p.type === "liveactivity").payload.aps;
    assert.equal(start.event, "start");
    assert.equal(start["content-state"].revision, started);
    assert.equal(start["stale-date"], Math.floor(started / 1000) + 60);
    now += 8000;
    await send("completed");
    assert.ok(pushes.some(p => p.type === "background" && p.sequence === now));
    assert.ok(!pushes.some(p => p.type === "alert"));
    now += 1000;
    await send("running");
    assert.equal(pushes.filter(p => p.type === "liveactivity").length, 1);
    now += 1000;
    await send("completed");
    await register(`activity:${pair}`);
    const update = pushes.filter(p => p.type === "liveactivity").at(-1).payload.aps;
    assert.equal(update.event, "update");
    assert.equal(update["content-state"].revision, now);
    assert.equal(update["content-state"].phase, "completed");

    const tokens = async () => JSON.parse(await readFile(data, "utf8")).devices[phone.device].push;
    const key = `activity:${pair}`;
    const original = await tokens();
    updateResult = {status:400, reason:"BadPriority"};
    now += 1000;
    await send("running");
    assert.deepEqual(await tokens(), original);
    for (const reason of ["BadDeviceToken", "DeviceTokenNotForTopic"]) {
        updateResult = {status:400, reason};
        now += 1000;
        await send("completed");
        const current = await tokens();
        assert.equal(current[key], undefined);
        assert.equal(current.alert, original.alert);
        assert.equal(current.start, original.start);
        updateResult = 200;
        now += 1000;
        await send("running");
        assert.equal(pushes.filter(p => p.type === "liveactivity").at(-1).payload.aps.event, "start");
        await register(key);
        assert.ok((await tokens())[key]);
    }
});

test("inline payload checks UTF-8 size, sequence and delivery type", async () => {
    const { pushPayload } = await import("./relay.mjs");
    const item = { sequence: 3, type: "alert", payload: { text: "状态".repeat(100) } };
    const message = { sequence: 3, ct: "x".repeat(3800) };
    assert.equal(pushPayload(item, message), item.payload);
    message.ct = "ciphertext";
    assert.equal(pushPayload(item, message).envelope.ct, message.ct);
    assert.equal(pushPayload({ ...item, type: "liveactivity" }, message), item.payload);
    assert.equal(pushPayload({ ...item, sequence: 4 }, message), item.payload);
});

test("transient restarts preserve a completion slot within the hourly limit", async () => {
    const { canRefresh } = await import("./relay.mjs");
    assert.ok(canRefresh([], false, 0));
    assert.equal(canRefresh([0], false, 101000), false);
    assert.ok(canRefresh([0], false, 120000));
    assert.equal(canRefresh([0, 120000], false, 300000), false);
    assert.ok(canRefresh([0, 120000], true, 200000));
    assert.equal(canRefresh([0, 120000, 200000], true, 300000), false);
});

test("admin activation, isolated sessions, safe tool metadata and device relationships", async t => {
    const { initialize } = await import("./admin.mjs");
    const dir = await mkdtemp(join(tmpdir(), "aistate-console-"));
    const file = join(dir, "test.json");
    const setup = await initialize(file + ".admin");
    await assert.rejects(initialize(file + ".admin"), {code:"EEXIST"});
    let now = Date.parse("2026-12-29T03:00:00Z");
    const sent = [];
    const relay = createRelay({file, now:()=>now, apns: async item => { sent.push(item); return 200; }}).listen(0,"127.0.0.1");
    t.after(async () => {
        await new Promise(resolve => relay.close(resolve));
        await rm(dir, {recursive:true, force:true});
    });
    await once(relay,"listening");
    const base = "http://127.0.0.1:" + relay.address().port;
    const call = async (path, expected, body, cookie="", origin=base) => {
        const res = await fetch(base + path, {method:body?"POST":"GET",headers:{
            "x-aistate":"admin","content-type":"application/json",cookie,origin
        },body: JSON.stringify(body)});
        assert.equal(res.status, expected, path);
        return res;
    };
    const status = "/admin/api/status", login = "/admin/api/login";
    const { code } = setup;
    const credentials = { ...setup, next: opaque(), remember: true };
    assert.equal((await (await call(status,401)).json()).setup,true);
    await call(login,403,credentials,"","https://example.org");
    await call(login,401,{...credentials,code:"no"});
    await call(login,400,{...credentials,next:"short"});
    const session = (await call(login,200,credentials)).headers.get("set-cookie");
    assert.match(session,/HttpOnly.*SameSite=Strict.*Max-Age=2592000/);
    const cookie = session.split(";")[0];
    await call(login,401,credentials);
    assert.equal((await (await call(status, 200, undefined, cookie)).json()).username, setup.username);
    const register = async platform => (await call("/v1/devices",201,{platform})).json();
    const mac = await register("mac"), phone = await register("iphone");
    const auth = user => ({Authorization:"Bearer "+user.device+"."+user.token});
    const post = async (user, path, body) => {
        const r = await fetch(base+"/v1/"+path,{method:"POST",headers:auth(user),body:JSON.stringify(body)});
        assert.ok(r.ok,path);
        return r.json();
    };
    const usage = status + "?usage=1";
    await call(usage,401);
    const report = async () => (await (await call(usage,200,undefined,cookie)).json()).usage;
    const stats = async () => (await report()).rows[0];
    const anonymousID = randomUUID();
    await post(mac,"usage/launch",{anonymousID});
    await post(mac,"usage/launch",{anonymousID});
    await post(phone,"usage/launch",{anonymousID:randomUUID()});
    await post(mac,"usage",{start:now-1000,end:now});
    await post(phone,"usage",{start:now-1000,end:now});
    assert.deepEqual((await report()).funnel,{launches:1,paired:0,active:0,seconds:0});
    assert.equal((await stats()).allActive,2);
    assert.equal((await stats()).seconds,0);
    const {pairing:id} = await post(mac,"pairings",{});
    await post(phone,"pairings/"+id+"/join",{publicKey:publicKey(),proof:cipher()});
    assert.equal((await stats()).pairings,0);
    await post(mac,"pairings/"+id+"/confirm",{confirmation:cipher()});
    assert.equal((await stats()).allActive,1);
    assert.equal((await stats()).pairings,1);
    assert.equal((await stats()).dau,0);
    now += 5000;
    const interval = {start:now-5000,end:now};
    await post(mac,"usage",interval);
    await post(phone,"usage",interval);
    await post(phone,"usage",interval);
    const two = await stats();
    assert.deepEqual((await report()).funnel,{launches:1,paired:1,active:1,seconds:10});
    assert.equal(two.dau,1);
    assert.equal(two.mau,1);
    assert.equal(two.seconds,10);
    assert.equal(two.devices[2].active,0);
    const watch = await post(phone,"watch-access",{});
    await post(watch,"usage",interval);
    const three = await stats();
    assert.equal(three.dau,1);
    assert.equal(three.seconds,15);
    assert.deepEqual(three.devices.map(d=>d.active),[1,1,1]);
    assert.equal((await fetch(base+"/v1/usage",{method:"POST",headers:auth(watch),
        body:JSON.stringify({start:now-999999,end:now})})).status,400);
    const ws = new WebSocket(base.replace("http","ws")+"/v1/desktop/ws",{headers:auth(mac)});
    await once(ws,"message");
    const ct = cipher();
    ws.send(JSON.stringify({sequence:42,ct,phase:"running",running:1,tools:[
        {tool:"codex",group:"verified",phase:"running",running:1,updated:now,private:"private-project"},
        {tool:"unknown",group:"verified",phase:"idle",running:0}
    ]}));
    await once(ws,"message");
    const result = await (await call(status,200,undefined,cookie)).json();
    assert.equal(result.tools.length,1);
    assert.equal(result.tools[0].tool,"codex");
    assert.equal(result.tools[0].online,true);
    assert.equal(result.devices.length,3);
    assert.equal(result.pairs,1);
    for (const secret of [ct,mac.token,phone.device,watch.token,code,"private-project","tokenHash"])
        assert.ok(!JSON.stringify(result).includes(secret));
    const tasks = [
        {focus:opaque(),tool:"workbuddy",phase:"running",calls:3,title:"手表开发者模式"},
        {focus:opaque(),tool:"codebuddy",phase:"running",calls:2,title:"并行任务"}
    ];
    for (const sequence of [43,44,45]) {
        if (sequence === 44) tasks[0].phase = "completed";
        ws.send(JSON.stringify({sequence,ct,phase:"running",running:1,tasks}));
        await once(ws,"message");
    }
    const tokenReply = await fetch(base+"/v1/push-tokens",{method:"PUT",headers:auth(phone),
        body:JSON.stringify({kind:"alert",token:randomBytes(32).toString("hex")})});
    assert.ok(tokenReply.ok);
    for (const task of tasks) task.run = opaque();
    await post(mac,"messages",{pair:id,id:opaque(),sequence:45,ct,tasks});
    await post(mac,"messages",{pair:id,id:opaque(),sequence:46,ct,tasks,
        taskNotices:[{type:"completed",focus:tasks[0].focus,identifier:opaque(),createdAt:now}]});
    ws.close();
    await once(ws,"close");
    const {events} = await (await call(status,200,undefined,cookie)).json();
    assert.ok(!events.some(e=>/\.(dis)?connect$/.test(e.type)));
    assert.equal(events.filter(e=>e.tool==="codebuddy").length,1);
    const buddy = events.filter(e=>e.type==="desktop.state" && e.tool==="workbuddy");
    assert.deepEqual(buddy.map(e=>e.phase),["completed","running"]);
    assert.equal(buddy[0].previous,"running");
    const delivery = events.find(e=>e.type==="apns.result" && e.notice==="completed");
    assert.equal(delivery.title,tasks[0].title);
    assert.equal(delivery.tool,"workbuddy");
    assert.equal(delivery.calls,3);
    const counts = await stats();
    assert.equal(counts.tasks,2);
    assert.equal(counts.alerts,1);
    assert.ok(!JSON.stringify(sent).includes(tasks[0].title));
    assert.ok(!(await readFile(file,"utf8")).includes(tasks[0].title));
    const account = await readFile(file+".admin","utf8");
    for (const secret of [credentials.next,code,cookie.split("=")[1]]) assert.ok(!account.includes(secret));
    const newPass = opaque();
    const changed = await call("/admin/api/password",200,{username:credentials.username,password:credentials.next,next:newPass},cookie);
    await call(status,401,undefined,cookie);
    const newCookie = changed.headers.get("set-cookie").split(";")[0];
    await call("/admin/api/logout",200,{},newCookie);
    await call(status,401,undefined,newCookie);
    const last = await call(login,200,{username:credentials.username,password:newPass});
    now+=9*3600000;
    await call(status,401,undefined,last.headers.get("set-cookie").split(";")[0]);
    for(let i=0;i<8;i++) await call(login,401,{});
    await call(login,429,{});
});

test("feedback survives restart, is deduplicated and only visible to signed-in admins", async t => {
    const { initialize } = await import("./admin.mjs");
    const dir = await mkdtemp(join(tmpdir(), "aistate-feedback-"));
    const file = join(dir, "data.json");
    const setup = await initialize(file + ".admin");
    let now = Date.now(), relay, base;
    async function start() {
        relay = createRelay({file, now: () => now}).listen(0, "127.0.0.1");
        await once(relay, "listening");
        base = "http://127.0.0.1:" + relay.address().port;
    }
    t.after(async () => {
        await new Promise(resolve => relay.close(resolve));
        await rm(dir, {recursive:true, force:true});
    });
    await start();
    async function post(path, body, user, status = 201) {
        const headers = {"content-type":"application/json", "x-aistate":"admin"};
        if (user) headers.authorization = "Bearer " + user.device + "." + user.token;
        const response = await fetch(base + path, {method:"POST", headers, body:JSON.stringify(body)});
        assert.equal(response.status, status, path);
        return response;
    }
    const login = await post("/admin/api/login", {...setup, next:opaque()}, null, 200);
    const cookie = login.headers.get("set-cookie").split(";")[0];
    const mac = await (await post("/v1/devices", {platform:"mac"})).json();
    const phone = await (await post("/v1/devices", {platform:"iphone"})).json();
    const watch = await (await post("/v1/watch-access", {}, phone)).json();
    const input = {requestId:opaque(), message:"  反馈\n<test>  ", contact:" example@example.org ", platform:"iphone"};
    const send = (user, body, status) => post("/v1/feedback", body, user, status);
    await send(null, input, 401);
    await send(watch, input, 403);
    await send(mac, input, 201);
    await send(mac, input, 200);
    await send(mac, {...input, message:"   "}, 400);
    await send(mac, {...input, message:"a".repeat(2001)}, 400);
    await send(mac, {...input, contact:"a".repeat(121)}, 400);
    await send(mac, input, 429);
    for (let i = 1; i <= 20; i++) {
        now += 61000;
        await send(phone, {requestId:opaque(), message:"建议 " + i}, 201);
    }
    await new Promise(resolve => relay.close(resolve));
    await start();
    const url = base + "/admin/api/status";
    assert.equal((await fetch(url+"?feedback=1")).status, 401);
    const read = async query => (await fetch(url+query,{headers:{cookie}})).json();
    assert.equal((await read("")).feedback, undefined);
    const first = (await read("?feedback=1")).feedback;
    assert.equal(first.total, 21);
    assert.equal(first.items.length, 20);
    assert.equal(first.items[0].platform, "iphone");
    assert.equal(first.items[0].message, "建议 20");
    const last = (await read("?feedback=2")).feedback;
    assert.deepEqual(last.items, [{platform:"mac", at:now-20*61000, message:"反馈\n<test>", contact:"example@example.org"}]);
    assert.ok(!(await readFile(file,"utf8")).includes("example@example.org"));
});

test("relay serves health and rejects unknown routes with or without the admin console", async t => {
    const { initialize } = await import("./admin.mjs");
    const dir = await mkdtemp(join(tmpdir(), "aistate-routes-"));
    t.after(() => rm(dir, { recursive: true, force: true }));
    const file = join(dir, "relay.json");
    for (const enabled of [false, true]) {
        if (enabled) await initialize(file + ".admin");
        const server = createRelay({ file }).listen(0, "127.0.0.1");
        await once(server, "listening");
        try {
            const base = "http://127.0.0.1:" + server.address().port;
            assert.equal((await fetch(base + "/health")).status, 200);
            assert.equal((await fetch(base + "/admin/")).status, enabled ? 200 : 404);
            assert.equal((await fetch(base + "/admin/api/status")).status, enabled ? 401 : 404);
            for (const path of ["/", "/unknown", "/admin/unknown", "/admin/api/unknown"]) {
                for (const method of ["GET", "POST"]) {
                    assert.equal((await fetch(base + path, { method })).status, 404, method + " " + path);
                }
            }
        } finally {
            await new Promise(done => server.close(done));
        }
    }
});

test("usage counts paired groups, splits Beijing midnight, persists and prunes without task content", async t => {
    const { createUsage } = await import("./usage.mjs");
    const dir = await mkdtemp(join(tmpdir(),"aistate-usage-"));
    t.after(()=>rm(dir,{recursive:true,force:true}));
    const file = join(dir,"test.usage");
    let now = Date.parse("2026-12-30T15:59:58Z");
    let usage = createUsage(file,()=>now);
    usage.foreground("separate","third","mac",now-1000,now);
    now += 4000;
    usage.foreground("phone","mac","mac",now-4000,now);
    usage.foreground("phone","mac","mac",now-3000,now);
    const tasks=[{run:opaque(),tool:"codex",title:"never store me"}];
    usage.tasks("mac",tasks);
    usage.alert(503);
    usage.flush();
    const saved = await readFile(file,"utf8");
    for (const secret of ["never store me",tasks[0].run,"separate"]) assert.ok(!saved.includes(secret));
    usage = createUsage(file,()=>now);
    usage.tasks("mac",tasks);
    const [today,yesterday] = usage.report().rows;
    assert.deepEqual([today.dau,today.mau,today.seconds,today.tasks,today.failed],[1,2,2,1,1]);
    assert.deepEqual([yesterday.dau,yesterday.seconds],[2,3]);
    now += 86400000;
    assert.equal(usage.report().rows[0].mau,0);
    usage.foreground("phone","phone","iphone",now,now);
    assert.equal(usage.report().rows[0].mau,1);
    now += 61*86400000;
    usage.flush();
    assert.deepEqual(JSON.parse(await readFile(file,"utf8")).days,{});
    assert.equal(usage.report().rows.length,30);
});

test("anonymous launch funnel, confirmed merges, optional watch, unpair and restart", async t => {
    const { createUsage } = await import("./usage.mjs");
    const dir = await mkdtemp(join(tmpdir(),"usage-launch-"));
    t.after(()=>rm(dir,{recursive:true,force:true}));
    const file = join(dir,"stats");
    const state = {devices:{mac:{platform:"mac"}, laptop:{platform:"mac"}, phone:{platform:"iphone"},
        solo:{platform:"mac"}, other:{platform:"iphone"}, watch:{platform:"watch",owner:"phone"}}, pairs:{}};
    let now = Date.parse("2026-12-02T10:00:00Z");
    let usage = createUsage(file,()=>now,state);
    const id = randomUUID();
    for (const device of ["mac","laptop","solo","phone","other"]) assert.ok(usage.launch(device,id));
    assert.equal(usage.launch("mac",randomUUID()),false);
    assert.equal(usage.launch("watch",id),false);
    assert.deepEqual(usage.report().funnel,{launches:3,paired:0,active:0,seconds:0});
    usage.pair(state.pairs.a = {desktop:"mac",phone:"phone",pairedAt:now});
    now += 10000;
    usage.record("phone",now-30000,now);
    usage.pair(state.pairs.b = {desktop:"laptop",phone:"other",pairedAt:now});
    usage.record("other",now,now);
    assert.equal(usage.report().rows[0].dau,2);
    usage.pair(state.pairs.c = {desktop:"laptop",phone:"phone",pairedAt:now});
    usage.flush();
    assert.ok(!(await readFile(file,"utf8")).includes(id));
    usage = createUsage(file,()=>now,JSON.parse(JSON.stringify(state)));
    const today = usage.report().rows[0];
    assert.deepEqual([today.launches,today.pairings,today.dau,today.mau,today.seconds],[2,1,1,1,10]);
    now += 86400000;
    usage = createUsage(file,()=>now,state);
    usage.record("watch",now-1500,now);
    assert.deepEqual(usage.report().funnel,{launches:2,paired:1,active:1,seconds:1});
    assert.equal(usage.report().rows[0].launches,0);
    state.pairs = {};
    now += 86400000;
    assert.equal(usage.record("watch",now,now),false);
    usage.record("mac",now-1000,now);
    assert.equal(usage.report().rows[0].dau,0);
    assert.equal(usage.report().rows[0].allActive,1);
});

test("existing pairs adopt anonymous identities without new conversion events", async t => {
    const {createUsage} = await import("./usage.mjs");
    const dir = await mkdtemp(join(tmpdir(),"usage-upgrade-"));
    t.after(()=>rm(dir,{recursive:true,force:true}));
    const state = {devices:{mac:{platform:"mac"},phone:{platform:"iphone"}},
        pairs:{a:{desktop:"mac",phone:"phone"}}};
    const now = Date.parse("2026-12-05T10:00:00Z");
    const usage = createUsage(join(dir,"stats"),()=>now,state);
    usage.foreground("phone","phone","iphone",now-2000,now);
    usage.pair(state.pairs.a,true);
    const id = randomUUID();
    assert.ok(usage.launch("mac",id));
    assert.ok(usage.record("mac",now-1000,now));
    assert.deepEqual(usage.report().funnel,{launches:1,paired:1,active:1,seconds:3});
    assert.equal(usage.report().rows[0].pairings,0);
    assert.equal(usage.report().rows[0].dau,1);
    const reset = createUsage(join(dir,"fresh"),()=>now,state);
    assert.ok(reset.launch("mac",id));
    assert.deepEqual(reset.report().funnel,{launches:1,paired:1,active:0,seconds:0});
});

test("tokenless queues expire from pairing time and never replay offline notices", async t => {
    const dir = await mkdtemp(join(tmpdir(), "aistate-queue-"));
    const file = join(dir, "relay.json");
    const sent = [];
    let now = Date.now();
    let result = 200;
    const start = () => createRelay({ file, now: () => now, apns: async item => {
        sent.push(item);
        return result;
    }}).listen(0, "127.0.0.1");
    let relay = start();
    const stop = () => new Promise(resolve => relay.close(resolve));
    t.after(async () => { await stop(); await rm(dir, { recursive: true, force: true }); });
    await once(relay, "listening");
    async function post(path, actor, body) {
        const response = await fetch(`http://127.0.0.1:${relay.address().port}/v1/${path}`, {
            method: path === "push-tokens" ? "PUT" : "POST",
            headers: actor ? { Authorization: `Bearer ${actor.device}.${actor.token}` } : {},
            body: JSON.stringify(body)
        });
        assert.ok(response.ok, path);
        return response.json();
    }
    const mac = await post("devices", null, { platform: "mac" });
    const phone = await post("devices", null, { platform: "iphone" });
    const { pairing: pair } = await post("pairings", mac);
    await post(`pairings/${pair}/join`, phone, { publicKey: publicKey(), proof: cipher() });
    await post(`pairings/${pair}/confirm`, mac, { confirmation: cipher() });
    const queue = async () => Object.values(JSON.parse(await readFile(file, "utf8")).deliveries);
    const register = (kind, token = opaque()) => post("push-tokens", phone, { kind, token });
    const notify = () => post("messages", mac, { pair, id: opaque(), sequence: ++now, ct: cipher(),
        notice: { type: "completed", focus: opaque() } });
    await notify();
    assert.equal((await queue()).length, 1);
    now += 5000;
    await register("alert");
    assert.equal(sent.length, 1);
    await register("alert", null);
    for (let i = 0; i < 10; i++) await notify();
    assert.equal((await queue()).length, 10);
    await stop();
    now += 120_000;
    relay = start();
    await once(relay, "listening");
    assert.equal((await queue()).length, 0);
    await notify();
    await post("messages", mac, { pair, id: opaque(), sequence: ++now, ct: cipher(),
        activity: {phase: "running", focus: opaque(), running: 1, approvals: 0, started: now, calls: 1, detail: cipher()} });
    assert.equal((await queue()).length, 0);
    await register("alert");
    assert.equal(sent.length, 1);
    await register("start");
    assert.equal(sent.at(-1).payload.aps.event, "start");
    result = 503;
    await notify();
    assert.equal((await queue())[0].attempt, 1);
    await register("alert", null);
    assert.equal((await queue()).length, 0);
});
