/* ============================================================================
 * Supraland Online — one-click Windows installer (GUI)
 * ----------------------------------------------------------------------------
 * Auto-detects Supraland (Steam / GOG / Epic), installs UE4SS if missing,
 * extracts the embedded mod + companion bridge (with a prebuilt Windows
 * Lua+LuaSocket runtime), enables the mod, and creates a bridge shortcut.
 *
 * Build (cross-compile from Linux): see tools/build_installer.sh
 *   zig cc -target x86_64-windows-gnu installer.c sonet_logic.c -o Setup.exe
 * The mod payload is appended afterwards (tools/make_payload.py + trailer).
 * ==========================================================================*/
#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shlobj.h>
#include <shellapi.h>
#include <wininet.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdarg.h>
#include "sonet_logic.h"

#pragma comment(lib, "user32.lib")
#pragma comment(lib, "gdi32.lib")
#pragma comment(lib, "shell32.lib")
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "advapi32.lib")
#pragma comment(lib, "wininet.lib")

#define UE4SS_URL   "https://github.com/UE4SS-RE/RE-UE4SS/releases/download/v3.0.1/UE4SS_v3.0.1.zip"
#define UE4SS_VER   "v3.0.1"
#define MOD_NAME    "SupralandOnline"

/* Version of the mod embedded in this installer. The build script derives it
 * from Scripts/net/protocol.lua and passes -DMOD_VERSION="x.y.z"; the fallback
 * keeps manual builds working. Used to detect + auto-remove an older install. */
#ifndef MOD_VERSION
#define MOD_VERSION "0.4.0"
#endif

#define WM_APP_LOG   (WM_APP + 1)
#define WM_APP_DONE  (WM_APP + 2)
#define WM_APP_PATH  (WM_APP + 3)

#define IDC_INSTALL 1001
#define IDC_BROWSE  1002
#define IDC_BRIDGE  1003
#define IDC_EXIT    1004
#define IDC_PATH    1005
#define IDC_LOG     1006

static HWND g_hwnd, g_log, g_path, g_install, g_browse, g_bridge, g_exit;
static HFONT g_font;
static char g_win64[SN_MAXPATH];      /* UTF-8, detected Win64 dir */
static volatile LONG g_busy = 0;

/* ---- encoding helpers ---- */
static void u2w(const char *u, wchar_t *w, int wn) {
    if (!u) { w[0] = 0; return; }
    MultiByteToWideChar(CP_UTF8, 0, u, -1, w, wn);
}
static void w2u(const wchar_t *w, char *u, int un) {
    if (!w) { u[0] = 0; return; }
    WideCharToMultiByte(CP_UTF8, 0, w, -1, u, un, NULL, NULL);
}

/* ---- thread-safe logging ---- */
static void logf(const char *fmt, ...) {
    char buf[4096];
    va_list ap; va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    size_t n = strlen(buf);
    char *line = (char *)malloc(n + 3);
    memcpy(line, buf, n); line[n] = '\r'; line[n + 1] = '\n'; line[n + 2] = 0;
    wchar_t *w = (wchar_t *)malloc((n + 3) * sizeof(wchar_t));
    u2w(line, w, (int)n + 3);
    free(line);
    if (!PostMessageW(g_hwnd, WM_APP_LOG, (WPARAM)w, 0)) free(w);
}

static void append_log(const wchar_t *text) {
    int len = GetWindowTextLengthW(g_log);
    SendMessageW(g_log, EM_SETSEL, (WPARAM)len, (LPARAM)len);
    SendMessageW(g_log, EM_REPLACESEL, FALSE, (LPARAM)text);
    SendMessageW(g_log, EM_SCROLLCARET, 0, 0);
}

static void set_path(const char *utf8) {
    wchar_t w[SN_MAXPATH]; u2w(utf8, w, SN_MAXPATH);
    SetWindowTextW(g_path, w);
}

/* ---- registry ---- */
static int reg_str(HKEY root, const char *sub, const char *val, char *out, size_t n) {
    wchar_t wsub[SN_MAXPATH], wval[256];
    u2w(sub, wsub, SN_MAXPATH); u2w(val, wval, 256);
    HKEY k;
    if (RegOpenKeyExW(root, wsub, 0, KEY_READ | KEY_WOW64_32KEY, &k) != ERROR_SUCCESS)
        return 0;
    wchar_t data[SN_MAXPATH]; DWORD cb = sizeof(data) - 2, type = 0;
    LONG r = RegQueryValueExW(k, wval, NULL, &type, (BYTE *)data, &cb);
    RegCloseKey(k);
    if (r != ERROR_SUCCESS || (type != REG_SZ && type != REG_EXPAND_SZ)) return 0;
    data[SN_MAXPATH - 1] = 0;
    if (type == REG_EXPAND_SZ) {
        wchar_t exp[SN_MAXPATH];
        DWORD e = ExpandEnvironmentStringsW(data, exp, SN_MAXPATH);
        if (e > 0 && e < SN_MAXPATH) { w2u(exp, out, (int)n); return 1; }
    }
    w2u(data, out, (int)n);
    return 1;
}

/* ---- game detection ---- */
static int try_root(const char *root, char *win64) {
    if (sn_find_win64(root, win64, SN_MAXPATH)) return 1;
    return 0;
}

static void detect_game(char *win64_out) {
    win64_out[0] = 0;
    char steam[SN_MAXPATH];
    char libs[SN_MAXLIBS][SN_MAXPATH];
    int nlib = 0;

    /* Steam roots from registry */
    const char *regs[] = {
        "Software\\Valve\\Steam", "SOFTWARE\\WOW6432Node\\Valve\\Steam", "SOFTWARE\\Valve\\Steam"
    };
    HKEY roots[] = { HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, HKEY_LOCAL_MACHINE };
    const char *vals[] = { "SteamPath", "InstallPath", "InstallPath" };
    for (int i = 0; i < 3; i++) {
        if (reg_str(roots[i], regs[i], vals[i], steam, sizeof(steam))) {
            sn_normalize(steam);
            /* libraryfolders.vdf */
            char vdf[SN_MAXPATH]; sn_join(vdf, sizeof(vdf), steam, "steamapps/libraryfolders.vdf");
            char *txt = sn_read_text(vdf);
            if (txt) {
                char more[SN_MAXLIBS][SN_MAXPATH];
                int m = sn_vdf_libraries(txt, more, SN_MAXLIBS);
                for (int j = 0; j < m && nlib < SN_MAXLIBS; j++)
                    snprintf(libs[nlib++], SN_MAXPATH, "%s", more[j]);
                free(txt);
            }
            if (nlib < SN_MAXLIBS) snprintf(libs[nlib++], SN_MAXPATH, "%s", steam);
        }
    }

    /* Check each library's common/Supraland */
    for (int i = 0; i < nlib; i++) {
        char root[SN_MAXPATH];
        sn_join(root, sizeof(root), libs[i], "steamapps/common/Supraland");
        if (try_root(root, win64_out)) { logf("Найдена игра (Steam): %s", root); return; }
    }

    /* Common locations across fixed drives */
    const char *suffixes[] = {
        "Program Files (x86)/Steam/steamapps/common/Supraland",
        "Program Files/Steam/steamapps/common/Supraland",
        "Steam/steamapps/common/Supraland",
        "SteamLibrary/steamapps/common/Supraland",
        "Games/Steam/steamapps/common/Supraland",
        "GOG Games/Supraland",
        "Games/Supraland",
        "Program Files/Epic Games/Supraland",
        "Supraland",
    };
    DWORD drives = GetLogicalDrives();
    for (int d = 0; d < 26; d++) {
        if (!(drives & (1u << d))) continue;
        wchar_t drv[4] = { (wchar_t)('A' + d), ':', '\\', 0 };
        UINT t = GetDriveTypeW(drv);
        if (t != DRIVE_FIXED && t != DRIVE_REMOTE) continue;
        char base[8]; snprintf(base, sizeof(base), "%c:/", 'A' + d);
        for (size_t s = 0; s < sizeof(suffixes) / sizeof(suffixes[0]); s++) {
            char root[SN_MAXPATH];
            sn_join(root, sizeof(root), base, suffixes[s]);
            if (try_root(root, win64_out)) { logf("Найдена игра: %s", root); return; }
        }
    }
}

/* ---- UE4SS ---- */
static int ue4ss_present(const char *win64) {
    char p[SN_MAXPATH];
    sn_join(p, sizeof(p), win64, "UE4SS.dll"); if (sn_file_exists(p)) return 1;
    sn_join(p, sizeof(p), win64, "ue4ss/UE4SS.dll"); if (sn_file_exists(p)) return 1;
    return 0;
}
static void get_mods_dir(const char *win64, char *out) {
    char p[SN_MAXPATH];
    sn_join(p, sizeof(p), win64, "ue4ss/UE4SS.dll");
    if (sn_file_exists(p)) { sn_join(out, SN_MAXPATH, win64, "ue4ss/Mods"); return; }
    sn_join(out, SN_MAXPATH, win64, "Mods");
}

static void ps_escape(const char *in, char *out, size_t n) {
    size_t j = 0;
    for (size_t i = 0; in[i] && j + 2 < n; i++) {
        if (in[i] == '\'') out[j++] = '\'';
        out[j++] = in[i];
    }
    out[j] = 0;
}

static int run_ps(const char *command) {
    char full[8192];
    snprintf(full, sizeof(full),
        "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command \"%s\"", command);
    wchar_t wcmd[8192]; u2w(full, wcmd, 8192);
    STARTUPINFOW si; ZeroMemory(&si, sizeof(si)); si.cb = sizeof(si);
    PROCESS_INFORMATION pi; ZeroMemory(&pi, sizeof(pi));
    if (!CreateProcessW(NULL, wcmd, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi))
        return -1;
    WaitForSingleObject(pi.hProcess, 180000);
    DWORD code = 1; GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
    return (int)code;
}

static int extract_zip(const char *zip, const char *dest) {
    char z[SN_MAXPATH * 2], d[SN_MAXPATH * 2], cmd[SN_MAXPATH * 4 + 256];
    ps_escape(zip, z, sizeof(z)); ps_escape(dest, d, sizeof(d));
    sn_mkdirs(dest);
    snprintf(cmd, sizeof(cmd), "Expand-Archive -LiteralPath '%s' -DestinationPath '%s' -Force", z, d);
    return run_ps(cmd);
}

static int copy_tree_contents(const char *src, const char *dst) {
    char s[SN_MAXPATH * 2], d[SN_MAXPATH * 2], cmd[SN_MAXPATH * 4 + 256];
    ps_escape(src, s, sizeof(s)); ps_escape(dst, d, sizeof(d));
    snprintf(cmd, sizeof(cmd),
        "Get-ChildItem -LiteralPath '%s' | Copy-Item -Destination '%s' -Recurse -Force", s, d);
    return run_ps(cmd);
}

static int download_file(const char *url, const char *dest) {
    wchar_t wurl[2048]; u2w(url, wurl, 2048);
    HINTERNET inet = InternetOpenW(L"SupralandOnlineSetup/1.0", INTERNET_OPEN_TYPE_PRECONFIG, NULL, NULL, 0);
    if (!inet) return 0;
    HINTERNET u = InternetOpenUrlW(inet, wurl, NULL, 0,
        INTERNET_FLAG_RELOAD | INTERNET_FLAG_SECURE | INTERNET_FLAG_IGNORE_CERT_CN_INVALID, 0);
    if (!u) { InternetCloseHandle(inet); return 0; }
    FILE *f = (FILE *)sn_open(dest, "wb");
    if (!f) { InternetCloseHandle(u); InternetCloseHandle(inet); return 0; }
    unsigned char buf[65536]; DWORD got = 0; long long total = 0; int ok = 1;
    while (InternetReadFile(u, buf, sizeof(buf), &got) && got > 0) {
        if (fwrite(buf, 1, got, f) != got) { ok = 0; break; }
        total += got;
        if ((total % (1024 * 512)) < (long long)got) logf("  загружено %lld КБ...", total / 1024);
    }
    fclose(f);
    InternetCloseHandle(u); InternetCloseHandle(inet);
    return ok && total > 100000;
}

/* find the dir to merge into Win64 (handles flat / ue4ss-subfolder / top-folder) */
static int find_ue4ss_root(const char *dir, char *out) {
    char p[SN_MAXPATH];
    const char *marks[] = { "dwmapi.dll", "UE4SS.dll", "ue4ss/UE4SS.dll" };
    for (int i = 0; i < 3; i++) {
        sn_join(p, sizeof(p), dir, marks[i]);
        if (sn_file_exists(p)) { snprintf(out, SN_MAXPATH, "%s", dir); return 1; }
    }
    /* one level of subfolders */
    wchar_t wdir[SN_MAXPATH], pat[SN_MAXPATH];
    u2w(dir, wdir, SN_MAXPATH);
    _snwprintf(pat, SN_MAXPATH - 1, L"%s\\*", wdir); pat[SN_MAXPATH - 1] = 0;
    WIN32_FIND_DATAW fd; HANDLE h = FindFirstFileW(pat, &fd);
    if (h == INVALID_HANDLE_VALUE) return 0;
    int found = 0;
    do {
        if (!(fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) continue;
        if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
        char sub[SN_MAXPATH], name[SN_MAXPATH];
        w2u(fd.cFileName, name, SN_MAXPATH);
        sn_join(sub, sizeof(sub), dir, name);
        if (find_ue4ss_root(sub, out)) { found = 1; break; }
    } while (FindNextFileW(h, &fd));
    FindClose(h);
    return found;
}

static int ensure_ue4ss(const char *win64, const char *exe_dir) {
    if (ue4ss_present(win64)) { logf("UE4SS уже установлен — пропускаю."); return 1; }
    logf("UE4SS не найден — устанавливаю %s...", UE4SS_VER);

    char zip[SN_MAXPATH]; zip[0] = 0;
    /* local zip next to the installer? */
    wchar_t wed[SN_MAXPATH], pat[SN_MAXPATH];
    u2w(exe_dir, wed, SN_MAXPATH);
    _snwprintf(pat, SN_MAXPATH - 1, L"%s\\UE4SS*.zip", wed); pat[SN_MAXPATH - 1] = 0;
    WIN32_FIND_DATAW fd; HANDLE h = FindFirstFileW(pat, &fd);
    if (h != INVALID_HANDLE_VALUE) {
        char name[SN_MAXPATH]; w2u(fd.cFileName, name, SN_MAXPATH);
        sn_join(zip, sizeof(zip), exe_dir, name);
        FindClose(h);
        logf("Использую локальный архив: %s", name);
    } else {
        wchar_t wtmp[SN_MAXPATH]; char tmp[SN_MAXPATH]; GetTempPathW(SN_MAXPATH, wtmp); w2u(wtmp, tmp, SN_MAXPATH); sn_normalize(tmp);
        sn_join(zip, sizeof(zip), tmp, "UE4SS_setup.zip");
        logf("Скачиваю UE4SS с GitHub...");
        if (!download_file(UE4SS_URL, zip)) {
            logf("Не удалось скачать UE4SS. Скачайте вручную:");
            logf("  %s", UE4SS_URL);
            logf("и положите UE4SS_v3.0.1.zip рядом с установщиком, затем повторите.");
            return 0;
        }
        logf("Загрузка завершена.");
    }

    wchar_t wtmpdir[SN_MAXPATH]; char tmpdir[SN_MAXPATH], extract[SN_MAXPATH];
    GetTempPathW(SN_MAXPATH, wtmpdir); w2u(wtmpdir, tmpdir, SN_MAXPATH); sn_normalize(tmpdir);
    sn_join(extract, sizeof(extract), tmpdir, "sonet_ue4ss_extract");
    /* clean previous extract */
    char rm[SN_MAXPATH * 2 + 128], esc[SN_MAXPATH * 2];
    ps_escape(extract, esc, sizeof(esc));
    snprintf(rm, sizeof(rm), "if (Test-Path -LiteralPath '%s') { Remove-Item -LiteralPath '%s' -Recurse -Force }", esc, esc);
    run_ps(rm);

    logf("Распаковываю UE4SS...");
    if (extract_zip(zip, extract) != 0) { logf("Ошибка распаковки UE4SS."); return 0; }
    char root[SN_MAXPATH];
    if (!find_ue4ss_root(extract, root)) { logf("Не нашёл UE4SS.dll в архиве."); return 0; }
    logf("Копирую UE4SS в папку игры...");
    if (copy_tree_contents(root, win64) != 0) { logf("Ошибка копирования UE4SS."); return 0; }
    if (!ue4ss_present(win64)) { logf("UE4SS.dll не появился после установки."); return 0; }
    logf("UE4SS установлен.");
    return 1;
}

/* ---- payload extraction (self) ---- */
static int extract_self_payload(const char *dest_mod_dir, const char *exe_path_utf8) {
    FILE *f = (FILE *)sn_open(exe_path_utf8, "rb");
    if (!f) { logf("Не открыть собственный exe."); return 0; }
    uint64_t off = 0;
    if (!sn_payload_locate(f, &off)) { fclose(f); logf("Полезная нагрузка не найдена в exe."); return 0; }
    int w = sn_payload_extract(f, off, dest_mod_dir);
    fclose(f);
    if (w < 0) { logf("Ошибка распаковки файлов мода."); return 0; }
    logf("Файлы мода установлены (%d шт.).", w);
    return 1;
}

/* ---- enable mod + config ---- */

static void enable_mod(const char *mods_dir) {
    char mod_dir[SN_MAXPATH]; sn_join(mod_dir, sizeof(mod_dir), mods_dir, MOD_NAME);
    /* enabled.txt */
    char en[SN_MAXPATH]; sn_join(en, sizeof(en), mod_dir, "enabled.txt");
    sn_write_text(en, "");
    /* mods.txt */
    char mt[SN_MAXPATH]; sn_join(mt, sizeof(mt), mods_dir, "mods.txt");
    char *old = sn_read_text(mt);
    char out[65536]; sn_mods_txt(old ? old : "", out, sizeof(out));
    sn_write_text(mt, out);
    free(old);
    logf("Мод включён (mods.txt + enabled.txt).");
}

static void configure_ini(const char *win64) {
    const char *cands[] = { "ue4ss/UE4SS-settings.ini", "UE4SS-settings.ini" };
    for (int i = 0; i < 2; i++) {
        char ini[SN_MAXPATH]; sn_join(ini, sizeof(ini), win64, cands[i]);
        if (!sn_file_exists(ini)) continue;
        char *old = sn_read_text(ini);
        if (!old) continue;
        char b1[65536], b2[65536], b3[65536];
        sn_ini_set(old, "ConsoleEnabled", "1", b1, sizeof(b1));
        sn_ini_set(b1, "GuiConsoleEnabled", "1", b2, sizeof(b2));
        sn_ini_set(b2, "GuiConsoleVisible", "1", b3, sizeof(b3));
        sn_write_text(ini, b3);
        free(old);
        logf("Консоль UE4SS включена (UE4SS-settings.ini).");
        return;
    }
}

static void make_shortcut(const char *mods_dir) {
    wchar_t desktop[SN_MAXPATH];
    if (SHGetFolderPathW(NULL, CSIDL_DESKTOPDIRECTORY, NULL, 0, desktop) != S_OK) return;
    char desk[SN_MAXPATH]; w2u(desktop, desk, SN_MAXPATH);
    char bat[SN_MAXPATH]; sn_join(bat, sizeof(bat), desk, "Supraland Online (мост).bat");
    /* bridge bat path with backslashes for cmd */
    char bridge_bat[SN_MAXPATH];
    snprintf(bridge_bat, sizeof(bridge_bat), "%s\\%s\\bridge\\run_bridge.bat", mods_dir, MOD_NAME);
    for (char *p = bridge_bat; *p; p++) if (*p == '/') *p = '\\';
    char content[SN_MAXPATH * 2];
    snprintf(content, sizeof(content), "@echo off\r\ncall \"%s\"\r\n", bridge_bat);
    sn_write_text(bat, content);
    logf("Ярлык моста создан на рабочем столе.");
}

/* Allow co-op traffic through Windows Firewall (TCP 27015). Without this the
 * host's bridge is often blocked on the Radmin adapter (Public profile) and
 * friends get stuck at "Connecting...". Writes a helper bat into the mod folder
 * and runs it elevated (one UAC prompt); the bat stays as a manual fallback
 * (right-click -> Run as administrator). Non-fatal if elevation is declined. */
static void add_firewall_rule(const char *mod_dir) {
    char bat[SN_MAXPATH]; sn_join(bat, sizeof(bat), mod_dir, "allow_firewall.bat");
    const char *content =
        "@echo off\r\n"
        "netsh advfirewall firewall delete rule name=\"Supraland Online\" >nul 2>&1\r\n"
        "netsh advfirewall firewall add rule name=\"Supraland Online\" dir=in action=allow protocol=TCP localport=27015\r\n"
        "netsh advfirewall firewall add rule name=\"Supraland Online\" dir=out action=allow protocol=TCP localport=27015\r\n";
    sn_write_text(bat, content);
    char esc[SN_MAXPATH * 2], cmd[SN_MAXPATH * 4 + 256];
    ps_escape(bat, esc, sizeof(esc));
    snprintf(cmd, sizeof(cmd),
        "try { Start-Process -FilePath '%s' -Verb RunAs -WindowStyle Hidden -Wait -ErrorAction Stop } catch { exit 1 }",
        esc);
    int rc = run_ps(cmd);
    if (rc == 0) {
        logf("Правило брандмауэра для TCP 27015 добавлено (Supraland Online).");
    } else {
        logf("Не удалось добавить правило брандмауэра автоматически.");
        logf("Запустите вручную: %s (правой кнопкой -> Запуск от имени администратора).", bat);
    }
}

/* Recursively remove a directory tree (used to clean an old mod version).
 * Uses PowerShell Remove-Item -Force, consistent with the other tree ops here.
 * Returns the PowerShell exit code (0 on success). */
static int remove_tree(const char *dir) {
    char esc[SN_MAXPATH * 2], cmd[SN_MAXPATH * 4 + 256];
    ps_escape(dir, esc, sizeof(esc));
    snprintf(cmd, sizeof(cmd),
        "if (Test-Path -LiteralPath '%s') { Remove-Item -LiteralPath '%s' -Recurse -Force -ErrorAction SilentlyContinue }",
        esc, esc);
    return run_ps(cmd);
}

/* ---- install worker ---- */
static DWORD WINAPI install_thread(LPVOID param) {
    char *exe_path = (char *)param;
    char exe_dir[SN_MAXPATH]; snprintf(exe_dir, sizeof(exe_dir), "%s", exe_path);
    char *slash = strrchr(exe_dir, '/'); if (!slash) slash = strrchr(exe_dir, '\\');
    if (slash) *slash = 0;

    logf("=== Установка Supraland Online ===");
    logf("Папка игры (Win64): %s", g_win64);

    if (!ensure_ue4ss(g_win64, exe_dir)) {
        PostMessageW(g_hwnd, WM_APP_DONE, 0, 0); free(exe_path); return 1;
    }
    char mods_dir[SN_MAXPATH]; get_mods_dir(g_win64, mods_dir);
    sn_mkdirs(mods_dir);
    char mod_dir[SN_MAXPATH]; sn_join(mod_dir, sizeof(mod_dir), mods_dir, MOD_NAME);
    logf("Папка модов: %s", mods_dir);

    /* Keep the user's pinned join-spawn point (so.setspawn) across a clean
     * reinstall: it lives in Scripts/spawn_point.json and is not in the payload,
     * so remove_tree would otherwise wipe it. Read it into memory, restore after. */
    char *saved_spawn = NULL;
    {
        char sp[SN_MAXPATH]; sn_join(sp, sizeof(sp), mod_dir, "Scripts/spawn_point.json");
        saved_spawn = sn_read_text(sp);
    }

    /* Detect an existing install and auto-remove an old version before laying
     * down the new one, so no stale files from previous releases survive. */
    char old_ver[64];
    int plan = sn_plan_install(mod_dir, MOD_VERSION, old_ver, sizeof(old_ver));
    if (plan == SN_INSTALL_CLEAN) {
        logf("Обнаружен установленный мод SupralandOnline (версия %s).", old_ver);
        logf("Устанавливаю новую версию %s — удаляю старую копию мода…", MOD_VERSION);
        remove_tree(mod_dir);
        if (sn_mod_installed(mod_dir)) {
            logf("Не удалось удалить старую копию мода. Закройте игру и мост, затем повторите.");
            if (saved_spawn) free(saved_spawn);
            PostMessageW(g_hwnd, WM_APP_DONE, 0, 0); free(exe_path); return 1;
        }
        logf("Старая версия удалена.");
    } else if (plan == SN_INSTALL_SAME) {
        logf("Мод версии %s уже установлен — обновляю файлы на месте.", MOD_VERSION);
    } else {
        logf("Устанавливаю Supraland Online %s (чистая установка).", MOD_VERSION);
    }

    if (!extract_self_payload(mod_dir, exe_path)) {
        if (saved_spawn) free(saved_spawn);
        PostMessageW(g_hwnd, WM_APP_DONE, 0, 0); free(exe_path); return 1;
    }
    if (saved_spawn) {
        char sp[SN_MAXPATH]; sn_join(sp, sizeof(sp), mod_dir, "Scripts/spawn_point.json");
        if (sn_write_text(sp, saved_spawn)) logf("Точка появления друзей (so.setspawn) сохранена.");
        free(saved_spawn);
    }
    enable_mod(mods_dir);
    configure_ini(g_win64);
    make_shortcut(mods_dir);
    add_firewall_rule(mod_dir);

    logf("");
    logf("=== Готово! ===");
    logf("1) Запустите мост: ярлык «Supraland Online (мост)» на рабочем столе.");
    logf("2) Запустите Supraland и загрузите сохранение.");
    logf("3) Хост: so.host (F7). Друг: so.join <Radmin-IP хоста> (F8).");
    logf("Все игроки должны быть в одной сети Radmin VPN.");
    PostMessageW(g_hwnd, WM_APP_DONE, 1, 0);
    free(exe_path);
    return 0;
}

/* ---- GUI ---- */
static void set_busy(int busy) {
    InterlockedExchange(&g_busy, busy);
    EnableWindow(g_install, !busy);
    EnableWindow(g_browse, !busy);
    EnableWindow(g_exit, !busy);
}

static int is_writable(const char *dir) {
    char probe[SN_MAXPATH];
    sn_join(probe, sizeof(probe), dir, ".sonet_write_test");
    FILE *f = (FILE *)sn_open(probe, "wb");
    if (!f) return 0;
    fclose(f);
    wchar_t w[SN_MAXPATH]; u2w(probe, w, SN_MAXPATH);
    DeleteFileW(w);
    return 1;
}

static void relaunch_elevated(void) {
    wchar_t wexe[SN_MAXPATH], wpath[SN_MAXPATH], params[SN_MAXPATH + 32];
    GetModuleFileNameW(NULL, wexe, SN_MAXPATH);
    u2w(g_win64, wpath, SN_MAXPATH);
    _snwprintf(params, SN_MAXPATH + 30, L"/win64 \"%s\"", wpath);
    params[SN_MAXPATH + 31] = 0;
    SHELLEXECUTEINFOW sei; ZeroMemory(&sei, sizeof(sei));
    sei.cbSize = sizeof(sei); sei.lpVerb = L"runas"; sei.lpFile = wexe;
    sei.lpParameters = params; sei.nShow = SW_SHOWNORMAL;
    if (ShellExecuteExW(&sei)) {
        logf("Запрашиваю права администратора (UAC)... Установка продолжится в новом окне.");
        PostQuitMessage(0);
    } else {
        logf("Не удалось получить права администратора. Запустите установщик от имени администратора.");
        MessageBoxW(g_hwnd, L"Нужны права администратора для записи в папку игры.\nЗапустите установщик от имени администратора.",
                    L"Supraland Online", MB_ICONERROR);
    }
}

static void start_install(void) {
    if (g_busy) return;
    if (!g_win64[0]) {
        MessageBoxW(g_hwnd, L"Игра не найдена. Нажмите «Обзор…» и укажите папку Supraland.",
                    L"Supraland Online", MB_ICONWARNING);
        return;
    }
    if (!is_writable(g_win64)) { relaunch_elevated(); return; }
    set_busy(1);
    wchar_t wexe[SN_MAXPATH]; GetModuleFileNameW(NULL, wexe, SN_MAXPATH);
    char *exe = (char *)malloc(SN_MAXPATH); w2u(wexe, exe, SN_MAXPATH);
    HANDLE th = CreateThread(NULL, 0, install_thread, exe, 0, NULL);
    if (th) CloseHandle(th);
    else { set_busy(0); free(exe); logf("Не удалось запустить поток установки."); }
}

static void browse_folder(void) {
    BROWSEINFOW bi; ZeroMemory(&bi, sizeof(bi));
    bi.hwndOwner = g_hwnd;
    bi.lpszTitle = L"Укажите папку игры Supraland (или папку Win64)";
    bi.ulFlags = BIF_RETURNONLYFSDIRS | BIF_NEWDIALOGSTYLE;
    LPITEMIDLIST pidl = SHBrowseForFolderW(&bi);
    if (!pidl) return;
    wchar_t wpath[SN_MAXPATH];
    if (SHGetPathFromIDListW(pidl, wpath)) {
        char path[SN_MAXPATH], win64[SN_MAXPATH];
        w2u(wpath, path, SN_MAXPATH);
        sn_normalize(path);
        if (sn_find_win64(path, win64, SN_MAXPATH)) {
            snprintf(g_win64, SN_MAXPATH, "%s", win64);
            set_path(g_win64); logf("Выбрана папка: %s", g_win64);
        } else {
            char exe[SN_MAXPATH]; sn_join(exe, sizeof(exe), path, "Supraland-Win64-Shipping.exe");
            if (sn_file_exists(exe)) {
                snprintf(g_win64, SN_MAXPATH, "%s", path);
                set_path(g_win64); logf("Выбрана папка Win64: %s", g_win64);
            } else {
                MessageBoxW(g_hwnd, L"В этой папке не найден Supraland-Win64-Shipping.exe.\nВыберите корневую папку игры или папку Win64.",
                            L"Supraland Online", MB_ICONWARNING);
            }
        }
    }
    CoTaskMemFree(pidl);
}

static void launch_bridge(void) {
    if (!g_win64[0]) return;
    char mods[SN_MAXPATH], bat[SN_MAXPATH];
    get_mods_dir(g_win64, mods);
    snprintf(bat, sizeof(bat), "%s/%s/bridge/run_bridge.bat", mods, MOD_NAME);
    for (char *p = bat; *p; p++) if (*p == '/') *p = '\\';
    wchar_t wbat[SN_MAXPATH], wdir[SN_MAXPATH];
    u2w(bat, wbat, SN_MAXPATH);
    char dir[SN_MAXPATH]; snprintf(dir, sizeof(dir), "%s\\%s\\bridge", mods, MOD_NAME);
    u2w(dir, wdir, SN_MAXPATH);
    ShellExecuteW(g_hwnd, L"open", wbat, NULL, wdir, SW_SHOWNORMAL);
}

static LRESULT CALLBACK WndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
    case WM_APP_LOG: {
        wchar_t *w = (wchar_t *)wp;
        if (w) { append_log(w); free(w); }
        return 0;
    }
    case WM_APP_PATH: {
        wchar_t *w = (wchar_t *)wp;
        if (w) { SetWindowTextW(g_path, w); free(w); }
        return 0;
    }
    case WM_APP_DONE: {
        set_busy(0);
        EnableWindow(g_bridge, TRUE);
        if (wp) MessageBoxW(hwnd,
            L"Установка завершена!\n\nЗапустите мост (ярлык на рабочем столе), затем игру.\nХост: so.host (F7) · Друг: so.join <IP> (F8).",
            L"Supraland Online", MB_ICONINFORMATION);
        else MessageBoxW(hwnd, L"Установка не завершена. Подробности в журнале выше.",
            L"Supraland Online", MB_ICONERROR);
        return 0;
    }
    case WM_COMMAND:
        switch (LOWORD(wp)) {
        case IDC_INSTALL: start_install(); return 0;
        case IDC_BROWSE: browse_folder(); return 0;
        case IDC_BRIDGE: launch_bridge(); return 0;
        case IDC_EXIT: PostQuitMessage(0); return 0;
        }
        break;
    case WM_CLOSE: DestroyWindow(hwnd); return 0;
    case WM_DESTROY: PostQuitMessage(0); return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

static HWND mk(const wchar_t *cls, const wchar_t *text, DWORD style, int x, int y, int w, int h, HWND parent, int id) {
    HWND c = CreateWindowW(cls, text, WS_CHILD | WS_VISIBLE | style, x, y, w, h, parent, (HMENU)(INT_PTR)id, NULL, NULL);
    SendMessageW(c, WM_SETFONT, (WPARAM)g_font, TRUE);
    return c;
}

int WINAPI wWinMain(HINSTANCE hInst, HINSTANCE hPrev, LPWSTR cmd, int show) {
    (void)hPrev; (void)cmd;
    CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    g_font = (HFONT)GetStockObject(DEFAULT_GUI_FONT);

    WNDCLASSW wc; ZeroMemory(&wc, sizeof(wc));
    wc.lpfnWndProc = WndProc; wc.hInstance = hInst;
    wc.lpszClassName = L"SupralandOnlineSetup";
    wc.hbrBackground = (HBRUSH)(COLOR_WINDOW + 1);
    wc.hCursor = LoadCursor(NULL, IDC_ARROW);
    wc.hIcon = LoadIcon(NULL, IDI_APPLICATION);
    RegisterClassW(&wc);

    g_hwnd = CreateWindowW(wc.lpszClassName, L"Supraland Online — установка кооп-мода",
        WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX,
        CW_USEDEFAULT, CW_USEDEFAULT, 660, 560, NULL, NULL, hInst, NULL);

    mk(L"STATIC", L"Установщик кооперативного мода для Supraland (через Radmin VPN).", 0, 16, 14, 610, 20, g_hwnd, 0);
    mk(L"STATIC", L"Папка игры (Win64):", 0, 16, 44, 200, 18, g_hwnd, 0);
    g_path = mk(L"EDIT", L"", WS_BORDER | ES_AUTOHSCROLL | ES_READONLY, 16, 64, 612, 24, g_hwnd, IDC_PATH);
    g_log = mk(L"EDIT", L"", WS_BORDER | WS_VSCROLL | ES_MULTILINE | ES_READONLY | ES_AUTOVSCROLL, 16, 98, 612, 330, g_hwnd, IDC_LOG);
    g_install = mk(L"BUTTON", L"Установить", BS_DEFPUSHBUTTON, 16, 440, 130, 34, g_hwnd, IDC_INSTALL);
    g_browse = mk(L"BUTTON", L"Обзор…", 0, 154, 440, 110, 34, g_hwnd, IDC_BROWSE);
    g_bridge = mk(L"BUTTON", L"Запустить мост", 0, 272, 440, 150, 34, g_hwnd, IDC_BRIDGE);
    g_exit = mk(L"BUTTON", L"Выход", 0, 518, 440, 110, 34, g_hwnd, IDC_EXIT);
    EnableWindow(g_bridge, FALSE);

    ShowWindow(g_hwnd, show);
    UpdateWindow(g_hwnd);

    /* Elevated relaunch passes the chosen Win64 path: /win64 "<path>" */
    int argc = 0; int auto_install = 0;
    LPWSTR *argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    if (argv) {
        for (int i = 1; i + 1 < argc; i++) {
            if (_wcsicmp(argv[i], L"/win64") == 0) {
                w2u(argv[i + 1], g_win64, SN_MAXPATH);
                sn_normalize(g_win64);
                auto_install = 1;
            }
        }
        LocalFree(argv);
    }

    if (auto_install && g_win64[0]) {
        set_path(g_win64);
        logf("Продолжаю установку с правами администратора...");
    } else {
        logf("Supraland Online — установщик. Ищу игру...");
        detect_game(g_win64);
        if (g_win64[0]) { set_path(g_win64); logf("Готово к установке. Нажмите «Установить»."); }
        else { set_path("(не найдена — нажмите «Обзор…»)"); logf("Игра не найдена автоматически. Укажите папку вручную."); }
    }

    if (auto_install) start_install();

    MSG msg;
    while (GetMessageW(&msg, NULL, 0, 0) > 0) {
        if (!IsDialogMessageW(g_hwnd, &msg)) {
            TranslateMessage(&msg); DispatchMessageW(&msg);
        }
    }
    CoUninitialize();
    return (int)msg.wParam;
}