#pragma once

#include <stddef.h>
#include <stdint.h>

inline int base64Value(char ch) {
  if (ch >= 'A' && ch <= 'Z') return ch - 'A';
  if (ch >= 'a' && ch <= 'z') return ch - 'a' + 26;
  if (ch >= '0' && ch <= '9') return ch - '0' + 52;
  if (ch == '+') return 62;
  if (ch == '/') return 63;
  return -1;
}

inline bool decodeBase64Chunk(const char *input, size_t length, uint8_t *output, size_t capacity,
                       size_t &outputLength) {
  outputLength = 0;
  if (length == 0 || length % 4 != 0) return false;
  for (size_t i = 0; i < length; i += 4) {
    int a = base64Value(input[i]);
    int b = base64Value(input[i + 1]);
    int c = input[i + 2] == '=' ? -2 : base64Value(input[i + 2]);
    int d = input[i + 3] == '=' ? -2 : base64Value(input[i + 3]);
    if (a < 0 || b < 0 || c == -1 || d == -1 || (c == -2 && d != -2) ||
        ((c == -2 || d == -2) && i + 4 != length)) {
      return false;
    }

    size_t bytes = c == -2 ? 1 : (d == -2 ? 2 : 3);
    if (outputLength + bytes > capacity) return false;
    uint32_t value = ((uint32_t)a << 18) | ((uint32_t)b << 12);
    if (c >= 0) value |= (uint32_t)c << 6;
    if (d >= 0) value |= (uint32_t)d;
    output[outputLength++] = (uint8_t)(value >> 16);
    if (bytes > 1) output[outputLength++] = (uint8_t)(value >> 8);
    if (bytes > 2) output[outputLength++] = (uint8_t)value;
  }
  return true;
}
