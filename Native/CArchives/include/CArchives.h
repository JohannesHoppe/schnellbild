// What Swift calls to read archives: UnRAR (through rar_shim.cpp, compiled
// with the vendored UnRAR source) and the system's libarchive (through
// libarchive_shim.cpp; macOS ships the library but no headers, so the few
// functions used are declared here, as in libarchive's archive.h and
// archive_entry.h, with the prefix sb_).
#ifndef SCHNELLBILD_CARCHIVES_H
#define SCHNELLBILD_CARCHIVES_H

#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>
#include <time.h>
#include <wchar.h>

#ifdef __cplusplus
extern "C" {
#endif

// MARK: UnRAR

typedef struct SBRar SBRar;

typedef struct {
    uint64_t size;            // unpacked
    int64_t modified;         // Unix time, 0 when unknown
    int is_directory;
    int is_encrypted;
    int split_before;         // continues from the previous volume
    int split_after;          // continues in the next volume
    int redirect_type;        // 0, or UnRAR's FSREDIR_*: 1-3 links and junctions, 4 hard link, 5 file copy
    int password_checked;     // encrypted RAR5 with a password check value: a wrong password fails before any data
    wchar_t redirect[4096];   // for a hard link or file copy: the entry whose data it has
} SBRarEntry;

/// Receives an entry's data; returns nonzero to go on, zero to stop.
typedef int (*SBRarData)(void *context, const uint8_t *bytes, size_t count);

/// Opens `path` (the first volume) for reading; `password` may be NULL.
/// `list_only` reads the names without unpacking (skipping is cheap then,
/// also in solid archives). Returns NULL with an UnRAR error code in
/// `result`; `password_asked` tells whether opening needed a password
/// (encrypted names).
/// Where an archive's bytes come from when it isn't a file on disk (it lies
/// inside another archive): UnRAR's files are then opened by name here, never
/// on disk. Called on the thread that calls sb_rar_*.
typedef struct {
    void *context;
    /// The number of the file with this name (its last path component), -1: not there.
    int (*open)(void *context, const char *name);
    int64_t (*size)(void *context, int file);
    /// Up to `count` bytes at `offset`; 0 at the end, -1 when they can't be read.
    ssize_t (*read)(void *context, int file, int64_t offset, void *out, size_t count);
    void (*close)(void *context, int file);
} SBRarSource;

/// `source` NULL: `path` is a file on disk.
SBRar *sb_rar_open(const char *path, const char *password, int list_only, const SBRarSource *source, int *result, int *password_asked);
/// The next entry: 0, 10 at the end, or an UnRAR error code.
int sb_rar_next(SBRar *rar, SBRarEntry *entry);
/// The current entry's name, whole (UTF-8, '/'-separated); valid until
/// the next sb_rar_next or sb_rar_close.
const char *sb_rar_name(const SBRar *rar);
/// The current entry's data through `data`; 0 or an UnRAR error code.
int sb_rar_read(SBRar *rar, SBRarData data, void *context);
/// Past the current entry without unpacking it (where the format allows).
int sb_rar_skip(SBRar *rar);
/// A later volume wasn't there (not downloaded yet, or missing).
int sb_rar_volume_missing(const SBRar *rar);
/// The archive ended where a header was due past the file's end (cut short).
int sb_rar_cut_short(const SBRar *rar);
/// The archive asked for a password (the names or the data are encrypted).
int sb_rar_password_asked(const SBRar *rar);
/// The archive's names are encrypted too.
int sb_rar_headers_encrypted(const SBRar *rar);
// Solid: a file is unpacked only after all before it
int sb_rar_solid(const SBRar *rar);
/// Part of a set of volumes.
int sb_rar_volume(const SBRar *rar);
/// A hard link's or file copy's source entry, UTF-8 ('/' or '\\' separated as stored).
void sb_rar_redirect_utf8(const SBRarEntry *entry, char *out, size_t size);
void sb_rar_close(SBRar *rar);

// MARK: libarchive (system)
//
// Each sb_archive_x calls archive_x of /usr/lib/libarchive.2.dylib, looked up
// there by name. Not linked by name: VLCKit carries a libarchive of its own
// and exports its functions, and the linker binds each name to the first
// library that has it, so one archive could pass through two libarchives of
// different versions.

struct archive;
struct archive_entry;

#define SB_ARCHIVE_EOF 1
#define SB_ARCHIVE_OK 0
#define SB_ARCHIVE_WARN (-20)
#define SB_ARCHIVE_FAILED (-25)
#define SB_ARCHIVE_FATAL (-30)
#define SB_AE_IFDIR 0040000
#define SB_AE_IFLNK 0120000
#define SB_AE_IFMT 0170000

struct archive *sb_archive_read_new(void);
int sb_archive_read_support_format_zip_seekable(struct archive *);
int sb_archive_read_support_format_zip_streamable(struct archive *);
int sb_archive_read_support_format_7zip(struct archive *);
int sb_archive_read_support_format_tar(struct archive *);
int sb_archive_read_support_filter_gzip(struct archive *);
int sb_archive_read_set_format_option(struct archive *, const char *module, const char *option, const char *value);
int sb_archive_read_add_passphrase(struct archive *, const char *);
int sb_archive_read_open_filenames(struct archive *, const char **filenames, size_t block_size);
// Reading through callbacks instead of files (an archive inside another one)
typedef ssize_t sb_archive_read_callback(struct archive *, void *context, const void **buffer);
typedef int64_t sb_archive_skip_callback(struct archive *, void *context, int64_t count);
typedef int64_t sb_archive_seek_callback(struct archive *, void *context, int64_t offset, int whence);
int sb_archive_read_set_read_callback(struct archive *, sb_archive_read_callback *);
int sb_archive_read_set_skip_callback(struct archive *, sb_archive_skip_callback *);
int sb_archive_read_set_seek_callback(struct archive *, sb_archive_seek_callback *);
int sb_archive_read_set_callback_data(struct archive *, void *context);
int sb_archive_read_open1(struct archive *);
int sb_archive_read_next_header(struct archive *, struct archive_entry **);
ssize_t sb_archive_read_data(struct archive *, void *, size_t);
int sb_archive_read_data_skip(struct archive *);
int sb_archive_read_free(struct archive *);
const char *sb_archive_error_string(struct archive *);
const char *sb_archive_entry_pathname_utf8(struct archive_entry *);
const char *sb_archive_entry_pathname(struct archive_entry *);
const char *sb_archive_entry_hardlink(struct archive_entry *);
int64_t sb_archive_entry_size(struct archive_entry *);
int sb_archive_entry_size_is_set(struct archive_entry *);
mode_t sb_archive_entry_filetype(struct archive_entry *);
time_t sb_archive_entry_mtime(struct archive_entry *);
int sb_archive_entry_is_encrypted(struct archive_entry *);

#ifdef __cplusplus
}
#endif

#endif
