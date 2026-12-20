import { releaseDate } from "./config.js";

export const releaseVersion = value => {
  if (typeof value !== "string" || !/^(0|[1-9]\d{0,9})\.(0|[1-9]\d{0,9})\.(0|[1-9]\d{0,9})$/.test(value)) return null;
  const parts=value.split(".").map(Number);return parts.every(part=>part<=2147483647)?parts:null;
};

export function createRelease(ui) {
  const {uiRevision, requestEpoch} = ui;
  const {words} = ui.config;
  const {settingsLayout} = ui.motion;

  const releaseSeenKey = "codex-usage-card.release-seen.v1";
  const releaseBase = "https://github.com/DrFanghaiz/codex-usage-card/releases/";
  const newerRelease = (a,b) => {
    const left=releaseVersion(a),right=releaseVersion(b);
    if(!left||!right)return false;
    for(let i=0;i<3;i++)if(left[i]!==right[i])return left[i]>right[i];
    return false;
  };
  const highestSeenRelease = (...values) => values.reduce((latest,value)=>releaseVersion(value) && (!latest || newerRelease(value,latest)) ? value : latest,null);
  const validRelease = data => data && releaseVersion(data.currentVersion) &&
    (data.latestVersion===null ? data.releaseUrl===null && data.lastSuccessAt===null : releaseVersion(data.latestVersion) &&
      data.releaseUrl===releaseBase+"tag/v"+data.latestVersion && releaseDate(data.lastSuccessAt)) &&
    (data.lastAttemptAt===null || releaseDate(data.lastAttemptAt)) && releaseDate(data.nextCheckAt) &&
    (data.errorCode===null || data.errorCode==="UPDATE_CHECK_FAILED" || data.errorCode==="UPDATE_OFFLINE");
  let releaseState = validRelease(globalThis.__codexQuotaReleasePayload) ? globalThis.__codexQuotaReleasePayload : null;
  let releaseSeen = globalThis.__codexQuotaReleaseSeen || null;
  try {releaseSeen=localStorage.getItem(releaseSeenKey) || releaseSeen;} catch {}
  const releaseCheckIntervalMs = 3600000;
  let manualCheck=false, checkResult="";
  let releaseTimer=null, releaseDeadline=null, releaseRequest=null, releaseSequence=0;
  let releaseDue=Date.parse(releaseState?.nextCheckAt) || 0, releaseCheckFailed=Boolean(releaseState?.errorCode);
  const hasNewRelease = () => Boolean(releaseState && newerRelease(releaseState.latestVersion,releaseState.currentVersion));
  const selfUpdateStages = {
    checking: {progress:8, step:words("确认","Check"), label:words("正在确认","Checking")},
    downloading: {progress:12, step:words("下载","Download"), label:words("正在下载","Downloading")},
    verifying: {progress:82, step:words("校验","Verify"), label:words("正在校验","Verifying")},
    installing: {progress:90, step:words("安装","Install"), label:words("正在安装","Installing")}
  };
  const updateSteps=Object.keys(selfUpdateStages);
  const updateBytes = bytes => bytes < 1024 ? `${bytes} B` :
    bytes < 1048576 ? `${Math.round(bytes/1024)} KB` : `${(bytes/1048576).toFixed(1)} MB`;
  const selfUpdateErrors = {
    SELF_UPDATE_DEV_CHECKOUT: words("开发副本不能自动更新。", "Updates are disabled in a development checkout."),
    SELF_UPDATE_INVALID_VERSION: words("请选择更新的版本。", "Choose a newer version."),
    SELF_UPDATE_UNCONFIRMED_RELEASE: words("版本未确认，请重新检查。", "Release unconfirmed. Check for updates again."),
    SELF_UPDATE_INVALID_INSTALLER: words("安装程序校验失败。", "Installer validation failed."),
    SELF_UPDATE_UNTRUSTED_HOST: words("下载地址不受信任。", "Untrusted download address."),
    SELF_UPDATE_HASH_MISMATCH: words("安装包校验失败。", "Archive checksum mismatch."),
    SELF_UPDATE_DOWNLOAD_FAILED: words("下载失败，请重试。", "Download failed. Try again."),
    SELF_UPDATE_INSTALL_FAILED: words("安装失败，请重试。", "Installation failed. Try again."),
    SELF_UPDATE_IN_PROGRESS: words("另一个窗口正在更新。", "An update is already running."),
    SELF_UPDATE_TIMEOUT: words("更新响应超时，请重试。", "Update timed out. Try again.")
  };
  let dismissedFailureAt=0;
  let selfUpdate=null, selfUpdateId=null, selfUpdateDeadline=null, selfUpdateNotice=null;
  const selfUpdateSeenKey="codex-usage-card.self-update-seen.v1";
  try { globalThis.__codexQuotaSelfUpdateSeen=localStorage.getItem(selfUpdateSeenKey) || globalThis.__codexQuotaSelfUpdateSeen; } catch {}
  const dismissSeenUpdate = () => {
    if(selfUpdate?.status!=="succeeded" || globalThis.__codexQuotaSelfUpdateSeen!==selfUpdate.completedAt)return;
    clearTimeout(selfUpdateNotice);
    selfUpdateNotice=null;
    selfUpdate=null;
  };
  const installedVersion = () => releaseState?.currentVersion || globalThis.__codexQuotaInstalledVersion;
  const selfUpdateTarget = () => selfUpdate?.stage ? selfUpdate.targetVersion :
    selfUpdate?.status==="succeeded" && (!hasNewRelease() || !newerRelease(releaseState.latestVersion,selfUpdate.targetVersion)) ? null :
    selfUpdate?.errorCode==="SELF_UPDATE_UNCONFIRMED_RELEASE" ? null :
    selfUpdate?.status==="failed" && newerRelease(selfUpdate.targetVersion,installedVersion()) ? selfUpdate.targetVersion :
    hasNewRelease() ? releaseState.latestVersion : null;
  const watchSelfUpdate = () => {
    clearTimeout(selfUpdateDeadline);
    selfUpdateDeadline=setTimeout(()=>{
      selfUpdateId=null;
      selfUpdate={targetVersion:selfUpdate.targetVersion,status:"failed",errorCode:"SELF_UPDATE_TIMEOUT",completedAt:new Date().toISOString()};
      syncReleaseUI();scheduleReleaseCheck();
    }, {checking:55000,downloading:135000,verifying:45000,installing:300000}[selfUpdate.stage]);
  };
  const restoreSelfUpdate = data => {
    if(selfUpdateId || !releaseVersion(data?.targetVersion))return;
    if(Object.hasOwn(selfUpdateStages,data.status)) {
      if(data.targetVersion===installedVersion()) {
        if(selfUpdate?.stage) { clearTimeout(selfUpdateDeadline); selfUpdate=null; }
        return;
      }
      const changed=selfUpdate?.stage!==data.status || selfUpdate?.targetVersion!==data.targetVersion;
      selfUpdate={...data,stage:data.status};
      if(changed) watchSelfUpdate();
      return;
    }
    if(!releaseDate(data.completedAt) || !["succeeded","failed"].includes(data.status))return;
    if(data.status==="failed" && Date.parse(data.completedAt)<=dismissedFailureAt)return;
    const age=Date.now()-Date.parse(data.completedAt);
    if(age < -60000 || age > (data.status==="succeeded" ? 600000 : 86400000) ||
      (selfUpdate?.completedAt && Date.parse(selfUpdate.completedAt)>=Date.parse(data.completedAt)))return;
    if(data.status==="succeeded" && (data.targetVersion!==installedVersion() ||
      globalThis.__codexQuotaSelfUpdateSeen===data.completedAt))return;
    clearTimeout(selfUpdateDeadline);
    selfUpdate={...data,stage:null};
  };

  const syncReleaseUI = () => {
    const available=hasNewRelease(), panel=document.getElementById("cq-settings"),link=panel?.querySelector(".cq-release-link");
    if(available && link && document.visibilityState==="visible" && !panel.hidden && !panel.inert && panel.getAttribute("aria-hidden")!=="true" && panel.closest(":popover-open") && Number(getComputedStyle(panel).opacity)>.99 && ui.layout.visible(link)) {
      let stored=null;
      try {stored=localStorage.getItem(releaseSeenKey);} catch {}
      releaseSeen=highestSeenRelease(releaseSeen,stored,releaseState.latestVersion);globalThis.__codexQuotaReleaseSeen=releaseSeen;
      try {if(stored!==releaseSeen)localStorage.setItem(releaseSeenKey,releaseSeen);} catch {}
    }
    for(const button of document.querySelectorAll(".cq-settings-button")) {
      const unseen=available && (!releaseVersion(releaseSeen) || newerRelease(releaseState.latestVersion,releaseSeen));
      button.toggleAttribute("data-cq-update",unseen);
      button.title=words("插件设置","Plugin settings")+(unseen?words(" · 有新版本"," · Update available"):"");
      button.setAttribute("aria-label",button.title);
    }
    const trigger=document.getElementById("codex-quota-trigger");
    if(trigger) {
      const base=words("本机用量","Local usage")+(available?words(` · 可更新 v${releaseState.latestVersion}`,` · Update v${releaseState.latestVersion}`):"");
      trigger.cqBaseLabel=base;
      trigger.cqBaseTitle=trigger.hasAttribute("data-cq-collapsed") && typeof HTMLElement.prototype.showPopover === "function" ? "" : base;
      trigger.toggleAttribute("data-cq-update",available);
      const badge=trigger.querySelector(".cq-trigger-update");
      if(badge) badge.hidden=!available;
      if(!trigger.hasAttribute("data-cq-alert")) { trigger.title=trigger.cqBaseTitle; trigger.setAttribute("aria-label",base); }
      if (trigger.hasAttribute("aria-describedby")) ui.usage.showSparkbarSummary(trigger);
    }
    if(link) {
      link.href=available?releaseBase+"tag/v"+releaseState.latestVersion:releaseBase+"latest";
      link.firstElementChild.textContent=releaseVersion(installedVersion()) ? `v${installedVersion()}` : words("版本更新","Updates");
      link.lastElementChild.textContent=checkResult && releaseCheckFailed ? checkResult : available ? words(`发现新版本 v${releaseState.latestVersion}`, `New version v${releaseState.latestVersion}`) : checkResult || words("版本说明","Release notes");
      link.title=releaseCheckFailed?words("更新检查未完成，显示最近确认的版本。","Check incomplete. Showing the last verified release.")
        :releaseState?.lastSuccessAt && Date.now()<Date.parse(releaseState.nextCheckAt)?available?words("查看更新说明与安装方式","View release notes and installation instructions")
        :newerRelease(releaseState.currentVersion,releaseState.latestVersion)?words("当前版本较新","Current version is newer")
        :words("已是最新稳定版","Latest stable version"):words("暂未确认最新版本","Latest version not confirmed");
      link.setAttribute("aria-label",`${link.firstElementChild.textContent} · ${link.lastElementChild.textContent} · ${link.title}`);
    }
    const check = panel?.querySelector(".cq-check-release");
    if (check) {
      check.disabled = Boolean(releaseRequest || selfUpdate?.stage);
      check.textContent = releaseRequest ? words("正在检查…","Checking…") : words("检查更新","Check for updates");
      check.title = releaseState && releaseDue>Date.now() ? words(`下次检查 ${new Date(releaseDue).toLocaleString()}`, `Next check ${new Date(releaseDue).toLocaleString()}`) : "";
    }
    const release=panel?.querySelector(".cq-release");
    if(!release)return;
    const stage=selfUpdate?.stage, succeeded=selfUpdate?.status==="succeeded";
    const mode=stage ? "running" : selfUpdate?.status || "idle";
    const progress=release.querySelector(".cq-self-update-progress");
    const bytes=stage==="downloading" && Number.isSafeInteger(selfUpdate.receivedBytes)
      ? " · "+updateBytes(selfUpdate.receivedBytes)+(selfUpdate.totalBytes>0 ? " / "+updateBytes(selfUpdate.totalBytes) : "") : "";
    // A byte readout may wrap on narrow cards. Animate its arrival and removal, not every tick.
    const layoutChanged=release.dataset.mode!==mode ||
      Boolean(bytes)!==Boolean(progress.querySelector(".cq-self-update-bytes").textContent);
    const render=()=>{
      release.dataset.mode=mode;
      const row=release.querySelector(".cq-release-row"), update=row.querySelector(".cq-self-update");
      row.hidden=Boolean(stage || succeeded);
      progress.hidden=!row.hidden;
      update.hidden=!selfUpdateTarget();
      check.toggleAttribute("data-cq-secondary",!update.hidden);
      update.disabled=Boolean(stage || releaseRequest);
      update.textContent=mode==="failed" && selfUpdateTarget()===selfUpdate.targetVersion ? words("重试更新","Retry update") : words("立即更新","Update now");
      const message=stage ? `${selfUpdateStages[stage].label} v${selfUpdate.targetVersion}` :
        succeeded ? words(`已更新至 v${selfUpdate.targetVersion}`,`Updated to v${selfUpdate.targetVersion}`) :
        mode==="failed" ? selfUpdateErrors[selfUpdate.errorCode] || selfUpdateErrors.SELF_UPDATE_INSTALL_FAILED : "";
      const status=release.querySelector(".cq-self-update-status");
      if(status.textContent!==message) status.textContent=message;
      if(progress.hidden) {
        progress.querySelector(".cq-self-update-bytes").textContent="";
        return;
      }
      const value=succeeded ? 100 : selfUpdate.progress ?? selfUpdateStages[stage].progress;
      progress.dataset.stage=stage || "succeeded";
      progress.querySelector(".cq-self-update-label").textContent=message;
      progress.querySelector(".cq-self-update-bytes").textContent=bytes;
      progress.querySelector(".cq-self-update-percent").textContent=value+"%";
      const track=progress.querySelector(".cq-self-update-track");
      track.setAttribute("aria-label",message+bytes);
      track.setAttribute("aria-valuenow",value);
      track.querySelector(".cq-self-update-fill").style.width=value+"%";
      const active=succeeded ? updateSteps.length : updateSteps.indexOf(stage);
      progress.querySelectorAll(".cq-self-update-steps span").forEach((step,index)=>{
        step.dataset.state=index<active ? "done" : index===active ? "active" : "pending";
      });
    };
    if(release.dataset.mode && layoutChanged) settingsLayout(release,render);
    else render();
    if(succeeded && !selfUpdateNotice && !ui.motion.localLayout && !ui.motion.paneMotion && !ui.disposed && document.visibilityState==="visible" &&
       !panel.inert && panel.closest(":popover-open") && ui.layout.visible(progress)) {
      globalThis.__codexQuotaSelfUpdateSeen=selfUpdate.completedAt;
      try {localStorage.setItem(selfUpdateSeenKey,selfUpdate.completedAt);} catch {}
      selfUpdateNotice=setTimeout(()=>{dismissSeenUpdate();syncReleaseUI();},3000);
    }
  };
  const scheduleReleaseCheck = () => {
    clearTimeout(releaseTimer);releaseTimer=null;
    if(ui.disposed || document.visibilityState!=="visible" || releaseRequest || selfUpdateId)return;
    releaseTimer=setTimeout(()=>requestReleaseCheck(),selfUpdate?.stage ? 2000 :
      Math.min(releaseCheckIntervalMs,Math.max(0,releaseDue-Date.now())));
  };
  const requestReleaseCheck = (force=false) => {
    if(ui.disposed || document.visibilityState!=="visible" || releaseRequest || selfUpdateId || force && selfUpdate?.stage)return;
    manualCheck=force;
    checkResult="";
    releaseRequest=`release-${requestEpoch}-${uiRevision}-${++releaseSequence}`;
    syncReleaseUI();
    const id=releaseRequest;
    // Latest release, policy and minimum tag each have a 15s helper deadline.
    releaseDeadline=setTimeout(()=>{
      if(releaseRequest!==id)return;
      if(manualCheck)checkResult=words("检查超时，请重试","Check timed out");
      releaseRequest=null;releaseCheckFailed=true;releaseDue=Date.now()+15*60*1000;
      if(releaseState) {releaseState={...releaseState,errorCode:"UPDATE_CHECK_FAILED",nextCheckAt:new Date(releaseDue).toISOString()};globalThis.__codexQuotaReleasePayload=releaseState;}
      syncReleaseUI();scheduleReleaseCheck();
    },50000);
    if(force) console.info("__codexQuotaReleaseRequest__",id,"force");
    else console.info("__codexQuotaReleaseRequest__",id);
  };
  globalThis.__codexQuotaUpdateRelease = (data,id) => {
    if(ui.disposed || id!==releaseRequest || !validRelease(data))return;
    clearTimeout(releaseDeadline);releaseDeadline=null;releaseRequest=null;
    if(data.errorCode && releaseState?.latestVersion && (!data.lastSuccessAt || Date.parse(data.lastSuccessAt)<Date.parse(releaseState.lastSuccessAt)))
      data={...data,latestVersion:releaseState.latestVersion,releaseUrl:releaseState.releaseUrl,lastSuccessAt:releaseState.lastSuccessAt};
    releaseState={...data};globalThis.__codexQuotaReleasePayload=releaseState;
    releaseCheckFailed=Boolean(data.errorCode);releaseDue=Math.max(Date.now()+60000,Date.parse(data.nextCheckAt));
    if(manualCheck)checkResult=data.errorCode==="UPDATE_OFFLINE" ? words("网络连接失败","Connection failed")
      : data.errorCode || !data.lastSuccessAt ? words("检查失败，请重试","Check failed")
      : data.cachedCheck===true ? words("刚刚已检查","Just checked")
      : newerRelease(data.currentVersion,data.latestVersion) ? words("当前版本较新","Current version is newer")
      : words("已是最新版","Up to date");
    if(manualCheck && !data.errorCode && !data.cachedCheck && selfUpdate?.errorCode==="SELF_UPDATE_UNCONFIRMED_RELEASE"){
      dismissedFailureAt=Date.parse(selfUpdate.completedAt) || Date.now();
      selfUpdate=null;
    }
    restoreSelfUpdate(data.selfUpdate);
    syncReleaseUI();scheduleReleaseCheck();
  };
  const requestSelfUpdate = event => {
    const targetVersion=selfUpdateTarget();
    if(!event.isTrusted || ui.disposed || !targetVersion || selfUpdate?.stage || releaseRequest)return;
    clearTimeout(releaseTimer);clearTimeout(selfUpdateNotice);selfUpdateNotice=null;
    selfUpdateId=`update-${requestEpoch}-${uiRevision}-${++releaseSequence}`;
    const retry=selfUpdate?.status==="failed" && selfUpdate.targetVersion===targetVersion;
    selfUpdate={stage:"checking",targetVersion};
    watchSelfUpdate();syncReleaseUI();
    console.info("__codexQuotaSelfUpdateRequest__",selfUpdateId,targetVersion,...(retry ? ["retry"] : []));
  };
  globalThis.__codexQuotaUpdateSelfUpdate = (data,id) => {
    if(ui.disposed || !selfUpdateId || id!==selfUpdateId || data?.targetVersion!==selfUpdate?.targetVersion)return;
    if(Object.hasOwn(selfUpdateStages,data.stage)) {
      const changed=data.stage!==selfUpdate.stage;
      if(changed && updateSteps.indexOf(data.stage)<updateSteps.indexOf(selfUpdate.stage))return;
      const floor=selfUpdateStages[data.stage].progress;
      const progress=Math.max(floor,selfUpdate.progress ?? 0,Number.isInteger(data.progress) ? Math.min(100,data.progress) : 0);
      if(!changed && data.receivedBytes<selfUpdate.receivedBytes)return;
      selfUpdate=changed ? {...data,progress} : {...selfUpdate,...data,progress};
      if(changed)watchSelfUpdate();
    } else if(data.status==="failed" || data.status==="succeeded") {
      clearTimeout(selfUpdateDeadline);selfUpdateId=null;
      if(data.status==="succeeded" && releaseState) {
        releaseState={...releaseState,currentVersion:data.targetVersion};
        globalThis.__codexQuotaReleasePayload=releaseState;
      }
      selfUpdate={...data,stage:null};
    } else return;
    syncReleaseUI();scheduleReleaseCheck();
  };
  restoreSelfUpdate(globalThis.__codexQuotaSelfUpdateStatus);
  const releaseVisibility = () => {
    if(document.visibilityState!=="visible"){clearTimeout(releaseTimer);releaseTimer=null;return;}
    syncReleaseUI();scheduleReleaseCheck();
  };
  const releaseStorage = event => {if(event.key===releaseSeenKey || event.key===null){releaseSeen=highestSeenRelease(releaseSeen,event.newValue);syncReleaseUI();}};
  document.addEventListener("visibilitychange",releaseVisibility);
  window.addEventListener("storage",releaseStorage);
  globalThis.__codexQuotaReleaseCleanup = () => {
    clearTimeout(releaseTimer);clearTimeout(releaseDeadline);releaseRequest=null;
    clearTimeout(selfUpdateDeadline);clearTimeout(selfUpdateNotice);selfUpdateId=null;
    document.removeEventListener("visibilitychange",releaseVisibility);window.removeEventListener("storage",releaseStorage);
    delete globalThis.__codexQuotaUpdateRelease;
    delete globalThis.__codexQuotaUpdateSelfUpdate;
  };

  return {
    hasNewRelease, selfUpdateStages, updateSteps, dismissSeenUpdate, syncReleaseUI,
    scheduleReleaseCheck, requestReleaseCheck, requestSelfUpdate,
    get selfUpdate() { return selfUpdate; },
  };
}
