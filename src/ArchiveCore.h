#ifndef ARCHIVECORE_H
#define ARCHIVECORE_H
// Reads archives from memory: ZIP (incl. ZIP64; stored, deflate, bzip2, LZMA), 7z (LZMA, LZMA2, deflate, bzip2, copy),
// TAR (GNU / pax long names), GZ, BZ2, XZ, TGZ / TBZ / TXZ and Unix ar (.deb). RAR has no free decoder here and is reported.
// Plain C, no Foundation. Every limit is checked; nothing here aborts. The LZMA decoder is written from the public LZMA
// specification (no code taken from the LZMA SDK or xz).
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct AC_Archive AC_Archive;

// `data` must stay valid until ac_close. name_hint (file name) only breaks ties. Returns NULL and fills err on failure.
AC_Archive *ac_open(const uint8_t *data, size_t len, const char *name_hint, char *err, size_t errlen);
void ac_close(AC_Archive *a);

const char *ac_kind(const AC_Archive *a);           // "zip", "7z", "tar", "tar.gz", "gz", "bz2", "xz", "ar" ...
size_t ac_count(const AC_Archive *a);
const char *ac_name(const AC_Archive *a, size_t i); // UTF-8, '/' separated, exactly as stored
uint64_t ac_size(const AC_Archive *a, size_t i);    // uncompressed size
int ac_is_dir(const AC_Archive *a, size_t i);
int ac_is_encrypted(const AC_Archive *a, size_t i);

// Returns 0 on success: *out is malloc'd (free it) with *outlen bytes. Non-zero: err says why (too large, encrypted, ...).
int ac_read(AC_Archive *a, size_t i, uint64_t cap, uint8_t **out, size_t *outlen, char *err, size_t errlen);

#ifdef __cplusplus
}
#endif
#endif
