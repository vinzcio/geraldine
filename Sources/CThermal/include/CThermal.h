#ifndef CTHERMAL_H
#define CTHERMAL_H

#include <stdbool.h>
#include <stdint.h>

// Reads on-die temperature sensors via IOKit's HID event system.
// Works on Apple Silicon and Intel, no special privileges required.
//
//   temps[]     filled with °C readings
//   names       flat buffer of maxCount * nameStride bytes; each sensor's
//               name is written null-terminated at names + i*nameStride
//   returns     number of sensors written (0 if unsupported)
int thermal_read(double *temps, char *names, int nameStride, int maxCount);

// Reads AppleSMC temperature keys used by common Mac health monitors.
// Sensor names are written as "SMC <key>".
int smc_thermal_read(double *temps, char *names, int nameStride, int maxCount);

typedef bool (*disk_walk_cancel_fn)(void *context);
typedef bool (*disk_walk_should_descend_fn)(const char *path, void *context);
typedef void (*disk_walk_skip_fn)(const char *path, int err, void *context);

typedef struct {
    uint64_t bytes;
    uint64_t scanned;
    bool cancelled;
} disk_walk_stats;

// Recursively walks `root_path` with Darwin getattrlistbulk(2) using a single
// reusable 64 KiB buffer and an iterative path stack (at most one open FD).
// Returns false if `root_path` returns ENOTSUP before emitting any entry, so
// the caller can fall back to FileManager.enumerator. Nested mounts returning
// ENOTSUP fall back inline via fdopendir + readdir + fstatat.
bool disk_walk_directory(
    const char *root_path,
    bool include_package_contents,
    disk_walk_cancel_fn is_cancelled,
    disk_walk_should_descend_fn should_descend,
    disk_walk_skip_fn on_skip,
    void *context,
    disk_walk_stats *out_stats
);

#endif
