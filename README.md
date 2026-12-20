# Power Widget

A Windows desktop widget that estimates how much power a PC is using, in watts and units (kWh), and what it costs in rupees. It includes a dashboard with daily and monthly totals.

## Install on a PC

Needs Windows 10 or 11. Nothing else has to be installed, and no administrator rights are needed.

1. On this page, choose **Code**, then **Download ZIP**.
2. Right-click the ZIP file, choose **Extract All**, and open the extracted folder.
3. Double-click **Install.cmd**. If Windows shows a warning, choose **More info**, then **Run anyway**.

The widget is installed in `Power Widget` in your user folder, starts straight away, and starts again at every sign-in.

To update, close the widget and repeat the same steps. Your settings and usage log are kept.

## Use

- Drag the widget to move it.
- Right-click it to open the dashboard or settings, keep it on top, or close it.
- Each PC keeps its own log. Nothing is sent anywhere.

## Settings

Right-click the widget and choose **Open settings**, then restart the widget after a change.

- `tariff`: Mahavitaran (MSEDCL) residential rates from 1 April 2026. Change these for another provider or when the rates change.
- `householdUnitsPerMonth`: your home's monthly units, which decides the slab rate.
- `monitors`: typical watts for each external monitor, by name. Others use `otherMonitor`.
- `cpuIdle`, `cpuMax`: used only when the processor does not report its own power.
- `nvidiaMax`: the most an NVIDIA GPU can draw. The installer fills this in if the GPU reports it.

## Accuracy

The figures are estimates. Processor power is measured on PCs that report it, which includes many Intel ones. Graphics cards, screens, drives and USB devices are estimated. AMD graphics cards are not counted separately.

## Remove

Close the widget, then delete the `Power Widget` folder in your user folder and `Power Widget` in the Startup folder (press Windows+R and enter `shell:startup`).
