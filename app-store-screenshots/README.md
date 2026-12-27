# App Store screenshot designs

Edit `copy.json` to change headlines and subtitles. Run the renderer from the repository root.

For the local visual editor, run `python3 app-store-screenshots/server.py` from the repository root and open http://127.0.0.1:8765. Edit the text and select **Kaydet ve PNG üret** to regenerate exports.

```bash
swift app-store-screenshots/render.swift
```

For the pictures of the Microsoft Store, put the captures of the workflow **Windows Store package** into `screenshots/windows/en-US/` and run `swift app-store-screenshots/render.swift windows`. The texts are in `copy-windows.json`, the result is in `export/windows/en-US/`.

PNG files are written to `app-store-screenshots/export/{ios,macos}/{locale}/{display type}/`.
The renderer uses the existing screenshots in `screenshots/apple` and requires macOS.
Run `ascelerate screenshot run` to capture the iPhone and iPad screens again, and `app-store-screenshots/capture-mac.sh` to capture the Mac screens. The terminal needs the macOS permission for screen recording to capture the Mac screens.
Mac captures currently exist in English only. Capture Turkish Mac screens before exporting a Turkish Mac set.

After reviewing the images, upload using ASCelerate with the appropriate app record and platform.

## YUZU AppScreen

The MIT-licensed upstream editor is cloned into the ignored `yuzu-appscreen/` directory.
To restore it in a fresh checkout, run

```bash
git clone https://github.com/YUZU-Hub/appscreen.git app-store-screenshots/yuzu-appscreen
python3 app-store-screenshots/yuzu-server.py
```

Open `http://127.0.0.1:8766/app-store-screenshots/yuzu-appscreen/index.html?device=phone&lang=en-US`.
Use `device=tablet` or `device=mac` to switch device. Mac currently supports English captures only.
Add `&export=1` to render and save PNG files into `app-store-screenshots/yuzu-export/`.
The import uses `copy.json` and the original captures under `screenshots/apple/`.
