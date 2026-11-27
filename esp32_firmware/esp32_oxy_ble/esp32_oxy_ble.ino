#include <Arduino.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>
#include <math.h>

// Define the pins connecting to the STM32
#define ESP_TX_PIN 41 // Connects to STM32 PA1 (RX)
#define ESP_RX_PIN 42 // Connects to STM32 PA0 (TX)
#define UART_BAUD 20000

BLEServer *pServer = NULL;
BLECharacteristic *pTxCharacteristic = NULL;
bool deviceConnected = false;
bool oldDeviceConnected = false;

// Standard Nordic UART Service UUIDs
#define SERVICE_UUID           "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
#define CHARACTERISTIC_UUID_RX "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"
#define CHARACTERISTIC_UUID_TX "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"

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

void notifyPhone(const char *msg, size_t len) {
  if (!deviceConnected || pTxCharacteristic == NULL || len == 0) return;
  // Send in 20-byte chunks so both Web Bluetooth and Flutter receive cleanly at any MTU
  const size_t chunkSize = 20;
  for (size_t offset = 0; offset < len; offset += chunkSize) {
    size_t n = (offset + chunkSize < len) ? chunkSize : (len - offset);
    pTxCharacteristic->setValue((uint8_t *)(msg + offset), n);
    pTxCharacteristic->notify();
    if (offset + n < len) delay(5);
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
    notifyPhone(err, strlen(err));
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
    Serial1.print(stmFrame);
    Serial.print("[OXY -> STM32] ");
    Serial.print(stmFrame);
  }

  // Send ACK notification back to Phone over Nordic UART TX
  char ackBuf[112];
  int ackLen = snprintf(
    ackBuf, sizeof(ackBuf),
    "ACK:OXY,%.3f,%.3f,%.3f,%.2f\n",
    pkt.x, pkt.y, pkt.distance, pkt.bearing
  );
  if (ackLen > 0) {
    notifyPhone(ackBuf, (size_t)ackLen);
  }
}

// Callback for connection status
class MyServerCallbacks: public BLEServerCallbacks {
    void onConnect(BLEServer* pServer) {
      deviceConnected = true;
      oxyRxBuffer = "";
      Serial.println("Phone Connected via Bluefruit / Geo2Oxy!");
      pServer->updateConnParams(pServer->getConnId(), 0x06, 0x0C, 0, 400);
    }
    void onDisconnect(BLEServer* pServer) {
      deviceConnected = false;
      oxyRxBuffer = "";
      Serial.println("Phone Disconnected!");

      // Safety feature: Send 'Stop' to STM32 if Bluetooth drops
      Serial1.print('S');
    }
};

// Callback for parsing both Bluefruit Control Pad (!B...) and Oxy coordinates
class MyCallbacks: public BLECharacteristicCallbacks {
    void onWrite(BLECharacteristic *pCharacteristic) {
      String rxValue = pCharacteristic->getValue();
      if (rxValue.length() == 0) return;

      // 1) Bluefruit Control Pad packets always start with "!B" and are at least 4 bytes long
      if (rxValue.length() >= 4 && rxValue[0] == '!' && rxValue[1] == 'B') {
        oxyRxBuffer = "";
        char button = rxValue[2];  // Which button was pressed?
        char action = rxValue[3];  // 1 = Pressed, 0 = Released

        char command = 'S'; // Default to Stop

        if (action == '1') {
          switch (button) {
            case '5': command = 'F'; break; // Up Arrow -> Forward
            case '6': command = 'B'; break; // Down Arrow -> Backward
            case '7': command = 'L'; break; // Left Arrow -> Left
            case '8': command = 'R'; break; // Right Arrow -> Right
            case '1': command = '1'; break; // Action Button 1
            case '2': command = '2'; break; // Action Button 2
          }
        } else if (action == '0') {
          command = 'S'; // Send Stop signal
        }

        Serial.print("Translated Command: ");
        Serial.println(command);

        Serial1.print(command);
        return;
      }

      // 2) Geotag-to-Oxy CSV or JSON payload (supports chunked BLE writes)
      lastOxyRxMs = millis();
      oxyRxBuffer += rxValue;

      if (oxyRxBuffer.length() > 1024) {
        oxyRxBuffer = "";
        return;
      }

      int nlIdx;
      while ((nlIdx = oxyRxBuffer.indexOf('\n')) >= 0) {
        String line = oxyRxBuffer.substring(0, nlIdx);
        oxyRxBuffer = oxyRxBuffer.substring(nlIdx + 1);
        processOxyLine(line);
      }

      String trimmed = oxyRxBuffer;
      trimmed.trim();
      if (trimmed.startsWith("{") && trimmed.endsWith("}")) {
        oxyRxBuffer = "";
        processOxyLine(trimmed);
      }
    }
};

void setup() {
  // Start UART0 / USB Serial for computer debugging & STM32 telemetry output
  Serial.begin(115200);

  // Start Hardware Serial1 to talk to the STM32 (20000 baud)
  Serial1.setRxBufferSize(1024);
  Serial1.begin(UART_BAUD, SERIAL_8N1, ESP_RX_PIN, ESP_TX_PIN);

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
  pTxCharacteristic->addDescriptor(new BLE2902());

  // Start Service & Advertising (include SERVICE_UUID for Web Bluetooth & Flutter filters)
  pService->start();
  BLEAdvertising *pAdvertising = pServer->getAdvertising();
  pAdvertising->addServiceUUID(SERVICE_UUID);
  pAdvertising->setScanResponse(true);
  pAdvertising->start();
  Serial.println("Waiting for Bluefruit / Geo2Oxy BLE connection...");
}

void loop() {
  // Forward incoming STM32 UART TX (Serial1 RX) data to USB Serial AND BLE Phone
  uint8_t uart_buf[128];
  while (Serial1.available() > 0) {
    int avail = Serial1.available();
    size_t to_read = (avail > (int)sizeof(uart_buf)) ? sizeof(uart_buf) : (size_t)avail;
    size_t n = Serial1.readBytes(uart_buf, to_read);
    if (n > 0) {
      Serial.write(uart_buf, n);
      notifyPhone((const char *)uart_buf, n);
    }
  }

  // Fallback flush if an Oxy CSV line arrived without trailing '\n'
  if (oxyRxBuffer.length() > 0 && (millis() - lastOxyRxMs) > 150) {
    String pending = oxyRxBuffer;
    oxyRxBuffer = "";
    processOxyLine(pending);
  }

  // Handle disconnection & restart advertising
  if (!deviceConnected && oldDeviceConnected) {
    delay(500);
    pServer->startAdvertising();
    oldDeviceConnected = deviceConnected;
  }
  if (deviceConnected && !oldDeviceConnected) {
    oldDeviceConnected = deviceConnected;
  }
  delay(1);
}
