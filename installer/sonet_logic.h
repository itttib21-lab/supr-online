/* sonet_logic.h — portable installer logic (testable on Linux & Windows).
 * Paths use '/' internally; Windows file APIs accept forward slashes. */
#ifndef SONET_LOGIC_H
#define SONET_LOGIC_H

#include <stddef.h>
#include <stdint.h>

#define SN_MAXPATH 1024
#define SN_MAXLIBS 32

/* Path helpers */
void sn_normalize(char *path);                 /* backslashes -> '/' */
void sn_join(char *out, size_t n, const char *a, const char *b);
int  sn_file_exists(const char *path);
int  sn_is_dir(const char *path);
int  sn_mkdirs(const char *path);              /* recursive */

/* Unicode-safe file I/O (UTF-8 paths; uses wide APIs on Windows). */
void *sn_open(const char *path, const char *mode);   /* FILE* or NULL */
char *sn_read_text(const char *path);                /* malloc'd NUL-terminated, or NULL */
int  sn_write_text(const char *path, const char *content);

/* Steam libraryfolders.vdf -> list of library root paths (normalized '/').
 * Returns count written to libs (each SN_MAXPATH). Handles new ("path") and
 * old (numeric key) formats. */
int  sn_vdf_libraries(const char *text, char libs[][SN_MAXPATH], int max);

/* Given a candidate game root, locate the Win64 dir containing
 * Supraland-Win64-Shipping.exe. Returns 1 and writes out on success. */
int  sn_find_win64(const char *root, char *out, size_t n);

/* mods.txt: ensure a "SupralandOnline : 1" line (replace existing or append).
 * Writes result to out. Pure string transform. */
void sn_mods_txt(const char *in, char *out, size_t n);

/* INI: set key=value (replace existing key line, case-insensitive, or append).
 * Writes result to out. */
void sn_ini_set(const char *in, const char *key, const char *val, char *out, size_t n);

/* ---- installed-mod version detection / upgrade planning ---- */

/* Compare dotted numeric versions ("0.4.0" vs "0.10.2"). Missing components
 * count as 0; a leading 'v' is ignored. Returns -1 if a<b, 0 if equal, 1 if a>b. */
int  sn_version_cmp(const char *a, const char *b);

/* True if a mod looks installed under mod_dir (Scripts/main.lua or version.txt). */
int  sn_mod_installed(const char *mod_dir);

/* Read the installed mod version. Tries mod_dir/version.txt first, then parses
 * Scripts/net/protocol.lua for MOD_VERSION = "x.y.z". Returns 1 and writes out
 * on success, 0 if no version could be determined. */
int  sn_read_mod_version(const char *mod_dir, char *out, size_t n);

/* Install plan results. */
#define SN_INSTALL_FRESH 0   /* no mod installed -> install clean */
#define SN_INSTALL_SAME  1   /* same version installed -> overwrite in place */
#define SN_INSTALL_CLEAN 2   /* old/different/unknown version -> remove first */

/* Decide how to install `new_version` over whatever is in mod_dir. Writes the
 * detected old version (or "unknown") to old_out. Returns one of SN_INSTALL_*. */
int  sn_plan_install(const char *mod_dir, const char *new_version, char *old_out, size_t n);

/* Self-extracting payload. Format (appended to exe):
 *   [entries...][u64 payload_offset][8-byte magic "SONETPK1"]   (last 16 bytes)
 * Each entry: [u32 name_len][name utf8][u64 data_len][data].
 * sn_payload_extract reads from `exe` at `offset`, writing each entry under
 * dest_dir (creating subdirs). Returns number of files written, or -1 on error. */
int  sn_payload_extract(void *exe_file, uint64_t offset, const char *dest_dir);

/* Locate the payload offset by reading the 16-byte trailer of the open exe.
 * Returns 1 on success (magic matched), writing *offset. */
int  sn_payload_locate(void *exe_file, uint64_t *offset);

#endif