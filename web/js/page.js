'use strict';
// Starts the engine after a click and does the browser's side of its work:
// the installer screen, the file picker and the storage that keeps the
// installed game, settings and saves between visits. Disc images are too big
// for the engine's memory, so they are copied into the browser's private
// storage and read from there a piece at a time.

const demoUrl = 'https://archive.org/download/outdemo_v2/outdemo_v2.exe';
const demoTabMessage = 'Your browser can’t fetch the demo for this page, so it downloads in a new tab. ' +
  'When it’s done, choose outdemo_v2.exe or drop it here.';
const canvas = document.getElementById('canvas');
const frame = document.getElementById('installer');
const log = document.getElementById('log');

// What the installer screen reported, for the engine to take one at a time.
const Event = { demo: 1, file: 2, failed: 3 };
const events = [];
// The engine sees stored images under this path; the folders below it are
// one per drop or choice.
const imageRoot = '/opfs/';
const discFolder = 'discs';
// Drops being copied or not yet taken by the engine; they are never removed.
const pendingDrops = new Set();
// Images the engine opened, by id.
const images = new Map();
let nextImage = 1;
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
    input.multiple = true;
    input.accept = '.exe,.iso,.bin,.cue,.mdf,.mds';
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

// Puts the files of one drop or choice where the engine reads them and
// passes their paths on together, so an image and its track list stay a
// pair. The demo's .exe goes into the engine's file system; disc images and
// track lists are copied into the browser's storage. Other files are passed
// on by name only, for the engine to refuse.
async function receive(files) {
  const list = [...files];

  if (list.length === 0) return;

  const drop = `${Date.now()}-${Math.floor(Math.random() * 1e6)}`;
  const paths = [];

  pendingDrops.add(drop);
  try {
    for (const file of list) {
      const name = file.name.replace(/[\/\\\r\n]/g, '_');

      if (/\.exe$/i.test(name)) {
        const path = '/tmp/' + name.replace(/[^A-Za-z0-9._-]/g, '_');

        Module.FS.writeFile(path, new Uint8Array(await file.arrayBuffer()));
        paths.push(path);
      } else if (/\.(iso|bin|cue|mdf|mds)$/i.test(name)) {
        await storeImageFile(drop, name, file);
        paths.push(`${imageRoot}${discFolder}/${drop}/${name}`);
      } else {
        paths.push('/tmp/' + name);
      }
    }

    events.push({ kind: Event.file, text: paths.join('\n'), drop });
  } catch (err) {
    pendingDrops.delete(drop);
    removeDrop(drop);
    events.push({ kind: Event.failed, text: `Copying the files into the browser’s storage failed: ${err.message ?? err}` });
  }
}

// Copies one file into the drop's folder, showing how far it got.
async function storeImageFile(drop, name, file) {
  const root = await navigator.storage.getDirectory();
  const discs = await root.getDirectoryHandle(discFolder, { create: true });
  const folder = await discs.getDirectoryHandle(drop, { create: true });
  const handle = await folder.getFileHandle(name, { create: true });

  if (!handle.createWritable) throw new Error('this browser cannot store files for the page');

  const writable = await handle.createWritable();
  let copied = 0;
  let shown = -1;
  const counter = new TransformStream({
    transform(chunk, controller) {
      copied += chunk.byteLength;
      const percent = Math.floor((copied * 100) / Math.max(file.size, 1));

      if (percent !== shown) {
        shown = percent;
        showLocalState(`Copying ${name}… ${percent}%`);
      }
      controller.enqueue(chunk);
    },
  });

  await file.stream().pipeThrough(counter).pipeTo(writable);
}

// The screen while the page copies, before the engine takes over again.
function showLocalState(message) {
  shownState = { busy: true, demo: shownState?.demo ?? false, message };
  if (screenLoaded) frame.contentWindow.installerState(shownState);
}

async function discsFolder() {
  const root = await navigator.storage.getDirectory();

  return root.getDirectoryHandle(discFolder);
}

async function removeDrop(drop) {
  try {
    await (await discsFolder()).removeEntry(drop, { recursive: true });
  } catch (err) {
    if (err.name !== 'NotFoundError') report(`Removing stored files failed: ${err.message}`);
  }
}

// Finds a stored file from the path the engine knows it by.
async function storedFile(path) {
  const parts = path.slice(imageRoot.length).split('/');
  let folder = await navigator.storage.getDirectory();

  for (const part of parts.slice(0, -1)) folder = await folder.getDirectoryHandle(part);

  return (await folder.getFileHandle(parts.at(-1))).getFile();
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
    const event = events.shift() ?? null;

    // From here the engine's records decide whether the drop stays.
    if (event?.drop) pendingDrops.delete(event.drop);
    return event;
  },

  installerDownload() {
    events.push({ kind: Event.failed, text: demoTabMessage });
  },

  // Lets go of every stored drop no record names; drops still on their way
  // to the engine stay.
  async imagesKeep(paths) {
    const kept = new Set(paths.filter((path) => path.startsWith(imageRoot + discFolder + '/'))
      .map((path) => path.split('/')[3]));
    let discs;

    try {
      discs = await discsFolder();
    } catch {
      return;
    }

    for await (const drop of discs.keys()) {
      if (!kept.has(drop) && !pendingDrops.has(drop)) await removeDrop(drop);
    }
  },

  // Resolves to the image's id and size; the id is -1 when the file is
  // missing and -2 when it cannot be read.
  async imageOpen(path) {
    try {
      const file = await storedFile(path);
      const id = nextImage++;

      images.set(id, file);
      return { id, size: file.size };
    } catch (err) {
      console.warn(`cannot open ${path}: ${err.message}`);
      return { id: err.name === 'NotFoundError' ? -1 : -2, size: 0 };
    }
  },

  // Resolves to the bytes read, fewer at the file's end, or null.
  async imageRead(id, offset, length) {
    const file = images.get(id);

    if (!file) return null;
    try {
      return new Uint8Array(await file.slice(offset, offset + length).arrayBuffer());
    } catch (err) {
      console.warn(`cannot read a stored image: ${err.message}`);
      return null;
    }
  },

  imageClose(id) {
    images.delete(id);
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
