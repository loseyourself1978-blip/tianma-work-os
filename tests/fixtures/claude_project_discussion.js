const api=window.twosProviderDOM;
const assert=(condition,why)=>{if(!condition)throw Error(why);};
document.documentElement.dataset.twosFixtureProvider='Claude';
history.replaceState(null,'','/code/project/demo?thread=t1&tracking=fixture');
document.body.innerHTML=`
  <main><section id="project"><div data-testid="user-message">Project question</div>
    <div data-is-streaming="false">Private project reply</div><textarea placeholder="Ask Claude"></textarea>
    <button aria-label="Send">Send</button><button aria-label="Stop">Stop</button></section>
  <aside id="thread"><div data-testid="user-message">Discussion question</div>
    <div data-is-streaming="false" data-message-id="discussion-1">Discussion reply</div>
    <form><textarea placeholder="引导此讨论串…"></textarea><button type="button" aria-label="Send">Send</button></form></aside></main>`;
const project=document.querySelector('#project'),thread=document.querySelector('#thread');
project.querySelector('textarea').value='Project draft';
// The official discussion editor removes its placeholder while it contains a draft.
const discussionEditor=thread.querySelector('textarea');
discussionEditor.setAttribute('aria-label','撰写您给 Claude 的回复');
project.querySelector('textarea').setAttribute('aria-label','输入您发送给 Claude 的提示词');
discussionEditor.addEventListener('input',()=>discussionEditor.removeAttribute('placeholder'));
let sends=0;
thread.querySelector('button').onclick=()=>{
  sends++;
  const editor=thread.querySelector('textarea'),u=document.createElement('div'),r=document.createElement('p');
  if(sends===1){u.dataset.testid='user-message';u.textContent=editor.value}
  else{
    // The real Code discussion has no user-message test id. Its screen-reader
    // heading and rendered Markdown are separate parts of the same transcript row.
    u.setAttribute('data-transcript-column-row','');
    const entry=document.createElement('div'),heading=document.createElement('h3'),body=document.createElement('div');
    entry.setAttribute('data-take-back-entry','');heading.setAttribute('data-transcript-words','');
    heading.textContent='您说：'+editor.value.split('\n')[0];
    body.setAttribute('data-prose-font','');body.textContent=editor.value;
    entry.append(heading,body);u.append(entry);
  }
  editor.value='';
  editor.setAttribute('placeholder','引导此讨论串…');
  r.dataset.isStreaming='false';r.dataset.messageId='reply-'+sends;r.textContent='Fixture reply '+sends;
  thread.querySelector('form').before(u,r);
};
project.querySelector('button').onclick=()=>{throw Error('Project composer was used');};
const stop=document.createElement('button');stop.setAttribute('aria-label','Stop');thread.append(stop);
assert(api.observe().state==='running' && api.isStop(stop) && !api.isStop(project.querySelector('[aria-label=Stop]')),'scope stop and generation');
stop.remove();
const url=api.conversationURL(location.href);
const request={provider:'Claude',targetURL:url,id:'discussion-1',text:'Synthetic discussion handoff'};
assert(api.conversationScope()===thread && api.latest().text==='Discussion reply','wrong source scope');
for(let i=1;i<=2;i++){
  const op={...request,id:'discussion-'+i,text:'Synthetic discussion handoff '+i};
  const reply=await transfer(op);
  assert(reply.state==='reply' && reply.reply==='Fixture reply '+i && reply.conversationURL===url,'wrong response '+reply.state);
  assert((await transfer({...op,inspectOnly:true})).state==='reply' && sends===i,'inspection replay');
  if(i===2){
    const body=thread.querySelector('[data-transcript-column-row] [data-prose-font]');
    body.append('Edited after submission');
    assert((await transfer({...op,inspectOnly:true})).state==='unknown' && sends===i,'accessible heading accepted a different body');
    body.textContent='[TWOS handoff '+op.id+']\n'+op.text;
    const heading=thread.querySelector('[data-take-back-entry] h3');
    heading.textContent='Claude 已回复：'+op.text;
    assert((await transfer({...op,inspectOnly:true})).state==='unknown' && sends===i,'assistant quote accepted as delivery');
    heading.textContent='您说：[TWOS handoff '+op.id+']';
  }
}
assert(project.querySelector('textarea').value==='Project draft','project draft changed');
// Reopen a discussion whose editor already contains the marked draft, before
// the new document has observed its empty-editor placeholder.
const retained={...request,id:'discussion-retained',text:'Retained discussion text'};
const replacement=discussionEditor.cloneNode(false);
replacement.removeAttribute('placeholder');
replacement.value='[TWOS handoff '+retained.id+']\n'+retained.text;
discussionEditor.replaceWith(replacement);
assert(api.composerSelection().element===replacement,'could not identify retained discussion');
assert((await transfer({...retained,resumeDraft:true})).state==='reply' && sends===3,'retained discussion delivery');
assert(project.querySelector('textarea').value==='Project draft','retained send changed project draft');
history.replaceState(null,'','?thread=t2');
assert(!api.composerSelection().element,'old editor survived a route switch');
assert(['target_changed','not_loaded'].includes((await transfer({...request,inspectOnly:true})).state),'cross-thread receipt');
history.replaceState(null,'','?thread=t1');
thread.querySelector('textarea').removeAttribute('placeholder');
thread.querySelector('textarea').removeAttribute('aria-label');
assert(!api.composerSelection().element && (await transfer(request)).state==='not_loaded','unidentified scope');
// A narrow Claude Code pane exposes only the thread transcript and its reply field.
project.remove();
const log=document.createElement('section');
log.setAttribute('aria-label','讨论串消息');
const row=document.createElement('div');row.setAttribute('data-transcript-column-row','');
log.append(row);thread.prepend(log);
const solo=thread.querySelector('textarea');
solo.setAttribute('aria-label','撰写您给 Claude 的回复');
solo.setAttribute('placeholder','引导此讨论串…');
assert(api.composerSelection().element===solo,'standalone discussion with its own transcript');
// Widening the same thread reintroduces the independent project and changes
// the outermost panel. Neither its visible draft nor the destination changes.
const layout=document.querySelector('main'),wide=document.createElement('section');
layout.prepend(project);thread.before(wide);wide.append(thread);
assert(api.composerSelection().element===solo && api.conversationScope()===wide,'lost original discussion after resize');
assert(project.querySelector('textarea').value==='Project draft','layout switch changed project draft');
history.replaceState(null,'','/code/project/other?thread=t1');
assert(!api.composerSelection().element,'same thread label in different project accepted');
history.replaceState(null,'','/code/project/demo?thread=t1');
const differentLog=log.cloneNode(true),changedPanel=document.createElement('section');
log.replaceWith(differentLog);wide.before(changedPanel);changedPanel.append(wide);
assert(!api.composerSelection().element,'different transcript accepted after panel replacement');
differentLog.replaceWith(log);changedPanel.before(wide);changedPanel.remove();
wide.before(thread);wide.remove();project.remove();
assert(api.composerSelection().element===solo,'original discussion not restored after narrowing');
history.replaceState(null,'','?thread=t2');
assert(!api.composerSelection().element,'old standalone editor during thread navigation');
history.replaceState(null,'','?thread=t1');
log.setAttribute('aria-label','Project messages');
assert(!api.composerSelection().element,'project transcript accepted as standalone discussion');
log.setAttribute('aria-label','讨论串消息');
solo.setAttribute('aria-label','输入您发送给 Claude 的提示词');
solo.removeAttribute('placeholder');
assert(!api.composerSelection().element,'project prompt accepted in place of discussion reply');
return 'matched';
