import { createPrivateKey, sign } from "node:crypto";
import { readFileSync } from "node:fs";
import { connect } from "node:http2";

export function createAPNs(env = process.env) {
    if (!env.APNS_KEY_FILE) return null;
    for (const name of ["APNS_TEAM_ID", "APNS_KEY_ID", "APNS_TOPIC"]) {
        if (!env[name]) throw new Error(`${name} is required when APNS_KEY_FILE is set`);
    }
    const key = createPrivateKey(readFileSync(env.APNS_KEY_FILE));
    const connections = new Map();
    let token;
    let expires = 0;
    function providerToken() {
        if (Date.now() < expires) return token;
        const header = Buffer.from(JSON.stringify({ alg: "ES256", kid: env.APNS_KEY_ID })).toString("base64url");
        const payload = Buffer.from(JSON.stringify({
            iss: env.APNS_TEAM_ID, iat: Math.floor(Date.now() / 1000)
        })).toString("base64url");
        const message = `${header}.${payload}`;
        const signature = sign("sha256", Buffer.from(message), { key, dsaEncoding: "ieee-p1363" });
        token = `${message}.${signature.toString("base64url")}`;
        expires = Date.now() + 45 * 60_000;
        return token;
    }
    return async ({ deviceToken, type, priority, collapse, payload, expires, environment = env.APNS_ENV }) => {
        if (env.AISTATE_STAGE === "test" && environment !== "sandbox") return 400;
        const origin = environment === "production"
            ? "https://api.push.apple.com" : "https://api.sandbox.push.apple.com";
        let connection = connections.get(origin);
        if (!connection || connection.closed || connection.destroyed) {
            connection = connect(origin);
            connections.set(origin, connection);
            const active = connection;
            active.on("error", () => active.destroy());
            active.on("goaway", () => active.close());
        }
        return new Promise((resolve, reject) => {
            const request = connection.request({
                ":method": "POST", ":path": `/3/device/${deviceToken}`,
                authorization: `bearer ${providerToken()}`,
                "apns-topic": env.APNS_TOPIC + (type === "liveactivity" ? ".push-type.liveactivity" : ""),
                "apns-push-type": type,
                "apns-priority": String(priority),
                "apns-collapse-id": collapse,
                "apns-expiration": String(Math.floor(expires / 1000))
            });
            let status;
            request.setTimeout(8000, () => request.destroy(new Error("APNs request timed out")));
            request.on("response", headers => { status = headers[":status"]; });
            let body = "";
            request.setEncoding("utf8");
            request.on("data", chunk => {
                if (status === 400 && body.length < 1024) body += chunk.slice(0, 1024);
            });
            request.once("error", reject);
            request.once("end", () => {
                if (status !== 400) return resolve(status ?? 503);
                let reason;
                try { reason = JSON.parse(body).reason; } catch { /* Unknown 400: keep token. */ }
                resolve({ status, reason });
            });
            request.end(JSON.stringify(payload));
        });
    };
}
