# ESP32 serial Bluetooth controller

Use an original ESP32-WROOM-32 board with its onboard USB-to-UART bridge as a dual-mode Bluetooth controller. The firmware uses the ESP-IDF controller directly through VHCI. UART0 carries binary H4 on GPIO1 (TX) and GPIO3 (RX) at 921600 baud, 8N1, without flow control. Leave those pins free. Close serial monitors before opening the port.

## Build and flash

From the repository root, build the board firmware inside Docker. The image contains the entire ESP-IDF toolchain.

```sh
mkdir -p .build/esp32-hci
docker run --rm --network none \
  -v "$PWD/Addons/ESP32HCI:/src:ro" \
  -v "$PWD/.build/esp32-hci:/out" \
  -w /src espressif/idf:v5.4.2 \
  bash -ec 'cmake -S /src -B /out -G Ninja -DIDF_TARGET=esp32 -DSDKCONFIG=/out/sdkconfig && cmake --build /out -j 6'
```

Flashing replaces the firmware on the selected board. Check the port and substitute your board's device name before running this command. This build targets the 4 MB module.

```sh
port=/dev/cu.usbserial-0001
(cd .build/esp32-hci && uvx --no-cache --from esptool==4.8.1 esptool.py --chip esp32 --port "$port" --baud 460800 write_flash @flash_args)
```

The board boots directly into controller mode. The ESP32 ROM can still print boot messages. The serial backend waits for HCI Reset Complete before sending guest traffic.

## Test and use

The optional hardware test runs two simulated guest sessions through the real host HCI server. It checks reset, local version, commands, Classic and LE features, and buffer sizes. It does not pair or connect to nearby devices.

```sh
zsh VPhoneExecutable/VPhoneVirtualization/Tests/run-hci-server-tests.sh "$port"
```

Use a Core Bundle built with serial support and an iPhone guest with the [hardware Bluetooth transport](../../Documents/en/machines/bluetooth-hci.md) installed. In Launchpad, start the VM normally. With hardware Bluetooth enabled and no free standard USB Bluetooth dongle, the startup picker offers connected USB serial devices. Choose the flashed board and click **Use Controller**. A serial bridge alone cannot identify the firmware on the board.

In the VM window, **Device → Input → Bluetooth Controller…** lets you select the serial port, automatic USB dongle selection, or Off. Save, stop the VM and start it again. This Mac remembers the serial choice for that VM and USB location. If you move the board, choose it again. If the Bluetooth address changes, restart the guest when prompted before pairing.

To override the saved choice for a single launch, use the CLI in `VPhone.bundle/Contents/MacOS`.

```sh
vphone-cli vm config myphone --hardware-bluetooth
vphone-cli vm launch myphone --bluetooth-serial "$port"
```

The serial option applies to one launch, including a detached launch. Omitting it uses the saved choice or automatic USB Bluetooth selection. Headless boots fail when the saved bridge is missing. Capture and HCI compatibility handling apply to both transports. The serial link has no hardware flow control.
