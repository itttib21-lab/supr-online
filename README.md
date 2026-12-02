# Supraland Online

Кооперативный мультиплеер для **Supraland** через **Radmin VPN**: общий мир,
общий прогресс и видимые персонажи друзей.

Co-op multiplayer for **Supraland** over **Radmin VPN** — shared world state,
shared campaign progression, and visible friend avatars.

> 🇷 Русская версия ниже. 🇬 English follows.

---

## 🇷🇹 Русский

### Что это

Supraland — одиночная игра на Unreal Engine 4.26 без встроенного мультиплеера и
без античита. Этот мод добавляет кооператив в стиле «хост + друзья»:

- **Хост-авторитет.** Один игрок — хост, его мир главный. Друзья подключаются к
  его IP в Radmin VPN.
- **Синхронизация мира.** Двери, сундуки, монеты, переключатели, разрушаемые
  объекты, лифты, ключи и чекпоинты синхронизируются между всеми.
- **Катсцены и секретные проходы.** Скрытые двери/стены/полы и секреты
  синхронизируются; открытие секрета и запуск катсцены рассылаются как события
  (уведомление + возможность проиграть на клиентах), а найденные секреты копятся
  в общем прогрессе.
- **Враги и физические блоки.** Хост симулирует ИИ/физику и стримит позиции;
  друзья видят их как интерполированные «марионетки» (полная синхронизация).
- **Общий прогресс.** Способности, открытия и (опционально) монеты объединяются
  через конфликт-устойчивые структуры (CRDT), так что прогресс друзей складывается.
- **Персонажи друзей + здоровье + ники.** Друзья выглядят как клон персонажа хоста
  (та же модель), с плавной интерполяцией движения и показателями здоровья. Над
  головой каждого — его ник, и у каждого игрока свой цвет (стабильный по id).
- **Надёжность.** Авто-переподключение при обрыве и периодический полный снимок
  мира (`so.resync`) устраняют любой дрейф синхронизации.
- **Старт вместе (v0.7.8).** Подключившийся игрок автоматически появляется в
  точке старта хоста (начальный дом). Хост может закрепить точное место командой
  `so.setspawn` (сохраняется навсегда); `so.spawn` — телепорт по требованию.
- **Подключение из главного меню (v0.7.9).** Другу не нужно загружать сохранение:
  `so.join` / F8 прямо из меню сам открывает карту мира, ждёт загрузки и входит
  в игру к хосту (мир и прогресс приходят от хоста).
- **Точная синхронизация (v0.4.0).** Синхронизация часов хоста (NTP-подобная) —
  плавная интерполяция даже когда часы машин расходятся; адаптивный буфер под
  джиттер сети; авто-замер пинга/джиттера; отсечение неизменившихся позиций
  (экономия трафика) с кейфрейм-heartbeat; валидация интентов + rate-limit на хосте.
- **Чат, список игроков, статус, пинг, качество синка.**

### Как это работает (важно)

UE4SS (загрузчик модов для UE4) использует **статически встроенный Lua**, который
не экспортирует C-API Lua, поэтому обычную библиотеку сокетов (LuaSocket) нельзя
загрузить прямо в игру. Решение — **компаньон-мост** (`bridge`): отдельный
Lua-процесс, где сокеты работают, выполняет весь сетевой обмен по TCP через
Radmin VPN. Мод внутри игры читает/пишет объекты UE4 и обменивается состоянием с
мостом через локальный файловый «почтовый ящик». **Ничего компилировать не нужно**
(готовый рантайм моста собирается скриптом или берётся из Releases).

Сетевое ядро синхронизации **полностью покрыто тестами** (115 тестов, включая
реальный TCP, снимок мира из 2000 объектов и сходимость 5 игроков). См.
[`docs/LIMITATIONS.md`](docs/LIMITATIONS.md) — что проверено, а что требует
калибровки под вашу версию игры.

### Быстрый старт

**Самый простой способ (Windows):** скачайте и запустите
[`installer/SupralandOnline-Setup.exe`](installer/) — он сам найдёт игру, поставит
UE4SS, мод и мост с готовым сетевым рантаймом, включит мод и создаст ярлык моста.
Ничего компилировать не нужно. Каждый игрок запускает установщик один раз.

Вручную:

1. Установите **UE4SS** для Supraland и **Radmin VPN** (см. [`docs/INSTALL.md`](docs/INSTALL.md)
   и [`docs/RADMIN_SETUP.md`](docs/RADMIN_SETUP.md)). Все игроки — в одной сети Radmin.
2. Установите мод:
   ```powershell
   powershell -ExecutionPolicy Bypass -File install.ps1
   ```
   (или `python3 tools/install.py`). Скрипт скопирует мод и мост и включит мод.
3. Запустите мост: `bridge\run_bridge.bat` (оставьте окно открытым).
4. Запустите Supraland, загрузите сохранение и нажмите **F6** — откроется
   **видимый интерфейс** (панель поверх экрана): статус сессии, список игроков,
   монеты, пинг и подсказки клавиш. Управление — клавишами (кликабельных кнопок
   нет: UE4SS не поддерживает клики по виджетам из Lua):
   - Хост: **F7** (или `so.host` в консоли UE4SS)
   - Друг: **F8** (или `so.join <Radmin-IP-хоста>`)
   - Сменить ник: **F11** (печатай имя, Enter=ок, Esc=отмена) или `so.name <имя>`
   - Ещё раз **F6** — скрыть интерфейс.
5. Калибровка под вашу версию: `so.dumpactors`, `so.inspect <имя>`,
   `so.dumpplayer`, затем правьте `Scripts/game/bindings.lua`
   (см. [`docs/CALIBRATION.md`](docs/CALIBRATION.md)).

Команды: `so.menu` (панель), `so.help`, `so.status`, `so.chat <текст>`, `so.leave`.
Клавиши: **F6** интерфейс, **F7** хост, **F8** join, **F9** выйти, **F10** статус.
Если UMG-панель недоступна на вашей сборке, интерфейс автоматически рисуется
экранным текстом (запасной вариант) — статус и подсказки видны в любом случае.

### Честно о границах

Это **работающий каркас кооператива с проверенным сетевым ядром**, а не «волшебная
кнопка», идеально синхронизирующая каждую головоломку из коробки. Точные имена
классов/свойств Supraland отличаются между версиями, поэтому привязки мира и
прогресса нужно один раз откалибровать в игре (инструменты обнаружения прилагаются).
Подробности и список ограничений — в [`docs/LIMITATIONS.md`](docs/LIMITATIONS.md).

---

## 🇬🇧 English

### What it is

Supraland is a single-player Unreal Engine 4.26 game with no built-in multiplayer
and no anti-cheat. This mod adds host-and-friends co-op:

- **Host-authoritative.** One player hosts; their world is the source of truth.
  Friends connect to the host's Radmin VPN IP.
- **World sync.** Doors, chests, coins, switches, breakables, elevators, keys, and
  checkpoints replicate to everyone.
- **Cutscenes & secret passages.** Hidden doors/walls/floors and secrets sync;
  revealing a secret or starting a cutscene broadcasts a one-shot event (client
  notification + hookable playback), and discovered secrets pool into shared
  progression.
- **Enemies & physics blocks.** The host simulates AI/physics and streams
  transforms; friends see interpolated puppets (full synchronization).
- **Shared progression.** Abilities, discoveries, and (optionally) coins pool via
  conflict-free CRDTs, so friends' progress combines deterministically.
- **Friend avatars + health + nicknames.** Remote players render as clones of the
  host's character (same model) with smooth interpolation and health vitals. A
  floating nickname above each head is tinted with a stable per-player color.
- **Reliability.** Auto-reconnect on drops and periodic full-world keyframes
  (`so.resync`) heal any sync drift.
- **Join at the start (v0.7.8).** Joining players are teleported to the host's
  spawn point (the starting house). The host pins the exact spot with
  `so.setspawn` (persisted); `so.spawn` teleports on demand.
- **Join from the main menu (v0.7.9).** Friends don't need to load a save:
  `so.join` / F8 from the menu opens the world map itself, waits for the
  character, and joins the host (world + progression come from the host).
- **Precision sync (v0.4.0).** Host-reference clock sync (NTP-like) keeps
  interpolation smooth even when machines' wall clocks differ; an adaptive buffer
  absorbs network jitter; automatic ping/jitter measurement; unchanged-pose
  suppression (bandwidth savings) with a keyframe heartbeat; host-side intent
  validation + per-peer rate limiting.
- **Chat, player list, status, ping, sync quality.**
- **Visible in-game interface.** Press **F6** (or `so.menu`) for an on-screen
  panel: live session status, player list, coins, ping, and a controls reference.
  Defaults to a UMG panel (`config.ui.renderer="umg"`); on-screen text (`"text"`)
  is available as a fallback. **Change your nickname in-interface with F11**
  (type, Enter=ok, Esc=cancel) or `so.rename` / `so.name <name>`. Keyboard-driven
  (F6–F11) — UE4SS has no per-widget mouse-click hooks from Lua.

### How it works (important)

UE4SS embeds Lua **statically without exporting the Lua C API**, so LuaSocket
cannot be loaded inside the game. The solution is a **companion bridge**: a
standalone Lua process (where sockets work) that runs all TCP over Radmin VPN.
The in-game mod reads/writes UE4 actors and exchanges state with the bridge over a
local file mailbox. **No C++ compilation is required** (the bridge runtime is
built by a script or downloaded from Releases).

The sync core is **fully tested** (115 tests, including real TCP, a 2000-object
world snapshot, and 5-player convergence). See [`docs/LIMITATIONS.md`](docs/LIMITATIONS.md)
for what is verified vs. what needs per-version calibration.

### Quick start

**Easiest (Windows):** download and run
[`installer/SupralandOnline-Setup.exe`](installer/) — it finds the game, installs
UE4SS + the mod + the bridge (with a prebuilt network runtime), enables the mod,
and creates a bridge shortcut. No compiler needed. Each player runs it once.

Manually:

1. Install **UE4SS** for Supraland and **Radmin VPN** ([`docs/INSTALL.md`](docs/INSTALL.md),
   [`docs/RADMIN_SETUP.md`](docs/RADMIN_SETUP.md)). Everyone joins the same Radmin network.
2. Install the mod: `powershell -ExecutionPolicy Bypass -File install.ps1`
   (or `python3 tools/install.py`).
3. Start the bridge: `bridge\run_bridge.bat` (leave it open).
4. Launch Supraland, load your save, and press **F6** — the **visible interface**
   opens (an on-screen panel): session status, player list, coins, ping, and a
   controls reference. Drive it right from the panel:
   - Host: **F7** (or `so.host` in the UE4SS console)
   - Friend: **F8** (or `so.join <host-Radmin-IP>`)
   - Press **F6** again to hide the panel.
5. Calibrate for your game version with `so.dumpactors` / `so.inspect` /
   `so.dumpplayer`, then edit `Scripts/game/bindings.lua`
   ([`docs/CALIBRATION.md`](docs/CALIBRATION.md)).

Commands: `so.menu` (panel), `so.help`, `so.status`, `so.chat <text>`, `so.leave`.
Keys: **F6** interface, **F7** host, **F8** join, **F9** leave, **F10** status.
If the UMG panel is unavailable on your build, the interface falls back to
on-screen text automatically — status and hints stay visible either way.

### Honest scope

This is a **working co-op framework with a verified network core**, not a magic
button that perfectly syncs every puzzle out of the box. Supraland's exact class
and property names vary by version, so the world/progression bindings need a
one-time in-game calibration (discovery tools included). Details and limitations:
[`docs/LIMITATIONS.md`](docs/LIMITATIONS.md).

---

## Repository layout

```
mod/SupralandOnline/      UE4SS mod (Lua): sync core + UE4 bindings + UI
  Scripts/
    net/                  protocol + TCP transport (used by the bridge)
    sync/                 world, progression (CRDT), avatars, replication engine
    game/                 UE4SS adapter, bindings, discovery, bridge adapter
    ui/                   visible UMG interface (F6) + console commands + keybinds
bridge/                   companion bridge (standalone Lua + LuaSocket)
cppmod/                   optional single-process C++ transport (advanced)
installer/                one-click Windows installer (SupralandOnline-Setup.exe)
tests/                    unit + real-TCP + bridge integration tests
tools/                    build scripts, installer, simulator, packaging
docs/                     setup, architecture, protocol, limitations
```

## Develop / test

```bash
make toolchain     # build local Lua 5.4 + LuaSocket (Linux/macOS)
make test          # unit + loopback integration (110 tests)
make test-tcp      # real TCP + companion bridge integration (5 tests)
make test-all      # everything (115 tests)
make sim           # headless 5-player co-op demo over real TCP
make package       # build a release zip
```

### Live dashboard / Живая демонстрация

A browser dashboard drives the **real replication engine** so you can watch co-op
sync happen: friends join, world objects change, progression pools, and every
client converges to the host's authoritative state.

```bash
node tools/dashboard_server.js   # open the printed URL (port 3000)
```

Click the map to move the selected player, use the action buttons to open doors /
loot chests / collect coins / unlock abilities as any peer, and watch the sync
indicators turn green. This visualizes the same `sync/replication.lua` used
in-game (the TCP path is verified separately by the tests).

Живая панель в браузере управляет **настоящим движком синхронизации**: видно, как
друзья подключаются, объекты мира меняются, прогресс объединяется, а все клиенты
сходятся к состоянию хоста. Запустите `node tools/dashboard_server.js`.

## License

MIT (see [`LICENSE`](LICENSE)). Vendored LuaSocket (MIT) and json.lua (MIT) keep
their own licenses. Not affiliated with Supra Games. Use at your own risk; back
up your saves.