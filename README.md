# LumaBar

Лёгкая нативная служба для macOS Menu Bar на **Rust (0 внешних крейтов) + AppKit / AVFoundation / IOKit / ColorSync / ScreenCaptureKit / ServiceManagement**, объединяющая аппаратные живые обои и полноценное управление дисплеями (лёгкая замена BetterDisplay).

- **Бинарник:** ~649 КБ (Apple Silicon, arm64)
- **Память:** ~50 МБ RAM с загруженным `2560×1440` видео, `0%` CPU в фоне на автопаузе
- **Язык интерфейса:** автоматическое переключение **Русский / English** по языку macOS + хинты при наведении на каждую настройку

## Возможности

### 1. Вкладка `Display` / `Дисплей`
- **Яркость от `-50%` до `100%`**: `0..100%` — аппаратная яркость (Apple `DisplayServices` / внешний `DDC/CI` по `IOAVService`), ниже `0%` — ночное затемнение ниже аппаратного минимума через Color LUT.
- **Синхронизация яркости (`Sync all displays`)**: синхронная регулировка всех подключённых мониторов (ползунком и клавишами).
- **Быстрый переключатель `HDR`**: включение/выключение HDR в один клик на совместимых мониторах.
- **Пресеты**: `☀ Day`, `☾ Evening`, `⚡ Gaming` (автопереключение яркости, LUT, Night Shift и максимальной герцовки).
- **DDC/CI на Apple Silicon (`IOAVService`)**: аппаратная яркость, контраст, громкость, переключение видеовходов (`DP 1/2`, `HDMI 1/2/3`, `USB-C 1/2`), перевод монитора в `Standby` (`VCP 0xD6`) и автозатемнение при блокировке (`dim_on_lock`).
- **Режимы экрана и ориентация**: тумблер **`HiDPI`** с запоминанием предыдущего режима, избранные режимы (`★`), список всех режимов, **поворот (`0° / 90° / 180° / 270°`)**, кнопка **Make Main** (назначить основным экраном) и **защита режима** после сна/переподключения.

### 2. Вкладка `Color & Tools` / `Цвет и Инструменты`
- **Color LUT & Temperature**: `Contrast`, `Gain`, `Gamma` и `Warmth` (цветовая температура) через раздельные R/G/B-таблицы `CGSetDisplayTransferByTable`.
- **Hardware RGB Gain (DDC/CI)**: аппаратные каналы `Red` / `Green` / `Blue` (`VCP 0x16/0x18/0x1A`) на матрице внешнего монитора.
- **Night Shift (`CoreBrightness`)**: включение и регулировка интенсивности системного macOS Night Shift.
- **ICC Color Profiles (`ColorSync`)**: выбор любого установленного цветового профиля дисплея и сброс на заводской.
- **Виртуальные экраны (`CGVirtualDisplay`)**: создание и отключение нативных HiDPI Dummy-мониторов (`16:9 QHD`, `16:9 4K`, `16:10`) без драйверов.
- **Окно PiP (`ScreenCaptureKit`)**: плавающее поверх всех окон масштабируемое зеркало выбранного (или виртуального) дисплея.

### 3. Вкладка `Wallpapers` / `Живые обои`
- Аппаратное бесшовное зацикливание видео (`.mp4`, `.mov`, `.m4v`) на уровне рабочего стола (`AVQueuePlayer` + `AVPlayerLooper`, не мешает засыпанию дисплея).
- Индивидуальные обои, масштаб (`Fill` / `Fit`), скорость (`0.5×–1.5×`) и звук для каждого монитора.
- Умная автопауза: при полноэкранном/развёрнутом окне на мониторе, при работе от батареи и опция **Keep playing on lock screen** (не ставить на паузу при блокировке).
- В `scripts/animate_wallpaper.swift` включён нативный Metal + `AVAssetWriter` генератор бесшовных видеолупов из статичной фотографии.

### Общее
- Нативный полупрозрачный **OSD HUD** и перехват системных клавиш яркости/звука для внешнего монитора под курсором (требует разрешение **Accessibility / Универсальный доступ**).
- **Launch at Login (`SMAppService`)** в футере.
- Автоматический **импорт настроек из BetterDisplay** (`~/Library/Preferences/pro.betterdisplay.BetterDisplay.plist`).

## Сборка и установка

Требуется macOS 13+ (Apple Silicon), Xcode Command Line Tools (`clang`) и Rust (`cargo`).

```bash
./scripts/bundle.sh
cp -R dist/LumaBar.app /Applications/
open /Applications/LumaBar.app
```

### CLI

```bash
/Applications/LumaBar.app/Contents/MacOS/lumabar --status
/Applications/LumaBar.app/Contents/MacOS/lumabar --import-betterdisplay
/Applications/LumaBar.app/Contents/MacOS/lumabar --wallpaper /path/to/loop.mp4
/Applications/LumaBar.app/Contents/MacOS/lumabar --version
```

Конфигурация сохраняется в `~/Library/Application Support/LumaBar/config.json`.
