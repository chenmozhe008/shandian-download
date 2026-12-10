const {test}=require("node:test");
const assert=require("node:assert/strict");
const fs=require("node:fs"),path=require("node:path"),vm=require("node:vm");
const src=fs.readFileSync(path.join(__dirname,"../ui/app.js"),"utf8");
const code=(first,next)=>{
 const a=src.indexOf(first),b=src.indexOf(next,a+first.length);
 assert(a>=0&&b>a);
 return src.slice(a,b);
};
const fixture=code("function xpcMetadataRefused(", "function errSummary(")+code("async function submitLink(","/// 真正投任务");
const raw="[Xinpianchang] test: Unable to download JSON metadata: HTTP Error 403: Forbidden";
const url="https://www.xinpianchang.com/a12345?from=fixture";
const failure=(id="1",overrides={})=>({id,status:"error",shandianError:raw,meta:{req:{url}},...overrides});
function sandbox(initial={}){
 const calls={toasts:[],choices:[],invokes:[],downloads:[],views:[]}; const opts={...initial};
 const ctx=vm.createContext({URL,Date,console,
  async invoke(name,params){calls.invokes.push({name,params});return name==="extension_status"?opts.connection : {}},
  async askChoice(d){calls.choices.push(d);return opts.choice},
  toast(text,buttons){calls.toasts.push({text,buttons});return ()=>{}},
  async switchView(v){calls.views.push(v);},
  $(){return {scrollIntoView(){},focus(){}}},copyText:async()=>true,
  state:{engineRunning:true,settings:{settings:{confirmNew:false}}},
  wechatShareUrl:()=>null,isFeishuDocument:()=>false,BAIDU_SHARE:/(?!)/, PAN_SHARE:/(?!)/,
  askDuplicate:async()=>({}),nextPending(){},async doAdd(...args){calls.downloads.push(args);}
 });
 vm.runInContext(fixture,ctx);
 return {ctx,calls};
}
test("a pasted New片场 link still runs the normal in-app path first",async()=>{
 const {ctx,calls}=sandbox();
 await ctx.submitLink(url);
 assert.equal(calls.invokes[0].name,"target_info");
 assert.equal(calls.downloads[0][0],url);
 assert.equal(calls.choices.length,0);
});
test("offering browser help requires a matching failed metadata request",()=>{
 const {ctx}=sandbox();
 assert(ctx.xpcMetadataRefused(failure()));
 assert(!ctx.xpcMetadataRefused(failure("2",{status:"done"})));
 assert(!ctx.xpcMetadataRefused(failure("2",{shandianError:"HTTP Error 403 while saving the file"})));
 assert(!ctx.xpcMetadataRefused({status:"error",shandianError:raw.replace("Xinpianchang","Other")}));
 assert.equal(ctx.xpcPageUrl({meta:{req:{url:"https://www.xinpianchang.com.example.com/a1"}}}),"");
 assert.equal(ctx.xpcPageUrl({meta:{req:{url:"https://www.xinpianchang.com@fixture.example.invalid/a1"}}}),"");
});
test("without an active extension the repair action leads to settings, not a retry",async()=>{
 const {ctx,calls}=sandbox({connection:{connected:false},choice:"setup"});
 await ctx.showXpcDownloadHelp(failure());
 assert(calls.choices[0].buttons.some(b=>b.value==="setup"&&b.primary));
 assert(calls.choices[0].desc.includes("网页里的「闪电下载」"));
 assert.deepEqual(calls.views,["settings"]);
 assert.equal(calls.invokes.filter(c=>c.name==="open_url").length,0);
});
test("with an extension, the selected action opens only the original site page",async()=>{
 const {ctx,calls}=sandbox({connection:{connected:true},choice:"open"});
 await ctx.showXpcDownloadHelp(failure());
 assert(calls.choices[0].buttons.some(b=>b.value==="open"&&b.primary));
 assert.equal(calls.invokes.find(c=>c.name==="open_url")?.params.url,url);
 assert.equal(calls.downloads.length,0);
});
test("four new failures produce one helpful notification instead of a stack of dialogs",()=>{
 const {ctx,calls}=sandbox();
 ctx.notifyXpcParseFailures([failure("historical")]); // first polling snapshot
 assert.equal(calls.toasts.length,0);
 const tasks=["1","2","3","4"].map(id=>failure(id));
 ctx.notifyXpcParseFailures(tasks);
 ctx.notifyXpcParseFailures(tasks);
 assert.equal(calls.toasts.length,1);
 assert.match(calls.toasts[0].text,/4 条/);
 assert.equal(calls.toasts[0].buttons.action.label,"查看解决办法");
 assert.equal(calls.choices.length,0);
});
