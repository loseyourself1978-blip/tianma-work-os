// Named isolated WKContentWorld, invoked by a confirmed native transfer only.
// Uses the site's visible composer and send control. No fetch, private APIs,
// cookies, background-history extraction, synthetic keys or provider fallback.
return await (async () => {
 'use strict';
 const dom=window.twosProviderDOM;
 if(!dom)return {state:'not_loaded',reason:'OBSERVER_UNAVAILABLE'};
 const clean=raw=>dom.conversationURL(raw);
 const original=clean(request.targetURL);
 if(!original)return {state:'target_changed'};
 const origin=new URL(original).origin;
 // A follow-up has a journalled conversation even before its response supplies a URL.
 const inspectionURL=request.inspectOnly && request.allowTeamMode ? request.inspectionURL : null;
 const onInspectionTarget=()=>!inspectionURL||clean(location.href)===inspectionURL;
 if(!onInspectionTarget())return {state:'target_changed'};
 if(new URL(original).searchParams.has('thread') && clean(location.href)!==original)return {state:'target_changed'};
 const scope=dom.conversationScope();
 if(!scope)return {state:'not_loaded',reason:'DISCUSSION_NOT_IDENTIFIED'};
 const scoped=scope!==document;
 if(scoped && clean(location.href)!==original)return {state:'target_changed'};
 const provider=request.provider;
 const host={ChatGPT:'chatgpt.com',DeepSeek:'chat.deepseek.com',Claude:'claude.ai'}[provider];
 const localFixture=location.hostname==='127.0.0.1'&&new URL(original).origin===location.origin;
 if((location.hostname!==host&&!localFixture)||location.origin!==origin||(!request.inspectOnly&&clean(location.href)!==original))return {state:request.inspectOnly?'unknown':'target_changed'};
 const lease=window.twosTransferLease;
 const same=()=>onInspectionTarget()&&window.twosTransferLease===lease&&location.origin===origin&&dom.conversationScope()===scope&&(!scoped||clean(location.href)===original);
 const teamModelMatches=()=>{
  const connection=request.allowTeamMode===true?window.twosProviderDOM?.teamConnection?.():null;
  if(request.teamWebsiteDefault===true)return connection?.state==='webDefault' ||
    (request.followWebsiteSelection===true && connection?.state==='webReady' && Boolean(connection.model));
  if(!request.expectedReviewModel)return true;
  if(request.allowTeamMode===true && connection?.state!=='webReady')return false;
  const label=connection?connection.model:window.twosProviderDOM?.teamModel?.(false);
  if(!label)return false;
  return Array.isArray(request.allowedTeamSelections)
    ? request.allowedTeamSelections.includes(label.trim().toLowerCase())
    : label===request.expectedReviewModel;
 };
 const targetCurrent=()=>same()&&teamModelMatches()&&clean(location.href)===original&&(!request.expectedActivity||window.twosProviderDOM?.activityIdentity()===request.expectedActivity);
 // A provider may briefly remove its selector during an effort change. Wait
 // only for that same dialog/document and recheck the complete target.
 let pickerDeadline=0;
 const waitForTeamPicker=async()=>{
  if(!request.expectedReviewModel||!same()||clean(location.href)!==original||window.twosProviderDOM?.teamModel?.(request.allowTeamMode===true))return false;
  if(!pickerDeadline)pickerDeadline=performance.now()+3000;
  while(performance.now()<pickerDeadline && same() && clean(location.href)===original){
   await new Promise(resolve=>setTimeout(resolve,75));
   if(window.twosProviderDOM?.teamModel?.(request.allowTeamMode===true))return targetCurrent();
  }
  return false;
 };
 const visible=el=>Boolean(el?.getClientRects().length)&&getComputedStyle(el).visibility!=='hidden';
 const normalize=s=>(s||'').replace(/\r\n?/g,'\n').trim();
 const plain=el=>{
  const copy=el.cloneNode(true);
  copy.querySelectorAll('button,[role=button],[data-twos-native-card],textarea,[contenteditable=true]').forEach(x=>x.remove());
  copy.querySelectorAll('h1,h2,h3,h4,h5,h6,[role=heading]').forEach(x=>{
   if(dom.speaker(x)==='user')x.remove();
  });
  return copy.textContent||'';
 };
 // Inspect challenge/login before any DOM mutation. Do not touch the challenge frame.
 const heading=[...document.querySelectorAll('h1,h2')].filter(visible).map(x=>x.textContent).join(' ');
 if(document.querySelector('iframe[src*="challenges.cloudflare.com"],#challenge-running,#challenge-stage')||/security verification|verify you are human|正在进行安全验证|验证您是真人/i.test(heading))return {state:'verification'};
 const alerts=[...document.querySelectorAll('[role=alert],[data-testid*=toast]')].filter(e=>visible(e)&&!e.closest('[data-message-author-role],[data-is-streaming],.font-claude-response,.ds-message,[data-twos-native-card]')).map(e=>e.innerText||'').join(' ');
 if(/at capacity|overloaded|服务繁忙|容量不足/i.test(alerts))return {state:'provider_limited',reason:'SERVICE_CAPACITY'};
 if(/usage limit|rate limit|limit reached|too many requests|额度|达到.{0,6}上限/i.test(alerts))return {state:'provider_limited',reason:'SERVICE_LIMIT'};
 if(/network error|connection lost|网络错误|网络连接失败/i.test(alerts))return {state:'unknown',reason:'NETWORK_UNAVAILABLE'};
 const composerFields=()=>{
  const selection=window.twosProviderDOM?.composerSelection();
  return selection?.element?[selection.element]:[];
 };
 const fields=composerFields();
 if(fields.length!==1 && (!request.inspectOnly || request.readinessOnly)){
  const login=[...scope.querySelectorAll('button,a')].filter(visible).some(e=>/^(log in|sign in|登录|登入)$/i.test(e.textContent.trim()));
  return {state:login?'login':'not_loaded',reason:window.twosProviderDOM?.composerSelection().reason||'OBSERVER_UNAVAILABLE'};
 }
 if(request.readinessOnly)return {state:'input_ready'};
 let input=fields[0];const value=()=>input instanceof HTMLTextAreaElement?input.value:input.innerText;
 // Claude's rich-text composer can expand paragraph breaks. Keep the full
 // Team instruction in a single JSON-encoded line; old receipts retain their wire format.
 const marker='[TWOS handoff '+request.id+']';
 const documentWire=request.teamReview===true && request.allowTeamMode===true && ['Claude','ChatGPT'].includes(provider) && request.teamWireVersion===2;
 const documentName='TWOS-instruction-'+request.id+'.txt';
 if(documentWire && (request.files?.length!==1 || request.files[0].name!==documentName ||
     request.files[0].id!==request.id || request.files[0].hash!==request.hash ||
     !/^[a-f0-9]{64}$/.test(request.hash)))return {state:'unsupported',reason:'ATTACHMENT_SCOPE_CHANGED'};
 const prompt=documentWire ? marker+' Read '+documentName+' in full and follow its instructions. SHA-256 '+request.hash :
  request.teamReview && request.teamWireVersion===1
   ? marker+' '+JSON.stringify({instruction:request.text}) : marker+'\n'+request.text;
 // Derive the observed Retry renderings from the complete frozen wire.
 // Never unescape arbitrary user or assistant text.
 const retryWires=new Set();
 if(request.allowTeamMode===true && provider==='ChatGPT' && request.teamWireVersion===1 && !request.files?.length){
  retryWires.add(prompt.replaceAll('\\"','\\\\"'));
  // An embedded multiline CSV introduces escaped backslashes in the outer JSON.
  // The provider can escape those too. Match the whole frozen projection.
  retryWires.add(prompt.replace(/\\(?=["\\])/g,'\\\\'));
  retryWires.delete(prompt);
 }
 const retryRendered=body=>request.inspectOnly && retryWires.has(normalize(body));
 // Bounded control metadata only, without private editor or file contents.
 const uploadShape=()=>[...scope.querySelectorAll('input[type=file]')].slice(0,12).map((e,index)=>{
  const chain=[];for(let p=e.parentElement,n=0;p&&p!==document.body&&n<4;p=p.parentElement,n++)chain.push({tag:p.tagName,role:p.getAttribute('role'),testID:p.getAttribute('data-testid'),className:String(p.className||'').slice(0,180),visible:visible(p),containsDraft:p.contains(input)});
  return {index,accept:e.accept.slice(0,400),multiple:e.multiple,disabled:e.disabled,directory:e.webkitdirectory||e.hasAttribute('directory'),capture:e.getAttribute('capture'),selfAriaHidden:e.getAttribute('aria-hidden'),ariaHidden:Boolean(e.closest('[aria-hidden=true]')),chain};
 });
 const isSendControl=e=>{
  const namedBy=(e.getAttribute('aria-labelledby')||'').trim().split(/\s+/).map(id=>document.getElementById(id)?.textContent||'').join(' ').trim();
  const labels=[e.getAttribute('aria-label'),e.getAttribute('title'),namedBy].map(v=>(v||'').trim()).filter(Boolean);
  const form=input?.closest('form');
  if(provider==='ChatGPT'&&form&&!form.contains(e)&&e.form!==form)return false;
  const caption=(e.matches('input[type=submit]')?e.value:e.textContent).trim();
  if([...labels,caption,e.getAttribute('data-testid')||''].some(v=>/voice|speech|dictat|stop|cancel|语音|听写|停止|取消/i.test(v)))return false;
  const send=/^(?:send(?: (?:a |the )?(?:message|prompt))?|发送(?:消息|提示词?|提示语|提示信息)?)(?:\s*[（(](?:Enter|Return|回车)[）)])?$/i;
  if(e.matches('[data-testid="send-button"],#composer-submit-button,[data-testid="chat-input-send"]')||[...labels,caption].some(v=>send.test(v)))return true;
  // An unlabelled native submitter belongs only to the form owning this editor.
  return provider==='ChatGPT'&&form&&e.matches('button[type=submit],input[type=submit]')&&e.form===form&&
   !labels.length&&!caption&&!e.hasAttribute('formaction')&&!e.hasAttribute('formtarget')&&
   !e.hasAttribute('aria-haspopup')&&!e.hasAttribute('data-testid');
 };
 const sendShape=()=>[...scope.querySelectorAll('button,[role=button]')].filter(isSendControl).slice(0,8).map(e=>({tag:e.tagName,testID:e.getAttribute('data-testid'),visible:visible(e),disabled:Boolean(e.disabled),ariaDisabled:e.getAttribute('aria-disabled'),inHistory:Boolean(e.closest('[data-twos-native-card],[data-message-author-role],[data-is-streaming],.font-claude-response'))}));
 const deepSeekSend=(requireEnabled=true)=>provider==='DeepSeek' ? window.twosProviderDOM?.deepSeekControl('send',requireEnabled)||null : null;
 // Limit reconciliation to visible conversation messages, not account history.
 const selectors=provider==='ChatGPT'?{user:'[data-message-author-role="user"],[data-testid="user-message"],[data-markdown-text-style="user-message"],[data-user-message-bubble]',reply:'[data-message-author-role="assistant"],[data-markdown-text-style="assistant-message"]'}:
 provider==='DeepSeek'?{user:'[data-role="user"],[data-message-role="user"],.ds-message .ds-collapsible-text',reply:'[data-role="assistant"],[data-message-role="assistant"],.ds-message .ds-markdown'}:
 {user:'[data-testid="user-message"]',reply:'[data-is-streaming],.font-claude-response'};
 const messages=()=>{
  const nodes=[...scope.querySelectorAll(selectors.user)];
  if(scoped && provider==='Claude'){
   const bodies=dom.discussionUserBodies();
   if(bodies.length)nodes.push(...bodies.filter(e=>!nodes.includes(e)));
   nodes.sort((a,b)=>a===b?0:a.compareDocumentPosition(b)&Node.DOCUMENT_POSITION_FOLLOWING?-1:1);
  }
  return nodes.filter(e=>visible(e)&&!e.closest('textarea,[contenteditable=true],[data-twos-native-card]')).slice(-8);
 };
 const matchesPrompt=e=>{
  const body=plain(e),compact=v=>v.replace(/\s/g,'');
  if(documentWire){
   const at=body.indexOf(marker);
   if(at<0)return false;
   const before=normalize(body.slice(0,at)),cover=normalize(body.slice(at));
   if(cover!==prompt)return false;
   if(before.includes(documentName))return true;
   // Claude puts its file card and the text bubble in sibling nodes of
   // the same user turn. Stop at the first boundary containing another
   // message, an answer, a composer, or the surrounding conversation.
   for(let turn=e,depth=0;turn&&turn!==scope&&turn!==document.body&&depth<6;turn=turn.parentElement,depth++){
    if(turn.querySelector(selectors.reply+',textarea,[contenteditable=true],nav,aside,[data-twos-native-card]'))break;
    const users=[...turn.querySelectorAll(selectors.user)];
    if(users.some(other=>other!==e&&!e.contains(other)&&!other.contains(e)))break;
    const cards=[...turn.querySelectorAll('button,[role=button]')].filter(node=>
     visible(node) && !node.closest('[data-twos-native-card]') &&
     [node.getAttribute('aria-label'),node.getAttribute('title'),node.innerText].some(label=>
      label?.split(/[,，\n]/).some(part=>part.trim()===documentName)));
    if(cards.length===1)return true;
    if(cards.length>1)return false;
   }
   return false;
  }
  if(compact(body)===compact(prompt)||retryRendered(body))return true;
  if(provider==='Claude'||provider==='ChatGPT'){
   // Both observed user-message renderers use inline Markdown code rather
   // than echoing its backticks. Restore only delimiters proved by the frozen
   // submitted body, inside actual inline CODE nodes. Never strip punctuation
   // globally or accept a prefix; changed code/body still fails reconciliation.
   const copy=e.cloneNode(true);
   for(const code of copy.querySelectorAll('code')){
    if(code.closest('pre'))continue;
    const value=code.textContent;
    for(let n=1;n<=16;n++){
     const fence='`'.repeat(n),wrapped=fence+value+fence;let at=prompt.indexOf(wrapped);
     while(at>=0){
      if(prompt[at-1]!=='`'&&prompt[at+wrapped.length]!=='`'){code.replaceWith(document.createTextNode(wrapped));at=-2;break;}
      at=prompt.indexOf(wrapped,at+1);
     }
     if(at===-2)break;
    }
   }
   if(compact(plain(copy))===compact(prompt))return true;
  }
  if(provider!=='ChatGPT'||!request.files?.length)return false;
  // The visible ChatGPT user-message wrapper prepends attachment captions.
  // Require the unique marker and the ENTIRE exact submitted body through
  // the end of this user message, never a substring inside an assistant reply.
  const at=body.indexOf('[TWOS handoff '+request.id+']');
  return at>=0&&compact(body.slice(at))===compact(prompt);
 };
 const turnHeadings=()=>provider==='ChatGPT'?(window.twosProviderDOM?.headings()||[]):[];
 const semanticReceipt=()=>{
  const headings=turnHeadings();
  for(let i=0;i<headings.length;i++){
   if(window.twosProviderDOM?.speaker(headings[i])!=='user')continue;
   // A modern ChatGPT turn has a semantic user heading but no stable user
   // data attribute. Its sibling tool/thinking output precedes the assistant
   // heading. Match a bounded single-user container before considering the
   // wider heading range; never accept only a prefix of the submitted body.
   let container=headings[i].parentElement;
   for(let depth=0;container&&container!==document.body&&depth<6;depth++,container=container.parentElement){
    if(headings.filter(h=>container.contains(h)).length!==1||container.querySelector(selectors.reply))break;
    if(matchesPrompt(container))return container;
   }
   const range=document.createRange();range.setStartAfter(headings[i]);
   if(headings[i+1])range.setEndBefore(headings[i+1]);else range.setEnd(document.body,document.body.childNodes.length);
   // Match the entire chosen body + unique marker. Heading boundaries exclude
   // another answer, composer and our own saved receipt. No history request.
   if(matchesPrompt(range.cloneContents()))return headings[i];
  }return null;
 };
 // Current ChatGPT renders a semantic user bubble with a nested searchable
 // body. Its collapse decoration is outside that body. Require the entire
 // submitted text inside the same user bubble, never any arbitrary text node
 // or an assistant quotation containing the marker.
 const matchesUser=e=>matchesPrompt(e)||(provider==='ChatGPT'&&e.matches('[data-user-message-bubble]')&&[...e.querySelectorAll('[data-search-result-target]')].some(body=>body.closest('[data-user-message-bubble]')===e&&matchesPrompt(body)));
 const receipt=()=>messages().find(e=>((!documentWire && (normalize(e.textContent)===normalize(prompt)||normalize(e.innerText)===normalize(prompt)))||matchesUser(e)))||semanticReceipt();
 const busy=()=>Boolean(window.twosProviderDOM?.deepSeekControl('stop',true))||[...scope.querySelectorAll('button,[role=button]')].some(e=>window.twosProviderDOM?.isStop(e));
 // The site can render a local user echo before accepting a new conversation.
 const provisionalChatGPT=()=>request.allowTeamMode===true && provider==='ChatGPT' &&
  /^\/c\/local-chatgpt(?::|%3a)[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\/?$/i.test(location.pathname);
 let provisionalCheck='NOTICE_NOT_CONFIRMED';
 const accountSwitchRejected=(user,nextUser)=>{
  if(nextUser){provisionalCheck='LATER_USER_TURN';return false;}
  const forbidden='textarea,[contenteditable=true],pre,code,[role=dialog],[data-twos-native-card],'+selectors.reply;
  const excluded='nav,aside,'+forbidden+','+selectors.user;
  // On the current website one user bubble can also own a separate native
  // error and Retry control. Anchor those to the full original prompt, never
  // to buttons, quotations or other markup inside the user's message body.
  const bubble=user.closest('[data-user-message-bubble]');
  const bodies=bubble?[...bubble.querySelectorAll('[data-search-result-target]')].filter(e=>
   e.closest('[data-user-message-bubble]')===bubble && matchesPrompt(e)):[];
  const body=bodies.length===1?bodies[0]:null;
  // A user-role envelope can wrap the entire turn, including its error bar.
  // In that layout receipt() can return the outer envelope (or the speaker
  // heading), while Retry belongs to a sibling of the exact rendered text.
  const ownedBodySelector='[data-search-result-target],[data-markdown-text-style="user-message"],[data-user-message-bubble]';
  const exactBodies=messages().flatMap(node=>[node,...node.querySelectorAll(ownedBodySelector)])
   .filter((node,index,all)=>all.indexOf(node)===index && visible(node) && matchesPrompt(node));
  const leaves=exactBodies.filter(node=>!exactBodies.some(inner=>inner!==node&&node.contains(inner)));
  const anchor=leaves.length===1?leaves[0]:null;
  const isNoticeControl=e=>{
   if(e.closest(forbidden))return false;
   // Some layouts use a form for the error action itself. A form alone does
   // not identify a composer; exclude controls inside the actual editable area.
   const section=e.closest('nav,aside');
   if(section&&!section.contains(user))return false;
   const owner=e.closest(selectors.user);
   if(!owner)return true;
   if(anchor && owner.contains(anchor) && !anchor.contains(e) && !e.contains(anchor) &&
      (anchor.compareDocumentPosition(e)&Node.DOCUMENT_POSITION_FOLLOWING))return true;
   return owner===bubble && body && !body.contains(e) && !e.contains(body) &&
    Boolean(body.compareDocumentPosition(e)&Node.DOCUMENT_POSITION_FOLLOWING);
  };
  const retry=[...scope.querySelectorAll('button,[role=button]')].filter(b=>visible(b)&&isNoticeControl(b)&&
   !b.disabled&&b.getAttribute('aria-disabled')!=='true'&&
   [b.innerText,b.getAttribute('aria-label')].some(s=>/^(重试|retry|try again)$/i.test((s||'').trim()))&&
   (user.compareDocumentPosition(b)&Node.DOCUMENT_POSITION_FOLLOWING));
  if(retry.length!==1){
   provisionalCheck=retry.length ? 'AMBIGUOUS_RETRY' : 'NO_BOUND_RETRY';
   return false;
  }
  const notice=/^(?:(?:你的|您的)(?:账户|帐户|账号|帐号)已切换[。！!，,]?请重新发送(?:此|这条)?消息[。！!]?|your account (?:has (?:been )?(?:changed|switched)|was switched)[.,!]?\s*please (?:re)?send (?:your|the|this) message(?: again)?[.!]?)$/i;
  const isNativeNotice=raw=>{
   const label=normalize(raw).replace(/\s+/g,' ').replace(/([。！])\s+/g,'$1');
   return notice.test(label) && !prompt.toLowerCase().includes(label.toLowerCase());
  };
  // The BEECH transcript presents the message, a disclosure, plain status
  // text and Retry in reading order. The status can be a bare text node
  // beside the bubble; previousElementSibling then skips it completely.
  // Inspect just the visible interval from the exact message to this one
  // native control, without depending on the provider's wrapper depth.
  const start=anchor || user, end=retry[0];
  if(!start.contains(end) && (start.compareDocumentPosition(end)&Node.DOCUMENT_POSITION_FOLLOWING)){
   const interval=document.createRange();interval.setStartAfter(start);interval.setEndBefore(end);
   const walker=document.createTreeWalker(interval.commonAncestorContainer,NodeFilter.SHOW_ALL);
   let tail=start;while(tail.lastChild)tail=tail.lastChild;
   walker.currentNode=tail;
   let label='',node,count=0;
   while((node=walker.nextNode()) && node!==end && ++count<=256){
    if(node.nodeType!==Node.TEXT_NODE || !node.textContent.trim())continue;
    const el=node.parentElement;
    if(!el || !visible(el) || el.closest('[hidden],[inert],[aria-hidden="true"],button,[role=button]'))continue;
    // A bare text node can share a parent with the matched user element.
    // Its position after the element proves it is outside the authored body.
    const sharedParent=anchor && el.contains(anchor) && !anchor.contains(node) &&
     !el.closest('nav,aside,'+forbidden);
    if((!isNoticeControl(el) && !sharedParent) || el.closest('blockquote,.markdown,.standard-markdown'))break;
    label+=node.textContent;
    if(label.length>200)break;
   }
   if(node===end && isNativeNotice(label))return true;
  }
  for(let control=retry[0],depth=0;control.parentElement&&control.parentElement!==document.body&&control.parentElement!==scope&&depth<5;control=control.parentElement,depth++){
   const parent=control.parentElement;
   // On the desktop layout the provider's notice and Retry are siblings
   // beside the user bubble. Never interpret the contents of that bubble.
   const prior=control.previousElementSibling;
   if(prior && visible(prior) && isNoticeControl(prior) && !prior.querySelector(excluded+',button,[role=button]') &&
      (user.compareDocumentPosition(prior)&Node.DOCUMENT_POSITION_FOLLOWING) &&
      isNativeNotice(prior.textContent))return true;
   // For a notice and button at different nesting depths, inspect the
   // preceding siblings of the control branch. Never scan chat text for
   // a substring or infer rejection from the retained composer alone.
   if(anchor){
    for(let sibling=control.previousElementSibling;sibling;sibling=sibling.previousElementSibling){
     if(sibling.contains(anchor) || !(anchor.compareDocumentPosition(sibling)&Node.DOCUMENT_POSITION_FOLLOWING))break;
     if(!visible(sibling)||!isNoticeControl(sibling)||sibling.querySelector(excluded))continue;
     if(isNativeNotice(plain(sibling)))return true;
    }
   }
   if(parent.contains(user)||parent.querySelector(excluded))break;
   if(isNativeNotice(plain(parent)))return true;
  }
  return false;
 };
 const result=async()=>{
  if(!same())return null;
  let user=receipt();
  // A provisional page may show only the leading characters of a rejected
  // user turn. The complete original still in its single composer and a native
  // rejection can identify this failure. Neither proves successful delivery.
  if(!user && provisionalChatGPT() && fields.length===1 && (normalize(value())===normalize(prompt)||retryRendered(value()))){
   const echo=messages().at(-1);
   if(echo){
    const prefix=normalize(plain(echo));
    const latest=[...turnHeadings(),...scope.querySelectorAll(selectors.reply)].every(n=>
     echo.contains(n)||n.contains(echo)||!(echo.compareDocumentPosition(n)&Node.DOCUMENT_POSITION_FOLLOWING));
    if(latest && prefix.length>=marker.length+48 && prefix.startsWith(marker) &&
       [prompt,...retryWires].some(w=>w.startsWith(prefix)) && accountSwitchRejected(echo,null)){
     return {state:'provider_rejected',reason:'ACCOUNT_SWITCH_REJECTED'};
    }
   }
  }
  if(!user)return null;
  const nextUser=[...messages(),...turnHeadings().filter(e=>window.twosProviderDOM?.speaker(e)==='user')].filter(e=>e!==user&&!user.contains(e)&&!e.contains(user)&&Boolean(user.compareDocumentPosition(e)&Node.DOCUMENT_POSITION_FOLLOWING)).sort((a,b)=>a.compareDocumentPosition(b)&Node.DOCUMENT_POSITION_FOLLOWING?-1:1)[0];
  const replies=[...scope.querySelectorAll(selectors.reply)].filter(e=>visible(e)&&!e.closest('[data-twos-native-card]')&&Boolean(user.compareDocumentPosition(e)&Node.DOCUMENT_POSITION_FOLLOWING)&&(!nextUser||Boolean(e.compareDocumentPosition(nextUser)&Node.DOCUMENT_POSITION_FOLLOWING)));
  const last=replies.at(-1);
  if(provisionalChatGPT()){
   const hasAssistantContent=replies.some(node=>normalize(plain(node)) ||
    node.querySelector('img,video,audio,canvas,iframe,[role=img]'));
   if(hasAssistantContent)provisionalCheck='ASSISTANT_CONTENT';
   else if(busy())provisionalCheck='PROVIDER_BUSY';
   else if(accountSwitchRejected(user,nextUser))return {state:'provider_rejected',reason:'ACCOUNT_SWITCH_REJECTED'};
   return {state:'provider_pending',provisionalCheck};
  }
  if(!busy()&&window.twosProviderDOM?.stoppedAfter(user,nextUser))return {state:'generation_stopped',reason:'PROVIDER_REPLY_INTERRUPTED',conversationURL:clean(location.href)};
  // DeepSeek's stop icon is not consistently labelled. A reply node can exist
  // while streaming, so require the observed idle composer arrow before calling
  // it a finished reply. Never infer completion from text silence alone.
  const deepSeekShape=provider==='DeepSeek'&&(location.hostname==='chat.deepseek.com'||document.querySelector('.ds-message'));
  const claudeStreaming=provider==='Claude'&&last&&(last.matches('[data-is-streaming="true"]')||last.querySelector('[data-is-streaming="true"]'));
  const settled=last&&!busy()&&!claudeStreaming&&(!deepSeekShape||Boolean(deepSeekSend(false)));
  if(settled&&window.twosProviderDOM?.interrupted(last))return {state:'generation_stopped',reason:'PROVIDER_REPLY_INTERRUPTED',conversationURL:clean(location.href)};
  let reply='';if(settled){
   const fileReference=e=>e.closest('p,td,li')&&/^(?:打开 .+ 的预览|Open .+ preview)$/i.test(e.getAttribute('aria-label')||'');
   const controls=[...last.querySelectorAll('button,[role=button],[role=toolbar],time,[data-twos-native-card]')].filter(e=>!fileReference(e)).map(e=>[e,e.getAttribute('style')]);
   try{controls.forEach(([e,s])=>e.setAttribute('style',(s||'')+';display:none!important'));reply=window.twosProviderDOM?.text?window.twosProviderDOM.text(last):(last.innerText||'');}
   finally{controls.forEach(([e,s])=>s===null?e.removeAttribute('style'):e.setAttribute('style',s));}
  }
  if(request.teamReview && settled && last){
   // The review protocol requests one fenced JSON object. Syntax highlighting
   // and the language label are presentation; the provider's code node has the original bytes.
   const bodies=[...last.querySelectorAll('.standard-markdown')].filter(visible);
   const root=bodies.length===1?bodies[0]:last;
   const codes=[...root.querySelectorAll('pre code')].filter(visible);
   if(codes.length===1){
    const code=codes[0].textContent.trim();
    // Never discard a second verdict, conflicting prose, or another code block.
    if(reply.trim()===code || /^json$/i.test(reply.slice(0,reply.lastIndexOf(code)).trim()) && reply.trimEnd().endsWith(code))reply=code;
   }
  }
  if(new TextEncoder().encode(reply).length>200000)return {state:'unknown',reason:'REPLY_TOO_LARGE'};
  // Only provider-owned message metadata on the matched outer turn is evidence.
  // Do not read model names from markdown, the selected composer, or model prose.
  const envelope=request.teamReview && last && last.closest('[data-message-id],[data-testid="assistant-message"]');
  const reported=envelope && !envelope.closest('.standard-markdown,.markdown,[contenteditable=true]') &&
      (envelope.getAttribute('data-model-id') || envelope.getAttribute('data-model'));
  const modelEvidence=typeof reported==='string' && /^[a-zA-Z0-9 ._-]{1,100}$/.test(reported) ? {reportedModel:reported} : {};
  const teamActivity=request.teamReview && !nextUser && messages().at(-1)===user ? window.twosProviderDOM?.activityIdentity() : null;
  let replyID=reply?dom.identity(last):'';
  if(request.inspectOnly && request.teamReview && request.previousRenderedBody && reply && !replyID)
   replyID=await dom.previousRenderedIdentity(last,dom.text(last));
  if(request.teamReview && reply && !replyID)return {state:'sent',conversationURL:clean(location.href)};
  // A rendered identity includes the assistant's text. Recompute the old
  // identity in this exact user turn before accepting a growing reply.
  if(request.inspectOnly && request.teamReview && replies.length===1 && replyID.startsWith('rendered-turn-v2:')
     && typeof request.previousRenderedBody==='string' && reply.startsWith(request.previousRenderedBody)){
   modelEvidence.previousRenderedIdentity=await dom.previousRenderedIdentity(last,request.previousRenderedBody);
  }
  return {...modelEvidence,...(request.teamReview && !nextUser && (busy() || claudeStreaming) ? {teamGenerating:true}:{}),...(teamActivity?{teamActivity}:{}),state:settled&&reply.trim()?'reply':'sent',conversationURL:clean(location.href),attachments:request.files?.map(({id,name,mime,size,hash})=>({id,name,mime,size,hash}))||[],...(reply?{reply,replyMessage:replyID||'rendered-answer'}:{})};
 };
 let existing=await result();if(existing)return existing;
 let partialMarkedTurn=false;
 if(request.inspectOnly && request.allowTeamMode && provider==='ChatGPT' && same()){
  // Some layouts have a user bubble with no speaker heading. The disclosure
  // can be a sibling of that bubble. Search only its single-user turn.
  const headings=turnHeadings(), users=messages();
  const marked=node=>node.textContent.includes(prompt.slice(0,Math.min(256,prompt.length)));
  const roots=[...users.filter(marked).reverse(),...headings.filter(h=>dom.speaker(h)==='user').reverse()];
  const opened=window.twosExpandedHandoffs ||= new WeakSet();
  for(const root of roots){
   for(let turn=root,depth=0;turn&&turn!==scope&&turn!==document.body&&depth<8;depth++,turn=turn.parentElement){
    const speakers=headings.filter(h=>turn.contains(h));
    const bubbles=users.filter(u=>turn.contains(u));
    if(speakers.some(h=>dom.speaker(h)==='assistant') || speakers.length>1 ||
       bubbles.some(u=>bubbles.some(other=>u!==other&&!u.contains(other)&&!other.contains(u))) ||
       turn.querySelector(selectors.reply+',form,textarea,[contenteditable=true],nav,aside'))break;
    if(!marked(turn))continue;
    partialMarkedTurn=true;
    const buttons=[...turn.querySelectorAll('button,[role=button]')].filter(button=>{
     if(!visible(button)||button.disabled||button.getAttribute('aria-expanded')==='true'||
        button.closest('a,pre,code,form,[contenteditable=true],[data-twos-native-card]'))return false;
     return [button.getAttribute('aria-label'),button.textContent].some(label=>
       /^(show more|显示更多|顯示更多)$/i.test((label||'').trim()));
    });
    if(buttons.length!==1)continue;
    if(!opened.has(buttons[0])){
     opened.add(buttons[0]);buttons[0].click();
     await new Promise(resolve=>setTimeout(resolve,75));
     if(!same())return {state:'target_changed'};
     existing=await result();if(existing)return existing;
    }
    break;
   }
  }
 }
 function composerAncestors(){
  const roots=[];
  for(let root=input?.parentElement,depth=0;root&&depth<8&&root!==document.body;root=root.parentElement,depth++){
   if(root.querySelector(selectors.user+','+selectors.reply))break;
   roots.push(root);
  }
  return roots;
 }
 // Recovery must test the same controls as dispatch. A full draft alone
 // cannot tell a user whether the site can currently submit it.
 function sendControl(roots){
  const named=[...scope.querySelectorAll('button,[role=button],input[type=submit]')].filter(e=>
   isSendControl(e)&&!e.closest('[data-twos-native-card],[data-message-author-role],[data-is-streaming],.font-claude-response'));
  // Bind to this editor before checking visibility. A temporarily hidden
  // submitter must not transfer ownership to a button elsewhere on the page.
  const owner=roots.find(root=>named.some(e=>root.contains(e)));
  const nearest=owner?named.filter(e=>owner.contains(e)):named;
  const displayed=nearest.filter(e=>visible(e)&&!e.closest('[inert],[aria-hidden=true]'));
  const enabled=displayed.filter(e=>!e.disabled&&!e.matches(':disabled')&&!e.closest('[aria-disabled=true]'));
  if(enabled.length===1)return {button:enabled[0],status:'ready'};
  if(enabled.length>1)return {status:'ambiguous'};
  const deepSeek=deepSeekSend();
  if(deepSeek&&(!owner||owner.contains(deepSeek)))return {button:deepSeek,status:'ready'};
  return {status:displayed.length?'disabled':nearest.length?'hidden':'missing'};
 }
 if(request.inspectOnly && request.inspectRetainedDraft && same() && clean(location.href)===original && request.allowTeamMode){
  const status=window.twosProviderDOM?.teamConnection()?.state;
  if(status==='webLogin'||status==='webVerification')return {state:status};
  if(busy())return {state:'busy'};
  if(status!=='webReady'&&status!=='webDefault')return {state:'unknown',reason:'MEMBER_SESSION_UNVERIFIED'};
 }
 if(request.inspectOnly && request.inspectRetainedDraft && fields.length===1 && same() && clean(location.href)===original){
  if(provider==='Claude' && request.allowTeamMode && pastedClaudeDraft())return {state:'retained_attachment'};
  if(partialMarkedTurn)return {state:'retained_partial'};
  if(!value().trim())return {state:'retained_empty'};
  if(retryWires.has(normalize(value())))return {state:'retained_reescaped'};
  if(normalize(value())!==normalize(prompt))return {state:'retained_changed'};
  if(request.checkSendControl===true){
   if(!targetCurrent())return {state:'target_changed'};
   const control=sendControl(composerAncestors());
   if(!control.button)return {state:'retained_send_unavailable',sendControlStatus:control.status,documentHidden:document.hidden};
  }
  return {state:'retained_exact'};
 }
 if(request.inspectOnly)return {state:'unknown',reason:'EXACT_RECEIPT_NOT_FOUND · SEND_CONTROL_SHAPE '+JSON.stringify(sendShape())+(request.files?.length?' · UPLOAD_CONTROL_SHAPE '+JSON.stringify(uploadShape()):'')};
 // An old draft may have been manually submitted outside TWOS. Losing that
 // draft is not proof of non-delivery: reconcile rather than recreate/resend.
 if(!targetCurrent() && !(await waitForTeamPicker()))return {state:'target_changed',reason:'BOUND_TASK_CHANGED'};
 if(request.resumeDraft&&!value().trim())return {state:'unknown'};
 if(busy())return {state:'busy'};
 const restoreRetryText=request.repairRejectedDraft===true && request.resumeDraft===true && retryWires.has(normalize(value()));
 if(value().trim()&&!restoreRetryText&&!(request.resumeDraft&&normalize(value())===normalize(prompt)))return {state:'draft_conflict'};
 function pastedClaudeDraft(){
  for(let root=input?.parentElement,depth=0;root&&root!==document.body&&depth<8;root=root.parentElement,depth++){
   if(root.querySelector(selectors.user+','+selectors.reply))break;
   if([...root.querySelectorAll('button,[role=button]')].some(b=>visible(b)&&
     /^(?:remove\s+(?:pasted (?:text|content)|paste)|移除\s*(?:已粘贴|粘贴的文本|已貼上|貼上的文字))/i.test((b.getAttribute('aria-label')||b.title||'').trim())))return true;
  }
  return false;
 }
 if(provider==='Claude' && request.allowTeamMode && pastedClaudeDraft())return {state:'draft_conflict',reason:'EXISTING_WEBSITE_ATTACHMENTS_PRESERVED'};
 // Some providers put uploaded cards beside, not inside, their labelled
 // composer. Expand only through bounded draft ancestors which contain no
 // conversation messages; never count an earlier message's file card.
 let composerScopes=composerAncestors();
 const bindExactComposer=()=>{
  const current=composerFields();
  if(current.length!==1||normalize(current[0] instanceof HTMLTextAreaElement?current[0].value:current[0].innerText)!==normalize(prompt))return false;
  input=current[0];composerScopes=composerAncestors();return true;
 };
 const inComposer=e=>scope.contains(e)&&visible(e)&&composerScopes.some(root=>root.contains(e))&&(!e.closest('aside')||scoped)&&!e.closest('nav,[data-twos-native-card],[data-message-author-role],[data-message-role],[data-role="user"],[data-role="assistant"],[data-testid="user-message"],[data-is-streaming],.font-claude-response,.ds-message');
 // Past uploaded files belong to conversation history, not the current draft.
 // Do not mistake them for newly selected attachments or re-upload evidence.
 const removeLabel=/^(?:Remove(?: attachment| file)?|移除(?:附件)?)\s*/i;
 const instructionFileLabel=e=>documentWire && [e.getAttribute('aria-label'),e.getAttribute('title'),e.innerText].some(label=>label?.split(/[,，\n]/)[0].trim()===documentName)?documentName:null;
 const fileLabel=e=>instructionFileLabel(e)||[e.getAttribute('aria-label'),e.getAttribute('title')].find(v=>v&&!removeLabel.test(v)&&/\.[a-z0-9]{1,10}$/i.test(v.trim()))?.trim();
 const attachmentChips=()=>{
  // ChatGPT images are filename-labelled popup buttons. Text/PDF cards
  // additionally have a sibling Remove button. Count each real card once;
  // discover unknown existing cards too, not just names in this request.
  const primary=[...scope.querySelectorAll('[data-testid*=attachment],[data-testid*=file-upload],[data-testid*=file-card],button,[role=button]')]
   .filter(e=>inComposer(e)&&(e.matches('[data-testid*=attachment],[data-testid*=file-upload],[data-testid*=file-card]')||fileLabel(e)));
  const outer=primary.filter(e=>!primary.some(other=>other!==e&&other.contains(e)));
  const removals=[...scope.querySelectorAll('[aria-label^="Remove attachment"],[aria-label^="Remove file"],[aria-label^="移除附件"],button[aria-label^="移除 "],button[aria-label^="Remove "]')].filter(inComposer);
  return [...outer,...removals.filter(e=>!outer.some(card=>card.contains(e)||(e.parentElement?.contains(card)&&fileLabel(card)&&(e.getAttribute('aria-label')||'').replace(removeLabel,'').trim()===fileLabel(card))))];
 };
 if((!request.files?.length || (documentWire&&!request.resumeDraft))&&attachmentChips().length)return {state:'draft_conflict',reason:'EXISTING_WEBSITE_ATTACHMENTS_PRESERVED'};
 if(request.preflightOnly)return {state:'ready'};
 if(!targetCurrent() && !(await waitForTeamPicker()))return {state:'target_changed'};
 // Keep the exact marked body as a recoverable draft while uploads settle.
 if(!request.resumeDraft || restoreRetryText){
  if(restoreRetryText && (!targetCurrent() || !retryWires.has(normalize(value()))))return {state:'draft_conflict'};
  input.focus();
  if(input instanceof HTMLTextAreaElement){
   Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype,'value').set.call(input,prompt);
   input.dispatchEvent(new Event('input',{bubbles:true}));
  }else{
   const range=document.createRange();range.selectNodeContents(input);
   const selection=getSelection();selection.removeAllRanges();selection.addRange(range);
   // The team's versioned wire format is one line of plain text. Use the
   // editor's text-input path so its model and rendered draft update together.
   const teamText=request.teamReview && (request.teamWireVersion===1 || documentWire);
   const textInput=teamText && (provider==='ChatGPT' || (provider==='Claude' && request.allowTeamMode===true));
   const body=textInput?prompt:prompt.replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/\n/g,'<br>');
   // macOS can smart-substitute a JSON delimiter during insertText. Keep the
   // web editor's own input event, with substitutions off only for this edit.
   const settings=textInput?['autocorrect','spellcheck','writingsuggestions']:[];
   const saved=settings.map(name=>[name,input.getAttribute(name)]);
   try{
    for(const name of settings)input.setAttribute(name,name==='autocorrect'?'off':'false');
    if(textInput && provider==='Claude'){
     // A large paste is converted to a separate document by Claude. Enter
     // bounded plain-text edits and verify the entire resulting draft below.
     // Each slice ends at a code point boundary, including supplementary CJK.
     for(let offset=0;offset<body.length;){
      let end=Math.min(offset+768,body.length);
      if(end<body.length && /[\uD800-\uDBFF]/.test(body[end-1]))end--;
      if(!same() || !input.isConnected || !input.contains(selection.anchorNode) ||
         !document.execCommand('insertText',false,body.slice(offset,end)))return {state:'draft',reason:'EXACT_DRAFT_NOT_CONFIRMED_NO_MESSAGE_SENT'};
      offset=end;
     }
    }else if(!document.execCommand(textInput?'insertText':'insertHTML',false,body))return {state:'unsupported'};
   }finally{
    for(const [name,originalValue] of saved){
     if(originalValue===null)input.removeAttribute(name);else input.setAttribute(name,originalValue);
    }
   }
  }
 }
 // Rich-text editors may reconcile their controlled value asynchronously.
 // Wait for the exact frozen body, never normalize away a content difference.
 const draftDeadline=performance.now()+2000;let stableDraft=0;
 while(performance.now()<draftDeadline){
  if(!targetCurrent() && !(await waitForTeamPicker()))return {state:'target_changed'};
  stableDraft=bindExactComposer()?stableDraft+1:0;
  if(stableDraft>=2)break;
  await new Promise(r=>setTimeout(r,50));
 }
 if(stableDraft<2)return {state:'draft',reason:'EXACT_DRAFT_NOT_CONFIRMED_NO_MESSAGE_SENT'};
 if(!targetCurrent() && !(await waitForTeamPicker()))return {state:"target_changed"};
 // An instruction document has a short, hashed marker in the editor. Staging
 // that marker must not depend on opening a file picker in a background tab.
 // The subsequent verified send still uploads and checks the frozen bytes.
 if(documentWire && request.draftOnly && request.prepareInstructionMarker===true){
  if(attachmentChips().length)return {state:'draft_conflict',reason:'EXISTING_WEBSITE_ATTACHMENTS_PRESERVED'};
  return {state:'draft',reason:'EXACT_DRAFT_CONFIRMED_NO_MESSAGE_SENT'};
 }
 // Exact native-selected bytes only. File objects use the website's standard
 // file input or labelled drop area. The visible attachment is verified below.
 if(request.files?.length){
  const files=request.files;
  if(files.length>8||files.reduce((n,f)=>n+f.size,0)>12000000)return {state:'unsupported',reason:'ATTACHMENT_LIMIT'};
  const manifest=JSON.stringify(files.map(({id,name,mime,size,hash})=>({id,name,mime,size,hash})));
  window.twosUploadReceipts ||= new Map();
  const previous=window.twosUploadReceipts.get(request.id);
  if(previous&&previous!==manifest)return {state:'unknown',reason:'ATTACHMENT_SCOPE_CHANGED'};
  const chips=attachmentChips;
  if(!previous){
   if(chips().length)return {state:'draft_conflict',reason:'EXISTING_WEBSITE_ATTACHMENTS_PRESERVED'};
   // Claude's file picker is a portal. Only use the dialog opened from
   // this exact composer during this operation; never search other dialogs.
   let uploadDialog=null,dropArea=null;
   const eligible=e=>!e.disabled&&!e.closest('[inert]')&&!e.parentElement?.closest('[aria-hidden=true]')&&
    !e.webkitdirectory&&!e.hasAttribute('directory')&&(files.length===1||e.multiple)&&files.every(f=>{
     const accept=e.accept.toLowerCase().split(',').map(x=>x.trim()).filter(Boolean);
     return !accept.length||accept.includes('*/*')||accept.some(a=>a===f.mime||a==='.'+f.name.split('.').at(-1).toLowerCase()||(a.endsWith('/*')&&f.mime.startsWith(a.slice(0,-1))));
    });
   const uploadInputs=()=>{
    if(uploadDialog)return uploadDialog.isConnected?[...uploadDialog.querySelectorAll('input[type=file]')].filter(eligible):[];
    const candidates=[...scope.querySelectorAll('input[type=file]')].filter(e=>!e.closest('[role=dialog],dialog')&&eligible(e));
    for(const root of composerScopes){
     const scoped=candidates.filter(e=>root.contains(e));
     if(scoped.length)return scoped;
    }
    return candidates;
   };
   const uploadMenuName=/^(?:Upload or add files|上传或添加文件|上傳或新增檔案)$/i;
   const draftUnchanged=()=>same()&&clean(location.href)===original&&input.isConnected&&normalize(value())===normalize(prompt);
   const findVisible=(root,selector)=>[...root.querySelectorAll(selector)].filter(visible);
   const named=(e,pattern)=>[e.getAttribute('aria-label'),e.innerText].some(v=>pattern.test((v||'').trim()));
   async function waitForUnique(find){
    const deadline=performance.now()+1500;
    while(draftUnchanged()&&performance.now()<deadline){
     const matches=find();
     if(matches.length)return matches.length===1?matches[0]:null;
     await new Promise(r=>setTimeout(r,50));
    }
    return null;
   }
   async function openClaudeUpload(){
    const modalSelector='[role=dialog],dialog[open]';
    const popups='[role=menu],'+modalSelector;
    if(scoped||findVisible(document,popups).length||!targetCurrent()||!bindExactComposer())return;
    const triggers=findVisible(scope,'button[aria-haspopup=menu]').filter(e=>inComposer(e)&&
     named(e,/^(?:Add files, connectors, and more|添加文件、连接器及更多(?:内容)?|添加|新增)$/i));
    if(triggers.length!==1)return;
    const trigger=triggers[0];trigger.click();
    const menu=await waitForUnique(()=>findVisible(document,'[role=menu]').filter(e=>
     trigger.getAttribute('aria-controls')===e.id&&Boolean(e.id) ||
     Boolean(trigger.id)&&e.getAttribute('aria-labelledby')===trigger.id));
    if(!menu||!draftUnchanged())return;
    const choices=findVisible(menu,'[role=menuitem]').filter(e=>named(e,uploadMenuName));
    if(choices.length!==1)return;
    choices[0].click();
    const dialog=await waitForUnique(()=>findVisible(document,modalSelector).filter(e=>
     findVisible(e,'h1,h2,h3,[role=heading]').some(h=>named(h,uploadMenuName))));
    if(!dialog||!draftUnchanged())return;
    const tabs=findVisible(dialog,'[role=tab]').filter(e=>named(e,/^(?:Upload|上传|上傳)$/i));
    if(tabs.length!==1)return;
    if(tabs[0].getAttribute('aria-selected')!=='true')tabs[0].click();
    if(!draftUnchanged())return;
    const choose=await waitForUnique(()=>findVisible(dialog,'button').filter(e=>named(e,/^(?:Choose files|选择文件|選擇檔案)$/i)));
    if(!choose)return;
    uploadDialog=dialog;
    const group=choose.closest('[role=group]');
    if(!group||!dialog.contains(group))return;
    const ids=(group.getAttribute('aria-labelledby')||'').trim().split(/\s+/).filter(Boolean);
    const label=group.getAttribute('aria-label')||ids.map(id=>document.getElementById(id)?.textContent||'').join(' ');
    if(/^(?:Drag files or photos here|将文件或照片拖到此处|將檔案或照片拖放到這裡)$/i.test(label.trim()))dropArea=group;
   }
   let inputs=uploadInputs();
   if(!inputs.length&&provider==='Claude'){
    await openClaudeUpload();
    inputs=uploadInputs();
   }
   // A modal may make the original editor inert. Bind the open dialog to
   // the verified, unchanged draft. After it closes, require the full
   // provider/model/target check again before sending any message.
   const inBoundDialog=()=>uploadDialog?.isConnected&&visible(uploadDialog)&&draftUnchanged()&&
    Boolean(input.closest('[inert],[aria-hidden=true]'))&&
    dom.teamConnection?.().state==='webComposer'&&!request.expectedActivity;
   const useDrop=()=>dropArea?.isConnected&&visible(dropArea)&&uploadDialog?.contains(dropArea)&&
    uploadDialog.querySelectorAll('input[type=file]').length===0;
   const controlDeadline=performance.now()+2500;let openedMenu=false;
   while(inputs.length!==1&&!useDrop()&&performance.now()<controlDeadline){
    if(!inBoundDialog()&&!targetCurrent() && !(await waitForTeamPicker()))return {state:'target_changed'};
    // ChatGPT's supported Add files menu may mount its native file input
    // lazily on a new chat. Open only the verified local composer menu, never
    // the file-picker action, history, a connector or a private upload API.
    if(inputs.length===0&&provider==='ChatGPT'&&!openedMenu){
     const menus=[...scope.querySelectorAll('button')].filter(e=>inComposer(e)&&/^(Add files and more|添加文件等内容)$/i.test(e.getAttribute('aria-label')||''));
     if(menus.length===1&&menus[0].getAttribute('aria-expanded')!=='true'){menus[0].click();openedMenu=true;}
    }
    await new Promise(r=>setTimeout(r,100));
    if(!inBoundDialog()&&!bindExactComposer())return {state:'draft',reason:'EXACT_DRAFT_NOT_CONFIRMED_NO_MESSAGE_SENT'};
    inputs=uploadInputs();
   }
   if(inputs.length!==1&&!useDrop())return {state:'unsupported',reason:'EXACT_FILE_UPLOAD_CONTROL_UNAVAILABLE · eligible='+inputs.length+' · total='+scope.querySelectorAll('input[type=file]').length+' · UPLOAD_CONTROL_SHAPE '+JSON.stringify(uploadShape())};
   const transfer=new DataTransfer();
   for(const f of files){
    const bytes=Uint8Array.from(atob(f.base64),c=>c.charCodeAt(0));
    const hash=[...new Uint8Array(await crypto.subtle.digest('SHA-256',bytes))].map(v=>v.toString(16).padStart(2,'0')).join('');
    if(bytes.length!==f.size||hash!==f.hash)return {state:'unsupported',reason:'ATTACHMENT_BYTES_CHANGED'};
    transfer.items.add(new File([bytes],f.name,{type:f.mime}));
   }
   if(!inBoundDialog()&&!targetCurrent()&&!(await waitForTeamPicker()))return {state:'target_changed'};
   if(!(uploadDialog?draftUnchanged():bindExactComposer()))return {state:'draft',reason:'UPLOAD_CONTROL_CHANGED_NO_MESSAGE_SENT'};
   if(inputs.length===1&&inputs[0].isConnected&&uploadInputs().length===1&&uploadInputs()[0]===inputs[0]){
    inputs[0].files=transfer.files;inputs[0].dispatchEvent(new Event('change',{bubbles:true}));
   }else if(!inputs.length&&useDrop()){
    dropArea.dispatchEvent(new DragEvent('drop',{dataTransfer:transfer,bubbles:true,cancelable:true}));
   }else{return {state:'draft',reason:'UPLOAD_CONTROL_CHANGED_NO_MESSAGE_SENT'};}
   window.twosUploadReceipts.set(request.id,manifest);
   const closeDeadline=performance.now()+3500;
   while(uploadDialog?.isConnected&&visible(uploadDialog)&&draftUnchanged()&&performance.now()<closeDeadline)
    await new Promise(r=>setTimeout(r,100));
   if(uploadDialog?.isConnected&&visible(uploadDialog))return {state:'draft',reason:'UPLOAD_NOT_CONFIRMED_NO_MESSAGE_SENT'};
  }
  let uploaded=false;
  const uploadDeadline=performance.now()+20000;
  for(let n=0;n<80 && performance.now()<uploadDeadline;n++){
   if(!targetCurrent() && !(await waitForTeamPicker()))return {state:'unknown',reason:'ATTACHMENT_TARGET_CHANGED'};
   if(!bindExactComposer()){await new Promise(r=>setTimeout(r,100));continue;}
   const observed=chips();
   const nodes=observed.filter(e=>!observed.some(other=>other!==e&&other.contains(e)));
   const available=new Set(nodes),remaining=[];
   const labels=e=>[fileLabel(e),...(e.innerText||'').split('\n'),(e.getAttribute('aria-label')||'').replace(removeLabel,''),e.getAttribute('title')||''].filter(Boolean).map(v=>v.trim());
   // The observed ChatGPT UI adds '(1)' before the extension when a name
   // already exists in this conversation. Original File bytes/name/hash stay
   // bound to the native manifest. Match exact names first, then only this
   // provider's visible duplicate-name suffix; never accept arbitrary aliases.
   for(const f of files){const chip=[...available].find(e=>labels(e).includes(f.name));if(chip)available.delete(chip);else remaining.push(f);}
   const names=remaining.every(f=>{
    if(provider!=='ChatGPT')return false;
    const dot=f.name.lastIndexOf('.');if(dot<=0)return false;
    const stem=f.name.slice(0,dot),ext=f.name.slice(dot);
    const chip=[...available].find(e=>labels(e).some(v=>v.startsWith(stem)&&v.endsWith(ext)&&/^\([1-9][0-9]*\)$/.test(v.slice(stem.length,-ext.length))));
    if(!chip)return false;available.delete(chip);return true;
   });
   const progress=[...scope.querySelectorAll('[role=progressbar],[data-testid*=uploading]')].some(inComposer);
   if(names&&nodes.length===files.length&&!progress){uploaded=true;break;}
   await new Promise(r=>setTimeout(r,250));
  }
  if(!uploaded){
   // Bounded control-shape diagnostics only: no DOM/text dump or account data.
   // Each ordinal refers to a caller-selected file, never an unselected file.
   const controls=[...scope.querySelectorAll('button,[role=button]')];
   const shape=files.map((f,i)=>({file:i,controls:controls.filter(e=>[(e.innerText||''),e.getAttribute('aria-label')||'',e.getAttribute('title')||''].some(v=>v.includes(f.name))).map(e=>({tag:e.tagName,role:e.getAttribute('role'),visible:visible(e),inComposer:inComposer(e),selectedByChip:chips().includes(e),aria:Boolean(e.getAttribute('aria-label')),title:Boolean(e.getAttribute('title'))})).slice(0,4)}));
   return {state:'draft',reason:'UPLOAD_NOT_CONFIRMED_NO_MESSAGE_SENT',diagnostics:{scopeCount:composerScopes.length,chipCount:chips().length,shape}};
  }
 }
 // Optional draft-only mode never reports SENT. Normal transfers require one
 // exact visible send control and then the complete marked user-message echo.
 if(request.draftOnly)return {state:'draft',reason:'EXACT_DRAFT_CONFIRMED_NO_MESSAGE_SENT'};
 const sendDeadline=performance.now()+8000;
 while(performance.now()<sendDeadline){
  await new Promise(r=>setTimeout(r,100));
  if(!targetCurrent() && !(await waitForTeamPicker()))return {state:'target_changed'};
  if(!bindExactComposer())return {state:'draft',reason:'EXACT_DRAFT_CHANGED_NO_MESSAGE_SENT'};
  const {button}=sendControl(composerScopes);
  if(!button)continue;
  const selectedAtSend=(request.expectedReviewModel || request.followWebsiteSelection===true)?{selectedAtSend:window.twosProviderDOM.teamModel(request.allowTeamMode===true)}:{};
  button.click(); // Exactly one real website control; never guess Enter or another icon.
  // WebKit can throttle timers in a background pane. Bound elapsed time as
  // well as poll count; forty delayed callbacks must not turn a five-second
  // receipt check into forty seconds. An unresolved send stays unknown.
  const receiptDeadline=performance.now()+5000;
  for(let j=0;j<40;j++){
   await new Promise(r=>setTimeout(r,125));
   if(!same())return {state:'unknown',reason:'AWAITING_CLICK_RECEIPT',...selectedAtSend};
   const confirmed=await result();if(confirmed)return {...confirmed,...selectedAtSend};
   if(performance.now()>=receiptDeadline)break;
  }
  return {state:'unknown',reason:'AWAITING_CLICK_RECEIPT',...selectedAtSend};
 }
 return {state:'draft',reason:'EXACT_SEND_CONTROL_NOT_READY_NO_MESSAGE_SENT · SEND_CONTROL_SHAPE '+JSON.stringify(sendShape()),
  sendControlStatus:sendControl(composerScopes).status,documentHidden:document.hidden};
})();
