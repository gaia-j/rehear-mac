//
//  ARRingBuffer.c
//  AudioReplay
//

#include "ARRingBuffer.h"

#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct ARRing {
    uint8_t *storage;
    uint32_t capacity;                 // bytes
    _Atomic uint64_t writeIndex;       // monotonically increasing byte counter
    _Atomic uint64_t readIndex;        // monotonically increasing byte counter
    _Atomic uint64_t dropped;
};

ARRing *ar_ring_create(uint32_t capacityBytes) {
    if (capacityBytes < sizeof(ARRecordHeader) * 4) {
        return NULL;
    }
    ARRing *ring = calloc(1, sizeof(ARRing));
    if (!ring) {
        return NULL;
    }
    ring->storage = calloc(capacityBytes, 1);
    if (!ring->storage) {
        free(ring);
        return NULL;
    }
    ring->capacity = capacityBytes;
    atomic_init(&ring->writeIndex, 0);
    atomic_init(&ring->readIndex, 0);
    atomic_init(&ring->dropped, 0);
    return ring;
}

void ar_ring_destroy(ARRing *ring) {
    if (!ring) {
        return;
    }
    free(ring->storage);
    free(ring);
}

static inline void ring_copy_in(ARRing *ring, uint64_t position, const void *src, uint32_t length) {
    uint32_t offset = (uint32_t)(position % ring->capacity);
    uint32_t first = ring->capacity - offset;
    if (first >= length) {
        memcpy(ring->storage + offset, src, length);
    } else {
        memcpy(ring->storage + offset, src, first);
        memcpy(ring->storage, (const uint8_t *)src + first, length - first);
    }
}

static inline void ring_copy_out(ARRing *ring, uint64_t position, void *dst, uint32_t length) {
    uint32_t offset = (uint32_t)(position % ring->capacity);
    uint32_t first = ring->capacity - offset;
    if (first >= length) {
        memcpy(dst, ring->storage + offset, length);
    } else {
        memcpy(dst, ring->storage + offset, first);
        memcpy((uint8_t *)dst + first, ring->storage, length - first);
    }
}

static inline float ring_sample(const float *const *planes, uint32_t plane, uint32_t frame, uint32_t stride) {
    const float *p = planes[plane];
    return p ? p[(size_t)frame * stride] : 0.0f;
}

bool ar_ring_write(ARRing *ring,
                   uint64_t hostTime,
                   double sampleRate,
                   uint32_t frameCount,
                   const float *const *planes,
                   uint32_t planeCount,
                   uint32_t stride,
                   uint32_t outChannels,
                   uint32_t flags) {
    if (frameCount == 0 || planeCount == 0 || (outChannels != 1 && outChannels != 2)) {
        return false;
    }
    if (stride == 0) {
        stride = 1;
    }

    const uint64_t dataBytes = (uint64_t)frameCount * outChannels * sizeof(float);
    const uint64_t total = sizeof(ARRecordHeader) + dataBytes;

    const uint64_t w = atomic_load_explicit(&ring->writeIndex, memory_order_relaxed);
    const uint64_t r = atomic_load_explicit(&ring->readIndex, memory_order_acquire);
    if (total > ring->capacity - (w - r)) {
        atomic_fetch_add_explicit(&ring->dropped, 1, memory_order_relaxed);
        return false;
    }

    ARRecordHeader header = {
        .hostTime = hostTime,
        .sampleRate = sampleRate,
        .frameCount = frameCount,
        .channelCount = outChannels,
        .flags = flags,
        .reserved = 0,
    };
    ring_copy_in(ring, w, &header, sizeof(header));

    // Copy samples in small stack chunks to keep memcpy-friendly wrap handling.
    enum { kChunkFrames = 256 };
    float chunk[kChunkFrames * 2];
    uint64_t position = w + sizeof(header);
    uint32_t frame = 0;
    while (frame < frameCount) {
        uint32_t n = frameCount - frame;
        if (n > kChunkFrames) {
            n = kChunkFrames;
        }
        if (outChannels == 1) {
            if (planeCount == 2) {
                for (uint32_t i = 0; i < n; i++) {
                    chunk[i] = 0.5f * (ring_sample(planes, 0, frame + i, stride) +
                                       ring_sample(planes, 1, frame + i, stride));
                }
            } else {
                for (uint32_t i = 0; i < n; i++) {
                    chunk[i] = ring_sample(planes, 0, frame + i, stride);
                }
            }
        } else {
            const uint32_t right = planeCount >= 2 ? 1 : 0;
            for (uint32_t i = 0; i < n; i++) {
                chunk[2 * i] = ring_sample(planes, 0, frame + i, stride);
                chunk[2 * i + 1] = ring_sample(planes, right, frame + i, stride);
            }
        }
        const uint32_t bytes = n * outChannels * (uint32_t)sizeof(float);
        ring_copy_in(ring, position, chunk, bytes);
        position += bytes;
        frame += n;
    }

    atomic_store_explicit(&ring->writeIndex, w + total, memory_order_release);
    return true;
}

bool ar_ring_peek_header(ARRing *ring, ARRecordHeader *outHeader) {
    const uint64_t r = atomic_load_explicit(&ring->readIndex, memory_order_relaxed);
    const uint64_t w = atomic_load_explicit(&ring->writeIndex, memory_order_acquire);
    if (w - r < sizeof(ARRecordHeader)) {
        return false;
    }
    ring_copy_out(ring, r, outHeader, sizeof(ARRecordHeader));
    return true;
}

bool ar_ring_read(ARRing *ring,
                  ARRecordHeader *outHeader,
                  float *const *dstPlanes,
                  uint32_t dstPlaneCount,
                  uint32_t dstCapacityFrames) {
    const uint64_t r = atomic_load_explicit(&ring->readIndex, memory_order_relaxed);
    const uint64_t w = atomic_load_explicit(&ring->writeIndex, memory_order_acquire);
    if (w - r < sizeof(ARRecordHeader)) {
        return false;
    }
    ARRecordHeader header;
    ring_copy_out(ring, r, &header, sizeof(header));
    *outHeader = header;

    const uint64_t dataBytes = (uint64_t)header.frameCount * header.channelCount * sizeof(float);
    const uint64_t total = sizeof(header) + dataBytes;

    if (header.frameCount > dstCapacityFrames || dstPlaneCount < header.channelCount) {
        atomic_store_explicit(&ring->readIndex, r + total, memory_order_release);
        return false;
    }

    enum { kChunkFrames = 256 };
    float chunk[kChunkFrames * 2];
    uint64_t position = r + sizeof(header);
    uint32_t frame = 0;
    const uint32_t ch = header.channelCount;
    while (frame < header.frameCount) {
        uint32_t n = header.frameCount - frame;
        if (n > kChunkFrames) {
            n = kChunkFrames;
        }
        const uint32_t bytes = n * ch * (uint32_t)sizeof(float);
        ring_copy_out(ring, position, chunk, bytes);
        if (ch == 1) {
            memcpy(dstPlanes[0] + frame, chunk, n * sizeof(float));
        } else {
            float *left = dstPlanes[0] + frame;
            float *right = dstPlanes[1] + frame;
            for (uint32_t i = 0; i < n; i++) {
                left[i] = chunk[2 * i];
                right[i] = chunk[2 * i + 1];
            }
        }
        position += bytes;
        frame += n;
    }

    atomic_store_explicit(&ring->readIndex, r + total, memory_order_release);
    return true;
}

void ar_ring_reset_reader(ARRing *ring) {
    const uint64_t w = atomic_load_explicit(&ring->writeIndex, memory_order_acquire);
    atomic_store_explicit(&ring->readIndex, w, memory_order_release);
}

uint64_t ar_ring_dropped_records(ARRing *ring) {
    return atomic_load_explicit(&ring->dropped, memory_order_relaxed);
}

uint32_t ar_ring_capacity(ARRing *ring) {
    return ring->capacity;
}

uint32_t ar_ring_readable_bytes(ARRing *ring) {
    const uint64_t r = atomic_load_explicit(&ring->readIndex, memory_order_relaxed);
    const uint64_t w = atomic_load_explicit(&ring->writeIndex, memory_order_acquire);
    return (uint32_t)(w - r);
}
