#include <Arduino.h>
#include <ESP32-HUB75-MatrixPanel-I2S-DMA.h>
#include <LittleFS.h>
#include <esp_timer.h>
#include <soc/i2s_reg.h>
#include <soc/soc.h>

namespace {
constexpr int kWidth = 64;
constexpr int kHeight = 64;
constexpr size_t kFrameBytes = kWidth * kHeight * 3;
constexpr size_t kAnimationFrameBytes = kWidth * kHeight * 2;
constexpr size_t kLiveFrameBytes = kWidth * kHeight;
constexpr size_t kAnimationHeaderBytes = 8;
constexpr unsigned int kMaxFrames = 96;
constexpr unsigned int kMinFrameMilliseconds = 1;
constexpr unsigned int kMaxFrameMilliseconds = 60000;
constexpr unsigned long kPanelHandoffTimeoutMs = 100;
constexpr char kFramePath[] = "/led64-v1.bin";
constexpr char kTemporaryPath[] = "/led64-v1.tmp";
constexpr char kAnimationPath[] = "/scene.bin";
constexpr char kAnimationTemp[] = "/scene.tmp";
constexpr uint8_t kAnimationMagic[] = {'L', 'E', 'D', '2'};

enum class Reception { none, still, animation, live };

MatrixPanel_I2S_DMA* matrix = nullptr;
bool panelReady = false;
bool storageReady = false;
fs::LittleFSFS animationStorage;
bool animationReady = false;
bool hasFrame = false;
uint32_t activeCRC = 0;
char command[96];
size_t commandLength = 0;
bool discardLine = false;
uint8_t frame[kFrameBytes];
size_t received = 0;
Reception receiving = Reception::none;
unsigned long receptionStarted = 0;
uint32_t expectedCRC = 0;
unsigned int brightness = 64;
unsigned int swapGreenBlue = 0;

File draft;
unsigned int draftFrames = 0;
unsigned int writtenFrames = 0;
unsigned int frameDuration = 0;
unsigned long draftActivity = 0;
File playing;
unsigned int playingFrames = 0;
unsigned int playingIndex = 0;
bool playingSwap = false;
int64_t nextFrameTimeUs = 0;
unsigned int preparedFrameMilliseconds = 0;
int64_t cycleStartedUs = 0;
int64_t lastCycleUs = 0;
unsigned int cycleRequestedMs = 0;
unsigned int lastCycleRequestedMs = 0;
uint8_t playbackPixels[kAnimationFrameBytes];
bool liveActive = false;
bool liveSwap = false;
size_t livePacketBytes = 0;
unsigned long liveActivity = 0;

uint32_t checksum(const uint8_t* bytes, size_t count) {
  uint32_t crc = 0xFFFFFFFF;
  for (size_t index = 0; index < count; ++index) {
    crc ^= bytes[index];
    for (int bit = 0; bit < 8; ++bit) {
      crc = (crc >> 1) ^ ((crc & 1) ? 0xEDB88320 : 0);
    }
  }
  return crc ^ 0xFFFFFFFF;
}

bool waitForPanelScan(uint32_t previousDescriptor) {
  const unsigned long started = millis();
  do {
    const uint32_t descriptor = REG_READ(I2S_OUT_EOF_DES_ADDR_REG(ESP32_I2S_DEVICE));
    if (descriptor != 0 && descriptor != previousDescriptor) return true;
    delay(1);
  } while (millis() - started < kPanelHandoffTimeoutMs);
  return false;
}

bool presentPanelBuffer() {
  const uint32_t previousDescriptor = REG_READ(I2S_OUT_EOF_DES_ADDR_REG(ESP32_I2S_DEVICE));
  matrix->flipDMABuffer();
  // The ESP32 driver queues the switch and immediately gives the old draw buffer back to us.
  // A scan ending on the new chain confirms the old buffer can be drawn into again.
  panelReady = waitForPanelScan(previousDescriptor);
  return panelReady;
}

bool showFrame() {
  matrix->setBrightness8(brightness);
  size_t offset = 0;
  for (int y = 0; y < kHeight; ++y) {
    for (int x = 0; x < kWidth; ++x) {
      const uint8_t red = frame[offset++];
      const uint8_t green = frame[offset++];
      const uint8_t blue = frame[offset++];
      matrix->drawPixelRGB888(x, y, red, swapGreenBlue ? blue : green,
                             swapGreenBlue ? green : blue);
    }
  }
  return presentPanelBuffer();
}

bool readFrame() {
  File file = LittleFS.open(kFramePath, FILE_READ);
  uint8_t settings[2];
  uint32_t savedCRC = 0;
  if (!file || file.size() != sizeof(settings) + sizeof(savedCRC) + sizeof(frame) ||
      file.read(settings, sizeof(settings)) != sizeof(settings) ||
      file.read(reinterpret_cast<uint8_t*>(&savedCRC), sizeof(savedCRC)) != sizeof(savedCRC) ||
      file.read(frame, sizeof(frame)) != sizeof(frame) ||
      settings[0] < 8 || settings[0] > 128 || settings[1] > 1 ||
      checksum(frame, sizeof(frame)) != savedCRC) {
    return false;
  }
  brightness = settings[0];
  swapGreenBlue = settings[1];
  activeCRC = savedCRC;
  return true;
}

bool saveFrame() {
  File file = LittleFS.open(kTemporaryPath, FILE_WRITE);
  if (!file) return false;
  const uint8_t settings[] = {static_cast<uint8_t>(brightness), static_cast<uint8_t>(swapGreenBlue)};
  const bool wroteAll =
      file.write(settings, sizeof(settings)) == sizeof(settings) &&
      file.write(reinterpret_cast<const uint8_t*>(&expectedCRC), sizeof(expectedCRC)) == sizeof(expectedCRC) &&
      file.write(frame, sizeof(frame)) == sizeof(frame);
  file.close();
  if (wroteAll && LittleFS.rename(kTemporaryPath, kFramePath)) return true;
  LittleFS.remove(kTemporaryPath);
  return false;
}

bool prepareNextFrame() {
  if (playingIndex == playingFrames) {
    playingIndex = 0;
    if (!playing.seek(kAnimationHeaderBytes)) return false;
  }
  uint8_t duration[2];
  if (playing.read(duration, sizeof(duration)) != sizeof(duration) ||
      playing.read(playbackPixels, sizeof(playbackPixels)) != sizeof(playbackPixels)) return false;
  const unsigned int milliseconds = duration[0] | (duration[1] << 8);
  if (milliseconds < kMinFrameMilliseconds || milliseconds > kMaxFrameMilliseconds) return false;

  size_t offset = 0;
  for (int y = 0; y < kHeight; ++y) {
    for (int x = 0; x < kWidth; ++x) {
      const uint16_t pixel = playbackPixels[offset] | (playbackPixels[offset + 1] << 8);
      offset += 2;
      uint8_t red, green, blue;
      MatrixPanel_I2S_DMA::color565to888(pixel, red, green, blue);
      matrix->drawPixelRGB888(x, y, red, playingSwap ? blue : green, playingSwap ? green : blue);
    }
  }
  ++playingIndex;
  preparedFrameMilliseconds = milliseconds;
  return true;
}

bool showPreparedFrame(int64_t scheduledStartUs) {
  const unsigned int duration = preparedFrameMilliseconds;
  const int64_t durationUs = static_cast<int64_t>(duration) * 1000;
  const int64_t nowUs = esp_timer_get_time();
  // Keep small scheduling delays from accumulating, but give a frame its full
  // time after an overrun of at least one frame. Always display frames in order.
  const int64_t startUs = nowUs - scheduledStartUs >= durationUs ? nowUs : scheduledStartUs;
  nextFrameTimeUs = startUs + durationUs;
  preparedFrameMilliseconds = 0;
  if (!presentPanelBuffer()) return false;
  if (playingIndex == 1) {
    const int64_t firstScanUs = esp_timer_get_time();
    if (cycleRequestedMs != 0) {
      lastCycleUs = firstScanUs - cycleStartedUs;
      lastCycleRequestedMs = cycleRequestedMs;
    }
    cycleStartedUs = firstScanUs;
    cycleRequestedMs = 0;
  }
  cycleRequestedMs += duration;
  return true;
}

bool playSavedAnimation() {
  if (!panelReady || !animationReady) return false;
  playing = animationStorage.open(kAnimationPath, FILE_READ);
  uint8_t header[kAnimationHeaderBytes];
  if (!playing || playing.read(header, sizeof(header)) != sizeof(header) ||
      memcmp(header, kAnimationMagic, sizeof(kAnimationMagic)) != 0 ||
      header[4] < 2 || header[4] > kMaxFrames || header[5] < 8 || header[5] > 128 || header[6] > 1 ||
      playing.size() != sizeof(header) + header[4] * (kAnimationFrameBytes + 2)) {
    playing.close();
    return false;
  }
  playingFrames = header[4];
  playingIndex = 0;
  playingSwap = header[6];
  preparedFrameMilliseconds = 0;
  cycleRequestedMs = 0;
  lastCycleUs = 0;
  matrix->setBrightness8(header[5]);
  if (prepareNextFrame() && showPreparedFrame(esp_timer_get_time())) return true;
  playing.close();
  return false;
}

void discardDraft() {
  draft.close();
  if (animationReady) animationStorage.remove(kAnimationTemp);
}

void beginReception(Reception kind, uint32_t crc) {
  expectedCRC = crc;
  received = 0;
  receiving = kind;
  receptionStarted = millis();
}

void restoreSavedDisplay() {
  if (!panelReady) return;
  hasFrame = storageReady && readFrame();
  if (playSavedAnimation() || !panelReady) return;
  if (hasFrame) {
    showFrame();
  } else {
    matrix->clearScreen();
    presentPanelBuffer();
  }
}

void stopLive() {
  if (!liveActive) return;
  liveActive = false;
  if (receiving == Reception::live) receiving = Reception::none;
  restoreSavedDisplay();
}

void handleLiveCommand() {
  if (strcmp(command, "LED64/3 PING") == 0) {
    Serial.println(panelReady ? "LED64/3 READY 64 64 STREAM" : "LED64/3 ERROR PANEL");
    return;
  }
  if (strcmp(command, "LED64/3 STOP") == 0) {
    stopLive();
    Serial.println("LED64/3 STOPPED");
    return;
  }
  if (!panelReady) {
    Serial.println("LED64/3 ERROR PANEL");
    return;
  }

  unsigned int requestedBrightness, requestedSwap, size;
  unsigned long crc;
  char extra;
  if (sscanf(command, "LED64/3 START %u %u %c", &requestedBrightness, &requestedSwap, &extra) == 2 &&
      requestedBrightness >= 8 && requestedBrightness <= 128 && requestedSwap <= 1) {
    discardDraft();
    playing.close();
    matrix->setBrightness8(requestedBrightness);
    liveSwap = requestedSwap;
    liveActive = true;
    liveActivity = millis();
    Serial.println("LED64/3 OPEN");
  } else if (liveActive && sscanf(command, "LED64/3 FRAME %u %8lx %c", &size, &crc, &extra) == 2 &&
             size > 0 && size <= kLiveFrameBytes && size % 2 == 0) {
    livePacketBytes = size;
    liveActivity = millis();
    beginReception(Reception::live, static_cast<uint32_t>(crc));
  } else {
    Serial.println("LED64/3 ERROR COMMAND");
  }
}

void handleAnimationCommand() {
  if (strcmp(command, "LED64/2 PING") == 0) {
    if (!panelReady) Serial.println("LED64/2 ERROR PANEL");
    else if (!animationReady) Serial.println("LED64/2 ERROR STORAGE");
    else if (playing) Serial.printf("LED64/2 READY 64 64 PLAYING %u\n", playingFrames);
    else Serial.println("LED64/2 READY 64 64 STILL");
    return;
  }
  if (!panelReady) {
    Serial.println("LED64/2 ERROR PANEL");
    return;
  }
  if (!animationReady) {
    Serial.println("LED64/2 ERROR STORAGE");
    return;
  }
  if (strcmp(command, "LED64/2 TIMING") == 0) {
    Serial.printf("LED64/2 TIMING %u %u\n", kMinFrameMilliseconds, kMaxFrameMilliseconds);
    return;
  }
  if (strcmp(command, "LED64/2 PERIOD") == 0) {
    if (playing && lastCycleUs > 0) {
      Serial.printf("LED64/2 PERIOD %u %lld\n", lastCycleRequestedMs, static_cast<long long>(lastCycleUs));
    } else {
      Serial.println("LED64/2 PERIOD WAIT");
    }
    return;
  }

  unsigned int count, requestedBrightness, requestedSwap, duration;
  unsigned long crc;
  char extra;
  if (sscanf(command, "LED64/2 BEGIN %u %u %u %c", &count, &requestedBrightness, &requestedSwap, &extra) == 3 &&
      count >= 2 && count <= kMaxFrames && requestedBrightness >= 8 && requestedBrightness <= 128 &&
      requestedSwap <= 1) {
    discardDraft();
    draft = animationStorage.open(kAnimationTemp, FILE_WRITE);
    const uint8_t header[] = {'L', 'E', 'D', '2', static_cast<uint8_t>(count),
                              static_cast<uint8_t>(requestedBrightness),
                              static_cast<uint8_t>(requestedSwap), 0};
    if (!draft || draft.write(header, sizeof(header)) != sizeof(header)) {
      discardDraft();
      Serial.println("LED64/2 ERROR STORAGE");
      return;
    }
    draftFrames = count;
    writtenFrames = 0;
    draftActivity = millis();
    Serial.println("LED64/2 OPEN");
  } else if (draft && writtenFrames < draftFrames &&
             sscanf(command, "LED64/2 FRAME %u %8lx %c", &duration, &crc, &extra) == 2 &&
             duration >= kMinFrameMilliseconds && duration <= kMaxFrameMilliseconds) {
    frameDuration = duration;
    draftActivity = millis();
    beginReception(Reception::animation, static_cast<uint32_t>(crc));
  } else if (strcmp(command, "LED64/2 COMMIT") == 0 && draft && writtenFrames == draftFrames) {
    draft.close();
    playing.close();
    if (!animationStorage.rename(kAnimationTemp, kAnimationPath)) {
      discardDraft();
      playSavedAnimation();
      Serial.println(panelReady ? "LED64/2 ERROR STORAGE" : "LED64/2 ERROR PANEL");
    } else if (playSavedAnimation()) {
      Serial.printf("LED64/2 OK %u\n", playingFrames);
    } else {
      Serial.println(panelReady ? "LED64/2 ERROR STORAGE" : "LED64/2 ERROR PANEL");
    }
  } else {
    Serial.println("LED64/2 ERROR COMMAND");
  }
}

void handleCommand() {
  if (strncmp(command, "LED64/3 ", 8) == 0) {
    handleLiveCommand();
    return;
  }
  if (liveActive && strcmp(command, "LED64/1 PING") != 0 && strcmp(command, "LED64/2 PING") != 0) {
    Serial.println("LED64/3 ERROR LIVE");
    return;
  }
  if (strncmp(command, "LED64/2 ", 8) == 0) {
    handleAnimationCommand();
    return;
  }
  if (strcmp(command, "LED64/1 PING") == 0) {
    if (!panelReady) Serial.println("LED64/1 ERROR PANEL");
    else if (!storageReady) Serial.println("LED64/1 ERROR STORAGE");
    else if (hasFrame) {
      Serial.printf("LED64/1 READY 64 64 %08lX\n", static_cast<unsigned long>(activeCRC));
    } else {
      Serial.println("LED64/1 READY 64 64 EMPTY");
    }
    return;
  }

  unsigned long crc = 0;
  unsigned int requestedBrightness = 0;
  unsigned int requestedSwap = 0;
  char extra;
  if (!panelReady || !storageReady ||
      sscanf(command, "LED64/1 FRAME %8lx %u %u %c", &crc, &requestedBrightness, &requestedSwap, &extra) != 3 ||
      requestedBrightness < 8 || requestedBrightness > 128 || requestedSwap > 1) {
    Serial.println("LED64/1 ERROR COMMAND");
    return;
  }
  brightness = requestedBrightness;
  swapGreenBlue = requestedSwap;
  discardDraft();
  beginReception(Reception::still, static_cast<uint32_t>(crc));
}

void finishFrame() {
  receiving = Reception::none;
  if (checksum(frame, sizeof(frame)) != expectedCRC) {
    Serial.println("LED64/1 ERROR CHECKSUM");
  } else if (!saveFrame()) {
    Serial.println("LED64/1 ERROR STORAGE");
  } else {
    playing.close();
    if (animationReady && animationStorage.exists(kAnimationPath) &&
        !animationStorage.remove(kAnimationPath)) {
      playSavedAnimation();
      Serial.println("LED64/1 ERROR STORAGE");
      return;
    }
    hasFrame = true;
    activeCRC = expectedCRC;
    if (showFrame()) Serial.printf("LED64/1 OK %08lX\n", static_cast<unsigned long>(expectedCRC));
    else Serial.println("LED64/1 ERROR PANEL");
  }
}

void finishAnimationFrame() {
  receiving = Reception::none;
  if (checksum(frame, kAnimationFrameBytes) != expectedCRC) {
    discardDraft();
    Serial.println("LED64/2 ERROR CHECKSUM");
    return;
  }
  const uint8_t duration[] = {static_cast<uint8_t>(frameDuration), static_cast<uint8_t>(frameDuration >> 8)};
  if (draft.write(duration, sizeof(duration)) != sizeof(duration) ||
      draft.write(frame, kAnimationFrameBytes) != kAnimationFrameBytes) {
    discardDraft();
    Serial.println("LED64/2 ERROR STORAGE");
    return;
  }
  draftActivity = millis();
  Serial.printf("LED64/2 STORED %u\n", ++writtenFrames);
}

void finishLiveFrame() {
  receiving = Reception::none;
  if (checksum(frame, livePacketBytes) != expectedCRC) {
    Serial.println("LED64/3 ERROR CHECKSUM");
    return;
  }
  const uint8_t* pixels = frame;
  if (livePacketBytes != kLiveFrameBytes) {
    size_t decoded = 0;
    for (size_t index = 0; index < livePacketBytes; index += 2) {
      const size_t count = frame[index];
      if (count == 0 || decoded + count > kLiveFrameBytes) {
        Serial.println("LED64/3 ERROR FRAME");
        return;
      }
      memset(playbackPixels + decoded, frame[index + 1], count);
      decoded += count;
    }
    if (decoded != kLiveFrameBytes) {
      Serial.println("LED64/3 ERROR FRAME");
      return;
    }
    pixels = playbackPixels;
  }
  for (int y = 0; y < kHeight; ++y) {
    for (int x = 0; x < kWidth; ++x) {
      const uint8_t value = pixels[y * kWidth + x];
      const uint8_t red = (value >> 5) * 255 / 7;
      const uint8_t green = ((value >> 2) & 7) * 255 / 7;
      const uint8_t blue = (value & 3) * 85;
      matrix->drawPixelRGB888(x, y, red, liveSwap ? blue : green, liveSwap ? green : blue);
    }
  }
  if (!presentPanelBuffer()) {
    stopLive();
    Serial.println("LED64/3 ERROR PANEL");
    return;
  }
  liveActivity = millis();
  Serial.printf("LED64/3 SHOWN %08lX\n", static_cast<unsigned long>(expectedCRC));
}
}

void setup() {
  Serial.setRxBufferSize(4096);
  Serial.begin(115200);

  // MicroFan ESP32-LEDPRO HUB75E pinout for a 64 × 64, 1/32-scan panel.
  HUB75_I2S_CFG config(kWidth, kHeight, 1);
  config.gpio.e = 32;
  config.double_buff = true;
  config.driver = HUB75_I2S_CFG::FM6124;
  matrix = new MatrixPanel_I2S_DMA(config);
  panelReady = matrix->begin() && waitForPanelScan(0);

  // This dedicated partition holds the frame across power cycles.
  storageReady = LittleFS.begin(true, "/littlefs", 4, "led64");
  animationReady = animationStorage.begin(true, "/animation", 4, "ledanim");
  if (panelReady) restoreSavedDisplay();
}

void loop() {
  if (receiving != Reception::none && millis() - receptionStarted > 3000) {
    if (receiving == Reception::animation) {
      discardDraft();
      Serial.println("LED64/2 ERROR TIMEOUT");
    } else if (receiving == Reception::live) {
      stopLive();
      Serial.println("LED64/3 ERROR TIMEOUT");
    } else {
      Serial.println("LED64/1 ERROR TIMEOUT");
    }
    receiving = Reception::none;
  }
  if (liveActive && millis() - liveActivity > 3500) stopLive();
  if (draft && millis() - draftActivity > 10000) discardDraft();

  while (Serial.available() > 0) {
    const uint8_t byte = Serial.read();
    if (receiving != Reception::none) {
      frame[received++] = byte;
      if (receiving == Reception::still && received == sizeof(frame)) finishFrame();
      if (receiving == Reception::animation && received == kAnimationFrameBytes) finishAnimationFrame();
      if (receiving == Reception::live && received == livePacketBytes) finishLiveFrame();
    } else if (byte == '\n') {
      if (!discardLine) {
        command[commandLength] = '\0';
        handleCommand();
      }
      commandLength = 0;
      discardLine = false;
    } else if (byte != '\r' && !discardLine) {
      if (commandLength < sizeof(command) - 1) command[commandLength++] = byte;
      else discardLine = true;
    }
  }
  if (playing && preparedFrameMilliseconds == 0 && !prepareNextFrame()) playing.close();
  if (playing && esp_timer_get_time() >= nextFrameTimeUs && !showPreparedFrame(nextFrameTimeUs)) playing.close();
  delay(1);
}
