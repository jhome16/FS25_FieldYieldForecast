# FS25_FieldYieldForecast

**Field Yield Forecast** - see how much each of your fields will yield before you harvest it.

- A HUD panel lists every field your farm owns. Select a field and a crop to see the projected yield in litres and tonnes, per hectare or acre.
- Uses the field's measured size, including ground you have added or removed.
- Averages fertilizer, lime, plowing, weeds, rolling and mulching across up to 60 points on the field.
- Pick any crop to see what it would yield on that field, or leave it on "Planted crop".
- Can be calibrated from your own harvests.
- The panel can be moved and resized with the mouse, and remembers where you put it.
- Available in 11 languages: en, de, fr, es, it, pl, cz, ru, br, nl, tr.

## Works with

The mod works on its own with the base game. These mods are picked up automatically when installed:

- **Precision Farming:** its soil type, pH, nitrogen and seed rate yield replaces the base game bonus.
- **Crop Rotation** (1.0.1.0 from ModHub): its yield bonus or penalty for the planted crop is included, worked out the same way the game does at harvest.
- **Row Crop System:** the planted crop is found between the rows. When it is used with Crop Rotation, the game drops Crop Rotation's bonus on row crops at harvest, so the forecast leaves it out too and the panel shows how much was lost, for example "+5% lost to Row Crop System". Penalties still count, and crops that are not row crops keep the full bonus.

## Keys

The keys can be adjusted in the game's controls menu.

- Show/hide panel: left Alt + Y
- Select field: left Alt + Up/Down
- Select crop: left Alt + Left/Right
- Mouse cursor: left Alt + M. Click a field to select it, click or scroll on the Crop line to change the crop, drag the title bar to move the panel, and drag the bottom-left corner or scroll on the title bar to resize it.

## Checking and calibrating

After a harvest, open the console (`~`) and type `fyfHarvestReport`. The report in `log.txt` shows the forecast from before the harvest, so you can compare it with what you got. Select the field in the panel before you start harvesting.

If a crop keeps coming in more than about 2% off, calibrate it:

- `fyfCalibrate <field> <actual litres>` uses the forecast kept from before that field's harvest, for example `fyfCalibrate 93 136109`.
- `fyfCalibrate <crop> <forecast litres> <actual litres>` takes both numbers, for example `fyfCalibrate MAIZE 98623 84170`.
- `fyfCalibrate` lists the calibrations, and `fyfCalibrate MAIZE clear` removes one.

Calibrations are saved in `modSettings/FS25_FieldYieldForecast.xml`. `fyfResetPosition` puts the panel back where it started.

## Download and install

1. Open the [latest release](https://github.com/jhome16/FS25_FieldYieldForecast/releases/latest) and download `FS25_FieldYieldForecast.zip`.
   Direct link: https://github.com/jhome16/FS25_FieldYieldForecast/releases/latest/download/FS25_FieldYieldForecast.zip
2. Put the zip file, without unzipping it, in your mods folder:
   - Windows: `Documents\My Games\FarmingSimulator2025\mods`
   - Mac: `~/Library/Application Support/FarmingSimulator2025/mods`
3. Start the game and enable the mod in your savegame.

Do not use "Code > Download ZIP" on this page. That zip has an extra folder level and the game will not load it.

<img width="3840" height="2160" alt="YF_2" src="https://github.com/user-attachments/assets/45901c04-b0d3-4417-a706-78db68451280" />

<img width="3840" height="2160" alt="YF_1" src="https://github.com/user-attachments/assets/f6a1e6aa-833a-4fa8-bee4-fa9cd9d30326" />



