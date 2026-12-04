//
//  ARRingBuffer.h
//  AudioReplay
//
//  Lock-free single-producer / single-consumer ring buffer used to move audio
//  out of real-time threads. The producer (Core Audio IOProc or AVAudioEngine tap)
//  never allocates, never locks and never blocks: if the ring is full the record
//  is dropped and a counter is incremented.
//

#ifndef ARRingBuffer_h
#define ARRingBuffer_h

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Header stored in front of every record. Samples follow, interleaved.
typedef struct ARRecordHeader {
    uint64_t hostTime;       ///< mach host time of the first frame of the record.
    double   sampleRate;     ///< Sample rate of the record.
    uint32_t frameCount;     ///< Frames in the record.
    uint32_t channelCount;   ///< Channels stored (1 or 2).
    uint32_t flags;          ///< Producer flags (see ARRecordFlag*).
    uint32_t reserved;
} ARRecordHeader;

enum {
    ARRecordFlagHostTimeEstimated = 1u << 0,
};

typedef struct ARRing ARRing;

/// Creates a ring able to hold `capacityBytes` of records. Returns NULL on failure.
ARRing *_Nullable ar_ring_create(uint32_t capacityBytes);
void ar_ring_destroy(ARRing *_Nullable ring);

/// Producer side (real-time safe).
///
/// `planes` holds `planeCount` pointers. Sample `i` of plane `p` is read at
/// `planes[p][i * stride]`, which supports both planar (stride 1) and interleaved
/// (planes[p] = base + p, stride = channelCount) layouts.
///
/// The record is stored with `outChannels` (1 or 2):
///  - out 1: 2 planes are averaged, otherwise plane 0 is used.
///  - out 2: 1 plane is duplicated, otherwise planes 0 and 1 are used.
/// A NULL plane pointer is treated as silence.
///
/// Returns false (and counts a drop) when there is not enough free space.
bool ar_ring_write(ARRing *_Nonnull ring,
                   uint64_t hostTime,
                   double sampleRate,
                   uint32_t frameCount,
                   const float *_Nullable const *_Nonnull planes,
                   uint32_t planeCount,
                   uint32_t stride,
                   uint32_t outChannels,
                   uint32_t flags);

/// Consumer side. Returns false when no complete record is available.
bool ar_ring_peek_header(ARRing *_Nonnull ring, ARRecordHeader *_Nonnull outHeader);

/// Reads the next record, de-interleaving it into `dstPlanes` (one per channel).
/// If `dstCapacityFrames` is too small, the record is skipped, `outHeader` is still
/// filled and the function returns false.
bool ar_ring_read(ARRing *_Nonnull ring,
                  ARRecordHeader *_Nonnull outHeader,
                  float *_Nonnull const *_Nonnull dstPlanes,
                  uint32_t dstPlaneCount,
                  uint32_t dstCapacityFrames);

/// Discards everything currently readable.
void ar_ring_reset_reader(ARRing *_Nonnull ring);

uint64_t ar_ring_dropped_records(ARRing *_Nonnull ring);
uint32_t ar_ring_capacity(ARRing *_Nonnull ring);
uint32_t ar_ring_readable_bytes(ARRing *_Nonnull ring);

#ifdef __cplusplus
}
#endif

#endif /* ARRingBuffer_h */
