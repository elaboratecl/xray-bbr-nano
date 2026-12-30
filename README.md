# xray-bbr-nano

**Ультракомпактный WSL2 Linux `6.18` BBRv1 + `tc fq` ускоритель для Windows (`< 50 МБ` ОЗУ) + нативный клиент `XTLS/Xray-core` (`VLESS + RAW + REALITY + xtls-rprx-vision`) с постоянным XUDP-носителем и охотником за чистым ECMP-маршрутом.**

> **English summary:** Ultra-slim (`<50 MB` idle RAM) WSL2 Linux `6.18` BBRv1+`fq` network appliance for Windows that fixes Windows TCP CUBIC upload collapse under ISP DPI/packet loss and eliminates Discord 60-second UDP port-rotation ping spikes (`250–1200 ms` -> flat `54–58 ms`, `0.0%` loss under 1440p60 streaming). Zero WinDivert / zero kernel drivers (100% FACEIT & Vanguard safe), 100% genuine `VLESS + REALITY + xtls-rprx-vision` on the wire.

---

## Зачем это нужно?

1. **На Windows нет полноценного `BBRv1 + tc fq`.** Штатный CUBIC при малейших потерях/переупорядочивании пакетов на ТСПУ проваливает выгрузку с `450 Мбит/с` до `1–40 Мбит/с`, а штатный WSL2 «из коробки» съедает **`~950–1020 МБ` ОЗУ** ради одного бинарника.
2. **Discord каждые 60 секунд ротирует локальный UDP-порт (`make-before-break`).** Обычные клиенты каждую минуту открывают новый TCP+REALITY сокет до VPS, заново попадая в лотерею ТСПУ/ECMP-очередей (`100–350 мс` пики и провалы демки в `144p`).
3. **Тихий PMTU blackhole в Hyper-V WinNAT.** Если у провайдера Path MTU меньше `1500` (например `1460` на Ростелекоме), `WinNAT` режет `ICMP Fragmentation Needed` до WSL2.
4. **Безопасно для античитов и анти-ТСПУ.** Никакого `WinDivert`, драйверов и нестандартных протоколов — на проводе 100% оригинальный `XTLS/Xray-core` (`VLESS + RAW + REALITY + xtls-rprx-vision + uTLS`).

---

## Реальные замеры (тариф 300/450 Мбит/с, Ростелеком -> VPS Франкфурт)

| Метрика | Обычный Windows `v2rayN` (CUBIC) | Обычный WSL2 + Xray | **`xray-bbr-nano`** |
| :--- | :---: | :---: | :---: |
| **Загрузка / Выгрузка (Speedtest)** | `215–308` / `3–47 Мбит/с` | `308` / `445 Мбит/с` | **`308.9` / `447.9 Мбит/с`** (100% тарифа) |
| **ОЗУ `vmmemWSL` (простой / под войсом)** | — | `953–1020 МБ` | **`46.8 МБ` / `76.9 МБ`** |
| **Discord Voice + 1440p60 стрим** | пики `300–1200 мс`, сред. `99+ мс` | пики `250–350 мс` каждые 60с | **ровная линия `54–58 мс`, `0.0%` потерь** |
| **TCP-сокетов до VPS за 6 ротаций Discord** | `6+` (новый хендшейк каждую мин.) | `6+` | **`1` (единый XUDP-носитель)** |
| **FACEIT / Vanguard Anti-Cheat** | Безопасно | Безопасно | **Безопасно (0 драйверов)** |

---

## Архитектура

```mermaid
flowchart LR
    App["Браузер / Игры / Discord"] --> Tun["v2rayN (xray_tun)"]
    Tun -->|"127.0.0.1:10810 (VLESS RAW)"| Nano["WSL2 bbr-xray (<50 MB RAM)<br/>Linux 6.18 Nano + BBRv1 + tc fq + quickack"]
    Nano -->|"Bulk TCP: 1-to-1 REALITY Vision<br/>(до 500 Мбит/с)"| VPS["Ваш VPS (3x-ui / Xray REALITY)"]
    Nano -->|"Discord/Games UDP: Единый XUDP-носитель<br/>SO_PRIORITY=6 + DSCP EF + TCP_INFO self-heal"| VPS
    VPS -->|"1 мс (Франкфурт)"| Net["Discord / Интернет"]
```

### Ключевые оптимизации внутри
- **Нано-ядро Linux `6.18` (`bzImage-nano`, ~2.9 МБ, Intel + AMD):** `CONFIG_SMP=n`, `CONFIG_SLUB_TINY=y`, `CONFIG_COMPACTION=y`, `CONFIG_CPU_MITIGATIONS=n`, буферы `hv_netvsc` `RX=1MB / TX=1MB / VRSS=1` (0 TX-дропов), встроенные `BBRv1` и `tc fq`.
- **Разблокировка 500 Мбит/с в 128 МБ VM:** принудительный `net.ipv4.tcp_mem = 16384 24576 32768` + `vm.percpu_pagelist_high_fraction = 10000`.
- **Live Split-Lane Dual-Carrier XUDP (`VoiceLane` + `MediaLane` с XUDP `GlobalID`-миграцией):** классифицирует Discord Voice (`60–240 Б`) и демку 1080p/1440p60 (`>90 КБ/с`, `>350 Б`) по каждой сессии и бесшовно переносит тяжёлое видео на `MediaLane` через нативный `GlobalID` — голос остаётся на чистом `VoiceLane` даже на одном и том же `IP:Port` сервера Discord.
- **Zero-Blip Shadow Carrier + Happy-Eyeballs Bulk ECMP Racing:** при первых признаках джиттера заранее прогревает теневой чистый `~50 мс` носитель, а для браузера/YouTube/загрузок делает ступенчатую гонку ECMP (`fastRTT+18 мс`), срезая вечерний TTFB в 3–4 раза.
- **Call-Aware Bulk Upload Pacing (`SO_MAX_PACING_RATE`):** во время активного звонка/игры плавно дозирует фоновые bulk-аплоады (`32 Мбит/с` на поток), а при выходе из звонка мгновенно возвращает `450+ Мбит/с`.
- **Multi-VPS Smart Pool & Quality Failover (`backups[]`):** резервные REALITY-серверы с автопереключением при обрыве или затяжной деградации пинга и плавным возвратом на Primary без смены ключа в `v2rayN`.
- **Встроенная Live веб-панель (`http://127.0.0.1:10811`):** прямо внутри `xray-nano` (`<1 МБ` ОЗУ) — графики RTT/джиттера и скорости за 120с, переключение серверов, `Re-hunt ECMP`, счётчики миграций и добавление `vless://` в 1 клик.

---

## Быстрая установка (QoL — 1 команда)

> Требования: Windows 10/11 x64 с включённым WSL2 (`wsl --install --no-distribution`), рабочий `vless://` REALITY-ключ (`xtls-rprx-vision`) и клиент вроде `v2rayN` / `Hiddify` / `NekoRay`.

### Способ 1 — PowerShell (от имени Администратора)
```powershell
irm https://raw.githubusercontent.com/elaboratecl/xray-bbr-nano/main/scripts/install.ps1 | iex
```

### Способ 2 — Офлайн-архив из Releases
1. Скачайте **`xray-bbr-nano-windows.zip`** со страницы [Releases](https://github.com/elaboratecl/xray-bbr-nano/releases/latest).
2. Распакуйте в любую папку и запустите двойным кликом **`setup.bat`**.

### Что сделает установщик автоматически
1. Проверит наличие **WSL2** (если не установлен — предложит установить в 1 клик через `wsl --install --no-distribution`).
2. Предложит режим: **`Nano Mode (<50 МБ ОЗУ)`** или **`Coexist Mode`** (не трогает существующий `.wslconfig`, если вы используете Docker/Ubuntu в WSL2; перед изменением один раз сохранит оригинал в `.wslconfig.bak.orig`).
3. Автоматически подхватит **`vless://...`** REALITY-ссылку из буфера обмена (или примет вставку вручную, включая кастомные ID 1–30 символов UUIDv5 и любые эмодзи в `#remark`) — сам распарсит IP, UUID, SNI, PublicKey, ShortId, SpiderX, Fingerprint и создаст чистый `xray-nano.json`.
4. Закрепит постоянный прямой **`/32`-маршрут** до вашего VPS через физический адаптер (исключая Radmin/Wintun/WireGuard/WARP и т.д.), чтобы режим TUN в `v2rayN` / `Happ` / `Hiddify` / `sing-box` никогда не уходил в петлю маршрутизации.
5. Измерит **точный Path MTU** вашего провайдера (`DF ping` бинарным поиском) и **базовый пинг до VPS** для калибровки `fastRTTMs`.
6. Скачает и проверит по **SHA-256** воспроизводимые артефакты из GitHub Releases (`bzImage-nano`, `xray-nano`, `rootfs-mini.tar.gz`).
7. Настроит автозапуск через Планировщик Windows (`Xray-BBR-Nano`, скрытый запуск, приоритет `AboveNormal`, автоперезапуск) и при неактивном `wslrelay` автоматически поднимет мост `netsh portproxy` (с автообновлением IP после каждой перезагрузки Windows).
8. Сгенерирует универсальный локальный ключ `vless://<uuid>@127.0.0.1:10810?encryption=none&security=none&type=tcp#...` и **сразу скопирует его в буфер обмена** — останется нажать `Ctrl+V` в `v2rayN` / `Happ` / `Hiddify` / `NekoRay` и выбрать новый профиль!

---

## Управление (QoL CLI)

После установки в папке установки (по умолчанию `C:\xray-bbr-nano`) доступен менеджер:

```powershell
# Интерактивное меню
powershell -File C:\xray-bbr-nano\xray-bbr-ctl.ps1

# Быстрые команды
powershell -File C:\xray-bbr-nano\xray-bbr-ctl.ps1 status       # ОЗУ, Voice/Media lanes, Failover pool, BBR/fq
powershell -File C:\xray-bbr-nano\xray-bbr-ctl.ps1 ui           # Открыть живую веб-панель (http://127.0.0.1:10811)
powershell -File C:\xray-bbr-nano\xray-bbr-ctl.ps1 bench        # Бенчмарк пинга, джиттера и скорости (+ Markdown таблица)
powershell -File C:\xray-bbr-nano\xray-bbr-ctl.ps1 update       # Автообновление с GitHub Releases по SHA-256
powershell -File C:\xray-bbr-nano\xray-bbr-ctl.ps1 add-backup   # Добавить резервный VPS (hot-reload без обрыва звонка!)
powershell -File C:\xray-bbr-nano\xray-bbr-ctl.ps1 doctor       # Полная самодиагностика (порты, PMTU, /32 маршруты, логи)
powershell -File C:\xray-bbr-nano\xray-bbr-ctl.ps1 import-link  # Сменить основной VPS по новой vless:// ссылке
powershell -File C:\xray-bbr-nano\xray-bbr-ctl.ps1 key          # Показать и скопировать ключ для v2rayN
powershell -File C:\xray-bbr-nano\xray-bbr-ctl.ps1 restart      # Перезапустить
```

Удаление в 1 клик (с автоматическим восстановлением резервной копии `.wslconfig`):
```powershell
powershell -ExecutionPolicy Bypass -File C:\xray-bbr-nano\uninstall.ps1
```

---

## Опционально: тюнинг вашего Linux VPS (рекомендуется)

Чтобы убрать Delayed ACK (`+20–40 мс`), ошибки `UdpRcvbufErrors` на демке экрана и выдать приоритет `x-ui` (не перезапускает `x-ui` и не рвёт текущие подключения других пользователей):

```bash
curl -fsSL https://raw.githubusercontent.com/elaboratecl/xray-bbr-nano/main/vps/tune-vps.sh | sudo bash
```

---

## Конфигурация (`xray-nano.json`)

Пример файла — [`config.example.json`](config.example.json):

```json
{
  "localListen": "0.0.0.0:10810",
  "localUUID": "GENERATED_LOCAL_UUID",
  "remoteAddr": "YOUR_VPS_IP:443",
  "remoteIP": "YOUR_VPS_IP",
  "remoteUUID": "YOUR_3XUI_VLESS_UUID",
  "remoteSNI": "your-sni.example.com",
  "remotePubK": "YOUR_REALITY_PUBLIC_KEY",
  "remoteSID": "YOUR_REALITY_SHORT_ID",
  "remoteSPX": "/",
  "fingerprint": "firefox",
  "mtu": 1460,
  "fastRTTMs": 60,
  "degradeRTTMs": 0,
  "enableXUDPCarrier": true
}
```

- `mtu` — точный Path MTU до VPS (автоподбирается установщиком).
- `fastRTTMs` — порог чистого маршрута для охотника (`minRTT + 8 мс`; `0` — отключить охотник).
- `degradeRTTMs` — порог деградации XUDP-носителя (`0` — авторасчёт относительно `fastRTTMs`).
- `enableXUDPCarrier` — `true` включает единый мультиплексный XUDP-носитель для Discord/игр.

---

## Воспроизводимая сборка (Security & Transparency)

Все бинарники в [Releases](https://github.com/elaboratecl/xray-bbr-nano/releases) собираются **исключительно через GitHub Actions** ([`.github/workflows/release.yml`](.github/workflows/release.yml)) напрямую из официальных исходников:
- [`microsoft/WSL2-Linux-Kernel`](https://github.com/microsoft/WSL2-Linux-Kernel) (`linux-msft-wsl-6.18.y`) + [`kernel/build-nano-kernel.sh`](kernel/build-nano-kernel.sh)
- [`XTLS/Xray-core`](https://github.com/XTLS/Xray-core) + [`cmd/xray-nano/main.go`](cmd/xray-nano/main.go)
- Официальный образ `alpine:3.21` + `iproute2`

---

## Лицензия

MIT — см. [`LICENSE`](LICENSE).
