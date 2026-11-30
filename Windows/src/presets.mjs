let database;

function openDatabase() {
  database ??= new Promise((resolve, reject) => {
    const request = indexedDB.open('display-presets', 1);
    request.onupgradeneeded = () => request.result.createObjectStore('presets');
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error);
  }).catch(error => {
    database = undefined;
    throw error;
  });
  return database;
}

export async function readPresets() {
  const db = await openDatabase();
  return new Promise((resolve, reject) => {
    const request = db.transaction('presets').objectStore('presets').getAll();
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error);
  });
}

export async function savePreset(slot, project) {
  const db = await openDatabase();
  return new Promise((resolve, reject) => {
    const transaction = db.transaction('presets', 'readwrite');
    transaction.oncomplete = resolve;
    transaction.onabort = () => reject(transaction.error);
    transaction.objectStore('presets').put({ slot, project }, slot);
  });
}
