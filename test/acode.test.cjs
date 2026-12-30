const { test } = require('node:test');
const assert = require('node:assert/strict');
const vm = require('node:vm');
const fs = require('node:fs');
const source = fs.readFileSync('lib/services/plugin_sandbox.dart', 'utf8');
const runtime = source.split("const runtime = r'''")[1].split("'''")[0];

function sandbox() {
  const calls = [];
  const ctx = {
    calls, console, __xc_pluginId: 'demo',
    document: { getElementById: () => ({ style: {} }) },
    flutter_inappwebview: {
      async callHandler(...args) {
        calls.push(args);
        return { ok: true, value: args[1] === 'fs.stat' ? {isDir: true} : 'ok' };
      },
    },
  };
  ctx.window = ctx;
  vm.runInNewContext(runtime, ctx);
  return ctx;
}

test('Acode lifecycle waits for asynchronous setup and cleanup', async () => {
  const w = sandbox();
  const commands = w.acode.require('commands');
  let count = 0;
  w.acode.setPluginInit('demo', async (base, page, {cacheFile}) => {
    assert.equal(base, 'plugins/demo/');
    await cacheFile.writeFile('settings');
    assert.equal(await cacheFile.readFile(), 'settings');
    commands.add({name: 'demo.run', exec(editor) {
      assert.equal(editor, w.editorManager.editor);
      count++;
    }});
  });
  w.acode.setPluginUnmount('demo', async () => {
    await Promise.resolve();
    commands.remove('demo.run');
  });
  await w.__plugin_activate();
  w.__plugin_run_command('demo.run');
  await w.__plugin_deactivate();
  w.__plugin_run_command('demo.run');
  assert.equal(count, 1);
  assert.deepEqual(w.calls, [
    ['host.registerCommand', 'demo.run'], ['host.unregisterCommand', 'demo.run']
  ]);
});

test('legacy commands, args and XunCode exports share the command palette', async () => {
  const w = sandbox();
  w.module.exports.activate = api => api.commands.registerCommand('native', () => 10);
  await w.__plugin_activate();
  assert.equal(await w.acode.exec('native'), 10);
  w.acode.require('commands').add('sum', (a, b) => a + b);
  assert.equal(await w.acode.exec('sum', 5, 6), 11);
  w.editorManager.editor.commands.addCommand({name: 'old', exec: () => 17});
  assert.equal(await w.acode.exec('old'), 17);
  w.editorManager.removeCommand('old');
  assert.equal(await w.acode.exec('old'), null);
});

test('fsOperation keeps bound paths and supports module calls', async () => {
  const w = sandbox();
  const api = w.acode.require('fsOperation');
  const file = api('/workspace/a.txt');
  await file.readFile('utf8');
  await file.writeFile('new');
  await api.readFile('/workspace/b.txt');
  assert.equal(await api('/workspace').isDirectory(), true);
  assert.deepEqual(w.calls.map(([, method, p]) => [method, p.path, p.data]), [
    ['fs.readFile', '/workspace/a.txt', undefined],
    ['fs.writeFile', '/workspace/a.txt', 'new'],
    ['fs.readFile', '/workspace/b.txt', undefined],
    ['fs.stat', '/workspace', undefined],
  ]);
});

test('file switches, save, change and unsubscribe', () => {
  const w = sandbox();
  const events = [];
  const manager = w.editorManager;
  manager.on('switch-file', f => events.push(f?.name));
  manager.on('save-file', f => events.push(f.uri));
  const stop = manager.on('change', t => events.push(t));
  const file = {name:'a', path:'/a'};
  w.__xuncode_setActiveFile(file);
  w.__xuncode_setActiveFile(file);
  assert.equal(manager.getFile('/a').session, manager.editor.session);
  w.__plugin_fire_hook('onSave', '/a');
  w.__plugin_fire_hook('onEditorChange', 'text');
  stop();
  w.__plugin_fire_hook('onEditorChange', 'ignored');
  w.__xuncode_setActiveFile(null);
  assert.deepEqual(events, ['a', '/a', 'text', undefined]);
  assert.equal(manager.activeFile, null);
});

test('failed plugin init rejects activation', async () => {
  const w = sandbox();
  w.acode.setPluginInit('demo', async () => { throw Error('init failed'); });
  await assert.rejects(w.__plugin_activate(), /init failed/);
});

test('current command registry and case-insensitive module names', () => {
  const w = sandbox();
  const api = w.acode.require('Commands');
  api.addCommand({name: 'echo', exec: (view, args) => [view, args]});
  assert.equal(w.acode.listCommands()[0].name, 'echo');
  assert.deepEqual(w.acode.execCommand('echo', null, 42), [w.editorManager.editor, 42]);
  api.removeCommand('echo');
  assert.equal(api.registry.list().length, 0);
  assert.equal(w.acode.require('url').basename('/a/b'), 'b');
  w.acode.define('Example', 0);
  assert.equal(w.acode.require('example'), 0);
});
