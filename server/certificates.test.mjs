import test from "node:test";
import assert from "node:assert/strict";
process.env.AISTATE_CERT_DOMAIN = "example.org";
process.env.AISTATE_RELAY_HOST = "192.0.2.1";
const { report, certificateReport } = await import("./certificates.mjs");
test("expiry, renewal failure and recovery are independent", () => {
    const now = Date.now();
    const ok = {valid:true, checked:now, last:now, active:true, expires:now+5*86400000};
    const snapshot = {"example.org":ok, "192.0.2.1":{...ok,failed:true}};
    const [domain, ip] = report(snapshot,now);
    assert.deepEqual(domain.alerts, ["证书即将到期"]);
    assert.equal(ip.days,5);
    assert.deepEqual(ip.alerts,["最近续期失败"]);
    snapshot[ip.host] = ok;
    assert.deepEqual(report(snapshot, now)[1].alerts, []);
    assert.ok(report(snapshot,now+6*86400000)[1].alerts.includes("证书已过期"));
    assert.ok(certificateReport("/missing/status.json",now).every(c=>c.alerts.length));
    assert.equal(certificateReport(undefined,now),undefined);
});
