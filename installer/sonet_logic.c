/* sonet_logic.c — portable installer logic. Builds on Linux (tests) and Windows. */
#include "sonet_logic.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <ctype.h>
#include <sys/stat.h>

#ifdef _WIN32
#  include <windows.h>
#  include <direct.h>
   typedef struct _stat sn_stat_t;
   static int sn_stat(const char *p, sn_stat_t *st) {
       wchar_t w[SN_MAXPATH]; MultiByteToWideChar(CP_UTF8, 0, p, -1, w, SN_MAXPATH);
       return _wstat(w, st);
   }
   static FILE *sn_fopen(const char *p, const char *m) {
       wchar_t w[SN_MAXPATH], wm[16];
       MultiByteToWideChar(CP_UTF8, 0, p, -1, w, SN_MAXPATH);
       MultiByteToWideChar(CP_UTF8, 0, m, -1, wm, 16);
       return _wfopen(w, wm);
   }
   static int sn_mkdir_one(const char *p) {
       wchar_t w[SN_MAXPATH]; MultiByteToWideChar(CP_UTF8, 0, p, -1, w, SN_MAXPATH);
       return _wmkdir(w);
   }
#  define sn_seek(f, off) _fseeki64((FILE*)(f), (long long)(off), SEEK_SET)
#  define sn_tell(f) _ftelli64((FILE*)(f))
#else
#  include <unistd.h>
   typedef struct stat sn_stat_t;
#  define sn_stat(p, st) stat((p), (st))
#  define sn_fopen(p, m) fopen((p), (m))
#  define sn_mkdir_one(p) mkdir((p), 0755)
#  define sn_seek(f, off) fseeko((FILE*)(f), (off_t)(off), SEEK_SET)
#  define sn_tell(f) ftello((FILE*)(f))
#endif

int _strnicmp_compat(const char *a, const char *b, size_t n);

static void sn_copy(char *dst, size_t n, const char *src) {
    if (n == 0) return;
    size_t i = 0;
    for (; src[i] && i + 1 < n; i++) dst[i] = src[i];
    dst[i] = 0;
}

void sn_normalize(char *path) {
    for (; *path; path++) if (*path == '\\') *path = '/';
}

void sn_join(char *out, size_t n, const char *a, const char *b) {
    char tmp[SN_MAXPATH * 2];
    size_t la = strlen(a);
    int need_sep = (la > 0 && a[la - 1] != '/' && b[0] != '/');
    if (b[0] == '/') b++;
    snprintf(tmp, sizeof(tmp), "%s%s%s", a, need_sep ? "/" : "", b);
    sn_copy(out, n, tmp);
}

int sn_file_exists(const char *path) {
    sn_stat_t st;
    return sn_stat(path, &st) == 0 && (st.st_mode & S_IFREG);
}

int sn_is_dir(const char *path) {
    sn_stat_t st;
    return sn_stat(path, &st) == 0 && (st.st_mode & S_IFDIR);
}

int sn_mkdirs(const char *path) {
    char tmp[SN_MAXPATH];
    sn_copy(tmp, sizeof(tmp), path);
    sn_normalize(tmp);
    size_t len = strlen(tmp);
    if (len == 0) return 0;
    if (tmp[len - 1] == '/') tmp[len - 1] = 0;
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = 0;
            if (!sn_is_dir(tmp)) sn_mkdir_one(tmp);
            *p = '/';
        }
    }
    if (!sn_is_dir(tmp)) sn_mkdir_one(tmp);
    return sn_is_dir(tmp);
}

void *sn_open(const char *path, const char *mode) { return sn_fopen(path, mode); }

char *sn_read_text(const char *path) {
    FILE *f = sn_fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END); long sz = ftell(f); fseek(f, 0, SEEK_SET);
    if (sz < 0 || sz > 4000000) { fclose(f); return NULL; }
    char *buf = (char *)malloc((size_t)sz + 1);
    if (!buf) { fclose(f); return NULL; }
    size_t rd = fread(buf, 1, (size_t)sz, f); buf[rd] = 0;
    fclose(f);
    return buf;
}

int sn_write_text(const char *path, const char *content) {
    FILE *f = sn_fopen(path, "wb");
    if (!f) return 0;
    size_t n = strlen(content);
    int ok = fwrite(content, 1, n, f) == n;
    fclose(f);
    return ok;
}

/* ---- VDF parsing ---- */
static int read_quoted(const char **p, char *out, size_t n) {
    const char *s = *p;
    while (*s && *s != '"') s++;
    if (!*s) return 0;
    s++; /* opening quote */
    size_t i = 0;
    while (*s && *s != '"') {
        if (s[0] == '\\' && s[1]) { s++; } /* unescape \\ \" etc. */
        if (i + 1 < n) out[i++] = *s;
        s++;
    }
    out[i] = 0;
    if (*s == '"') s++;
    *p = s;
    return 1;
}

static int all_digits(const char *s) {
    if (!*s) return 0;
    for (; *s; s++) if (!isdigit((unsigned char)*s)) return 0;
    return 1;
}

int sn_vdf_libraries(const char *text, char libs[][SN_MAXPATH], int max) {
    /* Collect quoted tokens, then pair "path"->value and numeric->value. */
    char tokens[256][SN_MAXPATH];
    int nt = 0;
    const char *p = text;
    while (nt < 256 && read_quoted(&p, tokens[nt], SN_MAXPATH)) nt++;
    int count = 0;
    for (int i = 0; i + 1 < nt && count < max; i++) {
        int is_path_key = (strcmp(tokens[i], "path") == 0);
        int is_num_key = all_digits(tokens[i]);
        if (is_path_key || is_num_key) {
            const char *val = tokens[i + 1];
            if (strchr(val, ':') || val[0] == '/') { /* looks like a path */
                sn_copy(libs[count], SN_MAXPATH, val);
                sn_normalize(libs[count]);
                count++;
                i++; /* skip value */
            }
        }
    }
    return count;
}

/* ---- game location ---- */
int sn_find_win64(const char *root, char *out, size_t n) {
    const char *subs[] = { "Supraland/Binaries/Win64", "Binaries/Win64", "" };
    char cand[SN_MAXPATH], exe[SN_MAXPATH];
    for (int i = 0; i < 3; i++) {
        if (subs[i][0]) sn_join(cand, sizeof(cand), root, subs[i]);
        else sn_copy(cand, sizeof(cand), root);
        sn_join(exe, sizeof(exe), cand, "Supraland-Win64-Shipping.exe");
        if (sn_file_exists(exe)) { sn_copy(out, n, cand); return 1; }
    }
    return 0;
}

/* ---- mods.txt ---- */
void sn_mods_txt(const char *in, char *out, size_t n) {
    /* Rebuild line by line; replace any SupralandOnline line; append if absent. */
    char buf[65536];
    size_t used = 0;
    int found = 0;
    const char *p = in ? in : "";
    while (*p) {
        const char *eol = strchr(p, '\n');
        size_t len = eol ? (size_t)(eol - p) : strlen(p);
        char line[SN_MAXPATH];
        size_t cl = len < sizeof(line) - 1 ? len : sizeof(line) - 1;
        memcpy(line, p, cl); line[cl] = 0;
        /* trim leading spaces for the name check */
        const char *t = line; while (*t == ' ' || *t == '\t') t++;
        if (_strnicmp_compat(t, "SupralandOnline", 15) == 0 &&
            (t[15] == 0 || t[15] == ' ' || t[15] == '\t' || t[15] == ':')) {
            used += (size_t)snprintf(buf + used, sizeof(buf) - used, "SupralandOnline : 1\n");
            found = 1;
        } else {
            used += (size_t)snprintf(buf + used, sizeof(buf) - used, "%s\n", line);
        }
        if (!eol) break;
        p = eol + 1;
    }
    if (!found) used += (size_t)snprintf(buf + used, sizeof(buf) - used, "SupralandOnline : 1\n");
    sn_copy(out, n, buf);
}

/* case-insensitive strncmp helper (portable) */
int _strnicmp_compat(const char *a, const char *b, size_t n) {
    for (size_t i = 0; i < n; i++) {
        int ca = tolower((unsigned char)a[i]), cb = tolower((unsigned char)b[i]);
        if (ca != cb) return ca - cb;
        if (!ca) return 0;
    }
    return 0;
}

/* ---- INI ---- */
void sn_ini_set(const char *in, const char *key, const char *val, char *out, size_t n) {
    char buf[65536];
    size_t used = 0;
    int found = 0;
    size_t klen = strlen(key);
    const char *p = in ? in : "";
    while (*p) {
        const char *eol = strchr(p, '\n');
        size_t len = eol ? (size_t)(eol - p) : strlen(p);
        char line[SN_MAXPATH];
        size_t cl = len < sizeof(line) - 1 ? len : sizeof(line) - 1;
        memcpy(line, p, cl); line[cl] = 0;
        const char *t = line; while (*t == ' ' || *t == '\t') t++;
        if (_strnicmp_compat(t, key, klen) == 0) {
            const char *after = t + klen;
            while (*after == ' ' || *after == '\t') after++;
            if (*after == '=' || *after == 0) {
                used += (size_t)snprintf(buf + used, sizeof(buf) - used, "%s = %s\n", key, val);
                found = 1;
                if (!eol) break;
                p = eol + 1;
                continue;
            }
        }
        used += (size_t)snprintf(buf + used, sizeof(buf) - used, "%s\n", line);
        if (!eol) break;
        p = eol + 1;
    }
    if (!found) used += (size_t)snprintf(buf + used, sizeof(buf) - used, "%s = %s\n", key, val);
    sn_copy(out, n, buf);
}

/* ---- installed-mod version detection / upgrade planning ---- */

/* Parse up to 4 dotted numeric components into v[]. Non-digits stop a component;
 * a leading 'v'/'V' is skipped. Missing components stay 0. */
static void parse_version(const char *s, int v[4]) {
    v[0] = v[1] = v[2] = v[3] = 0;
    if (!s) return;
    while (*s == ' ' || *s == '\t' || *s == 'v' || *s == 'V') s++;
    int i = 0;
    while (*s && i < 4) {
        if (isdigit((unsigned char)*s)) {
            int n = 0;
            while (isdigit((unsigned char)*s)) { n = n * 10 + (*s - '0'); s++; }
            v[i++] = n;
        } else if (*s == '.') {
            s++;               /* digit branch already advanced i */
        } else {
            break;
        }
    }
}

int sn_version_cmp(const char *a, const char *b) {
    int va[4], vb[4];
    parse_version(a, va);
    parse_version(b, vb);
    for (int i = 0; i < 4; i++) {
        if (va[i] != vb[i]) return va[i] < vb[i] ? -1 : 1;
    }
    return 0;
}

int sn_mod_installed(const char *mod_dir) {
    char p[SN_MAXPATH];
    sn_join(p, sizeof(p), mod_dir, "Scripts/main.lua");
    if (sn_file_exists(p)) return 1;
    sn_join(p, sizeof(p), mod_dir, "version.txt");
    if (sn_file_exists(p)) return 1;
    return 0;
}

/* Trim ASCII whitespace in place; returns the string. */
static char *trim_ws(char *s) {
    char *a = s;
    while (*a == ' ' || *a == '\t' || *a == '\r' || *a == '\n') a++;
    size_t n = strlen(a);
    while (n > 0 && (a[n - 1] == ' ' || a[n - 1] == '\t' || a[n - 1] == '\r' || a[n - 1] == '\n')) a[--n] = 0;
    return a;
}

int sn_read_mod_version(const char *mod_dir, char *out, size_t n) {
    if (out && n) out[0] = 0;
    char p[SN_MAXPATH];

    /* 1) version.txt marker (written by the installer payload). */
    sn_join(p, sizeof(p), mod_dir, "version.txt");
    char *t = sn_read_text(p);
    if (t) {
        char *v = trim_ws(t);
        if (*v) { sn_copy(out, n, v); free(t); return 1; }
        free(t);
    }

    /* 2) Fall back to parsing Scripts/net/protocol.lua for MOD_VERSION = "x". */
    sn_join(p, sizeof(p), mod_dir, "Scripts/net/protocol.lua");
    t = sn_read_text(p);
    if (!t) return 0;
    const char *m = strstr(t, "MOD_VERSION");
    int ok = 0;
    if (m) {
        const char *q = strchr(m, '"');
        if (q) {
            q++;
            const char *e = strchr(q, '"');
            if (e && e > q && (size_t)(e - q) < 64) {
                char tmp[64];
                size_t len = (size_t)(e - q);
                memcpy(tmp, q, len); tmp[len] = 0;
                /* sanity: must start with a digit */
                if (isdigit((unsigned char)tmp[0])) { sn_copy(out, n, tmp); ok = 1; }
            }
        }
    }
    free(t);
    return ok;
}

int sn_plan_install(const char *mod_dir, const char *new_version, char *old_out, size_t n) {
    if (old_out && n) old_out[0] = 0;
    if (!sn_mod_installed(mod_dir)) return SN_INSTALL_FRESH;
    char old[64]; old[0] = 0;
    int have = sn_read_mod_version(mod_dir, old, sizeof(old));
    if (old_out && n) sn_copy(old_out, n, have ? old : "unknown");
    if (!have) return SN_INSTALL_CLEAN;                 /* can't verify -> clean */
    if (sn_version_cmp(old, new_version) == 0) return SN_INSTALL_SAME;
    return SN_INSTALL_CLEAN;                            /* older/different -> clean */
}

/* ---- payload ---- */
static uint32_t rd_u32(FILE *f) {
    unsigned char b[4];
    if (fread(b, 1, 4, f) != 4) return 0;
    return (uint32_t)b[0] | ((uint32_t)b[1] << 8) | ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 24);
}
static uint64_t rd_u64(FILE *f) {
    unsigned char b[8];
    if (fread(b, 1, 8, f) != 8) return 0;
    uint64_t v = 0;
    for (int i = 7; i >= 0; i--) v = (v << 8) | b[i];
    return v;
}

int sn_payload_locate(void *exe_file, uint64_t *offset) {
    FILE *f = (FILE *)exe_file;
    if (sn_seek(f, 0) != 0) { /* ensure we can seek */ }
    /* seek to end */
    if (fseek(f, 0, SEEK_END) != 0) return 0;
    long long end = (long long)sn_tell(f);
    if (end < 16) return 0;
    if (sn_seek(f, end - 16) != 0) return 0;
    uint64_t off = rd_u64(f);
    char magic[9];
    if (fread(magic, 1, 8, f) != 8) return 0;
    magic[8] = 0;
    if (strcmp(magic, "SONETPK1") != 0) return 0;
    if ((long long)off >= end - 16) return 0;
    *offset = off;
    return 1;
}

int sn_payload_extract(void *exe_file, uint64_t offset, const char *dest_dir) {
    FILE *f = (FILE *)exe_file;
    if (sn_seek(f, offset) != 0) return -1;
    char magic[5];
    if (fread(magic, 1, 4, f) != 4) return -1;
    magic[4] = 0;
    if (strcmp(magic, "SNPK") != 0) return -1;
    uint32_t count = rd_u32(f);
    int written = 0;
    for (uint32_t i = 0; i < count; i++) {
        uint32_t nlen = rd_u32(f);
        if (nlen == 0 || nlen >= SN_MAXPATH) return -1;
        char name[SN_MAXPATH];
        if (fread(name, 1, nlen, f) != nlen) return -1;
        name[nlen] = 0;
        uint64_t dlen = rd_u64(f);
        /* build destination */
        char dest[SN_MAXPATH * 2];
        sn_join(dest, sizeof(dest), dest_dir, name);
        /* create parent dirs */
        char parent[SN_MAXPATH * 2];
        sn_copy(parent, sizeof(parent), dest);
        char *slash = strrchr(parent, '/');
        if (slash) { *slash = 0; sn_mkdirs(parent); }
        FILE *o = sn_fopen(dest, "wb");
        if (!o) return -1;
        unsigned char chunk[65536];
        uint64_t remaining = dlen;
        while (remaining > 0) {
            size_t want = remaining > sizeof(chunk) ? sizeof(chunk) : (size_t)remaining;
            size_t got = fread(chunk, 1, want, f);
            if (got == 0) { fclose(o); return -1; }
            if (fwrite(chunk, 1, got, o) != got) { fclose(o); return -1; }
            remaining -= got;
        }
        fclose(o);
        written++;
    }
    return written;
}