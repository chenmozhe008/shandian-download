const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const { test } = require('node:test');
const { webcrypto } = require('node:crypto');

const path = require('node:path');
const parent = 'C:\Downloads';
const prefix = 'v:';
const url = 'https://www.youtube.com/playlist?list=fixture';
test('submits and displays one collection with independent video progress', async () => {
  const source = fs.readFileSync(path.join(__dirname, '../ui/app.js'), 'utf8');
  const stored = new Map();
  const jobs = new Map();
  const calls = [];
  let nextId = 0;
  let failures = 1;
  let holdSubmission = null;
  let signalSubmission;
  const state = { tasks: [], settings: { settings: { notifyOnFinish: true } } };
  const context = vm.createContext({
    crypto: webcrypto, state, window: {},
    localStorage: { getItem: key => stored.get(key), setItem: (key, value) => stored.set(key, value) },
    ACTIVE: new Set(['running', 'ready', 'wait']),
    collectionFolderName: name => name,
    switchView() {},
    toast() {},
    chooseRedownloadMode: async () => "copy",
    closeConfirm() {},
    nextPending() {},
    async invoke(command, args) {
      assert.notEqual(command, 'add_task', 'each child must skip the top-level preparing row');
      return context.nativeInvoke(command, args);
    },
    async nativeInvoke(command, args) {
      calls.push([command, args]);
      if (command === 'list_tasks') return [...jobs.values()];
      if (command === 'add_task') {
        if (holdSubmission) {
          signalSubmission();
          await holdSubmission;
        }
        if (args.url.endsWith('item-7') && failures-- > 0) throw new Error('fixture video unavailable');
        if (!args.forceNew && [...jobs.values()].some(job => job.meta?.req?.url === args.url)) throw new Error('这个链接已经在下载列表里了');
        const id = prefix + ++nextId;
        const running = [...jobs.values()].filter(job => job.status === 'running').length;
        jobs.set(id, {
          id, dir: args.dir, status: running < 3 ? 'running' : 'wait', kind: 'video',
          meta: { req: { url: args.url }, res: { size: 100 } },
          progress: { downloaded: 25, speed: running < 3 ? 20 : 0 },
        });
        return id;
      }
      if (command === 'task_folder_path') return jobs.get(args.id).dir;
      if (command === 'pause_task') jobs.get(args.id).status = 'pause';
      if (command === 'resume_task') jobs.get(args.id).status = 'running';
      if (command === 'delete_task') jobs.delete(args.id);
    },
  });
  vm.runInContext(
    (source.includes('function episodeSortKey(')
      ? source.slice(source.indexOf('function episodeSortKey('), source.indexOf('const textOrder ='))
      : '') +
    source.slice(source.indexOf('const GROUP_KEY ='), source.indexOf('function multiCommonHead')) +
    source.slice(source.indexOf('const pendingPolish ='), source.indexOf('function canPolishTask(')) +
    source.slice(source.indexOf('const observedCollections ='), source.indexOf('function playDoneSound(')) +
    source.slice(source.indexOf('function sameDownloadDirectory('), source.indexOf('function chooseRedownloadMode(')) +
    source.slice(source.indexOf('function canSubStyle('), source.indexOf('function subStyleHint(')) +
    source.slice(source.indexOf('async function finishConfirm('), source.indexOf('// 按住标题拖动面板')) +
    '\nasync function refreshTasks() { state.tasks = mergeGroups(await invoke("list_tasks")); }' +
    '\nasync function waitForSubmission(id) { await collectionSubmissions.get(id); await refreshTasks(); }' +
    '\nfunction firstGroup() { return taskGroups[0]; }',
    context,
  );

  const batch = Array.from({ length: 11 }, (_, i) => ({
    url: 'https://video.example/item-' + i, name: 'Episode ' + i,
  }));
  const selections = new Map(batch.map((item, i) => [item.url, i === 10 ? [] : null]));
  const dir = parent + (parent.startsWith('/') ? '/' : '\\') + 'Collection';
  // A matching task created by an earlier version can be adopted after checking its folder.
  const existing = {
    id: prefix + 'existing', dir, status: 'running',
    meta: { req: { url: batch[0].url }, res: { size: 100 } },
    progress: { downloaded: 25, speed: 20 },
  };
  jobs.set(existing.id, existing);
  const firstVideo = { subtitles: true, subLangs: 'en', subFormat: 'srt' };
  await context.finishConfirm({ url, dir: parent, name: 'Collection', video: firstVideo, extra: { collection: true, batch }, selections });
  const group = context.firstGroup();
  await context.waitForSubmission(group.id);

  assert.equal(state.tasks.length, 1);
  assert.equal(state.tasks[0].id, group.id);
  assert.equal(state.tasks[0].collectionFiles.length, 10);
  assert.equal(state.tasks[0].collectionFiles.filter(file => file.status === 'running').length, 3);
  assert.equal(state.tasks[0].collectionFiles[7].status, 'error');
  assert.equal(group.collection.items[0].id, existing.id);
  assert.equal(state.tasks[0].progress.downloaded, 225);
  assert.ok(calls.filter(([type]) => type === 'add_task').every(([, args]) => args.dir === dir && args.rememberDir === parent));
  assert.ok(calls.filter(([type]) => type === 'add_task').every(([, args]) =>
    args.video.subtitles && args.video.subLangs === 'en' && args.video.subFormat === 'srt' && args.rememberVideo === false));
  assert.equal(calls.filter(([type]) => type === 'remember_video_options').length, 1);

  const mixedSizes = group.collection.items.slice(0, 4).map((item, index) => ({
    id: item.id, status: index < 3 ? 'done' : 'running',
    stage: index < 3 ? '' : '正在合并',
    meta: { res: { size: 100 } },
    progress: { downloaded: index < 3 ? 100 : 50 },
  }));
  const progress = context.collectionTask(group, mixedSizes);
  assert.equal(progress.collectionProgress, 0.35);
  assert.equal(progress.meta.res.size, 0, 'do not show known sizes as the full collection size');
  assert.equal(progress.progress.downloaded, 350);
  assert.equal(progress.collectionFiles[3].stage, '正在合并');
  mixedSizes[3].stage = parent.startsWith('/') ? '下载字幕' : '处理字幕';
  const subtitling = context.collectionTask(group, mixedSizes);
  assert.equal(subtitling.collectionSubtitlePending, 1);
  assert.equal(subtitling.collectionFiles.filter(file => file.mediaReady).length, 4);
  assert.notEqual(subtitling.status, 'done');

  const completed = group.collection.items.map((item, index) => ({
    id: item.id || prefix + 'extra', status: 'done', subs: index === 1 ? '中文字幕' : '中英字幕',
    missing: index === 2 || index === 3, fileState: index === 3 ? 'offline' : undefined,
  }));
  const reports = context.collectionTask(group, completed.filter((_, index) => index !== 7));
  assert.equal(reports.subs, '多种字幕');
  assert.equal(reports.collectionMissing, 1);
  assert.equal(reports.collectionFiles[2].missing, true);
  assert.equal(reports.collectionFiles[3].missing, false);
  assert.equal(reports.collectionFiles[3].fileState, 'offline');

  await context.changeCollectionPlayback(group, true);
  await context.refreshTasks();
  assert.equal(state.tasks[0].status, 'pause');
  assert.ok([...jobs.values()].every(job => job.status === 'pause'));
  await context.changeCollectionPlayback(group, false);
  await context.refreshTasks();
  await context.waitForSubmission(group.id);
  assert.equal(jobs.size, 10);
  assert.equal(state.tasks[0].collectionFiles.filter(file => file.status === 'error').length, 0);

  const previous = calls.filter(([type]) => type === 'add_task').length;
  await context.finishConfirm({ url, dir: parent, name: 'Collection', extra: { collection: true, batch }, selections });
  assert.equal(calls.filter(([type]) => type === 'add_task').length, previous);
  assert.equal(JSON.parse(stored.get('sd.taskGroups'))[0].collection.items.length, 10);

  await context.finishConfirm({
    url, dir: parent, name: 'Collection', video: { subtitles: true, subLangs: 'zh+en', subFormat: 'ass' },
    extra: { collection: true, batch: [batch[10]] }, selections: new Map([[batch[10].url, null]]),
  });
  await context.waitForSubmission(group.id);
  assert.equal(group.collection.items[0].video.subFormat, 'srt');
  assert.equal(group.collection.items.at(-1).video.subFormat, 'ass');
  const lastAdd = calls.filter(([type]) => type === 'add_task').at(-1)[1];
  assert.equal(lastAdd.video.subLangs, 'zh+en');
  assert.equal(lastAdd.video.subFormat, 'ass');
  assert.equal(calls.filter(([type]) => type === 'remember_video_options').length, 2);

  jobs.set('unrelated', { id: 'unrelated', status: 'done' });
  await context.removeCollection(group, false);
  await context.refreshTasks();
  assert.equal(state.tasks.length, 1);
  assert.equal(state.tasks[0].id, 'unrelated');

  const originalIds = group.collection.items.map(item => item.id);
  await context.finishConfirm({
    url, dir: parent, name: 'Collection', video: firstVideo,
    extra: { collection: true, redownloadGroup: group.id, batch: batch.slice(0, 2) },
    selections: new Map(batch.slice(0, 2).map(item => [item.url, null])),
  });
  const copy = state.tasks.find(task => task.collectionFiles && task.id !== group.id);
  assert.ok(copy?.collectionFiles);
  await context.waitForSubmission(copy.id);
  assert.equal(state.tasks.find(task => task.id === copy.id).collectionFiles.length, 2);
  assert.deepEqual(group.collection.items.map(item => item.id), originalIds);
  assert.ok(state.tasks.filter(task => task.id !== 'unrelated').every(task => task.collectionFiles), 'redownloaded episodes remain grouped');


  const submitting = {
    id:'grp:submission-test', name:'Waiting', ids:[prefix + 'already-running'], dir,
    collection:{ parent, items:[
      {id:prefix + 'already-running',name:'First',url:'https://video.example/first'},
      {name:'Second',url:'https://video.example/second'},
      {name:'Third',url:'https://video.example/third'},
    ]},
  };
  jobs.set(prefix + 'already-running', {
    id: prefix + 'already-running', status:'running',
    meta:{req:{url:'https://video.example/first'}}, progress:{downloaded:5},
  });
  let release;
  holdSubmission = new Promise(resolve => { release = resolve; });
  const started = new Promise(resolve => { signalSubmission = resolve; });
  context.scheduleCollection(submitting);
  await started;
  const pausing = context.changeCollectionPlayback(submitting, true);
  assert.equal(jobs.get(prefix + 'already-running').status, 'pause', 'pause existing tasks before waiting for an add response');
  holdSubmission = null;
  release();
  await pausing;
  assert.equal(jobs.get(submitting.collection.items[1].id).status, 'pause');
  assert.equal(submitting.collection.items[2].id, undefined, 'do not submit further episodes after pausing');
  const list = state.tasks;
  const activeGroup = list.find(task => task.id === copy.id);
  state.tasks = [{ ...activeGroup, status: 'running', collectionSubtitlePending: 1 }];
  context.notifyCollections();
  assert.equal(calls.filter(([command]) => command === 'notify_collection').length, 0);
  state.tasks = [{ ...activeGroup, status: 'done', collectionPolishBusy: 2 }];
  context.notifyCollections();
  context.notifyCollections();
  state.tasks[0].collectionPolishBusy = 1;
  context.notifyCollections();
  assert.equal(calls.filter(([command]) => command === 'notify_collection').length, 1);
  state.tasks[0].collectionPolishBusy = 0;
  state.tasks[0].collectionPolishFailed = 1;
  context.notifyCollections();
  context.notifyCollections();
  const notices = calls.filter(([command]) => command === 'notify_collection');
  assert.equal(notices.length, 2);
  assert.match(notices[1][1].heading, /1 [项集]失败/);
  state.tasks = list;
});
