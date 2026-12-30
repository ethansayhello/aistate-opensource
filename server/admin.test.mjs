import assert from "node:assert/strict";
import { mkdtemp, readFile, rm, stat } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { initialize } from "./admin.mjs";

test("each installation gets distinct credentials and stores only password and code hashes", async t => {
    const dir = await mkdtemp(join(tmpdir(), "admin-init-"));
    t.after(() => rm(dir, { recursive: true, force: true }));
    const file = join(dir, "first.admin");
    const first = await initialize(file);
    const second = await initialize(join(dir, "second.admin"));
    for (const key of ["username", "password", "code"]) {
        assert.ok(first[key] && second[key] && first[key] !== second[key]);
    }
    const contents = await readFile(file, "utf8");
    assert.equal(JSON.parse(contents).username, first.username);
    assert.ok(!contents.includes(first.password) && !contents.includes(first.code));
    if (process.platform !== "win32") assert.equal((await stat(file)).mode & 0o777, 0o600);
});
