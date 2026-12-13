
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const root = path.resolve(__dirname, '..');
const source = fs.readFileSync(path.join(root, 'browser-extension/background.js'), 'utf8');
const code = [
  source.slice(source.indexOf('function pickPlayingVideo'), source.indexOf('async function pickInTab')),
  source.slice(source.indexOf('function douyinFileStem'), source.indexOf('// 抖音网页版看视频时地址')),
].join('\n');
const hits = {
  123: {url:'https://media.example/first', title:'今天去爬山 #风景', author:'林老师'},
  456: {url:'https://media.example/second', title:'剪辑公开课', author:'Sam'},
};
const video = (id, paused=false) => ({ paused, getBoundingClientRect:()=>({left:0, top:0, right:200, bottom:200}), closest:()=>({getAttribute:()=>id})});
let videos = [];
let sent = [];
const context = vm.createContext({
  window:{__shandianAweme:hits}, document:{querySelectorAll:()=>videos}, location:new URL('https://www.douyin.com/'),
  URL, URLSearchParams, innerHeight:900, innerWidth:900, T:s=>s,
  sendToApp: async (...args)=>{sent.push(args); return true;},
});
vm.runInContext(code+'\n globalThis.pickInTab=async (_,id)=>pickPlayingVideo(id);',context);
(async()=>{
  const tab={id:4,url:'https://www.douyin.com/'};
  assert.equal(await context.downloadVideoInTab(tab), null);
  videos=[video('123'),video('456')];
  assert.equal(await context.downloadVideoInTab(tab), null);
  assert.equal(sent.length, 0);
  assert.equal(await context.downloadVideoInTab(tab,false,'456'), true);
  assert.equal(sent.at(-1)[0], 'https://media.example/second');
  assert.equal(sent.at(-1)[2], '剪辑公开课 · Sam.mp4');
  assert.equal(await context.downloadVideoInTab(tab,false,'789'), null);
  assert.equal(sent.length, 1);
  videos=[video('123')];
  assert.equal(await context.downloadVideoInTab(tab,false,''), null);
  assert.equal(await context.downloadVideoInTab(tab), true);
  assert.equal(sent.at(-1)[2], '今天去爬山 · 林老师.mp4');
  context.location=new URL('https://www.douyin.com/video/456');
  assert.equal(await context.downloadVideoInTab({...tab,url:context.location.href}), true);
  assert.equal(sent.at(-1)[0], 'https://media.example/second');
  assert.equal(context.douyinFileStem(' #只有标签 ', '849172684'), '抖音视频');
  assert.equal(context.douyinFileStem('url123abc', '真实作者'), '抖音视频 · 真实作者');
  assert.equal(context.douyinFileStem('A\\B / test: 脚本 https://example.com/', 'Robin'), 'A B test 脚本 · Robin');
  assert.equal(context.douyinFileStem('x'.repeat(60)+' teaching', '').length, 58);
  console.log('Douyin extension route and naming: 17 assertions passed.');
})().catch(e=>{console.error(e);process.exitCode=1;});
