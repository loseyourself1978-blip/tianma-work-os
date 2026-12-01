'use strict';
const $ = id => document.getElementById(id);
const slots = ['Planner','Builder','Reviewer','Supervisor','Tester','Compliance'];
const faces = ['ada','kai','ren','mira','sol','lou'];
const duties = ['Planner','Builder','Supervisor','Reviewer','Tester','Acceptance checker','Compliance reviewer'];
const providers = {Codex:'OpenAI',ChatGPT:'OpenAI',Claude:'Anthropic',DeepSeek:'DeepSeek'};
let state = {}, room, tab='members', focusAttempt='', composing=false, mentions=false, edit=null;
let currentKey='', recipients=[], sending='', errorLocal='', feedStamp='', sideStamp='', formRoom='';
const expanded=new Set();
const tr=(en,zh)=>state.zh?zh:en;
const terms={
  draft:['New','新建'],running:['Running','执行中'],stopping:['Stopping…','正在停止…'],stopped:['Stopped','已停止'],
  paused:['Paused','已暂停'],blocked:['Needs attention','需要处理'],awaitingOwner:['Ready for your review','等待你验收'],
  completed:['Completed','已完成'],accepted:['Accepted','已接受'],changes:['Changes requested','已要求修改'],
  leftUnconfirmed:['Left unconfirmed by owner','已留档 · 送达未确认'],
  retainedDraft:['Draft · not sent','草稿 · 尚未发送'],sent:['Sent','已发送'],unsent:['Not sent','未送达'],intent:['Preparing','准备中'],unknown:['Delivery unconfirmed','送达待确认'],
  sending:['Sending','发送中'],queued:['Queued','队列中'],failed:['Failed','失败'],cancelled:['Cancelled','已取消'],
  rejected:['Rejected','已拒绝'],interrupted:['Interrupted','已中断'],Planner:['Planning','计划'],Builder:['Production','执行'],
  Supervisor:['Supervision','监督'],Reviewer:['Review','审查'],Tester:['Testing','测试'],
  'Acceptance checker':['Acceptance checks','验收检查'],'Compliance reviewer':['Compliance review','合规审查'],
  coordinate:['Planning','规划'],direct:['Direct reply','定向回复'],consult:['Consultation','协作'],build:['Production','制作'],
  review:['Independent review','独立审核'],strategy:['Reviewing the approach','调整方案'],
  approve:['Reviewed','已审核'],revise:['Changes requested','需要修改'],identityPending:['Model identity unconfirmed','模型身份待核实'],
  reviewIdentityPending:['Review received · model identity unverified','已收到审核意见 · 模型身份待核实'],
  verify:['Local verification','本机验证'],
  localChecksUnavailable:['Local verification needs an assigned Codex builder and local checks enabled for this chat.','本机验证需要一位负责制作的 Codex 成员，并在本群开启本机验证。'],
  verificationCopyChanged:['A check changed a staged deliverable. Its result cannot verify the frozen files.','验证时临时副本中的交付文件发生了变化，本次结果无法验证冻结文件。'],
  noCommandEvidence:['No completed local command was recorded for this check.','本轮未收到本机命令完成记录。'],
  approvalRequired:['A local action is waiting for your decision in Codex.','Codex 有一项本机操作等待你决定。'],
  invalidReply:['The reply could not be applied to this task.','回复格式不完整或无法用于本轮任务。'],
  invalidReview:['The review could not be applied to this revision.','审核回复未满足当前版本的要求。'],
  readingOriginalReply:['Reading the original answer…','正在读取原会话的回复…'],
  originalReplyUnavailable:['The original answer could not be verified. Open the member window to inspect the assigned conversation.','未能确认原回复。可打开成员窗口查看本群绑定的会话。'],
  replyStillIncomplete:['The saved answer still cannot be applied. You can request a new answer from this member.','原回复仍无法用于本轮任务，可以请这位成员重新回答。'],
  requirementsUnverified:['The review has not verified every requirement. Provide the missing evidence or continue the task.','本轮审核尚未核实全部要求。可补充证据或继续任务。'],
  needs_evidence:['Evidence needed','等待证据'],decision:['Waiting for your reply','等待你回复'],
  identity:['The provider did not confirm the model used. Independent approval is pending.','提供方尚未确认实际模型，独立审核结论待核实。'],
  outputNeeded:['Choose where to save the files.','请选择成果保存位置。'],fileConflict:['The file changed or already belongs to someone else. Inspect it before continuing.','文件已变化或存在同名文件，请核对后再继续。'],
  changedDirectory:['The selected folder is unavailable or changed.','所选目录不可用或已变化。'],
  restart:['The app restarted. Check the existing dispatch to continue.','应用已重启，请核对已有派发以继续。'],
  unconfirmed:['Delivery is uncertain. Reconcile the original request.','送达情况待确认，请核对原请求。'],
  reviewerChat:['Open the member’s assigned conversation and reconcile.','请打开成员绑定的会话并核对。'],
  reviewerChanged:['The website model selection changed. Check the member settings.','网页所选模型已变化，请核对成员配置。'],
  webAccountChanged:['ChatGPT reported an account switch and rejected this message. Open the member window and choose Retry, then return to check the original draft.','ChatGPT 提示账户已切换，这条消息发送失败。打开成员窗口点「重试」，再返回群聊核对原草稿。'],
  webReplyPending:['Message sent. Waiting for the matching reply in the original conversation.','消息已送达，正在等待原会话中与它对应的回复。'],
  reviewerDraft:['The website retained a draft. Check the original conversation before continuing.','网页保留了草稿，请在原会话核对后继续。'],
  codexUnavailable:['Local Codex is unavailable. Open the member connection to check it.','本机 Codex 不可用，请打开成员连接核对。'],
  alreadyQueued:['This message is already queued. Use the connection action below.','相同消息已在队列中，请使用连接操作继续。'],
  reviewerUnavailable:['Open the member’s website and check sign-in, model selection and availability.','请打开该成员的网页核对登录、模型选择和可用性。'],
  attachmentUnsupported:['This channel cannot read this attachment. Choose a supported file or another member.','当前通道无法读取该附件，请选择支持的文件或成员。'],
  tooLarge:['Choose up to eight files, 8 MB each and 12 MB total.','最多八个文件，每个不超过 8 MB，总计不超过 12 MB。'],
  invalidRoster:['Check member names, duties and independent reviewer assignment.','请核对成员姓名、职责和独立审核分配。'],
  contextTooLarge:['The selected evidence is too large to send intact. Narrow the task or attachments.','完整证据超过通道容量，请缩小任务或附件。'],
  wrongVersion:['The message, task or file version changed. Check the current view.','消息、任务或文件版本已变化，请核对当前内容。'],
  memberUnavailable:['The addressed member is unavailable. Update the recipients or team.','指定成员不可用，请更新收件人或团队。'],
  legacyUnconfirmed:['An earlier dispatch has no terminal receipt. Ask about its history or explicitly start new work.','旧操作缺少终态记录，可询问历史，或明确发起新的工作。'],
  roster:['Team update','团队调整'],confirmContinuation:['This task was stopped. Send an explicit request to resume or start new work.','该任务已停止，请明确说明继续或开始新工作。'],
  goal:['Goal','任务目标'],privateNote:['Private note','私人备注'],
  busy:['An operation is in progress.','操作正在进行。'],invalidInput:['Check the message or member configuration.','请检查输入或成员配置。'],
  archiveError:['One or more saved chats could not be loaded.','部分群聊未能读取。'],
  storage:['The chat could not be safely saved. Check the task storage.','无法安全保存群聊，请检查任务存储。'],
  unavailable:['The requested action is unavailable.','当前操作不可用。'],timeout:['The request timed out. Check its receipt.','请求超时，请核对回执。']
};
function label(key){const copy=terms[key]||connectionCopy[key];return copy ? tr(...copy) : key || '';}
function el(tag,txt,cls){const x=document.createElement(tag);if(txt!==undefined)x.textContent=txt;if(cls)x.className=cls;return x;}
function btn(text,act,cls){const b=el('button',text,cls);b.type='button';b.onclick=act;return b;}
function post(action,args={}){window.webkit.messageHandlers.teamChat.postMessage({action,id:room?.id||state.id,...args});}
function member(id){return room?.members.find(m=>m.role===id);}
function display(m){return m?.displayName || m?.role || '';}
function face(m){
  const img=el('img',undefined,'portrait'), src=faces[slots.indexOf(m?.role)];
  img.alt=display(m);img.src='avatars/'+(src||faces[0])+'.png';
  img.onerror=()=>{const fallback=el('span','♙','portrait fallback');fallback.setAttribute('aria-label',img.alt);img.replaceWith(fallback);};
  return img;
}
function row(...children){const r=el('div',undefined,'line');r.append(...children);return r;}
function actionLink(t,fn){return btn(t,fn,'inline');}
function chooseTab(t,a=''){tab=t;focusAttempt=a;edit=null;sideStamp='';$('inspector').classList.add('open');renderSide();}
function saveDraft(){if(!room||!currentKey||sending===currentKey)return;post('draft',{key:currentKey,text:$('message').value,recipients:[...recipients]});}
function updateSend(){$('message').readOnly=!!sending&&sending===currentKey;$('send').disabled=!state.writable||!room||room.processing||sending===currentKey||(!$('message').value.trim()&&!(room.draft.attachments||[]).length);}
function send(){
  if(composing||$('send').disabled)return;
  sending=currentKey;updateSend();mentions=false;paintMentions();
  post('send',{key:currentKey,text:$('message').value,recipients:[...recipients]});
}
function attachment(ref){return actionLink('▤ '+ref.name,()=>post('attachment',{attachment:ref.id}));}
function chips(){
  const nodes=[];
  for(const id of recipients){const b=btn('@'+(display(member(id))||id)+' ×',()=>{recipients=recipients.filter(v=>v!==id);saveDraft();chips();},'chip');nodes.push(b);}
  for(const f of room?.draft.attachments||[]){const box=el('span',undefined,'chip');const remove=actionLink('×',()=>post('detach',{attachment:f.id,key:currentKey}));remove.setAttribute('aria-label',tr('Remove ','移除 ')+f.name);box.append(attachment(f),remove);nodes.push(box);}
  $('chips').replaceChildren(...nodes);
}
function paintMentions(){
  const list=$('mentions');list.hidden=!mentions;list.replaceChildren();
  if(!mentions||!room)return;
  for(const m of room.members){
    const b=btn(display(m),()=>{
      const t=$('message'),p=t.selectionStart;
      if(p>0&&t.value[p-1]==='@')t.setRangeText('',p-1,p,'end');
      if(!recipients.includes(m.role))recipients.push(m.role);
      mentions=false;paintMentions();saveDraft();chips();t.focus();
    });
    b.prepend(face(m));list.append(b);
  }
}
function historyList(){
  const needle=$('search').value.trim().toLocaleLowerCase(),list=$('rooms');list.replaceChildren();
  for(const r of state.rooms||[]){
    const name=r.title||tr('New task','新建任务');if(!name.toLocaleLowerCase().includes(needle))continue;
    const b=btn('',()=>{saveDraft();post('select',{id:r.id});},'roomlink');
    b.setAttribute('aria-current',String(r.id===state.id));b.append(el('strong',name,'ellipsis'),el('small',label(r.state),'ellipsis'));list.append(b);
  }
}
function textBlock(text,id){
  const section=el('div'),long=text.length>1100,full=expanded.has(id);
  section.append(el('div',long&&!full?text.slice(0,1050)+'…':text,'bubble'));
  if(long)section.append(actionLink(full?tr('Show less','收起'):tr('Read more','展开全文'),()=>{full?expanded.delete(id):expanded.add(id);feedStamp='';renderFeed();}));
  return section;
}
function cardEntry({m,name,text,time,owner=false,tag='',key,extra}){
  const box=el('article',undefined,'entry'+(owner?' owner':'')),content=el('div',undefined,'content');
  if(m)box.append(face(m));box.append(content);
  const meta=el('div',undefined,'metadata');meta.append(el('strong',name));if(tag)meta.append(el('small',tag));
  if(time){const clock=el('small',new Date(time*1000).toLocaleTimeString(state.zh?'zh-CN':'en-US',{hour:'2-digit',minute:'2-digit'}));meta.append(clock);}
  content.append(meta);if(text)content.append(textBlock(text,key));if(extra)content.append(extra);return box;
}
function attemptStatus(a){
  if(room?.unappliedReply===a.id || a.state==='completed' && a.text && !room.answers.some(x=>x.attemptID===a.id))return tr('Reply received · not applied','已收到回复 · 未能用于任务');
  if(a.state==='intent'||a.state==='sent'){
    if(a.transport==='completed')return tr('Reply received · verifying','已收到回复 · 核对中');
    if(a.transport==='accepted')return tr('Received by provider','提供方已接收');
    if(a.transport)return label(a.transport);
  }
  return label(a.state);
}
function renderFeed(){
  const log=$('feed');if(!room){log.replaceChildren();return;}
  const key=JSON.stringify([state.zh,room.id,room.unappliedReply,room.inputs,room.answers,room.attempts,room.queue,room.supplements,room.undelivered,room.historyRows,room.rosterChanges,room.skippedCopies]);
  if(feedStamp===key)return;feedStamp=key;
  const nearEnd=log.scrollHeight-log.scrollTop-log.clientHeight<90,oldTop=log.scrollTop,rows=[];
  for(const a of room.historyRows||[])rows.push([a.time,cardEntry({name:a.member==="Owner"?tr("You","你"):a.member,text:a.text,tag:tr('Earlier round','历史轮次')+' · '+label(a.state),time:a.time,key:'old'+a.time})]);
  for(const change of room.rosterChanges||[])rows.push([change.time,cardEntry({name:'TWOS',text:change.members.map(m=>display(m)+' · '+(m.duties||[m.role]).map(label).join(', ')).join('\n'),tag:tr('Team updated','团队已更新'),time:change.time,key:'roster'+change.time})]);
  for(const m of room.inputs){
    const tags=m.recipients.map(id=>'@'+(display(m.members.find(p=>p.role===id))||id));
    const extra=el('div');
    for(const a of m.attachments)extra.append(attachment(a));
    const pending=room.queue.filter(q=>q.message===m.id&&['direct','coordinate'].includes(q.kind)).map(q=>display(member(q.member))||q.member);
    if(pending.length)extra.append(el('small',tr('Queued for ','待处理 · ')+pending.join(', ')));
    if(room.skippedCopies?.[m.id])extra.append(el('small',tr('Duplicate kept in history · skipped','重复消息已保留 · 已跳过派发')));
    for(const entry of (room.undelivered||[]).filter(x=>x.message===m.id))extra.append(el('small',(display(m.members.find(x=>x.role===entry.member))||entry.member)+' · '+tr('Member removed before delivery','成员已移除，消息未派发')));
    for(const s of room.supplements.filter(s=>s.message===m.id))extra.append(el('small',(display(member(s.member))||s.member)+' · '+label(s.state)));
    rows.push([m.time,cardEntry({name:tr('You','你'),text:m.text,owner:true,tag:tags.join(' '),time:m.time,key:m.id,extra})]);
  }
  for(const a of room.attempts){
    const reply=room.answers.find(x=>x.attemptID===a.id),m=reply?.member||a.snapshot||member(a.member);
    const detail=actionLink(label(a.kind)+' · '+attemptStatus(a)+' ›',()=>chooseTab('activity',a.id));
    rows.push([a.time,cardEntry({m,name:display(m)||a.member,text:reply?.text||'',tag:m?.product||'',time:a.time,key:a.id,extra:detail})]);
  }
  if(rows.length)log.replaceChildren(...rows.sort((a,b)=>a[0]-b[0]).map(r=>r[1]));
  else {const center=el('div',undefined,'welcome');center.append(row(...room.members.slice(0,6).map(face)),el('h2',tr('What are we working on?','今天一起做什么？')));log.replaceChildren(center);}
  log.scrollTop=nearEnd||formRoom!==room.id ? log.scrollHeight:oldTop;
}
function field(title,control){const wrap=el('label',title);wrap.append(control);return wrap;}
function selectBox(items,selected,change){
  const box=el('select');for(const [id,title] of items){const opt=new Option(title,id);box.add(opt);}box.value=selected;box.onchange=()=>change(box.value);return box;
}
function rosterEditor(){
  const form=el('section',undefined,'card editor'),m=edit.value;
  const name=el('input');name.value=m.displayName;name.maxLength=40;name.oninput=()=>{m.displayName=name.value;};
  const provider=selectBox(Object.keys(providers).map(p=>[p,p]),m.product,p=>{
    m.product=p;m.provider=providers[p];m.model='';delete m.effort;renderSide(true);
  });
  form.append(row(face(m),el('strong',tr('Member settings','成员设置'))),field(tr('Name','姓名'),name),field(tr('Provider','提供方'),provider));
  if(m.product==='Codex'){
    const catalog=room.catalog||[],rows=catalog.map(v=>[v.model,v.displayName||v.model]);
    if(m.model&&!rows.some(r=>r[0]===m.model))rows.unshift([m.model,m.model]);
    const model=selectBox([['',tr('Connection default','连接默认选择')],...rows],m.model,v=>{m.model=v;m.effort='';renderSide(true);});
    const levels=catalog.find(v=>v.model===m.model)?.supportedReasoningEfforts||[];
    const options=levels.map(e=>[e.reasoningEffort,e.reasoningEffort]);
    if(m.effort&&!options.some(o=>o[0]===m.effort))options.push([m.effort,m.effort]);
    form.append(field(tr('Model','模型'),model),field(tr('Effort','强度'),selectBox([['',tr('Model default','模型默认')],...options],m.effort||'',v=>{m.effort=v;})));
  } else {
    form.append(el('small',m.model||tr('Use the selection on the provider website.','使用提供方网页中的选择。')),el('small',tr('Adjust supported effort on the provider website.','可用强度在提供方网页调整。')));
  }
  if(member(m.role)?.product===m.product)form.append(btn(tr('Open connection','打开成员连接'),()=>post('channel',{member:m.role})));
  const set=el('fieldset');set.append(el('legend',tr('Responsibilities','职责')));
  const originals=m.duties||[m.role];m.duties=[...originals];
  for(const d of duties){const b=el('input');b.type='checkbox';b.checked=m.duties.includes(d);b.onchange=()=>{m.duties=b.checked?[...m.duties,d]:m.duties.filter(v=>v!==d);};const l=el('label');l.append(b,document.createTextNode(label(d)));set.append(l);}
  const custom=el('input');custom.placeholder=tr('Custom responsibility','自定义职责');custom.value=originals.filter(d=>!duties.includes(d)).join(' / ');custom.maxLength=120;
  form.append(set,custom,el('small',tr('Changes apply to future assignments.','更改在后续分派时生效。')));
  const apply=btn(tr('Save','保存'),()=>{
    m.duties=[...m.duties.filter(d=>duties.includes(d)),...custom.value.split(' / ').map(x=>x.trim()).filter(Boolean)];
    const roster=room.members.map(p=>p.role===m.role?m:p);
    if(!roster.some(p=>p.role===m.role))roster.push(m);
    if(!m.displayName.trim()||!m.duties.length){localError('invalidRoster');return;}
    post('roster',{members:roster});edit=null;renderSide(true);
  },'primary');
  form.append(row(apply,btn(tr('Cancel','取消'),()=>{edit=null;renderSide(true);})));
  if(m.role!==slots[0]&&room.members.some(x=>x.role===m.role))form.append(btn(tr('Remove member','移除成员'),()=>{post('roster',{members:room.members.filter(x=>x.role!==m.role)});edit=null;renderSide(true);}));
  return form;
}
function startEdit(m){edit={value:JSON.parse(JSON.stringify(m))};tab='members';$('inspector').classList.add('open');renderSide(true);}
function renderSide(force=false){
  const detail=$('detail');if(!room){detail.replaceChildren();return;}
  const summary=JSON.stringify([room.id,state.zh,tab,focusAttempt,room.members,room.attempts,room.plans,room.allowLocalChecks,room.files,room.path,room.fileRevision,room.fileVerdict,room.verdict,room.revision,room.mismatch,room.state,room.catalog]);
  if(!force&&(summary===sideStamp||edit&&detail.querySelector('.editor')?.contains(document.activeElement)))return;
  sideStamp=summary;detail.replaceChildren();
  for(const id of ['members','activity','files'])$(id+'Tab').setAttribute('aria-selected',String(id===tab));
  if(tab==='members'){
    if(edit){detail.append(rosterEditor());return;}
    detail.append(el('h2',tr('Team members','团队成员')+' · '+room.members.length+'/6'));
    for(const m of room.members){
      const c=el('div',undefined,'card');c.append(row(face(m),el('strong',display(m))),el('div',(m.duties||[m.role]).map(label).join(' · ')),
        el('small',[m.product,m.model,m.effort].filter(Boolean).join(' · ')),row(actionLink(tr('Edit','编辑'),()=>startEdit(m)),actionLink(tr('Open connection','打开连接'),()=>post('channel',{member:m.role}))));if(m.product!=='Codex')c.append(actionLink(tr('Use current website selection','采用网页当前选择'),()=>post('adoptSelection',{member:m.role})));
      detail.append(c);
    }
    const add=btn(room.members.length===6?tr('Six-member limit','已达六名上限'):tr('＋ Add member','＋ 添加成员'),()=>{
      const i=slots.findIndex(s=>!member(s)),s=slots[i];if(i<0)return;
      startEdit({role:s,displayName:faces[i][0].toUpperCase()+faces[i].slice(1),product:'Codex',provider:'OpenAI',model:'',duties:[s==='Compliance'?'Compliance reviewer':s]});
    });add.disabled=room.members.length>=6;detail.append(add);
  } else if(tab==='activity'){
    for(const plan of room.plans||[]){const d=el('details',undefined,'card');d.append(el('summary',tr('Task plan','任务计划')),el('div',plan.requirements.join('\n'),'details'));detail.append(d);}
    const rows=focusAttempt?room.attempts.filter(a=>a.id===focusAttempt):[...room.attempts].reverse();
    if(focusAttempt)detail.append(actionLink(tr('All activity','全部活动'),()=>chooseTab('activity')));
    if(!rows.length)detail.append(el('p',tr('No dispatches yet.','尚未派发。'),'empty'));
    for(const a of rows){
      const d=el('div',undefined,'card');d.append(el('strong',(display(a.snapshot||member(a.member))||a.member)+' · '+label(a.kind)),el('div',attemptStatus(a)));
      d.append(el('small',tr('Requested','请求模型')+' · '+(a.requested||tr('Unknown','未知'))),
        el('div',tr('Reported','回报模型')+' · '+(a.actual||tr('Unconfirmed','未核实')),'small'));
      if(a.savedWebInstruction)d.append(actionLink(tr('View original website instruction','查看原网页指令'),()=>post('previewSavedInstruction',{step:a.id})));
      for(const x of a.activity)d.append(el('div',[x.kind,x.status,x.text].filter(Boolean).join(' · '),'details'));
      const answer=room.answers.find(x=>x.attemptID===a.id);
      if(focusAttempt===a.id && answer?.text)d.append(textBlock(answer.text,'receipt'+a.id));
      else if(a.text&&!answer)d.append(textBlock(a.text,'receipt'+a.id));
      detail.append(d);
    }
  } else {
    detail.append(el('h2',tr('Output folder','成果目录')),el('p',room.path||tr('Choose a folder when files are needed.','需要生成文件时选择目录。'),'details'),
      btn(room.path?tr('Change output folder…','更改成果目录…'):tr('Choose folder…','选择成果目录…'),()=>post('directory')));
    if(room.members.some(m=>m.product==='Codex' && (m.duties||[m.role]).includes('Builder'))){
      detail.append(el('p',tr('Local Codex checks use a temporary copy of this room’s files. The review receives the command, exit status and a short output excerpt. Internet access requires your approval for each turn.','允许本地 Codex 在本群文件的临时副本中运行命令和测试。命令、退出状态及部分终端输出会交给审核者，需要联网时，由你按轮次批准。'),'details'),
        btn(room.allowLocalChecks?tr('Disable local checks for future turns','关闭后续轮次的本机验证'):tr('Allow local build and verification','允许本群在本机制作和验证'),()=>post('localChecks',{enabled:!room.allowLocalChecks})));
    }
    if(room.path)detail.append(btn(tr('Show folder in Finder','在访达中查看目录'),()=>post('openFolder')));
    if(room.updated)detail.append(el('p',new Date(room.updated*1000).toLocaleString(state.zh?'zh-CN':'en-US'),'small'));
    for(const path of room.files){
      const c=el('div',undefined,'card');c.append(el('strong',path),el('div',!room.currentFiles.includes(path)?tr('Earlier version','较早版本'):room.mismatch===room.fileRevision?label('fileConflict'):room.fileVerdict?label(room.fileVerdict):tr('Draft · in review','草稿 · 待审核'),'small'));
      if(room.originalPaths?.[path])c.append(el('small',tr('Original filename: ','原文件名：')+room.originalPaths[path]));
      for(const [mode,title] of [['preview',tr('Preview','预览')],['open',tr('Open','打开')],['reveal',tr('Show in Finder','在 Finder 中显示')]])c.append(actionLink(title,()=>post('file',{path,mode})));
      detail.append(c);
    }
    if(room.state==='awaitingOwner')detail.append(btn(tr('Accept this version','接受此版本'),()=>post('accept',{version:room.revision}),'primary'));
  }
  detail.append(btn(tr('Close details','关闭详情'),()=>{$('inspector').classList.remove('open');},'narrowclose subtle'));
}
function localError(k){errorLocal=k;notice();}
const connectionCopy={
  preserveMemberWindow:['The member window has a draft, an active reply, or an unverified state. Check that window before returning to the assigned conversation.','成员窗口中有草稿、正在生成回复或状态待确认。请先在成员窗口核对，再返回本群会话。'],
  reviewerChat:['Return to this group’s conversation in the member window, then check the connection.','请在成员窗口打开本群绑定的会话，再刷新连接。'],
  reviewerUnavailable:['Check this member’s connection before continuing.','请先检查这位成员的连接。'],
  reviewerChanged:['The website selection differs from the member settings.','网页当前选择与成员设置不一致。'],
  checkingConnection:['Checking the connection…','正在检查连接…'],
  webLogin:['Sign in in this member’s window. Then return here to continue.','请在这位成员的窗口登录，完成后回到群聊继续。'],
  webVerification:['Complete the website verification, then return here.','请在成员窗口完成网站验证，再回到群聊。'],
  webLoading:['The member’s page is loading. Check again when it opens.','成员网页正在加载，打开后请重新检查。'],
  webComposer:['The member’s page has no unambiguous message box yet. Open it to check.','尚未识别到唯一输入框，请打开成员网页检查。'],
  webSelection:['Could not confirm the website’s model or signed-in default. Check the model in the member window.','尚未确认网页模型或已登录的默认选择，请在成员窗口核对模型。'],
  webDefaultOnly:['Signed in. The website shows its default selection. To use it, choose the default for future turns or open the member window to select the configured model.','已登录。网页只显示默认选择。可让后续轮次使用网页默认选择，也可打开成员窗口选择原定模型。'],
  webMismatch:['Switch the website to the member’s model, or adopt the current selection under Members.','请切换到成员设定的模型，或在成员栏采用网页当前选择。'],
  webUnavailable:['The member’s page could not be verified. Open it and refresh the connection.','暂时无法确认成员网页，请打开该窗口后重新检查。'],
  webReady:['Connection ready. Continue the queued message without typing it again.','连接已就绪，可直接继续这条待发消息。'],
  webBusy:['The provider is still replying. Check again after it finishes.','提供方正在回复，结束后请重新检查。'],
  webDraft:['The member’s window has a draft. Save or clear it, then check again.','成员窗口中有草稿，请先保留或清空，再重新检查。'],
  otherRoomDraft:['The website has an exact copy of an instruction saved in another team chat. Continuing clears that copy and resumes this chat’s queued message. The original instruction and its delivery record remain available under Activity in the other chat.','网页输入框里是另一群已保存的完整指令。点继续可移除这份副本，接着处理本群待办。原指令和发送记录仍可在原群的「执行过程」查看。'],
  webLimit:['The provider reported a usage or capacity limit. Check its window before continuing.','提供方提示用量或服务容量受限，请查看成员窗口后再继续。'],
  codexUnavailable:['Open local Codex and check the connection and chosen model.','请打开本机 Codex，核对连接和所选模型。']
};
function recoveryNotice(target,recovery){
  if(recovery.retained || recovery.uncertain){
    const name=display(member(recovery.member))||recovery.member;
    const copy={
      preserveMemberWindow:connectionCopy.preserveMemberWindow,
      checkingConnection:['Checking the original conversation…','正在核对原会话…'],
      draftPreparationDelayed:['TWOS is waiting for the member page to confirm the draft and its attachments. Check the original conversation to continue.','成员网页尚未确认草稿及附件。点「核对原会话」查看原草稿并继续。'],
      attachmentControlUnavailable:['The member page could not attach the file. Check the original draft to retry the upload.','成员网页还未附上文件。请核对原草稿，再重试上传。'],
      uploadOriginal:['The original text matches. Retry the attachment here. TWOS will send once the website confirms the file.','原草稿已核对。请在这里重试上传，网页确认附件后会发送一次。'],
      retainedExact:['The original draft matches. Send it once here, or send it in the member window and return to check.','已核对原草稿。可在这里发送一次，也可在成员窗口发送后返回核对。'],
      sendControlUnavailable:['Your draft is saved. Open the member window and TWOS will send it once when the website’s Send button is ready.','原草稿已保留。点「打开成员窗口并继续发送」，网页的发送按钮就绪后，TWOS 会发送这条草稿一次。'],
      retainedEmpty:['The original composer is empty. Check the member window. If you have never sent this draft there, you can restore its text.','原输入框已空。请检查成员窗口。如确认从未手动发送，可以恢复原草稿。'],
      retainedChanged:['The composer contains different text. Open the member window to review it.','输入框中已有其他内容，请打开成员窗口核对。'],
      retainedPartial:['This conversation contains the request marker. TWOS is checking the complete text before linking its reply.','已在原会话找到这条请求的标记。TWOS 需要核实完整正文，才能关联回复。'],
      retainedAttachment:['The member website has a pasted-text attachment. Open the member window to inspect it, then check the original conversation again.','成员网页中有一个粘贴文本附件。请打开成员窗口核对该附件，再回来核对原会话。'],
      retainedCheck:['Open the original conversation to locate the draft or the sent message, then check again.','请打开成员窗口找到原草稿或已发送消息，再回来核对。'],
      retainedDraft:['The website did not send this draft.','这份网页草稿尚未发送。']
    };
    target.hidden=false;
    const uncertainCopy={
      webAccountChanged:terms.webAccountChanged,
      provisionalEcho:['ChatGPT shows your message on a temporary page. Open the member window. If ChatGPT says the account switched, choose Retry there and return here to check the restored draft. If a reply is in progress, wait for it.','ChatGPT 的临时页面已显示这条消息。打开成员窗口；如果网页提示账户已切换，请点网页上的「重试」，然后返回核对草稿。如果已经开始回复，请等待回复完成。'],
      retainedOriginalUnconfirmed:['The draft matches your original instruction with website formatting. TWOS could not verify the earlier delivery. Open the member window to check the conversation before deciding whether to send there.','已认出原指令，网页调整了引号格式。先前的送达情况待确认。请打开成员窗口检查原对话，再决定是否在网页发送。'],
      rejectedDraftReady:['ChatGPT restored the original draft after the account switch. Send it to continue with the current account.','账户切换后，ChatGPT 已恢复原草稿。确认使用当前账户后即可继续发送。'],
      unconfirmed:['Delivery is unconfirmed. Check the original member conversation.','送达待确认，请核对原成员会话。'],
      checkingConnection:copy.checkingConnection,
      preserveMemberWindow:connectionCopy.preserveMemberWindow,
      retainedExact:['The original text is still in the composer. No matching sent message was found. Check the member window before taking any action.','原文仍在输入框中，当前未找到对应的已发送消息。请打开成员窗口核对。'],
      retainedEmpty:['The original composer is empty. No matching sent message was found in this conversation.','原输入框为空，当前会话中未找到对应的已发送消息。'],
      retainedChanged:['The composer contains different text. No matching sent message was found. Your draft is preserved.','输入框中是其他文字，当前未找到对应的已发送消息。已保留现有草稿。'],
      retainedPartial:['This conversation contains the request marker. TWOS is checking the complete text before linking its reply.','已在原会话找到这条请求的标记。TWOS 需要核实完整正文，才能关联回复。'],
      retainedAttachment:['The member website has a pasted-text attachment. Open the member window to inspect it, then check the original conversation again.','成员网页中有一个粘贴文本附件。请打开成员窗口核对该附件，再回来核对原会话。'],
      retainedCheck:['Could not verify delivery on this page. Open the original conversation and check again.','当前页面无法核实送达。请打开原成员会话后再核对。']
    };
    const confirmedCopy = recovery.state === 'checkingConnection' ? copy.checkingConnection :
      ['The member received this message. Check the original conversation for its reply.','成员已收到消息。可在原会话中核对对应回复。'];
    const sessionStatus=['webLogin','webVerification','webBusy','preserveMemberWindow'].includes(recovery.state);
    const message=sessionStatus?connectionCopy[recovery.state]:recovery.confirmedSent?confirmedCopy:recovery.uncertain?(uncertainCopy[recovery.state]||uncertainCopy.unconfirmed):(recovery.requiresUpload&&recovery.state==='retainedExact'?copy.uploadOriginal:(copy[recovery.state]||copy.retainedDraft));
    target.append(el('strong',name+' · '+recovery.provider),el('span',tr(...message)));
    if(recovery.state==='sendControlUnavailable'){
      const explanation={
        disabled:['The website has disabled Send.','网页的发送按钮当前为禁用状态。'],
        hidden:['The website’s Send button is hidden.','网页的发送按钮当前不可见。'],
        missing:['TWOS could not locate a Send button on this page.','TWOS 在当前页面找不到发送按钮。'],
        ambiguous:['The page shows several possible Send buttons.','当前页面上有多个可能的发送按钮。']
      }[recovery.sendControl];
      if(explanation)target.append(el('span',tr(...explanation)));
    }
    const actions=row();
    if(recovery.retained && recovery.state==='sendControlUnavailable')
      actions.append(btn(tr('Open member window and continue sending','打开成员窗口并继续发送'),()=>post('continueInMemberWindow',{step:recovery.step}),'primary'));
    if((recovery.retained && recovery.state==='retainedExact') || recovery.state==='rejectedDraftReady')
      actions.append(btn(recovery.requiresUpload?tr('Retry attachment and send','重试上传并发送'):tr('Send verified draft','发送已核对的草稿'),()=>post('sendRetained',{step:recovery.step}),'primary'));
    if(recovery.retained && recovery.state==='retainedEmpty')
      actions.append(btn(tr('I have not sent it · restore draft','确认未发送，恢复草稿'),()=>post('restoreDraft',{step:recovery.step}),'primary'));
    if(recovery.nextInstruction){
      actions.append(btn(tr('Keep original unconfirmed · check next instruction','保留原请求为未确认，核对下一条指令'),
        ()=>post('leaveUnconfirmedPlanning',{step:recovery.step,next:recovery.nextInstruction})));
    }
    const check=btn(tr('Check original conversation','核对原会话'),()=>post('checkConnection',{step:recovery.step}));
    check.disabled=recovery.state==='checkingConnection';
    actions.append(check,actionLink(tr('Open member window','打开成员窗口'),()=>post('channel',{member:recovery.member})));
    target.append(actions);
    if(recovery.checked)target.append(el('small',tr('Last checked ','上次检查 ')+new Date(recovery.checked*1000).toLocaleTimeString()));
    return;
  }
  const m=member(recovery.member), message=connectionCopy[recovery.state]||connectionCopy.webUnavailable;
  target.hidden=false;
  target.append(el('strong',(display(m)||recovery.member)+' · '+recovery.provider),el('span',tr(...message)));
  const actions=row();
  if(recovery.state==='webReady'){
    const copies=recovery.duplicates||0;
    actions.append(btn(copies?tr('Continue once · skip duplicate copies','继续一次，跳过重复消息'):tr('Continue queued message','继续待发消息'),
      ()=>post('continueConnection',{step:recovery.step,skipCopies:copies>0}),'primary'));
    if(copies)actions.append(actionLink(tr('Keep and send all','保留并继续全部'),()=>post('continueConnection',{step:recovery.step,skipCopies:false})));
  }else{
    if(recovery.state==='otherRoomDraft')
      actions.append(btn(tr('Keep original and continue this chat','保留原指令，继续本群'),()=>post('continuePastSavedDraft',{step:recovery.step}),'primary'));
    if(recovery.state==='reviewerChat' && recovery.hasBoundChat)
      actions.append(btn(tr('Open assigned conversation','打开本群绑定的会话'),()=>post('openAssignedConversation',{step:recovery.step})));
    if(recovery.state==='webDefaultOnly'){
      actions.append(btn(tr('Use website default for future turns','后续轮次使用网页默认选择'),
        ()=>post('useCheckedSelection',{step:recovery.step,observed:''})));
    }
    if(recovery.state==='webMismatch' && recovery.observed){
      target.append(el('span',tr('Member setting: ','成员设置：')+recovery.expected+tr(' · Website: ',' · 网页当前：')+recovery.observed));
      actions.append(btn(tr('Use ','采用 ')+recovery.observed+tr(' for future turns','，用于后续轮次'),
        ()=>post('useCheckedSelection',{step:recovery.step,observed:recovery.observed})));
    }
    const open=btn(recovery.state==='webLogin'?tr('Sign in to ','登录 ')+recovery.provider:tr('Open connection','打开成员连接'),
      ()=>post('channel',{member:recovery.member}),'subtle');
    const check=btn(recovery.state==='checkingConnection'?tr('Checking…','正在检查…'):tr('Refresh connection','刷新连接'),
      ()=>post('checkConnection',{step:recovery.step}),'primary');
    check.disabled=recovery.state==='checkingConnection';actions.append(open,check);
  }
  target.append(actions);
  if(recovery.checked && recovery.state!=='webReady')target.append(el('small',tr('Last checked ','上次检查 ')+new Date(recovery.checked*1000).toLocaleTimeString()));
}
function notice(){
  const target=$('notice');target.replaceChildren();
  const recovery=room?.recovery;
  target.classList.toggle('recovery',!!recovery?.step);
  if(room?.channelNotice==='reconnectingLocal'){
    target.hidden=false;
    target.append(el('span',tr('Connecting to local Codex to check the original task…','正在连接本机 Codex，连接后会自动核对原任务。')));
    return;
  }
  if(recovery?.step){
    recoveryNotice(target,recovery);
    if(state.error||errorLocal)target.append(el('small',label(state.error||errorLocal)));
    return;
  }
  if(room?.timedOutBuild){
    const attempt=room.timedOutBuild;
    target.hidden=false;
    if(room.completedBuild){
      target.append(el('span',tr('The member finished production. Its saved result is ready to recover.','成员已完成制作，可恢复已保存的原始结果。')),
        btn(tr('Recover files and continue to review','恢复文件并继续审核'),()=>post('recoverCompletedBuild',{step:attempt})));
    } else target.append(el('span',tr('Production reached its time limit. The plan is saved. Starting again uses another member turn.','制作达到时限。规划已保留，重新制作将使用一次成员调用。')),
      btn(tr('Retry production with this plan','沿用规划重新制作'),()=>post('retryTimedOutBuild',{step:attempt})));
    if(state.error||errorLocal)target.append(el('small',label(state.error||errorLocal)));
    return;
  }
  if(room?.unappliedReply){
    const step=room.unappliedReply, memberID=room.attempts.find(a=>a.id===step)?.member;
    target.hidden=false;
    target.append(el('span',label(room.reason)),btn(tr('Read original answer','重读原回复'),()=>post('rereadRoomReply',{step})),
      btn(tr('Request a new answer (one member call)','重新回答（使用一次成员调用）'),()=>post('retryInvalidReply',{step})));
    if(memberID)target.append(actionLink(tr('Open member window','打开成员窗口'),()=>post('channel',{member:memberID})));
    if(room.channelNotice||state.error)target.append(el('small',label(room.channelNotice||state.error)));
    return;
  }
  if(room?.reason==='decision' && !room.reviewNeedingFileEvidence){
    target.hidden=false;
    if(room.planAwaitingContinuation){
      const step=room.planAwaitingContinuation;
      target.append(el('span',tr('The team saved this plan while work was stopped.','工作停止期间，团队已保存这份计划。')),
        actionLink(tr('Read the plan','查看计划'),()=>chooseTab('activity',step)),
        btn(tr('Resume with this plan','按这份计划继续'),()=>post('confirmStoppedPlan',{step})));
      if(state.error||errorLocal)target.append(el('small',label(state.error||errorLocal)));
      return;
    }
    if(room.displayState==='reviewIdentityPending'){
      target.append(el('span',tr('TWOS could not verify that the builder and reviewer used different models. You can inspect the review and files or continue working in this chat.','TWOS 尚未核实制作和审核是否使用了不同模型。你可以查看审核意见和成果，也可以在本群继续工作。')));
      if(room.remainingLocalCheck)target.append(btn(tr('Check delivered files locally and request a new review','运行本机验证并重新审核'),()=>post('verifyRemainingEvidence',{step:room.remainingLocalCheck})));
      if(room.reviewAttempt)target.append(actionLink(tr('Read review','查看审核意见'),()=>chooseTab('activity',room.reviewAttempt)));
      if(room.files?.length)target.append(actionLink(tr('View files','查看成果文件'),()=>chooseTab('files')));
      if(state.error||errorLocal)target.append(el('small',label(state.error||errorLocal)));
      return;
    }
    target.append(el('strong',room.verdict==='needs_evidence'?label('needs_evidence'):label('decision')));
    if(room.remainingLocalCheck){
      const step=room.remainingLocalCheck;
      target.append(btn(tr('Run the remaining checks','运行剩余验证'),()=>post('verifyRemainingEvidence',{step})));
    }
    if(room.verdict==='needs_evidence' && !room.allowLocalChecks && room.members.some(m=>m.product==='Codex' && (m.duties||[m.role]).includes('Builder')))
      target.append(actionLink(tr('Set up local Codex checks','设置 Codex 本机验证'),()=>chooseTab('files')));
    if(room.issue){const details=el('details');details.append(el('summary',tr('View the request','查看需要补充的内容')),el('p',label(room.issue)));target.append(details);}
    target.append(actionLink(tr('Reply to the team','回复团队'),()=>$('message').focus()));
    if(state.error||errorLocal)target.append(el('small',label(state.error||errorLocal)));
    return;
  }
  const msgs=[errorLocal,state.error,room?.reason,room?.issue,room?.channelNotice].filter(Boolean);
  const text=[...new Set(msgs)].map(label).join(' · ');target.hidden=!text;
  if(!text)return;
  target.append(el('span',text));
  if(msgs.includes('approvalRequired')){
    const pending=room.attempts.find(a=>a.id===room.pending);
    if(pending)target.append(btn(tr('Review local action','查看待批准的操作'),()=>post('channel',{member:pending.member})));
  }
  if(msgs.includes('outputNeeded'))target.append(actionLink(tr('Choose folder','选择目录'),()=>post('directory')));
  if(room?.reviewNeedingFileEvidence){
    const step=room.reviewNeedingFileEvidence;
    target.append(btn(tr('Verify files and send the manifest to the reviewer','核对交付文件并发给审核者'),()=>post('recheckDeliveredFiles',{step})));
  } else if(room && ['paused','blocked','stopping'].includes(room.state)&&!room.stop)
    target.append(actionLink(tr('Reconcile','核对状态'),()=>post('reconcile')));
}
window.renderTeam=next=>{
  const prevRoom=room?.id;state=next;room=next.room;
  document.documentElement.lang=state.zh?'zh-CN':'en';
  const text={new:tr('＋ New task','＋ 新建任务'),import:tr('Load earlier chats','载入旧版群聊'),stop:tr('Stop','停止'),settings:tr('Details','详情'),
    membersTab:tr('Members','成员'),activityTab:tr('Activity','执行过程'),filesTab:tr('Files','成果文件'),send:tr('Send ↑','发送 ↑')};
  for(const [id,v] of Object.entries(text))$(id).textContent=v;
  $('search').placeholder=tr('Find a chat','查找群聊');$('search').setAttribute('aria-label',$('search').placeholder);
  $('message').placeholder=tr('Tell your team what you want to accomplish','告诉团队你想完成什么');$('message').setAttribute('aria-label',$('message').placeholder);
  $('attach').setAttribute('aria-label',tr('Attach files','添加附件'));$('mention').setAttribute('aria-label',tr('Mention members','提及成员'));
  $('new').disabled=!state.writable;$('stop').hidden=!room||!['running','paused','stopping'].includes(room.state);$('stop').disabled=room?.state==='stopping';
  $('title').textContent=room?.goal||tr('New task','新建任务');$('roomLabel').textContent=room?label(room.displayState||room.state):'AI Team';
  const l=$('language');l.setAttribute('aria-label',tr('Output language','输出语言'));l.replaceChildren(...[['auto',tr('Auto language','自动语言')],['zh-CN','简体中文'],['en','English']].map(([v,t])=>new Option(t,v)));l.value=room?.language||'auto';
  const m=room?.members[0];$('config').textContent=m?[m.product,m.model,m.effort].filter(Boolean).join(' · '):'';$('config').title=tr('Coordinator settings','协调者设置');
  if(prevRoom!==room?.id){edit=null;focusAttempt='';expanded.clear();mentions=false;errorLocal='';feedStamp='';sideStamp='';composing=false;}
  if(room && (formRoom!==room.id || currentKey!==room.draft.key)){
    $('message').value=room.draft.text||'';recipients=[...room.draft.recipients];currentKey=room.draft.key;sending='';mentions=false;
  }else if(state.error&&sending){sending='';}
  historyList();renderFeed();renderSide();chips();paintMentions();notice();updateSend();formRoom=room?.id||'';
};
$('new').onclick=()=>{saveDraft();post('new');};$('import').onclick=()=>post('import');$('search').oninput=historyList;
$('stop').onclick=()=>post('stop');$('settings').onclick=()=>chooseTab(tab);$('config').onclick=()=>{if(room)startEdit(room.members[0]);};
for(const t of ['members','activity','files'])$(t+'Tab').onclick=()=>chooseTab(t);
$('language').onchange=e=>post('language',{language:e.target.value});$('attach').onclick=()=>post('attach',{key:currentKey});
$('mention').onclick=()=>{mentions=!mentions;paintMentions();};$('send').onclick=send;
const input=$('message');
input.oncompositionstart=()=>{composing=true;};input.oncompositionend=()=>{composing=false;saveDraft();updateSend();};
input.oninput=()=>{errorLocal='';if(!composing)saveDraft();updateSend();if(!composing&&/(?:^|\s)@$/.test(input.value.slice(0,input.selectionStart))){mentions=true;paintMentions();}};
input.onkeydown=e=>{if(e.isComposing||composing||e.keyCode===229)return;if(e.key==='Escape'){mentions=false;paintMentions();}if(e.key==='Enter'&&!e.shiftKey){e.preventDefault();if(!e.repeat)send();}};
async function upload(files){
  if(!room||!files.length)return;
  const target=room.id,key=currentKey;
  if(files.length>8||files.some(f=>f.size>8000000)||files.reduce((n,f)=>n+f.size,0)>12000000){localError('tooLarge');return;}
  try{
    const parts=await Promise.all(files.map(f=>new Promise((ok,no)=>{const r=new FileReader();r.onerror=no;r.onload=()=>ok({name:f.name,bytes:String(r.result).split(',')[1]});r.readAsDataURL(f);})));
    if(room.id!==target||currentKey!==key){localError('wrongVersion');return;}post('upload',{key,files:parts});
  }catch{localError('attachmentUnsupported');}
}
input.onpaste=e=>{const files=Array.from(e.clipboardData?.files||[]);if(files.length){e.preventDefault();upload(files);}};
document.addEventListener('dragover',e=>{if(e.dataTransfer.types.includes('Files')){e.preventDefault();$('compose').classList.add('drop');}});
document.addEventListener('dragleave',e=>{if(!e.relatedTarget)$('compose').classList.remove('drop');});
document.addEventListener('drop',e=>{e.preventDefault();$('compose').classList.remove('drop');upload(Array.from(e.dataTransfer.files));});
