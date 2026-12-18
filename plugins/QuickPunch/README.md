# REAPER QuickPunch (Pro Tools QuickPunch for REAPER)

Кроссплатформенное расширение для REAPER — аналог **QuickPunch** из Pro Tools с открытым исходным кодом.

## Возможности
- Буферизация аудио **с момента нажатия Play** (вытягивание левого края айтема влево до точки старта воспроизведения; при записи со стопа буфер не добавляется).
- **Mid-recording seek (клик по ruler во время записи)**: QuickPunch сохраняет исходный pre-roll только для сегмента, начатого в исходной позиции, и не приклеивает старые аудиоданные к сегменту после seek. LiveWaveScale начинает новую визуальную волну в новой позиции при перемещении транспорта вперёд или назад; после punch-out QuickPunch собирает свежий pre-roll для следующего punch-in.
- Нативная поддержка **FLAC** и **WAV** (24-bit).
- Полная совместимость с **`Input FX`**: при включённом Input Monitoring и `JS: REAPER QuickPunch Input FX Tap` в конце цепочки буфер пишется с обработкой; иначе используется аппаратный вход.
- Семпл-точное выравнивание стыка по форме волны (корреляция Пирсона + микро-кроссфейд).
- **0% нагрузки** на аудиопоток, когда нет совместимых вооружённых аудиотреков.
- **`Unlimited (from Play start)`** по умолчанию или фиксированный предел `0.1–300` секунд.
- Отдельный шаг **`QuickPunch Finalize`** в Undo History, совместимый с последующим Auto Strip Silence.
- Настройки через **ReaImGui** (`Options → REAPER QuickPunch → Settings…`).

## Режимы хранения файлов

### Full Undo (по умолчанию)
Сохраняются исходная запись и QuickPunch `-pre` файл. Полностью работают `Recorded media`, `QuickPunch Finalize` и отмена Strip Silence.

### Save disk space
После успешного создания и подключения `-pre` исходная запись удаляется, если её не использует другой take. На диске остаётся один файл. Undo Strip Silence продолжает работать, но возврат к **`Recorded media`** в этом режиме невозможен.

## Установка через ReaPack
1. Подключите общий репозиторий набора (см. [главную страницу](../../README.md)).
2. Откройте **`Extensions → ReaPack → Browse packages`** и найдите:
   - **`REAPER QuickPunch`** — основной плагин и companion-скрипт `QuickPunch Settings.lua`;
   - **`REAPER QuickPunch Input FX Tap`** — опциональный JSFX для записи преролла с Input FX.
3. Выделите нужные пакеты → ПКМ → **Install** → **Apply** → перезапустите REAPER.

Для окна Settings требуется **ReaImGui** (из стандартного репозитория ReaTeam Extensions).

## Ручная установка (macOS)
1. Скопируйте `macos/reaper_quickpunch.dylib` в `~/Library/Application Support/REAPER/UserPlugins/`.
2. Скопируйте `scripts/QuickPunch Settings.lua` в `~/Library/Application Support/REAPER/Scripts/QuickPunch/`.
3. При необходимости установите `effects/QuickPunch_InputFX_Tap` в `Effects/` и выполните:
   ```bash
   codesign -s - --force ~/Library/Application\ Support/REAPER/UserPlugins/reaper_quickpunch.dylib
   ```
4. Перезапустите REAPER.

## Ручная установка (Windows x64)
1. Скопируйте `windows/reaper_quickpunch-x64.dll` в `%APPDATA%\REAPER\UserPlugins\`.
2. Скопируйте `scripts/QuickPunch Settings.lua` в `%APPDATA%\REAPER\Scripts\QuickPunch\`.
3. Перезапустите REAPER.

## Использование
Меню **`Options → REAPER QuickPunch`**:
- `Enable QuickPunch` — включает/выключает плагин;
- `Unlimited (from Play start)` — переключает безлимитный преролл;
- `Settings…` — открывает ReaImGui-окно с длиной преролла и режимом хранения.

Нажмите **Play**, затем на лету **Record**, остановите запись и потяните левый край айтема влево.
