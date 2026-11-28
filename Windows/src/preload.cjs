const { contextBridge, ipcRenderer } = require('electron');

contextBridge.exposeInMainWorld('board', {
  onPortChoices: callback => ipcRenderer.on('board:port-choices', (_event, choices) => callback(choices)),
  choosePort: (request, id) => ipcRenderer.send('board:choose-port', request, id),
  save: (format, contents) => ipcRenderer.invoke('board:save', format, contents),
});
