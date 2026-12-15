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

Build the VPhone scheme and use the CLI in that build's `VPhone.bundle/Contents/MacOS`. Follow the [hardware Bluetooth setup](../../Documents/en/machines/bluetooth-hci.md) for an iPhone guest on iOS 26 or later. If you already use custom patch overrides, preserve them when running `fw set-patches`, which replaces the complete override lists.

```sh
vphone-cli vm config myphone --hardware-bluetooth
vphone-cli vm launch myphone --bluetooth-serial "$port"
```

The serial option applies to one launch, including a detached launch. Omitting it uses the usual USB Bluetooth selection. Capture and the existing HCI compatibility handling apply to both transports. The serial link has no hardware flow control. High-throughput workloads such as sustained audio need separate validation.
