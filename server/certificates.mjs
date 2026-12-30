import { connect, checkServerIdentity } from "node:tls";
import { execFileSync } from "node:child_process";
import { readFileSync, writeFileSync, renameSync } from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

const day = 86400000;
const domain = process.env.AISTATE_CERT_DOMAIN;
const targets = [
    { host: domain, alias: "www." + domain, unit: "aistate-domain-renew", warn: 14 },
    { host: process.env.AISTATE_RELAY_HOST, unit: "aistate-renew", warn: 2 }
].filter(target => target.host);

export function report(snapshot, now) {
    return targets.map(({host, alias, warn}) => {
        const s = snapshot?.[host] ?? {};
        const alerts = [];
        const days = s.expires ? (s.expires - now) / day : null;
        if (!s.checked || now - s.checked > 900000) alerts.push("监控数据缺失或过期");
        if (!s.valid) alerts.push("证书验证失败");
        if (days !== null && days <= warn) alerts.push(days <= 0 ? "证书已过期" : "证书即将到期");
        if (!s.active) alerts.push("续期定时器未运行");
        if (s.failed) alerts.push("最近续期失败");
        if (!s.last || now - s.last > day) alerts.push("24 小时内无续期检查记录");
        return { host, alias, checked:s.checked, issued:s.issued, expires:s.expires,
            days:days === null ? null : Math.floor(days * 10) / 10,
            last:s.last, failed:s.failed, changed:s.changed, alerts };
    });
}

function read(file) {
    try { return JSON.parse(readFileSync(file, "utf8")); } catch { return {}; }
}
export function certificateReport(file, now) {
    return file ? report(read(file), now) : undefined;
}

function probe(host, alias) {
    return new Promise(resolve => {
        // Read the served leaf even on expiration. Never send application data.
        const socket = connect({ host:"127.0.0.1", port:443, servername:alias ? host : "",
            rejectUnauthorized:false, checkServerIdentity:(_, cert) => checkServerIdentity(host, cert) });
        socket.setTimeout(5000, () => socket.destroy());
        socket.on("error", () => socket.destroy());
        socket.on("close", () => resolve({valid:false}));
        socket.once("secureConnect", () => {
            const cert = socket.getPeerCertificate();
            resolve({valid:socket.authorized && (!alias || !checkServerIdentity(alias, cert)),
                issued:Date.parse(cert.valid_from), expires:Date.parse(cert.valid_to), fingerprint:cert.fingerprint256});
            socket.destroy();
        });
    });
}

function property(unit, name) {
    return execFileSync("systemctl", ["show", unit, "--value", "-p", name],
        {encoding:"utf8", timeout:4000, env:{...process.env, LC_ALL:"C", TZ:"UTC"}}).trim();
}

async function collect(file) {
    if (!targets.length) throw new Error("Missing certificate monitor targets");
    const previous = read(file), next = {};
    for (const {host, unit, alias} of targets) {
        const old = previous[host] ?? {};
        const cert = await probe(host, alias);
        const entry = next[host] = { ...old, ...cert, checked:Date.now(), active:false };
        if (cert.valid && old.fingerprint && old.fingerprint !== cert.fingerprint) entry.changed = entry.checked;
        try {
            entry.last = Date.parse(property(unit+".service", "ExecMainExitTimestamp")) || null;
            entry.failed = property(unit+".service", "Result") !== "success";
            entry.active = property(unit+".timer", "ActiveState") === "active";
        } catch { entry.active = false; }
    }
    for (const item of report(next, Date.now())) {
        if (item.alerts.length) console.error("<3>"+item.host+" "+item.alerts.join("、"));
    }
    writeFileSync(file+".tmp", JSON.stringify(next), {mode:0o644});
    renameSync(file+".tmp", file);
}
if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) await collect(process.argv[2]);
