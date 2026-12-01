#pragma once

#include <ArduinoJson.h>
#include <math.h>
#include <stdlib.h>
#include <TFT_eSPI.h>
#include "base64_chunk.h"
#include "img/ui_labels_zh.h"

namespace PortfolioScreen {

enum class State { unlinked, empty, waiting, live, snapshot, stale };

constexpr int nameWidth = 64, nameHeight = 16;

struct Row {
  char code[17], market[3], pnl[24], pct[24], dailyPnl[24];
  uint8_t nameBits[nameWidth * nameHeight / 8];
  bool hasName;
  int dir, dailyDir;
};

struct Page {
  State state;
  char currency[4], pnl[24], pct[24], value[24], cost[24], dailyPnl[24], dailyPct[24];
  int dir, dailyDir, number, pages, count;
  Row rows[2];
};

static Page current{}, drawn{};
static bool invalidated = true;
static bool dataChanged = false;
static unsigned long lastPacketMs = 0, changedMs = 0, dailyChangedMs = 0;
static int lastPulse = -1, lastFlash = -1, lastDailyFlash = -1;

inline void invalidate() { invalidated = true; }

template <size_t N>
inline bool readText(JsonVariantConst field, char (&out)[N]) {
  const char *text = field.as<const char *>();
  if (!text || strlen(text) >= N) return false;
  strcpy(out, text);
  return true;
}

// Receive at most two preformatted positions. A malformed or truncated packet
// leaves the last complete frame in place on both WiFi and USB.
inline bool ingest(const char *json, unsigned long now) {
  JsonDocument doc;
  if (deserializeJson(doc, json)) return false;
  Page next{};
  const char *state = doc["state"] | "";
  if (!strcmp(state, "empty")) next.state = State::empty;
  else if (!strcmp(state, "waiting")) next.state = State::waiting;
  else if (!strcmp(state, "live")) next.state = State::live;
  else if (!strcmp(state, "snapshot")) next.state = State::snapshot;
  else if (!strcmp(state, "stale")) next.state = State::stale;
  else return false;
  JsonArrayConst rows = doc["rows"].as<JsonArrayConst>();
  next.number = doc["page"] | 0;
  next.pages = doc["pages"] | 0;
  next.dir = doc["dir"] | 0;
  if (!rows || rows.size() > 2 || next.number < 1 || next.pages < next.number ||
      !readText(doc["currency"], next.currency) || !readText(doc["pnl"], next.pnl) ||
      !readText(doc["pct"], next.pct) || !readText(doc["value"], next.value) ||
      !readText(doc["cost"], next.cost)) return false;
  if (!readText(doc["dailyPnl"], next.dailyPnl)) strcpy(next.dailyPnl, "--");
  if (!readText(doc["dailyPct"], next.dailyPct)) strcpy(next.dailyPct, "--");
  next.dailyDir = strcmp(next.dailyPnl, "--") ? (doc["dailyDir"] | 0) : 0;
  for (JsonObjectConst obj : rows) {
    Row &row = next.rows[next.count++];
    if (!readText(obj["code"], row.code) || !readText(obj["pnl"], row.pnl) ||
        !readText(obj["pct"], row.pct)) return false;
    if (!readText(obj["dailyPnl"], row.dailyPnl)) strcpy(row.dailyPnl, "--");
    row.dailyDir = strcmp(row.dailyPnl, "--") ? (obj["dailyDir"] | 0) : 0;
    readText(obj["market"], row.market);  // Optional on older bridges.
    const char *bitmap = obj["nameBitmap"] | "";
    size_t decoded = 0;
    const size_t encodedSize = (sizeof(row.nameBits) + 2) / 3 * 4;
    row.hasName = strlen(bitmap) == encodedSize &&
                  decodeBase64Chunk(bitmap, encodedSize, row.nameBits, sizeof(row.nameBits), decoded) &&
                  decoded == sizeof(row.nameBits);
    row.dir = obj["dir"] | 0;
  }
  if (current.state == State::live && next.state == State::live &&
      !strcmp(current.currency, next.currency) && strcmp(current.pnl, next.pnl)) {
    changedMs = now;
  }
  if (current.state == State::live && next.state == State::live &&
      !strcmp(current.currency, next.currency) && strcmp(current.dailyPnl, next.dailyPnl)) {
    dailyChangedMs = now;
  }
  if (memcmp(&current, &next, sizeof(Page))) {
    current = next;
    dataChanged = true;
  }
  lastPacketMs = now;
  return true;
}

// Same black canvas as the watchlist, with the salary clock's gold for currency.
// PortfolioScene uses these RGB565 values for its Mac preview.
constexpr uint16_t bg = TFT_BLACK, ink = TFT_WHITE, muted = 0xDEFB, rule = 0x6B4D;
constexpr uint16_t gold = 0xFE69, amber = 0xFCC0, rise = 0xFA06, fall = 0x0746;

inline uint16_t tone(int sign) { return sign > 0 ? rise : sign < 0 ? fall : ink; }

inline void text(const char *s, int x, int y, int width, uint16_t fg, uint16_t backing,
                 bool right = false, int font = 2) {
  tft.setTextSize(1);
  if (tft.textWidth(s, font) > width) font = font == 4 ? 2 : 1;
  if (tft.textWidth(s, font) > width) font = 1;
  tft.setTextColor(fg, backing);
  tft.setTextDatum(right ? TR_DATUM : TL_DATUM);
  if (tft.textWidth(s, font) <= width) {
    tft.drawString(s, x, y, font);
  } else {
    char fitted[24];
    snprintf(fitted, sizeof(fitted), "%s", s);
    char *end = nullptr;
    const double number = strtod(s, &end);
    if (end != s && isfinite(number) && (!*end ||
        (end[1] == '\0' && strchr("KMBT%", *end)))) {
      // Preserve sign and unit when compacting a large numeric amount.
      // Three significant digits fit even when the exponent is large.
      for (int precision = 2; precision >= 0; --precision) {
        const char *format = *s == '+' ? "%+.*e%s" : "%.*e%s";
        snprintf(fitted, sizeof(fitted), format, precision, number, end);
        if (tft.textWidth(fitted, font) <= width) break;
      }
    }
    if (tft.textWidth(fitted, font) <= width) tft.drawString(fitted, x, y, font);
    else {
      // For non-numeric text use the established bounded rendering.
      size_t length = strlen(fitted);
      while (length && tft.textWidth(fitted, font) > width) fitted[--length] = '\0';
      tft.drawString(fitted, x, y, font);
    }
  }
  tft.setTextDatum(TL_DATUM);
}

// Amount and rate share a bounded column, with font fallback for large values.
inline void paintSummary(const char *amount, const char *rate, int dir, int x) {
  tft.fillRect(x, 57, 98, 55, bg);
  text(amount, x, 59, 98, tone(dir), bg, false, 4);
  text(rate, x, 91, 98, tone(dir), bg);
}

inline void logo(int x, int y, int scale, uint16_t color) {
  for (int i = 0; i < 3; ++i) {
    int h = (5 + 3 * i) * scale;
    tft.fillRect(x + i * 4 * scale, y - h, 2 * scale, h, color);
  }
}

inline bool hasAccount(State state) { return state != State::empty && state != State::unlinked; }

inline void paintBase(State state) {
  tft.fillScreen(bg);
  logo(13, 25, 1, gold);
  tft.drawBitmap(35, 9, pf_title, PF_TITLE_W, PF_TITLE_H, ink);
  tft.drawFastHLine(12, 33, 216, rule);
  if (!hasAccount(state)) {
    tft.fillRoundRect(99, 70, 42, 34, 7, gold);
    logo(108, 98, 2, bg);
    if (state == State::unlinked) {
      tft.drawBitmap((240-PF_LINK_W)/2, 124, pf_link, PF_LINK_W, PF_LINK_H, ink);
    } else {
      tft.drawBitmap((240-PF_EMPTY_W)/2, 117, pf_empty, PF_EMPTY_W, PF_EMPTY_H, ink);
      tft.drawBitmap((240-PF_HINT_W)/2, 157, pf_hint, PF_HINT_W, PF_HINT_H, muted);
    }
    return;
  }
  tft.drawFastHLine(12, 118, 216, rule);
  tft.drawBitmap(18, 42, pf_daily, PF_DAILY_W, PF_DAILY_H, muted);
  tft.drawBitmap(132, 42, pf_pnl, PF_PNL_W, PF_PNL_H, muted);
  tft.drawFastVLine(120, 42, 65, rule);
  tft.drawBitmap(12, 125, pf_value, PF_VALUE_W, PF_VALUE_H, muted);
  tft.drawBitmap(132, 125, pf_cost, PF_COST_W, PF_COST_H, muted);
  tft.drawFastVLine(120, 128, 26, rule);
  tft.drawFastHLine(12, 164, 216, rule);
  tft.drawBitmap(12, 169, pf_rows, PF_ROWS_W, PF_ROWS_H, muted);
  tft.drawBitmap(156-PF_TODAY_W, 169, pf_today, PF_TODAY_W, PF_TODAY_H, muted);
  tft.drawBitmap(228-PF_FLOAT_W, 169, pf_float, PF_FLOAT_W, PF_FLOAT_H, muted);
}

inline void paintStatus(State state, int pulse, bool labelChanged) {
  const uint8_t *bits = pf_setup;
  int width = PF_SETUP_W;
  uint16_t fg = muted;
  if (state == State::live) { bits = pf_live; width = PF_LIVE_W; fg = fall; }
  if (state == State::waiting) { bits = pf_wait; width = PF_WAIT_W; fg = gold; }
  if (state == State::stale) { bits = pf_stale; width = PF_STALE_W; fg = amber; }
  if (state == State::snapshot) { bits = pf_close; width = PF_CLOSE_W; }
  if (labelChanged) tft.fillRect(147, 9, 83, 20, bg);
  if (state == State::unlinked) return;
  const int x = 228 - width - 9;
  if (!labelChanged) tft.fillRect(x - 5, 14, 11, 11, bg);
  if (state == State::live && pulse > 0) tft.drawCircle(x, 19, 2 + pulse, fg);
  tft.fillCircle(x, 19, 2, fg);
  if (labelChanged) tft.drawBitmap(228-width, 12, bits, width, PF_LIVE_H, fg);
}

inline void draw(unsigned long now) {
  State status = current.state;
  if ((status == State::live || status == State::snapshot) && now - lastPacketMs > 10000UL)
    status = State::stale;
  const bool full = invalidated || hasAccount(drawn.state) != hasAccount(status) ||
                    (!hasAccount(status) && drawn.state != status);
  const int pulseCycle[] = {0, 1, 2, 1};
  int pulse = status == State::live ? pulseCycle[(now / 320) % 4] : 0;
  const unsigned long age = now - changedMs;
  const int flash = status == State::live && changedMs && age < 600 ? (age < 280 ? 2 : 1) : 0;
  const unsigned long dailyAge = now - dailyChangedMs;
  const int dailyFlash = status == State::live && dailyChangedMs && dailyAge < 600 ? (dailyAge < 280 ? 2 : 1) : 0;
  if (!full && !dataChanged && drawn.state == status && pulse == lastPulse && flash == lastFlash && dailyFlash == lastDailyFlash) return;
  if (full) paintBase(status);
  if (full || drawn.state != status || pulse != lastPulse) paintStatus(status, pulse, full || drawn.state != status);
  lastPulse = pulse;
  if (hasAccount(status)) {
    if (full || strcmp(current.currency, drawn.currency)) {
      tft.fillRoundRect(101, 9, 39, 17, 4, gold);
      text(current.currency, 106, 9, 32, bg, gold);
    }
    if (full || current.dailyDir != drawn.dailyDir ||
        strcmp(current.dailyPnl, drawn.dailyPnl) || strcmp(current.dailyPct, drawn.dailyPct)) {
      paintSummary(current.dailyPnl, current.dailyPct, current.dailyDir, 18);
    }
    if (full || current.dir != drawn.dir ||
        strcmp(current.pnl, drawn.pnl) || strcmp(current.pct, drawn.pct)) {
      paintSummary(current.pnl, current.pct, current.dir, 132);
    }
    if (full || strcmp(current.value, drawn.value)) {
      tft.fillRect(12, 141, 104, 19, bg);
      text(current.value, 12, 141, 104, ink, bg);
    }
    if (full || strcmp(current.cost, drawn.cost)) {
      tft.fillRect(132, 141, 98, 19, bg);
      text(current.cost, 132, 141, 98, ink, bg);
    }
    if (full || current.number != drawn.number || current.pages != drawn.pages) {
      tft.fillRect(38, 169, 53, 14, bg);
      if (current.pages > 1) {
        char number[24];
        snprintf(number, sizeof(number), "%d/%d", current.number, current.pages);
        text(number, 40, 172, 50, muted, bg, false, 1);
      }
    }
    for (int i = 0; (full || dataChanged) && i < 2; ++i) {
      const int y = 184 + 27 * i;
      if (i >= current.count) {
        if (i < drawn.count && !full) tft.fillRect(10, y, 220, 26, bg);
        continue;
      }
      const Row &row = current.rows[i];
      const Row &prior = drawn.rows[i];
      const bool newRow = full || i >= drawn.count;
      if (newRow || row.dir != prior.dir) tft.fillRect(12, y + 4, 3, 12, tone(row.dir));
      if (newRow || row.hasName != prior.hasName || strcmp(row.code, prior.code) ||
          strcmp(row.market, prior.market) || memcmp(row.nameBits, prior.nameBits, sizeof(row.nameBits))) {
        tft.fillRect(20, y, 66, 25, bg);
        if (row.hasName) tft.drawBitmap(20, y, row.nameBits, nameWidth, nameHeight, ink);
        else text(row.code, 20, y, 65, ink, bg);
        char detail[21];
        snprintf(detail, sizeof(detail), "%s%s%s", row.market, row.hasName && row.market[0] ? " " : "",
                 row.hasName ? row.code : "");
        text(detail, 20, y + 16, 65, muted, bg, false, 1);
      }
      if (newRow || row.dailyDir != prior.dailyDir || strcmp(row.dailyPnl, prior.dailyPnl)) {
        tft.fillRect(87, y + 2, 70, 17, bg);
        text(row.dailyPnl, 156, y + 2, 69, tone(row.dailyDir), bg, true);
      }
      if (newRow || row.dir != prior.dir || strcmp(row.pnl, prior.pnl) || strcmp(row.pct, prior.pct)) {
        tft.fillRect(160, y, 69, 26, bg);
        text(row.pnl, 228, y, 68, tone(row.dir), bg, true);
        text(row.pct, 228, y + 16, 68, tone(row.dir), bg, true, 1);
      }
    }
    if (full || flash != lastFlash || current.dir != drawn.dir) {
      tft.fillRect(125, 61, 2, 28, bg);
      if (flash) {
        int height = flash == 2 ? 28 : 12;
        tft.fillRect(125, 61 + (28 - height) / 2, 2, height, tone(current.dir));
      }
    }
    if (full || dailyFlash != lastDailyFlash || current.dailyDir != drawn.dailyDir) {
      tft.fillRect(13, 61, 2, 28, bg);
      if (dailyFlash) {
        int height = dailyFlash == 2 ? 28 : 12;
        tft.fillRect(13, 61 + (28 - height) / 2, 2, height, tone(current.dailyDir));
      }
    }
  }
  lastFlash = flash;
  lastDailyFlash = dailyFlash;
  if (full || dataChanged) drawn = current;
  drawn.state = status;
  invalidated = false;
  dataChanged = false;
}

inline void fillInfo(JsonObject info) {
  info["supported"] = true;
  const char *states[] = {"unlinked", "empty", "waiting", "live", "snapshot", "stale"};
  info["screen_state"] = states[static_cast<int>(drawn.state)];
  info["age_s"] = current.state == State::unlinked ? -1L : long((millis() - lastPacketMs) / 1000UL);
  info["rows"] = drawn.count;
  int named = 0;
  for (int i = 0; i < drawn.count; ++i) if (drawn.rows[i].hasName) ++named;
  info["named_rows"] = named;
  info["page"] = drawn.number;
}
}  // namespace PortfolioScreen
