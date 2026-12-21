// Public rendered UI only, in TWOS's isolated content world. Observation never
// returns conversation text. Explicit handoff alone may read one final answer.
(() => {
 'use strict';
 const hosts={'chatgpt.com':'ChatGPT','claude.ai':'Claude','chat.deepseek.com':'DeepSeek'};
 const provider=hosts[location.hostname];
 const visible=e=>Boolean(e?.getClientRects().length)&&getComputedStyle(e).visibility!=='hidden'&&!e.closest('[hidden],[inert],[aria-hidden="true"]');
 const excluded='nav,aside,[role=menu],[data-twos-native-card]';
 // A Claude Code project can display two independent chat histories at once.
 // Only the discussion identified by the public URL and its own composer may participate.
 const isProject=url=>url.pathname.startsWith('/code/project/') && (url.hostname==='claude.ai'||(url.origin===location.origin && selectedProvider()==='Claude'));
 function conversationURL(raw){
  const url=new URL(raw),threads=isProject(url)?url.searchParams.getAll('thread'):[];
  if(threads.length && (threads.length!==1||!/^[A-Za-z0-9_-]{1,160}$/.test(threads[0])))return null;
  url.search='';url.hash='';if(threads.length)url.searchParams.set('thread',threads[0]);return url.href;
 }
 const discussionBindings=window.twosDiscussionBindings ||= new WeakMap();
 const editorSelector='textarea,#prompt-textarea,[contenteditable=true][role=textbox],.tiptap[contenteditable=true]';
 const threadTranscripts=scope=>[...scope.querySelectorAll('[aria-label="讨论串消息"],[aria-label="Thread messages" i],[aria-label="Discussion messages" i]')]
  .filter(e=>visible(e)&&!e.closest(history+',nav,[role=dialog],[data-twos-native-card]'));
 function conversationScope(){
  if(!isProject(location)||!new URL(location.href).searchParams.has('thread'))return document;
  const route=conversationURL(location.href);
  if(!route)return null;
  const editors=[...document.querySelectorAll(editorSelector)].filter(e=>visible(e)&&!e.closest(history+',nav,[role=menu],[role=dialog],[data-twos-native-card]'));
  const roots=editors.filter(e=>!editors.some(parent=>parent!==e&&parent.contains(e)));
  const threadID=new URL(location.href).searchParams.get('thread');
  const label=e=>(e.getAttribute('aria-label')||'').trim();
  const projectPrompts=roots.filter(e=>/^(?:输入您发送给 Claude 的提示词|(?:write|enter) your prompt to Claude)$/i.test(label(e)));
  const standalone=roots.length===1 && window.twosLoadedDiscussion===route;
  const replyLabel=e=>/^(?:撰写您给 Claude 的回复|(?:compose|write) your reply to Claude)$/i.test(label(e));
  const targets=roots.filter(e=>{
   const bound=e.closest('[data-thread-id]');
   if(bound)return bound.getAttribute('data-thread-id')===threadID;
   const labels=[e.getAttribute('aria-label'),e.getAttribute('placeholder'),e.getAttribute('data-placeholder'),e.querySelector('[data-placeholder]')?.getAttribute('data-placeholder')];
   if(labels.some(v=>/^(?:引导此讨论串|引导此讨论串的对话|guide this thread|steer this thread)(?:\.{3}|…)?$/i.test((v||'').trim())))return true;
   // A populated Claude discussion drops the placeholder. Its accessible
   // reply label and the separate project prompt remain visible after relaunch.
   if(replyLabel(e) && (standalone || (projectPrompts.length===1 && projectPrompts[0]!==e)))return true;
   const remembered=discussionBindings.get(e);
   const filled=e instanceof HTMLTextAreaElement?e.value:e.textContent;
   return Boolean(filled?.trim() && remembered?.route===route &&
     remembered.panel.contains(e) && roots.every(other=>other===e||!remembered.panel.contains(other)));
  });
  if(targets.length!==1)return null;
  const editor=targets[0],bound=editor.closest('[data-thread-id]');
  if(bound && roots.filter(e=>bound.contains(e)).length===1)return bound;
  let root=editor;
  if(roots.length===1){
   if(!standalone || !replyLabel(editor))return null;
   // In the narrow layout the official discussion transcript and reply field
   // share a panel; the independent project composer is absent.
   const logs=threadTranscripts(document);
   if(logs.length!==1 || logs[0].contains(editor))return null;
   while(root && !root.contains(logs[0]))root=root.parentElement;
   if(!root||root===document.body||root===document.documentElement)return null;
  }else{
   while(root.parentElement && !roots.some(e=>e!==editor&&root.parentElement.contains(e)))root=root.parentElement;
  }
  if(root===editor||!root.querySelector('button,[role=button]'))return null;
  // A website may change the URL before replacing the discussion editor.
  // Without a DOM thread id, a reused editor cannot prove the new destination.
  const previous=discussionBindings.get(editor);
  if(previous && previous.route!==route)return null;
  if(previous?.panel===root && previous.transcript && root.contains(previous.transcript))return root;
  const logs=threadTranscripts(root);
  const transcript=logs.length===1 && !logs[0].contains(editor)?logs[0]:null;
  // Responsive layouts can wrap the same reply field and transcript in a
  // different panel. Keep their binding only while both DOM nodes survive.
  if(previous && previous.panel!==root &&
     (!replyLabel(editor) || !transcript || transcript!==previous.transcript ||
      (!standalone && projectPrompts.length!==1)))return null;
  discussionBindings.set(editor,{route,panel:root,transcript});return root;
 }
 const exclusions=scope=>scope===document?excluded:'nav,[role=menu],[data-twos-native-card]';
 const all=s=>{
  const scope=conversationScope();
  return scope?[...scope.querySelectorAll(s)].filter(e=>visible(e)&&!e.closest(exclusions(scope))):[];
 };
 const selectedProvider=()=>provider||(location.hostname==='127.0.0.1'?document.documentElement.dataset.twosFixtureProvider:null);
 const assistant='[data-message-author-role="assistant"],[data-markdown-text-style="assistant-message"]';
 const history=assistant+',[data-message-author-role="user"],[data-testid="user-message"],[data-user-message-bubble],[data-role="user"],[data-role="assistant"],[data-message-role="user"],[data-message-role="assistant"],[data-is-streaming],.font-claude-response,.ds-message';
 const speaker=e=>/^(?:(?:You said|你说)[:：]?\s*)+(?:You)?$/i.test(e.textContent.trim())?'user':/^(?:(?:ChatGPT said|ChatGPT 说)[:：]?\s*)+(?:ChatGPT)?$/i.test(e.textContent.trim())?'assistant':null;
 const headings=()=>[...(conversationScope()?.querySelectorAll('h1,h2,h3,h4,h5,h6,[role=heading]')||[])].filter(e=>speaker(e)&&!e.closest(excluded+','+history+',textarea,[contenteditable=true],[hidden],[inert],[aria-hidden="true"]')&&(visible(e)||visible(e.parentElement)));
 const sourceKey=e=>e.closest('[data-message-id]')?.getAttribute('data-message-id')||e.closest('[data-testid^="conversation-turn-"]')?.getAttribute('data-testid')||'';
 const replies=()=>{
  const p=selectedProvider(),s=p==='ChatGPT'?assistant:p==='Claude'?'[data-is-streaming],.font-claude-response':p==='DeepSeek'?'[data-role="assistant"],[data-message-role="assistant"],.ds-message .ds-markdown':assistant;
  const nodes=all(s).filter(e=>!e.parentElement?.closest(s));
  if(p&&p!=='ChatGPT')return nodes;
  const groups=new Map(),hs=headings();
  for(const e of nodes){
   const preceding=hs.filter(h=>Boolean(h.compareDocumentPosition(e)&Node.DOCUMENT_POSITION_FOLLOWING)).at(-1);
   // A shared outer article can contain several turns. Prefer each public
   // speaker heading (including visually hidden accessibility headings) before
   // the generic article, while retaining within-turn summary grouping.
   const group=preceding||sourceKey(e)||e.closest('article,[data-testid^="conversation-turn-"]')||'latest';
   groups.set(group,e);
  }
  return [...groups.values()];
 };
 // One resolver is shared by observation, message cards, uploads and dispatch.
 // Exclude hidden compatibility fields and reply/canvas editors. Nested editor
 // wrappers are one editing root; two independent roots remain ambiguous.
 function composerSelection(){
  if(!conversationScope())return {element:null,count:0,reason:'DISCUSSION_NOT_IDENTIFIED'};
  const candidates=all(editorSelector).filter(e=>!e.disabled&&!e.readOnly&&!e.closest(history+',[role=dialog]'));
  const roots=candidates.filter(e=>!candidates.some(parent=>parent!==e&&parent.contains(e)));
  const known=roots.filter(e=>e.id==='prompt-textarea'||e.querySelector('#prompt-textarea')||e.matches('[data-testid="chat-input"],[data-testid="composer-input"]'));
  const fields=known.length===1 && !isProject(location)?known:roots;
  return {element:fields.length===1?fields[0]:null,count:roots.length,reason:fields.length===1?'COMPOSER_IDENTIFIED':roots.length?'AMBIGUOUS_COMPOSER':'INPUT_UNAVAILABLE'};
 }
 const input=()=>composerSelection().element;
 // The ChatGPT Tab suggestion is an inert decoration inside an empty
 // paragraph. innerText includes the whole suggestion and its keyboard hint.
 // Ignore only that exact structure. Never remove a node from the live editor.
 function composerText(field){
  if(field instanceof HTMLTextAreaElement)return field.value;
  const raw=field.innerText||'';
  if(!raw||location.hostname!=='chatgpt.com'||!field.matches('.ProseMirror[contenteditable=true]')||
     field.childNodes.length!==1)return raw;
  const paragraph=field.firstElementChild;
  if(!paragraph?.matches('p[data-empty-paragraph]'))return raw;
  const widget=paragraph.querySelector(':scope > span.ProseMirror-widget[data-cumberbatch][inert][aria-hidden][contenteditable=false]');
  if(!widget||widget.getAttribute('aria-hidden')==='false'||widget.querySelector('[contenteditable=true],input,textarea,button,a,[data-testid]'))return raw;
  for(const child of paragraph.childNodes){
   if(child===widget)continue;
   if(child.nodeType!==Node.ELEMENT_NODE||!child.matches('br.ProseMirror-trailingBreak,img.ProseMirror-separator')||
      child.hasAttribute('src')||child.childNodes.length)return raw;
  }
  return '';
 }
 const semanticStop=e=>visible(e)&&!e.closest(exclusions(conversationScope())+','+history)&&!e.disabled&&(e.matches('[data-testid="stop-button"]')||/^(stop(?: generating| response)?|停止(?:生成|回复)?)$/i.test(e.getAttribute('aria-label')||e.getAttribute('title')||e.textContent.trim()));
 const isStop=e=>Boolean(e&&conversationScope()?.contains(e))&&(semanticStop(e)||e===deepSeekControl('stop',true));
 const stop=()=>all('button,[role=button]').some(semanticStop)||Boolean(deepSeekControl('stop',true));
 function discussionUserBodies(){
  if(selectedProvider()!=='Claude'||!isProject(location))return [];
  const root=conversationScope();
  if(!root||root===document)return [];
  const result=[];
  for(const heading of [...root.querySelectorAll('[data-take-back-entry] > h3[data-transcript-words]')].slice(-48)){
   if(!/^(?:您说|你说|You said)[:：]/i.test(heading.textContent.trim())||
      heading.closest('blockquote,pre,code,.standard-markdown,'+history+',[data-twos-native-card]'))continue;
   const row=heading.closest('[data-transcript-column-row]');
   if(!row||!root.contains(row)||row.querySelectorAll('h3[data-transcript-words]').length!==1)continue;
   const bodies=[...row.querySelectorAll('[data-prose-font]')].filter(el=>visible(el)&&
    el.closest('[data-transcript-column-row]')===row&&!el.closest('h3,button,[role=button],textarea,[contenteditable=true],[data-twos-native-card]'));
   if(bodies.length===1)result.push(bodies[0]);
  }
  return result;
 }
 const users=()=>all('[data-message-author-role="user"],[data-testid="user-message"],[data-markdown-text-style="user-message"],[data-user-message-bubble],[data-role="user"],[data-message-role="user"],.ds-collapsible-text').concat(discussionUserBodies(),headings().filter(e=>speaker(e)==='user')).filter(e=>!e.closest(assistant));
 const hasLaterUser=reply=>users().some(e=>Boolean(reply.compareDocumentPosition(e)&Node.DOCUMENT_POSITION_FOLLOWING));
 const stoppedAfter=(anchor,before=null)=>selectedProvider()==='ChatGPT'&&Boolean(anchor)&&all('span,div,p').some(e=>
  !e.children.length&&!e.closest(history+',[data-markdown-text-style],.standard-markdown,blockquote,pre,code,textarea,[contenteditable=true]')&&
  /^(?:Stopped thinking|已停止思考)[。.]?$/i.test(e.textContent.trim())&&Boolean(anchor.compareDocumentPosition(e)&Node.DOCUMENT_POSITION_FOLLOWING)&&
  (!before||Boolean(e.compareDocumentPosition(before)&Node.DOCUMENT_POSITION_FOLLOWING)));
 const latestUser=()=>users().sort((a,b)=>a.compareDocumentPosition(b)&Node.DOCUMENT_POSITION_FOLLOWING?-1:1).at(-1);
 // Opaque identity for the currently rendered user turn. No message text
 // leaves the observer. A remounted unidentified turn fails closed for controls.
 function activityIdentity(){
  const user=latestUser();if(!user)return '';
  const key=sourceKey(user);if(key)return 'public:'+key;
  const ids=window.twosActivityIdentities ||= new WeakMap();
  if(!ids.has(user))ids.set(user,crypto.randomUUID());return 'rendered:'+ids.get(user);
 }
 // One scoped control resolver feeds activity, native Stop and dispatch.
 // Prefer accessible semantics. The two unlabeled 16px controls below were
 // observed in the isolated DeepSeek client on 2026-11-05; an unknown icon
 // stays unknown. A missing Send icon is never proof of generation/completion.
 const deepSeekShapes={send:"M8.3125 0.980206C8.66767 1.05312 8.97902 1.2042 9.2627 1.43235C9.48724 1.613 9.73029 1.85795 9.97949 2.10716L14.707 6.8347L13.293 8.24876L9 3.95579V15.0417H7V3.95579L2.70703 8.24876L1.29297 6.8347L6.02051 2.10716C6.26971 1.85795 6.51277 1.613 6.7373 1.43235C6.97662 1.23988 7.28445 1.04404 7.6875 0.980206C7.8973 0.947029 8.1031 0.955183 8.3125 0.980206Z",stop:"M2 4.88C2 3.68009 2 3.08013 2.30557 2.65954C2.40426 2.52371 2.52371 2.40426 2.65954 2.30557C3.08013 2 3.68009 2 4.88 2H11.12C12.3199 2 12.9199 2 13.3405 2.30557C13.4763 2.40426 13.5957 2.52371 13.6944 2.65954C14 3.08013 14 3.68009 14 4.88V11.12C14 12.3199 14 12.9199 13.6944 13.3405C13.5957 13.4763 13.4763 13.5957 13.3405 13.6944C12.9199 14 12.3199 14 11.12 14H4.88C3.68009 14 3.08013 14 2.65954 13.6944C2.52371 13.5957 2.40426 13.4763 2.30557 13.3405C2 12.9199 2 12.3199 2 11.12V4.88Z"};
 function deepSeekControl(kind,requireEnabled=false){
  if(selectedProvider()!=='DeepSeek')return null;
  let root=input()?.parentElement;
  for(let n=0;root&&root!==document.body&&n<5;n++,root=root.parentElement){
   if(root.querySelector(history))break;
   const controls=[...root.querySelectorAll('button,[role=button]')].filter(e=>visible(e)&&!e.closest(excluded+','+history));
   const recognized=controls.map(e=>{
    const label=e.getAttribute('aria-label')||e.getAttribute('title')||e.textContent.trim();
    if(/^(?:Send(?: message| prompt)?|发送(?:消息|提示)?)$/i.test(label)||e.matches('[data-testid="send-button"],[data-testid="chat-input-send"]'))return {element:e,kind:'send'};
    if(/^(?:Stop(?: generating| response)?|停止(?:生成|回复)?)$/i.test(label)||e.matches('[data-testid="stop-button"]'))return {element:e,kind:'stop'};
    if(!e.matches('.ds-button--primary.ds-button--circle'))return null;
    const svg=e.querySelector('svg');if(!svg || !(svg.getAttribute('viewBox')==='0 0 16 16'||(!svg.hasAttribute('viewBox')&&svg.getAttribute('width')==='16'&&svg.getAttribute('height')==='16')) || svg.querySelectorAll('path').length!==1)return {element:e,kind:'unknown'};
    const path=svg.querySelector('path').getAttribute('d');
    return {element:e,kind:Object.keys(deepSeekShapes).find(k=>deepSeekShapes[k]===path)||'unknown'};
   }).filter(Boolean);
   // Do not choose among duplicate, contradictory or unrecognized primary controls.
   if(recognized.length){
    if(recognized.length!==1||recognized[0].kind!==kind)return null;
    const e=recognized[0].element;
    if(requireEnabled&&(e.disabled||e.getAttribute('aria-disabled')==='true'||e.classList.contains('ds-button--disabled')))return null;
    return e;
   }
  }return null;
 }
 function observe(){
  if(!selectedProvider())return {state:'unknown',reason:'UNSUPPORTED_PROVIDER'};
  if(document.querySelector('iframe[src*="challenges.cloudflare.com"],#challenge-running,#challenge-stage')||all('h1,h2').some(e=>/security verification|verify you are human|正在进行安全验证|验证您是真人/i.test(e.textContent)))return {state:'waiting_user',reason:'VERIFICATION'};
  // Generation is observable even if the website temporarily disables or
  // remounts its composer. An ambiguous input must not hide a real Stop signal.
  const last=replies().at(-1),stream=stop()||Boolean(last&&(last.matches('[data-is-streaming="true"]')||last.querySelector('[data-is-streaming="true"]')));
  const selection=composerSelection(),facts={composerCandidates:selection.count};
  if(stream)return {state:'running',reason:'VISIBLE_GENERATION_CONTROL',...facts};
  if(!selection.element)return {state:all('button,a').some(e=>/^(log in|sign in|登录|登入)$/i.test(e.textContent.trim()))?'waiting_user':'unknown',reason:selection.reason,...facts};
  if(selectedProvider()==='DeepSeek'&&!deepSeekControl('send'))return {state:'unknown',reason:'GENERATION_STATE_UNCONFIRMED',...facts};
  if(stoppedAfter(latestUser()))return {state:'idle',reason:'NATIVE_GENERATION_INTERRUPTED',...facts};
  if(last&&hasLaterUser(last))return {state:'unknown',reason:'LATEST_USER_AWAITS_REPLY',...facts};
  return {state:'idle',reason:'VISIBLE_IDLE_COMPOSER',...facts};
 }
 function replyState(reply){
  if(!reply?.isConnected||!replies().includes(reply))return {complete:false,reason:'REPLY_REPLACED'};
  const status=observe();
  if(reply.matches('[data-is-streaming="true"]')||reply.querySelector('[data-is-streaming="true"]'))return {complete:false,reason:'REPLY_STREAMING'};
  const nextUser=users().filter(e=>Boolean(reply.compareDocumentPosition(e)&Node.DOCUMENT_POSITION_FOLLOWING)).sort((a,b)=>a.compareDocumentPosition(b)&Node.DOCUMENT_POSITION_FOLLOWING?-1:1)[0];
  if(interrupted(reply)||stoppedAfter(reply,nextUser))return {complete:false,reason:'REPLY_INTERRUPTED'};
  if(status.state!=='idle')return {complete:false,reason:status.reason};
  if(!text(reply).trim())return {complete:false,reason:'EMPTY_REPLY'};
  return {complete:true,reason:'COMPLETE_REPLY'};
 }
 function interrupted(reply){
  if(!reply)return false;
  if(selectedProvider()==='DeepSeek'){
   // Only provider chrome in this exact message can mark a partial answer.
   // Never interpret quoted "Stopped" or a code example inside Markdown.
   const message=reply.closest('.ds-message');
   if(!message)return false;
   if([...message.querySelectorAll('*')].some(e=>visible(e)&&!e.closest('.ds-markdown,[data-twos-native-card],blockquote,pre,code')&&
    !e.children.length&&/^(?:已停止|Stopped|Response stopped)[。.]?$/i.test(e.textContent.trim())))return true;
   // DeepSeek puts Continue generating in a sibling toolbar, outside
   // .ds-message, when the answer (rather than thinking) was interrupted.
   const nextUser=users().filter(e=>Boolean(reply.compareDocumentPosition(e)&Node.DOCUMENT_POSITION_FOLLOWING))
    .sort((a,b)=>a.compareDocumentPosition(b)&Node.DOCUMENT_POSITION_FOLLOWING?-1:1)[0];
   return all('button,[role=button]').some(e=>e.classList.contains('ds-button')&&!e.closest('.ds-markdown,blockquote,pre,code')&&
    /^(?:继续生成|Continue generating)[。.]?$/i.test(e.textContent.trim())&&
    Boolean(reply.compareDocumentPosition(e)&Node.DOCUMENT_POSITION_FOLLOWING)&&
    (!nextUser||Boolean(e.compareDocumentPosition(nextUser)&Node.DOCUMENT_POSITION_FOLLOWING)));
  }
  if(selectedProvider()!=='Claude')return false;
  // Provider-owned interruption UI, outside the answer Markdown. A quotation
  // inside an answer must never be interpreted as a stop command or terminal.
  return [...reply.querySelectorAll('*')].some(e=>visible(e)&&!e.closest('.standard-markdown,[data-twos-native-card],button,[role=button]')&&
   !e.children.length&&/^(?:Claude(?:'s|’s) response was interrupted\.?|Claude 的回复已中断[。.]?)$/i.test(e.textContent.trim()));
 }
 function userText(user){
  if(speaker(user)!=='user')return text(user);
  const hs=headings(),next=hs[hs.indexOf(user)+1],range=document.createRange();range.setStartAfter(user);
  if(next)range.setEndBefore(next);else range.setEnd(document.body,document.body.childNodes.length);
  const fragment=range.cloneContents();
  fragment.querySelectorAll(excluded+','+assistant+',textarea,[contenteditable=true],form,button,[role=button]').forEach(e=>e.remove());
  return fragment.textContent||'';
 }
 // Public message IDs remain preferred. Without one, hash only this reply and
 // its preceding user turn, never its position in a virtualized history list.
 // Identical question/answer pairs without public IDs are intentionally
 // indistinguishable: reconcile instead of risking another send.
 const identityCache=window.twosReplyIdentityCache ||= new Map();
 function identityEntry(reply,body=text(reply)){
  const user=users().filter(e=>Boolean(e.compareDocumentPosition(reply)&Node.DOCUMENT_POSITION_FOLLOWING))
   .sort((a,b)=>a.compareDocumentPosition(b)&Node.DOCUMENT_POSITION_FOLLOWING?-1:1).at(-1);
  const question=user?userText(user):'';
  if(new TextEncoder().encode(body).length>200000||new TextEncoder().encode(question).length>200000)return null;
  const key=JSON.stringify([selectedProvider(),user?sourceKey(user):'',question,body]);
  let entry=identityCache.get(key);if(entry)return entry;
  entry={value:'',pending:null};identityCache.set(key,entry);
  if(identityCache.size>32)identityCache.delete(identityCache.keys().next().value);
  entry.pending=crypto.subtle.digest('SHA-256',new TextEncoder().encode(key)).then(bytes=>{
   entry.value='rendered-turn-v2:'+[...new Uint8Array(bytes)].map(x=>x.toString(16).padStart(2,'0')).join('');
   window.twosHandoffIdentityReady?.();
  }).catch(()=>{});
  return entry;
 }
 function identity(reply){return sourceKey(reply)||identityEntry(reply)?.value||'';}
 async function previousRenderedIdentity(reply,body){
  const entry=identityEntry(reply,body);
  if(entry)await entry.pending;
  return entry?.value||'';
 }
 async function resolvedLatest(){
  const result=latest();
  if(result.reason==='REPLY_IDENTITY_PENDING')await identityEntry(replies().at(-1))?.pending;
  return latest();
 }
 function text(el){
  // Current Claude puts its public progress/status line alongside, not inside,
  // the final standard-markdown body. Read that body without forwarding status
  // placeholders or duplicate accessibility announcements. Keep the outer
  // message for streaming/identity checks and card placement.
  if(selectedProvider()==='Claude'){
   const bodies=[...el.querySelectorAll('.standard-markdown')].filter(e=>visible(e)&&!e.closest('[class~="group/status"],[role=status],[data-twos-native-card]')&&!e.parentElement?.closest('.standard-markdown'));
   if(bodies.length)return bodies.map(body=>textBody(body)).join('\n\n');
  }
  return textBody(el);
 }
 function textBody(el){
  // Inline file references are answer content, not toolbar controls. Preserve
  // their visible name without activating the preview or exporting file bytes.
  const fileReference=e=>e.closest('p,td,li')&&/^(?:打开 .+ 的预览|Open .+ preview)$/i.test(e.getAttribute('aria-label')||'');
  const controls=[...[...el.querySelectorAll('button,[role=button],[role=toolbar],time,[data-twos-native-card]')].filter(e=>!fileReference(e)),
   ...[...el.querySelectorAll('h3,[role=heading]')].filter(e=>/^(Claude (?:已回复|说|said|replied)[:：])/.test(e.textContent.trim()))
  ].map(e=>[e,e.getAttribute('style')]);
  try{controls.forEach(([e,s])=>e.setAttribute('style',(s||'')+';display:none!important'));return el.innerText||'';}
  finally{controls.forEach(([e,s])=>s===null?e.removeAttribute('style'):e.setAttribute('style',s));}
 }
 function latest(){
  const status=observe();if(status.state!=='idle')return status;
  if(stoppedAfter(latestUser()))return {state:'unknown',reason:'REPLY_INTERRUPTED'};
  const reply=replies().at(-1);if(!reply)return {state:'unknown',reason:'NO_COMPLETE_REPLY'};
  const eligibility=replyState(reply);if(!eligibility.complete)return {state:'unknown',reason:eligibility.reason};
  const body=text(reply);if(!body.trim())return {state:'unknown',reason:'EMPTY_REPLY'};
  if(new TextEncoder().encode(body).length>200000)return {state:'unsupported',reason:'REPLY_TOO_LARGE'};
  // No sidebars, unrelated selection, quoted prior card or partial stream.
  const message=identity(reply);if(!message)return {state:'unknown',reason:'REPLY_IDENTITY_PENDING'};
  return {state:'reply',text:body,message};
 }
 async function seedSnapshot(){
  const result=await resolvedLatest(),user=latestUser();
  window.twosSeedDocumentID ||= crypto.randomUUID();result.documentID=window.twosSeedDocumentID;
  if(user){
   const body=userText(user);
   if(new TextEncoder().encode(body).length>200000)return {state:'unsupported',reason:'CURRENT_MESSAGE_TOO_LARGE'};
   const hash=[...new Uint8Array(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(body)))].map(x=>x.toString(16).padStart(2,'0')).join('');
   if(latestUser()!==user)return {state:'unknown',reason:'SOURCE_TURN_CHANGED'};
   result.userAnchor=(sourceKey(user)||'rendered-user-v2')+':'+hash;
  }
  const current=latest();
  if(current.state!==result.state||current.message!==result.message||current.text!==result.text)return {state:'unknown',reason:'SOURCE_TURN_CHANGED'};
  return result;
 }
 function navigationSafety(){
  const status=observe(),field=input();
  if(status.state!=='idle'||!field)return {state:status.state,hasDraft:true};
  if(composerText(field).trim())return {state:'idle',hasDraft:true};
  // Only inspect the current composer, not files in conversation history.
  let root=field.parentElement;
  for(let depth=0;root&&root!==document.body&&depth<8;root=root.parentElement,depth++){
   if(root.querySelector('[data-message-author-role],[data-testid="user-message"],[data-is-streaming],.font-claude-response,.ds-message'))break;
   if([...root.querySelectorAll('button,[role=button],[data-testid*=attachment],[data-testid*=file-upload]')].some(e=>visible(e)&&(e.matches('[data-testid*=attachment],[data-testid*=file-upload]')||/^(Remove(?: attachment| file)?|移除(?:附件)?)\s+/i.test(e.getAttribute('aria-label')||'')||/\.[a-z0-9]{1,10}$/i.test(e.getAttribute('aria-label')||''))))return {state:'idle',hasDraft:true};
  }
  return {state:'idle',hasDraft:false};
 }
 async function selectedOrLatest(){
  const selection=getSelection();
  if(selection?.rangeCount===1&&!selection.isCollapsed){
   const range=selection.getRangeAt(0),node=range.commonAncestorContainer;
   const element=node.nodeType===Node.ELEMENT_NODE?node:node.parentElement;
   const body=selection.toString();
   const safe=element&&!element.closest('nav,aside,[role=dialog],[role=menu],[data-twos-native-card],textarea,[contenteditable=true]');
   const inReply=replies().some(e=>e.contains(range.startContainer)&&e.contains(range.endContainer)&&replyState(e).complete);
   if(safe&&body.trim()&&new TextEncoder().encode(body).length<=200000&&(!selectedProvider()||(inReply&&observe().state==='idle'))){
    return {state:'reply',text:body,message:'selected-content'};
   }
   return {state:'unknown',reason:'SELECT_A_COMPLETE_REPLY_NOT_A_FLOATING_CONTROL'};
  }
  return resolvedLatest();
 }
 function teamPicker(){
  const selectors=['[data-testid="model-selector-dropdown"]','[data-testid="model-switcher-dropdown-button"]','[data-testid="model-selector"]','[aria-label^="Model:" i]','[aria-label^="模型"]','[aria-label*="ChatGPT model" i]','[aria-label*="ChatGPT 模型"]'];
  return all(selectors.join(',')).filter(e=>e.matches('button,[role=button],[role=combobox]')&&!e.closest(history));
 }
 function teamModel(allowMode=false){
  if(!composerSelection().element)return '';
  const buttons=teamPicker();
  if(buttons.length!==1)return '';
  const b=buttons[0], raw=b.getAttribute('aria-label')||'';
  const generic=/^(?:(?:select|choose|switch) (?:the )?(?:chatgpt )?model|(?:选择|切换)\s*(?:ChatGPT\s*)?模型|模型|model)[：:]?$/i;
  const label=generic.test(raw.trim())?'':raw.replace(/^(?:model|模型)\s*[:：]\s*/i,'').trim();
  const names=[label,...(b.innerText||'').split(/[\r\n]+/)].map(v=>v.trim()).filter(v=>v && v.length<=100 && !generic.test(v));
  const effort=/^(?:(?:thinking|reasoning) effort|思考强度|推理强度|low|medium|high|extra high|xhigh|低|中|中等|高|超高)$/i;
  const choices=selectedProvider()==='ChatGPT'?names.filter(v=>!effort.test(v)):names;
  const pattern=selectedProvider()==='Claude'?/\b(opus|sonnet|haiku|fable)\b/i:selectedProvider()==='ChatGPT'?/\b(gpt[- ]?\d|o\d\b)/i:/deepseek[- ]?(?:v|r)\d/i;
  return choices.find(v=>pattern.test(v))||(allowMode?choices.find(v=>!/[\r\n]/.test(v)):'')||'';
 }
 // Positive, public UI evidence only. A guest may also have a composer.
 // Classify only the blocking account sheet. Never collect field values,
 // reasons, payment instruments, prices or account data from a billing UI.
 function accountNotice(){
  if(selectedProvider()!=='ChatGPT')return false;
  return [...document.querySelectorAll('[role=dialog],[role=alertdialog],dialog[open],[aria-modal=true]')]
   .filter(d=>visible(d)&&!d.closest(history+',article,[data-twos-native-card]'))
   .some(d=>[...d.querySelectorAll('h1,h2,h3,[role=heading]')].some(h=>
     visible(h)&&/(?:\bplan failed to renew\b|renewal (?:payment )?(?:failed|declined)|(?:订阅|套餐|方案)?.{0,10}续[费订]失败|无法续[费订])/i.test(h.textContent||'')));
 }
 function teamConnection(beforeDispatch=false){
  const controls=s=>[...document.querySelectorAll(s)].filter(e=>visible(e)&&!e.closest(history+',article,[data-twos-native-card]'));
  if(!selectedProvider())return {state:'webUnavailable'};
  if(accountNotice())return {state:'webAccountNotice'};
  if(document.querySelector('#challenge-running,#challenge-stage,iframe[src*="challenges.cloudflare.com"]')||controls('h1,h2').some(e=>/security verification|verify you are human|安全验证|验证您是真人/i.test(e.textContent)))return {state:'webVerification'};
  if(controls('a,button,[role=button]').some(e=>e.matches('[data-testid="login-button"]')||/^(log in|sign in|登录|登入)$/i.test((e.getAttribute('aria-label')||e.textContent).trim()))||controls('input[autocomplete="current-password"]').length)return {state:'webLogin'};
  const field=composerSelection().element;
  if(!field)return {state:'webComposer'};
  if(beforeDispatch){
   const warning=controls('[role=alert],[data-testid*=toast]').map(e=>e.innerText||'').join(' ');
   if(/at capacity|usage limit|rate limit|limit reached|too many requests|服务繁忙|容量不足|额度已用完|达到.{0,6}上限/i.test(warning))return {state:'webLimit'};
   if(stop())return {state:'webBusy'};
   const draft=composerText(field);
   if(draft.trim()){
    const marker=/^\[TWOS handoff ([A-Fa-f0-9-]{36})\] /.exec(draft);
    return marker?{state:'webDraft',handoff:marker[1]}:{state:'webDraft'};
   }
   // Claude can restore a home-page attachment before restoring its cover text.
   // Report that held draft before dispatch can add a second room's file.
   if(selectedProvider()==='Claude'&&location.pathname==='/new'&&!location.search&&!location.hash){
    const labels=controls('button,[role=button]').filter(e=>!e.closest('nav,aside,[role=menu],[role=dialog]'))
     .map(e=>(e.getAttribute('aria-label')||e.title||'').trim())
     .filter(name=>/^(?:Remove(?: attachment| file)?|移除(?:附件)?)\s+/i.test(name));
    if(labels.length){
     const own=labels.length===1&&/ TWOS-instruction-([A-Fa-f0-9-]{36})\.txt$/.exec(labels[0]);
     return own?{state:'webDraft',handoff:own[1]}:{state:'webDraft'};
    }
   }
  }
  const model=teamModel(true);
  if(model)return {state:'webReady',model};
  const profile=controls('[data-testid="accounts-profile-button"],[data-testid="profile-button"],[data-testid="user-menu-button"],button[aria-label="Open profile menu" i],button[aria-label="打开个人资料菜单"]');
  const pickers=teamPicker();
  const effortOnly=selectedProvider()==='ChatGPT' && pickers.length===1 &&
    /^(?:low|medium|high|extra high|xhigh|低|中|中等|高|超高)$/i.test((pickers[0].innerText||'').trim());
  if((!pickers.length||effortOnly)&&profile.length)return {state:'webDefault'};
  return {state:'webSelection'};
 }
 // Claude persists its new-chat draft across member windows. Match the saved
 // cover and the bytes shown in the file preview before releasing this copy.
 async function savedClaudeFileDraft(id,hash,release){
  const page=()=>selectedProvider()==='Claude' && location.pathname==='/new' && !location.search && !location.hash;
  const field=composerSelection().element;
  if(!page()||!field)return false;
  const read=()=>field instanceof HTMLTextAreaElement?field.value:field.innerText||'';
  const name='TWOS-instruction-'+id+'.txt',prefix='[TWOS handoff '+id+'] Read '+name+' in full and follow its instructions. SHA-256 ';
  const initial=read(),fileHash=initial.slice(prefix.length);
  const digest=async s=>Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(s))),b=>b.toString(16).padStart(2,'0')).join('');
  if(initial!=='' && (!initial.startsWith(prefix)||!/^[a-f0-9]{64}$/.test(fileHash)||await digest(initial)!==hash))return false;
  const same=()=>page()&&composerSelection().element===field&&read()===initial;
  const label=e=>(e.getAttribute('aria-label')||e.getAttribute('title')||e.innerText||'').trim();
  const buttons=()=>all('button,[role=button]').filter(e=>!e.closest('aside,nav,[role=dialog],[data-twos-native-card]'));
  const controls=()=>{
   if(!same())return null;
   const allButtons=buttons(),remove=allButtons.filter(b=>/^(?:Remove(?: attachment| file)?|移除(?:附件)?)\s+/i.test(label(b)));
   const cards=allButtons.filter(b=>label(b).split(/[,，\n]/)[0].trim()===name);
   if(remove.length!==1||cards.length!==1||label(remove[0]).replace(/^(?:Remove(?: attachment| file)?|移除(?:附件)?)\s+/i,'')!==name)return null;
   return {preview:cards[0],remove:remove[0]};
  };
  const original=controls();if(!original)return false;
  if(!release)return true;
  // Claude renders the file preview in a portal outside the composer and may
  // nest its named dialog inside a dialog shell. Resolve the visible overlay
  // itself, including when the page behind it becomes inert.
  const dialogs=()=>[...document.querySelectorAll('[role=dialog],dialog[open],.cds-dialog-regions')].filter(visible);
  const preview=()=>{
   const ds=dialogs(),named=ds.filter(d=>[...d.querySelectorAll('h1,h2,h3,[role=heading]')].some(h=>h.textContent.trim()===name));
   const inner=named.filter(d=>!named.some(other=>other!==d&&d.contains(other)));
   return inner.length===1&&ds.every(d=>d.contains(inner[0])||inner[0].contains(d))?inner[0]:null;
  };
  if(dialogs().length)return false;
  const wait=async f=>{for(let i=0;i<40;i++){const v=f();if(v)return v;await new Promise(r=>setTimeout(r,100));}return null;};
  original.preview.click();
  const dialog=await wait(preview);
  if(!dialog)return 'previewUnavailable';
  const content=await wait(()=>[...dialog.querySelectorAll('pre,code,.whitespace-pre-wrap,[role=document]')].some(e=>e.textContent.length>0));
  let matches=false;
  if(content)for(const node of dialog.querySelectorAll('pre,code,.whitespace-pre-wrap,[role=document]')){
   for(const s of new Set([node.textContent,node.innerText])){
    if(!s||s.length>12000000)continue;
    const actual=await digest(s);
    // For an attachment-only draft the saved native cover commits to the file hash.
    if(initial ? actual===fileHash : await digest(prefix+actual)===hash){matches=true;break;}
   }
   if(matches)break;
  }
  const close=[...dialog.querySelectorAll('button,[role=button]')].filter(b=>visible(b)&&
   [b.getAttribute('aria-label'),b.getAttribute('title'),b.textContent,...[...b.querySelectorAll('svg title')].map(t=>t.textContent)]
    .some(t=>/^(?:close(?: preview)?|关闭(?:预览)?)$/i.test((t||'').trim())));
  if(close.length!==1)return 'previewCloseUnavailable';
  close[0].click();
  if(!await wait(()=>!dialogs().length))return 'previewCloseUnavailable';
  if(!matches)return 'previewMismatch';
  const current=controls();
  if(!current||current.remove!==original.remove||current.preview!==original.preview)return 'draftChanged';
  current.remove.click();
  if(!await wait(()=>same()&&!buttons().includes(current.remove)&&!buttons().includes(current.preview)))return false;
  if(initial==='')return same();
  field.focus();if(!same())return false;
  if(field instanceof HTMLTextAreaElement)field.select();
  else{const range=document.createRange();range.selectNodeContents(field);const s=getSelection();s.removeAllRanges();s.addRange(range);}
  return document.execCommand('delete',false)&&!read().trim();
 }
 async function savedHomeDraftMatches(id,hash,release=false){
  if(selectedProvider()==='Claude')return savedClaudeFileDraft(id,hash,release);
  const onHome=()=>selectedProvider()==='ChatGPT' && location.pathname==='/' && !location.search && !location.hash &&
   teamConnection(true).handoff===id;
  if(!onHome())return false;
  const field=input(),form=field?.closest('form');
  if(!form || [...form.querySelectorAll(editorSelector)].some(e=>visible(e)&&e!==field&&!field.contains(e)&&!e.contains(field)))return false;
  function plain(){
   if(form.querySelector('input[type=file]') && [...form.querySelectorAll('input[type=file]')].some(e=>e.files?.length))return false;
   const chips='[data-testid*=attachment],[data-testid*=file-card],[data-file-id],button[aria-label^="Remove " i],button[aria-label^="移除"],[contenteditable=false],img,video,audio,canvas';
   return ![...form.querySelectorAll(chips)].some(e=>visible(e)) &&
    (field instanceof HTMLTextAreaElement || (field.isContentEditable &&
     [...field.querySelectorAll('*')].every(e=>/^(P|DIV|BR|SPAN)$/.test(e.tagName))));
  }
  const read=()=>field instanceof HTMLTextAreaElement?field.value:field.innerText;
  if(!plain())return false;
  const initial=read(),bytes=await crypto.subtle.digest('SHA-256',new TextEncoder().encode(initial));
  const digest=Array.from(new Uint8Array(bytes),b=>b.toString(16).padStart(2,'0')).join('');
  if(digest!==hash || !onHome() || input()!==field || !plain() || read()!==initial)return false;
  if(!release)return true;
  field.focus();
  if(!onHome() || input()!==field || !plain() || read()!==initial)return false;
  if(field instanceof HTMLTextAreaElement)field.select();
  else{const r=document.createRange();r.selectNodeContents(field);const sel=getSelection();sel.removeAllRanges();sel.addRange(r);}
  return document.execCommand('delete',false) && !read().trim();
 }
 window.twosProviderDOM={composerText,latestUser,userText,accountNotice,savedHomeDraftMatches,conversationScope,conversationURL,discussionUserBodies,teamModel,teamConnection,activityIdentity,observe,latest,resolvedLatest,seedSnapshot,selectedOrLatest,replies,text,navigationSafety,composerSelection,replyState,identity,previousRenderedIdentity,isStop,deepSeekControl,interrupted,speaker,headings,stoppedAfter};
 // Only a genuine user activation of a recognized native Stop control signals
 // the host. Isolated-world handler + native frame/origin checks stay in force.
 if(!window.twosNativeStopListener){
  window.twosNativeStopListener=true;
  const revokeFromNativeStop=event=>{
   if(event.type==='keydown'&&!['Enter',' '].includes(event.key))return;
   if(event.type==='pointerdown'&&event.button!==0)return;
   const control=event.target instanceof Element?event.target.closest('button,[role=button]'):null;
   if(!event.isTrusted||!control||!window.twosProviderDOM?.isStop(control))return;
   window.twosTransferLease=crypto.randomUUID();
   window.webkit?.messageHandlers?.twosHandoff?.postMessage({action:'nativeStop',source:location.href});
  };
  // Capture intent before the provider disables/replaces its Stop on release.
  // Click remains for accessibility activation. Repeated revocation is safe;
  // none of these events grant sending, execution or approval permission.
  for(const type of ['pointerdown','keydown','click'])document.addEventListener(type,revokeFromNativeStop,true);
 }

})();
