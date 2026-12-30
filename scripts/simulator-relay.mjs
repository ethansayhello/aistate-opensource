// Daily tests use the production relay with a local delivery adapter, never APNs.
import { spawn } from "node:child_process";
import { writeFileSync } from "node:fs";
import { createRelay } from "../server/relay.mjs";

const [dir, phone, bundle] = process.argv.slice(2);
if (!/^[-A-F0-9]{36}$/i.test(phone) || !bundle.startsWith("com.aistate.daily")) throw Error("Expected QA simulator");
const server = createRelay({
    file: dir + "/relay.json", logSnapshots: true,
    apns: async ({ payload, type }) => {
        if (type === "liveactivity") return 400; // ActivityKit is exercised via live snapshots.
        // The foreground notification delegate fetches the newest snapshot before
        // completing delivery. Keep the local HTTP event loop responsive.
        const child = spawn("xcrun", ["simctl", "push", phone, bundle, "-"],
            { stdio: ["pipe", "ignore", "inherit"], timeout: 10000 });
        child.stdin.on("error", () => {});
        child.stdin.end(JSON.stringify(payload));
        const status = await new Promise((resolve, reject) => {
            child.once("error", reject);
            child.once("close", resolve);
        });
        console.log("simctl push", payload.notice ?? "refresh", status);
        return status === 0 ? 200 : 503;
    }
});
server.listen(0, "127.0.0.1", () => writeFileSync(dir + "/address", "http://127.0.0.1:" + server.address().port));
