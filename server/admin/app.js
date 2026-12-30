"use strict";
const $ = s => document.querySelector(s);
const paths = {
    grid:"M3 3h7v7H3z M14 3h7v7h-7z M3 14h7v7H3z M14 14h7v7h-7z",
    terminal:"M3 4h18v16H3z M7 9l3 3-3 3 M13 15h4",
    phone:"M6 2h12v20H6z M11 18h2",
    feedback:"M4 4h16v13h-9l-6 4v-4H4z M8 9h8 M8 13h5",
    log:"M5 2h14v20H5z M9 7h6 M9 12h6 M9 17h4",
    refresh:"M20 11a8 8 0 1 0-2 7 M20 4v7h-7",
    pulse:"M2 12h5l3-8 4 16 3-8h5"
};
const icon = k => '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="' + paths[k] + '"/></svg>';
for (const el of document.querySelectorAll("[data-icon]")) el.insertAdjacentHTML("afterbegin",icon(el.dataset.icon));
const nav = [...document.querySelectorAll("nav button")];
const esc = v => String(v ?? "—").replaceAll("&","&amp;").replaceAll("<","&lt;").replaceAll(">","&gt;");
const tag = (s, tone="") => '<span class="tag '+tone+'">'+esc(s)+'</span>';
const time = t => t ? new Date(t).toLocaleString("zh-CN",{hour12:false}) : "—";
const phases = { running:"运行中", awaiting_approval:"待确认", waiting_reply:"等待回复", error:"出错", stale:"可能已停止", completed:"已完成", idle:"空闲" };
const groups = {verified:"采集正常",pending:"待验证",disabled:"已关闭"};
const tools = {codex:"Codex",codebuddy:"CodeBuddy",workbuddy:"WorkBuddy"};
const platforms = {mac:"Mac",iphone:"iPhone",watch:"Apple Watch"};
const events = {"desktop.state":"任务变化","pair.add":"设备绑定","pair.remove":"设备解绑","apns.result":"推送响应","auth.login":"管理员登录","auth.changed":"密码已更新","auth.failed":"登录失败","service.start":"服务启动"};
const channel = {alert:"通知",background:"后台刷新",liveactivity:"实时活动"};
const activity = {update:"更新",start:"启动",end:"结束"};
const notices = {...phases,approval:"待确认",resolved:"已处理"};
let feedbackPage = 1, refreshPending = false;
let page = 0, data, loading = false, epoch = 0;
function reset(setup) {
    epoch++;
    data = null;
    $("#accountName").textContent = "";
    $("dialog").close();
    $("#desk").hidden = true;
    $("#section").replaceChildren();
    $("#gate").hidden = false;
    $("#setup").disabled = $("#setup").hidden = !setup;
    $("#hint").textContent = setup ? "首次登录需验证激活码并修改初始密码" : "登录查看服务与设备状态";
    $("#signin button").textContent = setup ? "激活并登录" : "登录";
    for (const form of document.forms) { form.reset(); form.querySelector("p[role=alert]").textContent = ""; }
}
function select(i) {
    if (data) delete data.feedback;
    page = i;
    feedbackPage = 1;
    if (page === 4 || page === 5) refresh();
    nav.forEach((el,n) => el.classList.toggle("active", n === page));
    $("header h1").textContent = nav[page].textContent;
    $("#section").innerHTML = (page === 3 ? '<div class="filters"><input type="search" aria-label="搜索日志" placeholder="搜索工具、任务标题或状态"><select aria-label="日志筛选"><option value="">全部事件</option><option value="apns">推送</option><option value="desktop">工具</option><option value="auth">登录与安全</option><option value="device">设备</option><option value="error">异常</option></select></div>' : "") + '<div id="view"></div>';
    if (page === 3) { $(".filters input").oninput = render; $(".filters select").onchange = render; }
    render();
}
function table(title, headers, rows, target) {
    const more = target && !page ? '<button data-page="'+target+'">查看全部 →</button>' : "";
    return '<article><div class="row"><h2>'+title+'</h2>'+more+'</div><div class="scroll"><table><thead><tr>'+
        headers.map(h=>'<th>'+h+'</th>').join("")+'</tr></thead><tbody>'+
        (rows.length ? rows.map(row=>'<tr>'+row.map(v=>'<td>'+v+'</td>').join("")+'</tr>').join("") :
            '<tr><td colspan="'+headers.length+'" class="empty">暂无记录</td></tr>')+'</tbody></table></div></article>';
}
function render() {
    if (!data) return;
    const d = data;
    const uptime = Math.floor((d.time - d.started)/60000);
    const macs = d.devices.filter(v=>v.platform==="mac" && v.online);
    const running = macs.reduce((total,v)=>total+(v.running||0),0);
    const slice = rows => page ? rows : rows.slice(0,5);
    let html = "";
    if (!page) {
        const cards = [["服务状态","运行正常",Math.floor(uptime/60)+" 小时 "+uptime%60+" 分钟","pulse"],
            ["运行任务",running,macs.length+" 台 Mac 在线","terminal"],["绑定设备",d.devices.length,d.pairs+" 组电脑与手机配对","phone"],
            ["待推送",d.queue,d.apns?"APNs 已配置":"APNs 未配置","log"]];
        html = '<div class="metrics">'+cards.map(([label,n,hint,k])=>'<div class="card">'+icon(k)+'<p>'+label+'</p><strong>'+n+'</strong><small>'+hint+'</small></div>').join("")+'</div>';
    }
    if (!page && d.certificates) {
        html += table("HTTPS 证书", ["访问地址","到期时间","剩余天数","本期签发","最近续期检查","最近检测到换证","监控状态"],
            d.certificates.map(c => [
                esc(c.host)+(c.alias ? "<br>"+esc(c.alias) : ""), time(c.expires), c.days ?? "—", time(c.issued),
                (c.failed ? tag("失败","warn") : c.last ? tag("成功","ok") : "暂无记录")+"<br>"+time(c.last),
                time(c.changed), tag(c.alerts.length ? "告警" : "正常", c.alerts.length ? "warn" : "ok")+"<br>"+time(c.checked)
            ]));
    }
    if (page === 0 || page === 1) {
        html += table("工具状态",["工具","所属 Mac","采集状态","当前任务","运行数","最近事件"],slice(d.tools).map(t=>[
            "<b>"+esc(tools[t.tool])+"</b>","<code>"+esc(t.mac)+"</code>",
            t.online ? tag(groups[t.group],t.group==="verified"?"ok":t.group==="pending"?"warn":"") : tag("电脑离线"),
            !t.online || t.group==="disabled" ? "—" : tag(phases[t.phase],({running:"run",completed:"ok",error:"bad",awaiting_approval:"warn",waiting_reply:"warn"})[t.phase]),
            t.online && t.group!=="disabled"? t.running:"—",time(t.updated)
        ]),1);
        if(page) html += "<p>每行代表一个已接入的工具实例。当前任务显示优先级最高的可见状态，最近事件只统计当前可见任务。</p>";
    }
    if(page === 2) {
        html += table("绑定设备",["平台","设备编号","配对对象","连接状态","通知","最近通信"],d.devices.map(v=>[
            "<b>"+esc(platforms[v.platform])+"</b>","<code>"+esc(v.id)+"</code>",v.links.map(x=>"<code>"+esc(x)+"</code>").join("<br>"),
            v.platform==="watch"?tag("已授权","run"):v.online?tag("在线","ok"):tag("未保持连接"),
            v.platform==="iphone"?(v.push?"已注册":"未注册"):"—",time(v.seen)
        ]));
        html += "<p>编号已脱敏。Apple Watch 可通过 iPhone 同步，最近通信仅统计设备直接访问云端的时间。</p>";
    }
    if(!page || page===3) {
        const q = $(".filters input")?.value.trim().toLowerCase() || "";
        const filter = $(".filters select")?.value;
        const rows = d.events.filter(e => !/^(mac|iphone)\.(connect|disconnect)$/.test(e.type)).map(e=>{
            const failed = e.type==="auth.failed" || e.status>=400 || e.phase==="error";
            const state = [e.previous!==e.phase && phases[e.previous],phases[e.phase]].filter(Boolean).join(" → ");
            const detail = [state, e.calls!=null && e.calls+" 次调用", e.mac && "Mac "+e.mac,
                e.running!=null && "运行 "+e.running+" 项", channel[e.channel], activity[e.activity],
                notices[e.notice]!==state && notices[e.notice], e.status && "HTTP "+e.status,
                e.elapsed!=null && e.elapsed+" ms"].filter(Boolean).join(" · ");
            return {type:e.type,failed,values:[time(e.at),events[e.type],tools[e.tool],e.title,detail || "—"]};
        }).filter(r=>(!filter || (filter==="error"?r.failed:filter==="device"?r.type.startsWith("pair."):r.type.startsWith(filter+"."))) && r.values.join(" ").toLowerCase().includes(q));
        html += table(page?"事件日志":"最近事件",["时间","事件","工具","任务标题","状态详情"],
            slice(rows).map(({values:[at,name,tool,title,detail],failed})=>[at,tag(name,failed?"bad":"run"),
                tool?tag(tool,"run"):"—",'<span class="task-title">'+esc(title)+'</span>',
                '<span class="event-detail">'+esc(detail)+'</span>']),3);
        if(page) html+="<p>仅显示本次服务启动后最近 500 条事件，已匹配 "+rows.length+" 条。</p>";
        else html+='<article><div class="row"><h2>服务信息</h2></div><div class="info">'+[["启动时间",time(d.started)],["运行环境","Node.js "+d.version],["进程内存",Math.round(d.memory/1048576)+" MB"],["推送服务",d.apns?"已配置":"未配置"]].map(([k,v])=>"<div><small>"+k+"</small>"+esc(v)+"</div>").join("")+"</div></article>";
    }
    if (page === 4) {
        const box = d.feedback;
        if (!box || box.page !== feedbackPage) html = "<p>正在加载反馈…</p>";
        else {
            const pages = Math.max(1, Math.ceil(box.total / box.size));
            html = table("用户留言 · " + box.total, ["提交时间","来源","反馈内容","联系方式"],
                box.items.map(item => [time(item.at),tag(platforms[item.platform],"run"),
                    '<span class="feedback-body">'+esc(item.message)+'</span>',
                    '<span class="feedback-contact">'+esc(item.contact || "未填写")+'</span>']));
            html += '<div class="pager"><button id="prev" '+(box.page<=1?"disabled":"")+'>上一页</button>'+
                '<span>'+box.page+' / '+pages+'</span><button id="next" '+(box.page>=pages?"disabled":"")+'>下一页</button></div>';
        }
    }
    if (page === 5) html = d.usage ? usageView(d.usage) : "<p>正在加载用户统计…</p>";
    const alarms = (d.certificates || []).filter(c => c.alerts.length);
    if (alarms.length) html = '<div role="alert" class="cert-alert"><strong>HTTPS 证书告警</strong>'+
        alarms.map(c => '<div>'+esc(c.host)+' · '+esc(c.alerts.join("、"))+'</div>').join("")+'</div>'+html;
    $("#view").innerHTML = html;
    if (page === 4 && $("#prev")) {
        $("#prev").onclick = () => { feedbackPage--; render(); refresh(); };
        $("#next").onclick = () => { feedbackPage++; render(); refresh(); };
    }
    for (const el of document.querySelectorAll("[data-page]")) el.onclick=()=>select(Number(el.dataset.page));
}
async function refresh() {
    if(loading) { refreshPending = true; return; }
    const current = epoch;
    loading = true;
    try {
        const res = await fetch("./api/status" + (page === 5 ? "?usage=1" : page === 4 ? "?feedback=" + feedbackPage : ""),{signal:AbortSignal.timeout(8000)});
        const d = await res.json();
        if(current !== epoch) return;
        if(res.status===401) return reset(d.setup);
        if (res.status === 503 && d.error) {
            reset(false);
            $("#signin [role=alert]").textContent = d.error;
            return;
        }
        if(!res.ok) throw Error();
        if(page !== 4) delete d.feedback;
        data=d;
        $("#accountName").textContent = d.username;
        $("#gate").hidden=true;
        $("#desk").hidden=false;
        $("#notice").textContent="";
        $("#stamp").textContent="更新于 "+time(d.time).split(" ").pop();
        if(!$("#view")) select(0);
        else render();
    } catch {
        if(!data) reset(false);
        $(data?"#notice":"#signin [role=alert]").textContent="无法刷新服务状态，请检查网络后重试。";
        if(data) $("#view").replaceChildren();
    } finally {
        loading=false;
        if(refreshPending) { refreshPending=false; refresh(); }
    }
}
async function post(path, body) {
    const res=await fetch("./api/"+path,{method:"POST",headers:{"content-type":"application/json","x-aistate":"admin"}, body:JSON.stringify(body)});
    if(!res.ok) {
        const d=await res.json();
        if(d.setup!==undefined && d.setup!==!$("#setup").disabled) reset(d.setup);
        throw Error(res.status===429?"尝试过于频繁，请稍后重试":d.error || "操作失败，请刷新页面");
    }
}
for(const form of document.forms) form.onsubmit=async ev=>{
    ev.preventDefault();
    const input=Object.fromEntries(new FormData(form));
    const warn=form.querySelector("[role=alert]");
    if(input.next!==input.confirm) {warn.textContent="两次输入的新密码不同";return;}
    delete input.confirm;
    input.remember=!!input.remember;
    const submit=form.querySelector(".primary");
    submit.disabled=true;
    try {
        await post(form.id==="signin"?"login":"password",input);
        form.reset();
        $("dialog").close();
        await refresh();
    } catch(err){warn.textContent=err.message;}
    finally{submit.disabled=false;}
};
nav.forEach((el,i)=>el.onclick=()=>select(i));
$("#refresh").onclick=refresh;
$("#change").onclick = () => {
    $("#password").reset();
    $("#password [name=username]").value = data.username;
    $("#password [role=alert]").textContent = "";
    $("dialog").showModal();
};
$("#cancel").onclick=()=>$("dialog").close();
$("#exit").onclick=async()=>{try{await post("logout",{});reset(false);}catch{$("#notice").textContent="退出失败，请重试";}};
setInterval(()=>{if(data && !document.hidden) refresh();},5000);
document.addEventListener("visibilitychange",()=>{if(!document.hidden && data) refresh();});
refresh();

function usageView({rows, since, funnel}) {
    const today = rows[0];
    if (!today) return "<p>暂无统计记录</p>";
    const duration = seconds => seconds < 60 ? seconds + " 秒" :
        (seconds >= 3600 ? Math.floor(seconds/3600) + " 小时 " : "") + Math.floor(seconds%3600/60) + " 分" + (seconds < 3600 && seconds%60 ? " " + seconds%60 + " 秒" : "");
    const average = row => row.dau ? duration(Math.round(row.seconds/row.dau)) : "—";
    const cards = [
        ["今日配对日活", today.dau, "DAU · 配对设备去重", "phone"],
        ["本月活跃用户", today.mau, "MAU · 自然月累计去重", "grid"],
        ["日活用户总时长", duration(today.seconds), "人均 " + average(today), "pulse"],
        ["今日推送任务", today.tasks, "Apple 接受通知 " + today.alerts + " 条", "terminal"]
    ];
    const stages = [
        ["启动 Mac", funnel.launches],
        ["配对过 iPhone", funnel.paired],
        ["今日活跃", funnel.active]
    ];
    const conversion = stages.map(([label,count],i) => {
        const previous = stages[i-1]?.[1];
        const hint = !i ? "去重用户" : previous ? "上一步的 " + (100*count/previous).toFixed(1)+"%" : "—";
        return '<div><small>'+label+'</small><strong>'+count+' 人</strong>'+
            '<progress aria-label="'+label+'" max="'+Math.max(1,funnel.launches)+'" value="'+count+'"></progress><small>'+hint+'</small></div>';
    }).join("");
    const panel = '<article><div class="row"><h2>用户漏斗</h2><small>近 30 天启动过 Mac 的用户</small></div>'+
        '<div class="conversion">'+conversion+'<div><small>今日活跃用户总时长</small><strong>'+duration(funnel.seconds)+
        '</strong><small>人均 '+average({dau:funnel.active,seconds:funnel.seconds})+'</small></div></div>'+
        '<p>第二步统计当前或近 30 天有配对记录的用户。顶部日活还包含近 30 天未重启 Mac 的用户。</p></article>';
    const history = rows.slice(0,14).reverse();
    const peak = Math.max(1,...history.map(row=>row.dau));
    const graph = history.map(row => '<div><b>'+row.dau+'</b><svg viewBox="0 0 20 80" preserveAspectRatio="none" aria-hidden="true"><rect rx="3" width="20" y="'+(80-80*row.dau/peak)+'" height="'+(80*row.dau/peak)+'"/></svg><small>'+esc(row.date.slice(5))+'</small></div>').join("");
    return '<div class="metrics">'+cards.map(([label,n,hint,k])=>'<div class="card">'+icon(k)+'<p>'+label+'</p><strong>'+n+'</strong><small>'+hint+'</small></div>').join("")+'</div>'+panel+
        '<article><div class="row"><h2>日活趋势</h2><small>北京时间 · 自 '+esc(since)+' 起采集</small></div><div class="usage-bars">'+graph+'</div></article>'+
        table("今日分端使用",["平台","活跃用户","前台时长"],today.devices.map(d=>[platforms[d.platform], d.active, duration(d.seconds)]))+
        table("每日明细 · 最近 30 天",["日期","Mac 启动人数","配对人数","全部前台人数","配对日活","当月累计月活","日活总时长","人均时长","推送任务","通知接受","失败尝试"],rows.map(r=>[esc(r.date),r.launches,r.pairings,r.allActive,r.dau,r.mau,duration(r.seconds),average(r),r.tasks,r.alerts,r.failed]))+
        '<p>启动和配对按当天发生的人数去重。全部前台人数包括未配对用户。仅在 Mac 与 iPhone 配对期间使用任一端才计入日活和时长，手表可选。时长累加各端前台使用时间，同时使用会分别计时。离线或旧版客户端可能漏报。</p>'+
        '<p>推送任务按中继接收的任务轮次去重。通知仅统计可见提醒，Apple 接受不代表设备已展示。失败尝试包含后续重试成功的请求。</p>';
}
