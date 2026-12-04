'use strict';
// Starts the engine after a click and does the browser's side of its work:
// the installer screen, the file picker and the storage that keeps the
// installed game, settings and saves between visits.

const demoUrl = 'https://archive.org/download/outdemo_v2/outdemo_v2.exe';
const demoTabMessage = 'Your browser can’t fetch the demo for this page, so it downloads in a new tab. ' +
  'When it’s done, choose outdemo_v2.exe or drop it here.';
const canvas = document.getElementById('canvas');
const frame = document.getElementById('installer');
const log = document.getElementById('log');

// What the installer screen reported, for the engine to take one at a time.
const Event = { demo: 1, file: 2, failed: 3 };
const events = [];
let shownState = null;
let screenLoaded = false;
let flushing = false;
let flushAgain = false;

function report(text) {
  log.textContent = text;
}

// The installer screen calls this through the same bridge it uses on macOS.
window.droverInstallerMessage = (action) => {
  if (shownState?.busy) return;

  if (action === 'choose') {
    const input = document.createElement('input');

    input.type = 'file';
    input.accept = '.exe';
    input.onchange = () => receive(input.files);
    input.click();
  } else if (action === 'demo') {
    // Opening a tab needs this click, so it cannot wait for the engine.
    if (!shownState?.demo) window.open(demoUrl, '_blank', 'noopener');
    events.push({ kind: Event.demo, text: '' });
  }
};

window.droverInstallerDrop = (files) => {
  if (!shownState?.busy) receive(files);
};

// Puts each file where the engine reads it. Disc images need the in-place
// reader, which the browser version does not have yet.
async function receive(files) {
  for (const file of files) {
    if (!/\.exe$/i.test(file.name)) {
      events.push({ kind: Event.failed, text: `${file.name}: the browser version takes the demo’s outdemo_v2.exe for now. Disc images come later.` });
      continue;
    }

    const path = '/tmp/' + file.name.replace(/[^A-Za-z0-9._-]/g, '_');

    Module.FS.writeFile(path, new Uint8Array(await file.arrayBuffer()));
    events.push({ kind: Event.file, text: path });
  }
}

// The screen's own script talks to `window.webkit`, as in the macOS web view.
const bridge = '<script>' +
  'window.webkit={messageHandlers:{installer:{postMessage:a=>parent.droverInstallerMessage(a)}}};' +
  'addEventListener("drop",e=>{e.preventDefault();parent.droverInstallerDrop(e.dataTransfer.files)});' +
  '</script>';

const drover = {
  installerShow(html) {
    screenLoaded = false;
    frame.onload = () => {
      screenLoaded = true;
      if (shownState) frame.contentWindow.installerState(shownState);
    };
    frame.srcdoc = html.replace('<head>', '<head>' + bridge).replace('Outlaws for Mac', 'Outlaws in your browser');
    frame.hidden = false;
  },

  installerHide() {
    frame.hidden = true;
    frame.srcdoc = '';
    shownState = null;
    canvas.focus();
  },

  installerState(state) {
    shownState = state;
    if (screenLoaded) frame.contentWindow.installerState(state);
  },

  installerPoll() {
    return events.shift() ?? null;
  },

  installerDownload() {
    events.push({ kind: Event.failed, text: demoTabMessage });
  },

  // Writes the storage folder back to the browser. Writes that come in while
  // one is running are covered by one more pass.
  storageFlush() {
    if (flushing) {
      flushAgain = true;
      return;
    }

    flushing = true;
    Module.FS.syncfs(false, (err) => {
      flushing = false;
      if (err) report('Saving to browser storage failed: ' + err);
      if (flushAgain) {
        flushAgain = false;
        drover.storageFlush();
      }
    });
  },
};

// The game's folder lives in the browser's storage; it is read back before
// the engine starts, and the engine works inside it.
function mountStorage() {
  const fs = Module.FS;

  fs.mkdir('/drover');
  fs.mount(Module.IDBFS, {}, '/drover');
  Module.addRunDependency('storage');
  fs.syncfs(true, (err) => {
    if (err) report('Reading browser storage failed: ' + err);
    fs.chdir('/drover');
    Module.removeRunDependency('storage');
  });
}

var Module = {
  canvas,
  drover,
  preRun: [mountStorage],
  print: (text) => console.log(text),
  printErr: (text) => console.warn(text),
  onAbort: (what) => report('The game stopped: ' + what),
};

document.querySelector('#start button').onclick = async () => {
  document.getElementById('start').hidden = true;
  // Ask the browser to keep the installed game even when space runs low.
  if (navigator.storage?.persist) await navigator.storage.persist();

  const script = document.createElement('script');

  script.src = 'drover.js';
  document.body.append(script);
};
