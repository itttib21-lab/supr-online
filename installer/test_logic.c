/* test_logic.c — Linux unit tests for the portable installer logic.
 * Build: gcc -O2 -o test_logic test_logic.c sonet_logic.c
 * Run:   ./test_logic [payload_file]   (payload test optional) */
#include "sonet_logic.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures = 0, checks = 0;
#define OK(cond, msg) do { checks++; if (!(cond)) { failures++; printf("  FAIL: %s\n", msg); } } while (0)
#define EQS(a, b) do { checks++; if (strcmp((a),(b)) != 0) { failures++; printf("  FAIL: '%s' != '%s'\n", (a), (b)); } } while (0)

static void write_file(const char *path, const char *content) {
    char parent[SN_MAXPATH]; snprintf(parent, sizeof(parent), "%s", path);
    char *s = strrchr(parent, '/'); if (s) { *s = 0; sn_mkdirs(parent); }
    FILE *f = fopen(path, "wb"); if (f) { fputs(content, f); fclose(f); }
}

int main(int argc, char **argv) {
    printf("== path helpers ==\n");
    char p[SN_MAXPATH];
    snprintf(p, sizeof(p), "C:\\Steam\\steamapps"); sn_normalize(p);
    EQS(p, "C:/Steam/steamapps");
    char j[SN_MAXPATH];
    sn_join(j, sizeof(j), "C:/Steam", "steamapps/common"); EQS(j, "C:/Steam/steamapps/common");
    sn_join(j, sizeof(j), "C:/Steam/", "/steamapps"); EQS(j, "C:/Steam/steamapps");

    printf("== vdf parsing (new format) ==\n");
    const char *vdf_new =
        "\"libraryfolders\"\n{\n\t\"0\"\n\t{\n\t\t\"path\"\t\t\"C:\\\\Program Files (x86)\\\\Steam\"\n\t\t\"label\"\t\t\"\"\n\t}\n"
        "\t\"1\"\n\t{\n\t\t\"path\"\t\t\"D:\\\\SteamLibrary\"\n\t}\n}\n";
    char libs[SN_MAXLIBS][SN_MAXPATH];
    int n = sn_vdf_libraries(vdf_new, libs, SN_MAXLIBS);
    OK(n == 2, "two libraries");
    if (n >= 1) EQS(libs[0], "C:/Program Files (x86)/Steam");
    if (n >= 2) EQS(libs[1], "D:/SteamLibrary");

    printf("== vdf parsing (old format) ==\n");
    const char *vdf_old = "\"LibraryFolders\"\n{\n\t\"TimeNextStatsReport\"\t\t\"123\"\n\t\"ContentStatsID\"\t\t\"456\"\n"
        "\t\"1\"\t\t\"D:\\\\Games\\\\Steam\"\n\t\"2\"\t\t\"E:\\\\SteamLib\"\n}\n";
    n = sn_vdf_libraries(vdf_old, libs, SN_MAXLIBS);
    OK(n == 2, "two old-format libraries");
    if (n >= 1) EQS(libs[0], "D:/Games/Steam");
    if (n >= 2) EQS(libs[1], "E:/SteamLib");

    printf("== game location ==\n");
    const char *root = "/tmp/sonet_test_game";
    char exe[SN_MAXPATH];
    snprintf(exe, sizeof(exe), "%s/Supraland/Binaries/Win64/Supraland-Win64-Shipping.exe", root);
    write_file(exe, "MZ");
    char win64[SN_MAXPATH];
    OK(sn_find_win64(root, win64, sizeof(win64)) == 1, "found win64");
    EQS(win64, "/tmp/sonet_test_game/Supraland/Binaries/Win64");
    OK(sn_find_win64("/tmp/sonet_nonexistent_xyz", win64, sizeof(win64)) == 0, "missing root rejected");

    printf("== mods.txt ==\n");
    char out[65536];
    sn_mods_txt("ConsoleEnablerMod : 1\nBPModLoaderMod : 1\n", out, sizeof(out));
    OK(strstr(out, "SupralandOnline : 1") != NULL, "appended");
    OK(strstr(out, "ConsoleEnablerMod : 1") != NULL, "kept others");
    sn_mods_txt("SupralandOnline : 0\nOther : 1\n", out, sizeof(out));
    OK(strstr(out, "SupralandOnline : 1") != NULL, "enabled existing");
    OK(strstr(out, "SupralandOnline : 0") == NULL, "old disabled line gone");
    sn_mods_txt("SupralandOnlineFoo : 1\n", out, sizeof(out));
    OK(strstr(out, "SupralandOnlineFoo : 1") != NULL, "prefix not clobbered");
    OK(strstr(out, "SupralandOnline : 1") != NULL, "real entry appended");

    printf("== ini set ==\n");
    sn_ini_set("ConsoleEnabled = 0\nGuiConsoleEnabled = 1\n", "ConsoleEnabled", "1", out, sizeof(out));
    OK(strstr(out, "ConsoleEnabled = 1") != NULL, "replaced value");
    OK(strstr(out, "ConsoleEnabled = 0") == NULL, "old value gone");
    OK(strstr(out, "GuiConsoleEnabled = 1") != NULL, "kept other key");
    sn_ini_set("[Section]\nFoo = 2\n", "GuiConsoleVisible", "1", out, sizeof(out));
    OK(strstr(out, "GuiConsoleVisible = 1") != NULL, "appended missing key");

    printf("== version compare ==\n");
    OK(sn_version_cmp("0.4.0", "0.4.0") == 0, "equal versions");
    OK(sn_version_cmp("0.3.0", "0.4.0") < 0, "older < newer");
    OK(sn_version_cmp("0.5.0", "0.4.0") > 0, "newer > older");
    OK(sn_version_cmp("0.4.0", "0.10.0") < 0, "numeric not lexicographic");
    OK(sn_version_cmp("1.0", "1.0.0") == 0, "missing components are 0");
    OK(sn_version_cmp("v0.4.0", "0.4.0") == 0, "leading v ignored");
    OK(sn_version_cmp("0.4.1", "0.4.0") > 0, "patch bump");

    printf("== installed version detection ==\n");
    system("rm -rf /tmp/sonet_modver_*");
    char mv[64];
    /* fresh: nothing installed */
    OK(sn_mod_installed("/tmp/sonet_modver_fresh") == 0, "empty dir not installed");
    OK(sn_plan_install("/tmp/sonet_modver_fresh", "0.4.0", mv, sizeof(mv)) == SN_INSTALL_FRESH, "fresh plan");
    /* version.txt marker */
    write_file("/tmp/sonet_modver_txt/version.txt", "0.3.0\n");
    OK(sn_mod_installed("/tmp/sonet_modver_txt") == 1, "version.txt marks install");
    OK(sn_read_mod_version("/tmp/sonet_modver_txt", mv, sizeof(mv)) == 1, "read version.txt");
    EQS(mv, "0.3.0");
    OK(sn_plan_install("/tmp/sonet_modver_txt", "0.4.0", mv, sizeof(mv)) == SN_INSTALL_CLEAN, "older -> clean");
    EQS(mv, "0.3.0");
    /* protocol.lua fallback (pre-version.txt installs) */
    write_file("/tmp/sonet_modver_lua/Scripts/main.lua", "-- mod\n");
    write_file("/tmp/sonet_modver_lua/Scripts/net/protocol.lua",
               "local P = {}\nP.VERSION = 2\nP.MOD_VERSION = \"0.2.0\"\nreturn P\n");
    OK(sn_mod_installed("/tmp/sonet_modver_lua") == 1, "main.lua marks install");
    OK(sn_read_mod_version("/tmp/sonet_modver_lua", mv, sizeof(mv)) == 1, "parse protocol.lua");
    EQS(mv, "0.2.0");
    OK(sn_plan_install("/tmp/sonet_modver_lua", "0.4.0", mv, sizeof(mv)) == SN_INSTALL_CLEAN, "lua version older -> clean");
    /* version.txt wins over protocol.lua */
    write_file("/tmp/sonet_modver_both/version.txt", "0.4.0\n");
    write_file("/tmp/sonet_modver_both/Scripts/main.lua", "-- mod\n");
    write_file("/tmp/sonet_modver_both/Scripts/net/protocol.lua", "P.MOD_VERSION = \"0.1.0\"\n");
    OK(sn_read_mod_version("/tmp/sonet_modver_both", mv, sizeof(mv)) == 1, "both markers read");
    EQS(mv, "0.4.0");
    OK(sn_plan_install("/tmp/sonet_modver_both", "0.4.0", mv, sizeof(mv)) == SN_INSTALL_SAME, "same version -> in place");
    /* installed but no version info anywhere -> clean install */
    write_file("/tmp/sonet_modver_nover/Scripts/main.lua", "-- ancient mod\n");
    OK(sn_plan_install("/tmp/sonet_modver_nover", "0.4.0", mv, sizeof(mv)) == SN_INSTALL_CLEAN, "unknown version -> clean");
    EQS(mv, "unknown");
    /* downgrade also cleans (different version) */
    write_file("/tmp/sonet_modver_newer/version.txt", "0.9.0\n");
    OK(sn_plan_install("/tmp/sonet_modver_newer", "0.4.0", mv, sizeof(mv)) == SN_INSTALL_CLEAN, "different/newer -> clean");
    system("rm -rf /tmp/sonet_modver_*");

    printf("== payload round-trip ==\n");
    if (argc > 1) {
        FILE *f = fopen(argv[1], "rb");
        OK(f != NULL, "payload opens");
        if (f) {
            uint64_t off = 0;
            OK(sn_payload_locate(f, &off) == 1, "trailer located");
            int w = sn_payload_extract(f, off, "/tmp/sonet_payload_out");
            OK(w > 0, "files extracted");
            printf("  extracted %d files\n", w);
            OK(sn_file_exists("/tmp/sonet_payload_out/Scripts/main.lua"), "main.lua present");
            OK(sn_file_exists("/tmp/sonet_payload_out/enabled.txt"), "enabled.txt present");
            OK(sn_file_exists("/tmp/sonet_payload_out/bridge/runtime/lua.exe"), "runtime lua.exe present");
            OK(sn_read_mod_version("/tmp/sonet_payload_out", mv, sizeof(mv)) == 1, "payload version.txt readable");
            printf("  payload mod version: %s\n", mv);
            fclose(f);
        }
    } else {
        printf("  (skipped: no payload file argument)\n");
    }

    printf("\n%d checks, %d failures\n", checks, failures);
    return failures ? 1 : 0;
}