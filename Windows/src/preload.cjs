const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('board', {
  onPortChoices: callback => ipcRenderer.on('board:port-choices', (_event, choices) => callback(choices)),
  choosePort: (request, id) => ipcRenderer.send('board:choose-port', request, id),
  onBluetoothChoices: callback =>
    ipcRenderer.on('board:bluetooth-choices', (_event, choices) => callback(choices)),
  chooseBluetooth: (request, id) => ipcRenderer.send('board:choose-bluetooth', request, id),
  onScreenChoices: callback => ipcRenderer.on('board:screen-choices', (_event, choices) => callback(choices)),
  chooseScreen: (request, id) => ipcRenderer.send('board:choose-screen', request, id),
  alignFaces: zoomPercent => ipcRenderer.invoke('board:align-faces', zoomPercent),
  save: (format, contents) => ipcRenderer.invoke('board:save', format, contents),
});
