import { createHmac, randomBytes } from "node:crypto";
import { existsSync, readFileSync, renameSync, writeFileSync } from "node:fs";

const day = 86400000;
const dayOf = stamp => Math.floor((stamp + 8 * 3600000) / day);
const date = n => new Date(n * day).toISOString().slice(0, 10);
const platforms = ["mac", "iphone", "watch"];

// No account IDs, titles, tokens or request text in the statistics store.
export function createUsage(file, now, state = {devices:{}, pairs:{}}) {
    const data = existsSync(file) ? JSON.parse(readFileSync(file, "utf8")) :
        { salt: randomBytes(32).toString("hex"), since: dayOf(now()), days: {} };
    const key = value => createHmac("sha256", data.salt).update(value).digest("hex").slice(0,32);
    let dirty = false, lastDay;
    function prune() {
        const today = dayOf(now());
        if (today === lastDay) return;
        lastDay = today;
        for (const n of Object.keys(data.days)) {
            if (+n < today - 59) { delete data.days[n]; dirty = true; }
            else if (+n < today - 1 && data.days[n].through) {
                delete data.days[n].through;
                delete data.days[n].runs;
                dirty = true;
            }
        }
    }
    function bucket(n) {
        prune();
        return data.days[n] ??= { users:{}, through:{}, runs:{}, tasks:0, alerts:0, failed:0,
            ms:{mac:0,iphone:0,watch:0} };
    }
    // Bind a client ID to its authenticated installation. Only a verified
    // pairing can join two existing identities, never an ID supplied by a peer.
    function merge(old, owner) {
        if (old === owner) return;
        const from = key("user:" + old), to = key("user:" + owner);
        for (const row of Object.values(data.days)) {
            if (row.time?.[from] !== undefined) {
                row.time[to] = (row.time[to] ?? 0) + row.time[from];
                delete row.time[from];
                dirty = true;
            }
            for (const group of [row.users, row.launches, row.paired, row.all]) {
                if (!group?.[from]) continue;
                group[to] = (group[to] ?? 0) | group[from];
                delete group[from];
                dirty = true;
            }
        }
        for (const actor of Object.values(state.devices)) {
            if (actor.usageID === old) actor.usageID = owner;
        }
    }
    function launch(device, uuid) {
        const actor = state.devices[device];
        if (!actor || !["mac","iphone"].includes(actor.platform) ||
            typeof uuid !== "string" || !/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(uuid)) return false;
        // The device record can outlive a rotated or reset statistics file.
        const install = createHmac("sha256", device).update(uuid.toLowerCase()).digest("hex").slice(0,32);
        if (actor.installID && actor.installID !== install) return false;
        actor.installID = install;
        actor.usageID ??= install;
        const launches = bucket(dayOf(now())).launches ??= {};
        const user = key("user:" + actor.usageID);
        launches[user] = (launches[user] ?? 0) | (actor.platform === "mac" ? 1 : 2);
        dirty = true;
        return true;
    }
    function pair({desktop,phone}, initial = false) {
        const mac = state.devices[desktop], mobile = state.devices[phone];
        if (!mac || !mobile) return;
        const owner = mac.usageID ?? mobile.usageID ?? randomBytes(16).toString("hex");
        if (mobile.usageID && mobile.usageID !== owner) merge(mobile.usageID, owner);
        if (initial && !mobile.usageID) merge(phone, owner); // pre-upgrade DAU
        mac.usageID = mobile.usageID = owner;
        if (!initial) {
            (bucket(dayOf(now())).paired ??= {})[key("user:" + owner)] = 1;
            dirty = true;
        }
    }
    function record(device, start, end) {
        const actor = state.devices[device];
        if (!actor) return false;
        const root = actor.owner ?? device;
        const owner = state.devices[root]?.usageID;
        if (!owner) return false;
        let since = Infinity;
        for (const p of Object.values(state.pairs)) {
            if (p.desktop === root || p.phone === root) since = Math.min(since, p.pairedAt ?? 0);
        }
        if (actor.platform === "watch" && since === Infinity) return false;
        return foreground(owner, device, actor.platform, start, end, since);
    }
    function foreground(owner, device, platform, start, end, since = 0) {
        const stamp = now();
        if (!platforms.includes(platform) || !Number.isSafeInteger(start) || !Number.isSafeInteger(end)
            || end < start || end - start > 65000 || end > stamp + 30000 || start < stamp - 300000) return false;
        const user = key("user:" + owner), source = key("device:" + device);
        end = Math.min(end, stamp);
        start = Math.min(start, end);
        for (let n = dayOf(start); n <= dayOf(end); n++) {
            const row = bucket(n);
            const from = Math.max(start, n * day - 28800000, row.through[source] ?? 0);
            const to = Math.min(end, (n + 1) * day - 28800000);
            if (to < from) continue;
            const mask = 1 << platforms.indexOf(platform);
            const all = row.all ??= {...row.users};
            all[user] = (all[user] ?? 0) | mask;
            if (to >= since) {
                row.users[user] = (row.users[user] ?? 0) | mask;
                const elapsed = to - Math.max(from, since);
                row.ms[platform] += elapsed;
                const time = row.time ??= {};
                time[user] = (time[user] ?? 0) + elapsed;
            }
            row.through[source] = to;
            dirty = true;
        }
        return true;
    }
    function tasks(device, items) {
        if (!Array.isArray(items)) return;
        const today = dayOf(now()), row = bucket(today);
        for (const item of items.slice(0,40)) {
            if (!/^[0-9a-f]{32}$/.test(item?.run) || !["codex","workbuddy","codebuddy"].includes(item.tool)) continue;
            const id = key("run:" + device + ":" + item.run);
            if (row.runs[id] || data.days[today-1]?.runs?.[id]) continue;
            row.runs[id] = true;
            row.tasks++;
            dirty = true;
        }
    }
    function alert(status) {
        bucket(dayOf(now()))[status === 200 ? "alerts" : "failed"]++;
        dirty = true;
    }
    function flush() {
        prune();
        if (!dirty) return;
        try {
            writeFileSync(file+".tmp", JSON.stringify(data), {mode:0o600});
            renameSync(file+".tmp",file);
            dirty = false;
        } catch { console.error("usage persistence failed"); }
    }
    function report() {
        prune();
        const today = dayOf(now()), rows = [];
        const unique = new Set(), macs = new Set(), paired = new Set();
        for (const p of Object.values(state.pairs)) {
            const owner = state.devices[p.desktop]?.usageID;
            if (owner) paired.add(key("user:" + owner));
        }
        for (let n = Math.max(data.since, today - 59); n <= today; n++) {
            if (date(n).endsWith("-01")) unique.clear();
            const row = data.days[n], users = Object.values(row?.users ?? {});
            for (const id of Object.keys(row?.users ?? {})) unique.add(id);
            if (n < today - 29) continue;
            const launched = Object.keys(row?.launches ?? {}).filter(id => row.launches[id] & 1);
            for (const id of launched) macs.add(id);
            for (const id of [...Object.keys(row?.paired ?? {}), ...Object.keys(row?.users ?? {})]) paired.add(id);
            const devices = platforms.map((platform,i) => ({
                platform, active:users.filter(mask => mask & (1 << i)).length,
                seconds:Math.floor((row?.ms[platform] ?? 0) / 1000)
            }));
            rows.push({date:date(n), launches:launched.length, pairings:Object.keys(row?.paired ?? {}).length,
                allActive:Object.keys(row?.all ?? row?.users ?? {}).length, dau:users.length, mau:unique.size, devices,
                seconds:Math.floor(platforms.reduce((total,p) => total+(row?.ms[p] ?? 0),0)/1000),
                tasks:row?.tasks ?? 0, alerts:row?.alerts ?? 0, failed:row?.failed ?? 0});
        }
        const active = [...macs].filter(id => data.days[today]?.users[id]);
        const funnel = { launches:macs.size, paired:[...macs].filter(id => paired.has(id)).length, active:active.length,
            seconds:Math.floor(active.reduce((sum,id) => sum + (data.days[today].time?.[id] ?? 0),0)/1000) };
        return { since:date(data.since), funnel, rows:rows.reverse() };
    }
    return {launch, pair, record, foreground, tasks, alert, report, flush};
}
