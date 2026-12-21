// neon_model.h (m2mpegd only): the few NEON intrinsics 3dom2_mpeg.cpp's M2MPEGD_FAST code uses, in plain C++, so
// that a PC build runs the same source as the ARM build and both can be checked on the emulator's MPEG dumps. Each function does what the
// ARM instruction is defined to do (Arm NEON Intrinsics Reference), lane by lane. Not for speed. The ARM build includes
// <arm_neon.h> instead and never sees this file.
#ifndef M2MPEGD_NEON_MODEL_H
#define M2MPEGD_NEON_MODEL_H

#include <cstdint>
#include <cstring>

struct uint8x8_t  { uint8_t v[8]; };
struct uint8x16_t { uint8_t v[16]; };
struct uint16x8_t { uint16_t v[8]; };
struct int16x4_t  { int16_t v[4]; };
struct int16x8_t  { int16_t v[8]; };
struct int32x4_t  { int32_t v[4]; };

// Loads and stores
inline uint8x8_t vld1_u8(const uint8_t *p) { uint8x8_t r; std::memcpy(r.v, p, 8); return r; }
inline uint8x16_t vld1q_u8(const uint8_t *p) { uint8x16_t r; std::memcpy(r.v, p, 16); return r; }
inline int32x4_t vld1q_s32(const int32_t *p) { int32x4_t r; std::memcpy(r.v, p, 16); return r; }
inline void vst1_u8(uint8_t *p, uint8x8_t a) { std::memcpy(p, a.v, 8); }
inline void vst1q_u8(uint8_t *p, uint8x16_t a) { std::memcpy(p, a.v, 16); }

// Halves
inline uint8x8_t vget_low_u8(uint8x16_t a) { uint8x8_t r; std::memcpy(r.v, a.v, 8); return r; }
inline uint8x8_t vget_high_u8(uint8x16_t a) { uint8x8_t r; std::memcpy(r.v, a.v + 8, 8); return r; }
inline uint8x16_t vcombine_u8(uint8x8_t lo, uint8x8_t hi) { uint8x16_t r; std::memcpy(r.v, lo.v, 8); std::memcpy(r.v + 8, hi.v, 8); return r; }
inline int16x8_t vcombine_s16(int16x4_t lo, int16x4_t hi) { int16x8_t r; std::memcpy(r.v, lo.v, 8); std::memcpy(r.v + 4, hi.v, 8); return r; }

// VRHADD: (a + b + 1) >> 1 without losing the carry
inline uint8x8_t vrhadd_u8(uint8x8_t a, uint8x8_t b) { uint8x8_t r; for (int i = 0; i < 8; ++i) r.v[i] = uint8_t((uint32_t(a.v[i]) + b.v[i] + 1) >> 1); return r; }
inline uint8x16_t vrhaddq_u8(uint8x16_t a, uint8x16_t b) { uint8x16_t r; for (int i = 0; i < 16; ++i) r.v[i] = uint8_t((uint32_t(a.v[i]) + b.v[i] + 1) >> 1); return r; }

// VADDL: widening add; VADD: modular add; VMOVL: zero extension
inline uint16x8_t vaddl_u8(uint8x8_t a, uint8x8_t b) { uint16x8_t r; for (int i = 0; i < 8; ++i) r.v[i] = uint16_t(uint32_t(a.v[i]) + b.v[i]); return r; }
inline uint16x8_t vaddq_u16(uint16x8_t a, uint16x8_t b) { uint16x8_t r; for (int i = 0; i < 8; ++i) r.v[i] = uint16_t(uint32_t(a.v[i]) + b.v[i]); return r; }
inline int16x8_t vaddq_s16(int16x8_t a, int16x8_t b) { int16x8_t r; for (int i = 0; i < 8; ++i) r.v[i] = int16_t(uint16_t(uint32_t(uint16_t(a.v[i])) + uint16_t(b.v[i]))); return r; }
inline uint16x8_t vmovl_u8(uint8x8_t a) { uint16x8_t r; for (int i = 0; i < 8; ++i) r.v[i] = a.v[i]; return r; }
inline int16x8_t vreinterpretq_s16_u16(uint16x8_t a) { int16x8_t r; std::memcpy(r.v, a.v, 16); return r; }

// VRSHRN #n: (a + (1 << (n - 1))) >> n computed without overflow, the low 8 bits kept
inline uint8x8_t vrshrn_n_u16(uint16x8_t a, int n) { uint8x8_t r; for (int i = 0; i < 8; ++i) r.v[i] = uint8_t((uint32_t(a.v[i]) + (1u << (n - 1))) >> n); return r; }

// VQMOVN: signed saturation to 16 bits; VQMOVUN: signed 16 bits saturated to unsigned 8 bits
inline int16x4_t vqmovn_s32(int32x4_t a) { int16x4_t r; for (int i = 0; i < 4; ++i) r.v[i] = int16_t(a.v[i] < -32768 ? -32768 : a.v[i] > 32767 ? 32767 : a.v[i]); return r; }
inline uint8x8_t vqmovun_s16(int16x8_t a) { uint8x8_t r; for (int i = 0; i < 8; ++i) r.v[i] = uint8_t(a.v[i] < 0 ? 0 : a.v[i] > 255 ? 255 : a.v[i]); return r; }

// VMAX, VMIN, VDUP
inline int16x8_t vmaxq_s16(int16x8_t a, int16x8_t b) { int16x8_t r; for (int i = 0; i < 8; ++i) r.v[i] = a.v[i] > b.v[i] ? a.v[i] : b.v[i]; return r; }
inline int16x8_t vminq_s16(int16x8_t a, int16x8_t b) { int16x8_t r; for (int i = 0; i < 8; ++i) r.v[i] = a.v[i] < b.v[i] ? a.v[i] : b.v[i]; return r; }
inline int16x8_t vdupq_n_s16(int16_t x) { int16x8_t r; for (int i = 0; i < 8; ++i) r.v[i] = x; return r; }

#endif
