import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { once } from "node:events";
import { randomBytes, scryptSync } from "node:crypto";
import { createRelay } from "./relay.mjs";

test("public staging admin has isolated HTTPS session, redirect and logout", async t => {
    const dir = await mkdtemp(join(tmpdir(), "staging-"));
    const file = join(dir, "relay.json");
    const username = randomBytes(10).toString("hex");
    const password = randomBytes(24).toString("hex");
    const salt = randomBytes(32).toString("hex");
    const hash = scryptSync(password, salt, 64, { N: 32768, r: 8, p: 3, maxmem: 64 * 1024 * 1024 });
    await writeFile(file + ".admin", JSON.stringify({ salt, password: hash.toString("hex"), sessions: [] }), {mode: 0o600});
    delete process.env.AISTATE_ADMIN_USERNAME;
    const legacy = createRelay({ file }).listen(0, "127.0.0.1");
    await once(legacy, "listening");
    try {
        const status = await fetch(`http://127.0.0.1:${legacy.address().port}/admin/api/status`);
        assert.equal(status.status, 503);
    } finally {
        await new Promise(done => legacy.close(done));
    }
    process.env.AISTATE_ADMIN_USERNAME = username;
    process.env.AISTATE_STAGE = "test";
    const server = createRelay({file}).listen(0, "127.0.0.1");
    t.after(async () => {
        await new Promise(done => server.close(done));
        await rm(dir, {recursive:true,force:true});
    });
    await once(server, "listening");
    const base = "http://127.0.0.1:"+server.address().port+"/admin";
    const get = (path, cookie="") => fetch(base+path, {headers:{cookie}, redirect:"manual"});
    const post = (path, body, cookie="") => fetch(base+"/api/"+path, {method:"POST",
        headers:{"x-aistate":"admin","content-type":"application/json",cookie},body:JSON.stringify(body)});
    assert.equal((await get("")).headers.get("location"),"/test/admin/");
    assert.match(await (await get("/")).text(),/AIState · 测试/);
    assert.equal((await post("login", {password})).status, 401);
    assert.equal((await post("login", {username: randomBytes(10).toString("hex"), password})).status, 401);
    assert.equal((await post("login", {username, password: randomBytes(24).toString("hex")})).status, 401);
    const response = await post("login", {username, password});
    assert.equal(response.status,200);
    const value = response.headers.get("set-cookie");
    assert.match(value,/^__Secure-AIStateTest=[\w-]{43}; HttpOnly; Path=\/test\/admin\/; SameSite=Strict; Secure/);
    const cookie = value.split(";")[0];
    assert.equal((await get("/api/status",cookie.replace("__Secure-AIStateTest","__Host-AIStateAdmin"))).status,401);
    assert.equal((await get("/api/status",cookie)).status,200);
    assert.equal((await post("logout",{},cookie)).status,200);
    assert.equal((await get("/api/status",cookie)).status,401);
});
