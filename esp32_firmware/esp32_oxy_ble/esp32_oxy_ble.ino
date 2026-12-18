#include <Arduino.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>
#include <math.h>
#include <string.h>
#include <freertos/FreeRTOS.h>
#include <freertos/queue.h>
#include <freertos/semphr.h>

// Define the pins connecting to the STM32
#define ESP_TX_PIN 41 // Connects to STM32 PA1 (RX)
#define ESP_RX_PIN 42 // Connects to STM32 PA0 (TX)
#define UART_BAUD 20000

// Framed BLE TX queue limits (one complete '\n'-terminated line per queue item)
#define BLE_LINE_MAX_LEN      112
#define BLE_CTRL_QUEUE_LEN    20
#define BLE_CSV_QUEUE_LEN     6
#define BLE_NOTIFY_GAP_MS     10UL
#define BLE_RETRY_CONGEST_MS  20UL
#define BLE_RETRY_NOSUB_MS    50UL
#define BLE_MAX_CONGEST_RETRY 12
#define BLE_MAX_NOSUB_RETRY   40

// Standard Nordic UART Service UUIDs
#define SERVICE_UUID           "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
#define CHARACTERISTIC_UUID_RX "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"
#define CHARACTERISTIC_UUID_TX "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"

struct BleTxItem {
  uint8_t len;
  char data[BLE_LINE_MAX_LEN];
};

enum TxNotifyOutcome : uint8_t {
  TX_OK = 0,
  TX_RETRY_CONGESTED = 1,
  TX_NO_SUBSCRIBER = 2
};

BLEServer *pServer = NULL;
BLECharacteristic *pTxCharacteristic = NULL;
volatile bool deviceConnected = false;
bool oldDeviceConnected = false;
bool bootStopSent = false;
unsigned long bootReadyMs = 0;
volatile uint16_t activeConnId = 0;
volatile uint16_t negotiatedMtu = 23;
volatile bool resetBleSession = false;
volatile TxNotifyOutcome txOutcome = TX_OK;

QueueHandle_t bleCtrlQueue = NULL;
QueueHandle_t bleCsvQueue = NULL;
SemaphoreHandle_t serial1TxMutex = NULL;
SemaphoreHandle_t oxyRxMutex = NULL;

// Active line being transmitted on loopTask only (single BLE notify writer)
BleTxItem activeBleItem;
bool hasActiveBleItem = false;
size_t activeBleOffset = 0;
uint8_t activeBleRetries = 0;
unsigned long nextBleSendMs = 0;

// UART1 line accumulator (loopTask only)
char uartLineBuf[BLE_LINE_MAX_LEN];
size_t uartLineLen = 0;

static const double RAD_TO_DEG_D = 180.0 / 3.14159265358979323846;

struct OxyPacket {
  double x;
  double y;
  double distance;
  double bearing;
  double lat1;
  double lng1;
  double lat2;
  double lng2;
  bool valid;
};

String oxyRxBuffer = "";
unsigned long lastOxyRxMs = 0;

void sendToStm32(const char *data, size_t len) {
  if (data == NULL || len == 0) return;
  if (serial1TxMutex != NULL) {
    xSemaphoreTake(serial1TxMutex, pdMS_TO_TICKS(15));
  }
  Serial1.write((const uint8_t *)data, len);
  if (serial1TxMutex != NULL) {
    xSemaphoreGive(serial1TxMutex);
  }
}

void clearOxyRxBuffer() {
  if (oxyRxMutex != NULL) xSemaphoreTake(oxyRxMutex, pdMS_TO_TICKS(15));
  oxyRxBuffer = "";
  if (oxyRxMutex != NULL) xSemaphoreGive(oxyRxMutex);
}

bool isControlBleLine(const char *line, size_t len) {
  if (len >= 4 && (strncmp(line, "ACK:", 4) == 0 ||
                   strncmp(line, "ERR:", 4) == 0 ||
                   strncmp(line, "STM:", 4) == 0)) {
    return true;
  }
  if (len >= 3 && (strncmp(line, "L2:", 3) == 0 ||
                   strncmp(line, "HW:", 3) == 0)) {
    return true;
  }
  return false;
}

// Thread-safe: strips '\r'/'\n', appends single '\n', and pushes to control or CSV queue.
void enqueueBleLine(const char *raw, size_t rawLen) {
  if (!deviceConnected || raw == NULL || rawLen == 0) return;

  size_t trimmedLen = rawLen;
  while (trimmedLen > 0 && (raw[trimmedLen - 1] == '\n' || raw[trimmedLen - 1] == '\r')) {
    trimmedLen--;
  }
  if (trimmedLen == 0) return;

  if (trimmedLen > (BLE_LINE_MAX_LEN - 2)) {
    trimmedLen = BLE_LINE_MAX_LEN - 2;
  }

  BleTxItem item;
  memcpy(item.data, raw, trimmedLen);
  item.data[trimmedLen] = '\n';
  item.data[trimmedLen + 1] = '\0';
  item.len = (uint8_t)(trimmedLen + 1);

  if (isControlBleLine(item.data, item.len)) {
    if (bleCtrlQueue != NULL && xQueueSend(bleCtrlQueue, &item, 0) != pdTRUE) {
      BleTxItem dropped;
      xQueueReceive(bleCtrlQueue, &dropped, 0);
      xQueueSend(bleCtrlQueue, &item, 0);
    }
  } else {
    if (bleCsvQueue != NULL && xQueueSend(bleCsvQueue, &item, 0) != pdTRUE) {
      BleTxItem dropped;
      xQueueReceive(bleCsvQueue, &dropped, 0);
      xQueueSend(bleCsvQueue, &item, 0);
    }
  }
}

void flushUartLine() {
  if (uartLineLen > 0) {
    enqueueBleLine(uartLineBuf, uartLineLen);
    uartLineLen = 0;
  }
}

void drainBleQueues() {
  BleTxItem dummy;
  if (bleCtrlQueue != NULL) {
    while (xQueueReceive(bleCtrlQueue, &dummy, 0) == pdTRUE) {}
  }
  if (bleCsvQueue != NULL) {
    while (xQueueReceive(bleCsvQueue, &dummy, 0) == pdTRUE) {}
  }
  hasActiveBleItem = false;
  activeBleOffset = 0;
  activeBleRetries = 0;
  uartLineLen = 0;
}

size_t getBleMaxPayloadChunk() {
  uint16_t effMtu = negotiatedMtu;
  if (pServer != NULL && deviceConnected) {
    uint16_t liveMtu = pServer->getPeerMTU(activeConnId);
    if (liveMtu >= 23 && liveMtu > effMtu) {
      effMtu = liveMtu;
      negotiatedMtu = liveMtu;
    }
  }
  if (effMtu < 23) effMtu = 23;
  size_t maxPayload = (size_t)(effMtu - 3);
  if (maxPayload < 20) maxPayload = 20;
  if (maxPayload > BLE_LINE_MAX_LEN) maxPayload = BLE_LINE_MAX_LEN;
  return maxPayload;
}

void serviceBleTx() {
  if (resetBleSession) {
    resetBleSession = false;
    drainBleQueues();
  }

  if (!deviceConnected || pTxCharacteristic == NULL) {
    if (hasActiveBleItem) {
      drainBleQueues();
    }
    return;
  }

  unsigned long now = millis();
  if ((long)(now - nextBleSendMs) < 0) return;

  if (!hasActiveBleItem) {
    if (bleCtrlQueue != NULL && xQueueReceive(bleCtrlQueue, &activeBleItem, 0) == pdTRUE) {
      hasActiveBleItem = true;
    } else if (bleCsvQueue != NULL && xQueueReceive(bleCsvQueue, &activeBleItem, 0) == pdTRUE) {
      hasActiveBleItem = true;
    } else {
      return;
    }
    activeBleOffset = 0;
    activeBleRetries = 0;
  }

  size_t maxChunk = getBleMaxPayloadChunk();
  size_t remaining = (size_t)activeBleItem.len - activeBleOffset;
  size_t n = (remaining > maxChunk) ? maxChunk : remaining;

  txOutcome = TX_OK;
  pTxCharacteristic->setValue((uint8_t *)(activeBleItem.data + activeBleOffset), n);
  pTxCharacteristic->notify();

  if (txOutcome == TX_OK) {
    activeBleOffset += n;
    activeBleRetries = 0;
    if (activeBleOffset >= (size_t)activeBleItem.len) {
      hasActiveBleItem = false;
      activeBleOffset = 0;
    }
    nextBleSendMs = now + BLE_NOTIFY_GAP_MS;
  } else if (txOutcome == TX_NO_SUBSCRIBER) {
    activeBleRetries++;
    if (!isControlBleLine(activeBleItem.data, activeBleItem.len) ||
        activeBleRetries >= BLE_MAX_NOSUB_RETRY) {
      hasActiveBleItem = false;
      activeBleOffset = 0;
      activeBleRetries = 0;
    }
    nextBleSendMs = now + BLE_RETRY_NOSUB_MS;
  } else {
    // Congestion or GATT TX failure: retry exact chunk instead of dropping mid-line
    activeBleRetries++;
    if (activeBleRetries >= BLE_MAX_CONGEST_RETRY) {
      hasActiveBleItem = false;
      activeBleOffset = 0;
      activeBleRetries = 0;
    }
    nextBleSendMs = now + BLE_RETRY_CONGEST_MS;
  }
}

bool extractJsonNumber(const String &json, const char *key, double &outVal) {
  String pattern = String("\"") + key + "\"";
  int keyIdx = json.indexOf(pattern);
  if (keyIdx < 0) return false;

  int colonIdx = json.indexOf(':', keyIdx + pattern.length());
  if (colonIdx < 0) return false;

  int start = colonIdx + 1;
  while (start < (int)json.length() && (json[start] == ' ' || json[start] == '\t')) {
    start++;
  }
  int end = start;
  while (end < (int)json.length() &&
         (isDigit(json[end]) || json[end] == '-' || json[end] == '+' || json[end] == '.' || json[end] == 'e' || json[end] == 'E')) {
    end++;
  }
  if (end <= start) return false;
  outVal = json.substring(start, end).toDouble();
  return true;
}

bool parseCsvOxy(const String &msg, OxyPacket &out) {
  if (!msg.startsWith("OXY,")) return false;

  double values[8] = {0};
  int fieldIdx = 0;
  int start = 4; // after "OXY,"

  while (fieldIdx < 8 && start <= (int)msg.length()) {
    int commaIdx = msg.indexOf(',', start);
    String token;
    if (commaIdx < 0) {
      token = msg.substring(start);
      start = msg.length() + 1;
    } else {
      token = msg.substring(start, commaIdx);
      start = commaIdx + 1;
    }
    token.trim();
    values[fieldIdx++] = token.toDouble();
  }

  if (fieldIdx < 2) return false;

  out.x = values[0];
  out.y = values[1];
  out.distance = (fieldIdx > 2) ? values[2] : sqrt(out.x * out.x + out.y * out.y);
  if (fieldIdx > 3) {
    out.bearing = values[3];
  } else {
    double brg = atan2(out.x, out.y) * RAD_TO_DEG_D;
    if (brg < 0.0) brg += 360.0;
    out.bearing = brg;
  }
  out.lat1 = (fieldIdx > 4) ? values[4] : 0.0;
  out.lng1 = (fieldIdx > 5) ? values[5] : 0.0;
  out.lat2 = (fieldIdx > 6) ? values[6] : 0.0;
  out.lng2 = (fieldIdx > 7) ? values[7] : 0.0;
  out.valid = true;
  return true;
}

bool parseJsonOxy(const String &msg, OxyPacket &out) {
  if (!msg.startsWith("{") || !msg.endsWith("}")) return false;

  bool hasX = extractJsonNumber(msg, "x", out.x);
  bool hasY = extractJsonNumber(msg, "y", out.y);
  if (!hasX || !hasY) return false;

  if (!extractJsonNumber(msg, "d", out.distance)) {
    out.distance = sqrt(out.x * out.x + out.y * out.y);
  }
  if (!extractJsonNumber(msg, "brg", out.bearing)) {
    double brg = atan2(out.x, out.y) * RAD_TO_DEG_D;
    if (brg < 0.0) brg += 360.0;
    out.bearing = brg;
  }

  extractJsonNumber(msg, "lat1", out.lat1);
  extractJsonNumber(msg, "lng1", out.lng1);
  extractJsonNumber(msg, "lat2", out.lat2);
  extractJsonNumber(msg, "lng2", out.lng2);
  out.valid = true;
  return true;
}

void processOxyLine(String msg) {
  msg.trim();
  if (msg.length() == 0) return;

  OxyPacket pkt = {0, 0, 0, 0, 0, 0, 0, 0, false};
  if (!parseCsvOxy(msg, pkt) && !parseJsonOxy(msg, pkt)) {
    Serial.print("[BLE WARN] Unknown payload: ");
    Serial.println(msg);
    const char *err = "ERR:INVALID_PAYLOAD\n";
    enqueueBleLine(err, strlen(err));
    return;
  }

  // Forward compact Oxy frame to STM32 via Serial1: OXY,x,y,dist,brg\n
  char stmFrame[96];
  int frameLen = snprintf(
    stmFrame, sizeof(stmFrame),
    "OXY,%.3f,%.3f,%.3f,%.2f\n",
    pkt.x, pkt.y, pkt.distance, pkt.bearing
  );
  if (frameLen > 0) {
    if (frameLen >= (int)sizeof(stmFrame)) frameLen = sizeof(stmFrame) - 1;
    sendToStm32(stmFrame, (size_t)frameLen);
    Serial.print("[OXY -> STM32] ");
    Serial.print(stmFrame);
  }

  // Enqueue ACK notification for loopTask BLE TX pacer (never call notify() inside onWrite)
  char ackBuf[BLE_LINE_MAX_LEN];
  int ackLen = snprintf(
    ackBuf, sizeof(ackBuf),
    "ACK:OXY,%.3f,%.3f,%.3f,%.2f\n",
    pkt.x, pkt.y, pkt.distance, pkt.bearing
  );
  if (ackLen > 0) {
    if (ackLen >= (int)sizeof(ackBuf)) ackLen = sizeof(ackBuf) - 1;
    enqueueBleLine(ackBuf, (size_t)ackLen);
  }
}

class TxCharCallbacks : public BLECharacteristicCallbacks {
    void onStatus(BLECharacteristic *pCharacteristic, Status s, uint32_t code) override {
      (void)pCharacteristic;
      (void)code;
      if (s == BLECharacteristicCallbacks::Status::ERROR_GATT) {
        txOutcome = TX_RETRY_CONGESTED;
      } else if (s == BLECharacteristicCallbacks::Status::ERROR_NO_SUBSCRIBER ||
                 s == BLECharacteristicCallbacks::Status::ERROR_NOTIFY_DISABLED ||
                 s == BLECharacteristicCallbacks::Status::ERROR_NO_CLIENT) {
        txOutcome = TX_NO_SUBSCRIBER;
      } else if (s == BLECharacteristicCallbacks::Status::SUCCESS_NOTIFY) {
        txOutcome = TX_OK;
      }
    }
};

// Callback for connection status and MTU updates
class MyServerCallbacks: public BLEServerCallbacks {
#if defined(CONFIG_NIMBLE_ENABLED)
    void onConnect(BLEServer* srv, ble_gap_conn_desc *desc) override {
      deviceConnected = true;
      activeConnId = desc->conn_handle;
      uint16_t mtu = srv->getPeerMTU(activeConnId);
      negotiatedMtu = (mtu >= 23) ? mtu : 23;
      clearOxyRxBuffer();
      resetBleSession = true;
      Serial.print("Phone Connected via Bluefruit / Geo2Oxy! MTU=");
      Serial.println(negotiatedMtu);
      srv->requestConnParams(activeConnId, 0x06, 0x0C, 0, 400);
    }
    void onMtuChanged(BLEServer* srv, ble_gap_conn_desc *desc, uint16_t mtu) override {
      (void)srv;
      (void)desc;
      negotiatedMtu = (mtu >= 23) ? mtu : 23;
      Serial.print("BLE MTU negotiated: ");
      Serial.println(negotiatedMtu);
    }
#elif defined(CONFIG_BLUEDROID_ENABLED)
    void onConnect(BLEServer* srv, esp_ble_gatts_cb_param_t *param) override {
      deviceConnected = true;
      activeConnId = param->connect.conn_id;
      uint16_t mtu = srv->getPeerMTU(activeConnId);
      negotiatedMtu = (mtu >= 23) ? mtu : 23;
      clearOxyRxBuffer();
      resetBleSession = true;
      Serial.print("Phone Connected via Bluefruit / Geo2Oxy! MTU=");
      Serial.println(negotiatedMtu);
      srv->requestConnParams(param->connect.remote_bda, 0x06, 0x0C, 0, 400);
    }
    void onMtuChanged(BLEServer* srv, esp_ble_gatts_cb_param_t *param) override {
      (void)srv;
      negotiatedMtu = (param->mtu.mtu >= 23) ? param->mtu.mtu : 23;
      Serial.print("BLE MTU negotiated: ");
      Serial.println(negotiatedMtu);
    }
#endif
    void onDisconnect(BLEServer* srv) override {
      (void)srv;
      deviceConnected = false;
      negotiatedMtu = 23;
      clearOxyRxBuffer();
      resetBleSession = true;
      Serial.println("Phone Disconnected!");

      // Safety feature: Send 'Stop' to STM32 if Bluetooth drops
      sendToStm32("S", 1);
    }
};

// Callback for parsing both Bluefruit Control Pad (!B...) and Oxy coordinates
class MyCallbacks: public BLECharacteristicCallbacks {
    void onWrite(BLECharacteristic *pCharacteristic) override {
      String rxValue = pCharacteristic->getValue();
      if (rxValue.length() == 0) return;

      // 1) Bluefruit Control Pad packets always start with "!B" and are at least 4 bytes long
      if (rxValue.length() >= 4 && rxValue[0] == '!' && rxValue[1] == 'B') {
        clearOxyRxBuffer();
        char button = rxValue[2];  // Which button was pressed?
        char action = rxValue[3];  // 1 = Pressed, 0 = Released

        if (button == 'A' || button == '1') {
          if (action == '1') {
            char command = 'A';
            Serial.println("Translated Command: A (AUTO)");
            sendToStm32(&command, 1);
          }
          // Latched Auto mode: releasing button does not force Stop
          return;
        }

        char command = 'S'; // Default to Stop

        if (action == '1') {
          switch (button) {
            case '5': command = 'F'; break; // Up Arrow -> Forward
            case '6': command = 'B'; break; // Down Arrow -> Backward
            case '7': command = 'L'; break; // Left Arrow -> Left
            case '8': command = 'R'; break; // Right Arrow -> Right
            case '2': command = '2'; break; // Action Button 2
          }
        } else if (action == '0') {
          command = 'S'; // Send Stop signal
        }

        Serial.print("Translated Command: ");
        Serial.println(command);

        sendToStm32(&command, 1);
        return;
      }

      // Optional single-byte uppercase RC/Auto command when not receiving an Oxy line
      if (rxValue.length() == 1) {
        char c = rxValue[0];
        if (c == 'A' || c == 'S' || c == 'F' || c == 'B' || c == 'L' || c == 'R') {
          bool oxyEmpty = true;
          if (oxyRxMutex != NULL) xSemaphoreTake(oxyRxMutex, pdMS_TO_TICKS(15));
          oxyEmpty = (oxyRxBuffer.length() == 0);
          if (oxyRxMutex != NULL) xSemaphoreGive(oxyRxMutex);
          if (oxyEmpty) {
            Serial.print("Direct Command: ");
            Serial.println(c);
            sendToStm32(&c, 1);
            return;
          }
        }
      }

      // 2) Geotag-to-Oxy CSV or JSON payload (supports chunked BLE writes)
      String readyLines[4];
      int readyCount = 0;

      if (oxyRxMutex != NULL) xSemaphoreTake(oxyRxMutex, pdMS_TO_TICKS(15));
      lastOxyRxMs = millis();
      oxyRxBuffer += rxValue;

      if (oxyRxBuffer.length() > 1024) {
        oxyRxBuffer = "";
      } else {
        int nlIdx;
        while (readyCount < 4 && (nlIdx = oxyRxBuffer.indexOf('\n')) >= 0) {
          readyLines[readyCount++] = oxyRxBuffer.substring(0, nlIdx);
          oxyRxBuffer = oxyRxBuffer.substring(nlIdx + 1);
        }

        if (readyCount == 0) {
          String trimmed = oxyRxBuffer;
          trimmed.trim();
          if (trimmed.startsWith("{") && trimmed.endsWith("}")) {
            oxyRxBuffer = "";
            readyLines[readyCount++] = trimmed;
          }
        }
      }
      if (oxyRxMutex != NULL) xSemaphoreGive(oxyRxMutex);

      for (int i = 0; i < readyCount; i++) {
        processOxyLine(readyLines[i]);
      }
    }
};

void setup() {
  // Start UART0 / USB Serial for computer debugging & STM32 telemetry output
  Serial.begin(115200);

  bleCtrlQueue = xQueueCreate(BLE_CTRL_QUEUE_LEN, sizeof(BleTxItem));
  bleCsvQueue = xQueueCreate(BLE_CSV_QUEUE_LEN, sizeof(BleTxItem));
  serial1TxMutex = xSemaphoreCreateMutex();
  oxyRxMutex = xSemaphoreCreateMutex();

  // Keep TX pin cleanly idle-HIGH before UART1 attaches to prevent boot glitch on STM32 RX
  digitalWrite(ESP_TX_PIN, HIGH);
  pinMode(ESP_TX_PIN, OUTPUT);
  pinMode(ESP_RX_PIN, INPUT_PULLUP);

  // Start Hardware Serial1 to talk to the STM32 (20000 baud)
  Serial1.setRxBufferSize(1024);
  Serial1.begin(UART_BAUD, SERIAL_8N1, ESP_RX_PIN, ESP_TX_PIN);
  while (Serial1.available() > 0) {
    Serial1.read();
  }
  bootReadyMs = millis();

  // Initialize BLE
  BLEDevice::init("ESP32-RC-Receiver");
  BLEDevice::setMTU(256);

  pServer = BLEDevice::createServer();
  pServer->setCallbacks(new MyServerCallbacks());
  BLEService *pService = pServer->createService(SERVICE_UUID);

  // RX Characteristic (Phone -> ESP32): supports both Write & Write Without Response
  BLECharacteristic *pRxCharacteristic = pService->createCharacteristic(
    CHARACTERISTIC_UUID_RX,
    BLECharacteristic::PROPERTY_WRITE |
    BLECharacteristic::PROPERTY_WRITE_NR
  );
  pRxCharacteristic->setCallbacks(new MyCallbacks());

  // TX Characteristic (ESP32 -> Phone): carries STM32 telemetry + Oxy ACKs
  pTxCharacteristic = pService->createCharacteristic(
    CHARACTERISTIC_UUID_TX,
    BLECharacteristic::PROPERTY_NOTIFY
  );
#if !defined(CONFIG_NIMBLE_ENABLED)
  pTxCharacteristic->addDescriptor(new BLE2902());
#endif
  pTxCharacteristic->setCallbacks(new TxCharCallbacks());

  // Start Service & Advertising (include SERVICE_UUID for Web Bluetooth & Flutter filters)
  pService->start();
  BLEAdvertising *pAdvertising = pServer->getAdvertising();
  pAdvertising->addServiceUUID(SERVICE_UUID);
  pAdvertising->setScanResponse(true);
  pAdvertising->start();
  Serial.println("Waiting for Bluefruit / Geo2Oxy BLE connection...");
}

void loop() {
  // 1) Non-blocking Serial1 RX -> line-framed queue (never delayed by BLE TX)
  bool didWork = false;
  while (Serial1.available() > 0) {
    didWork = true;
    int c = Serial1.read();
    if (c < 0) break;
    uint8_t ch = (uint8_t)c;
    Serial.write(ch);

    if (ch == '\r') {
      continue;
    }
    if (ch == '\n') {
      flushUartLine();
    } else {
      uartLineBuf[uartLineLen++] = (char)ch;
      if (uartLineLen >= (BLE_LINE_MAX_LEN - 2)) {
        flushUartLine();
      }
    }
  }

  // 2) Fallback flush if an Oxy CSV line arrived without trailing '\n'
  String pendingOxy = "";
  if (oxyRxMutex != NULL) xSemaphoreTake(oxyRxMutex, pdMS_TO_TICKS(5));
  if (oxyRxBuffer.length() > 0 && (millis() - lastOxyRxMs) > 150) {
    pendingOxy = oxyRxBuffer;
    oxyRxBuffer = "";
  }
  if (oxyRxMutex != NULL) xSemaphoreGive(oxyRxMutex);
  if (pendingOxy.length() > 0) {
    didWork = true;
    processOxyLine(pendingOxy);
  }

  // 3) Paced single-writer BLE notification transmitter (1 line / chunk per slot)
  serviceBleTx();

  // One-shot safety stop ~1.5s after boot once STM32 completes sensor init
  if (!bootStopSent && (millis() - bootReadyMs) >= 1500UL) {
    bootStopSent = true;
    if (!deviceConnected) {
      sendToStm32("S", 1);
    }
  }

  // 4) Handle disconnection & restart advertising
  bool connectedNow = deviceConnected;
  if (!connectedNow && oldDeviceConnected) {
    delay(500);
    pServer->startAdvertising();
    oldDeviceConnected = connectedNow;
  }
  if (connectedNow && !oldDeviceConnected) {
    oldDeviceConnected = connectedNow;
  }

  if (!didWork) {
    delay(1);
  }
}
